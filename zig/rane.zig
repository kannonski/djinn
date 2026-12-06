//! Controller mode: a Rane ONE MKII, while plugged in, plays the decks. Its
//! platters move the tracks like records, its buttons and pads play them, its
//! browse knobs pick from the library, and its own mixer mixes them: each
//! deck plays on its own pair of USB outputs (Engine.split). The protocol is
//! Serato DJ Pro's, read off the wire; see README.

const std = @import("std");
const builtin = @import("builtin");
const djinn = @import("djinn");
const midi = @import("midi.zig");
const output = @import("output.zig");
const Server = @import("server.zig").Server;
const sectioncache = @import("sectioncache.zig");
const Library = @import("library.zig").Library;
const Engine = djinn.engine.Engine;
const Platter = djinn.platter.Platter;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.rane);

/// Its MIDI ports' and its audio device's names contain this.
pub const name: [:0]const u8 = "Rane ONE";
/// Frames a period on its sound card, for the platters.
const period = 128;

/// Tempo fader ranges, cycled by RANGE.
const ranges = [_]f32{ 0.08, 0.16, 0.5 };
/// What PITCH BEND +/- add to the motor's speed while held.
const bend = 0.04;
/// A second push of a deck's knob this soon after the first: an instant double.
const double_push_ns = 400 * std.time.ns_per_ms;
/// Hot cue colours, Serato's first three then more: 2 bits each of red, green, blue.
const cue_colours = [8]u8{ 0x30, 0x38, 0x03, 0x3C, 0x0C, 0x33, 0x0F, 0x22 };

/// A section pad's colour, as the page draws its name (LABEL_INK); white
/// when unnamed.
fn sectionColour(label: ?[]const u8) u8 {
    const l = label orelse return 0x2A;
    const Ink = struct { name: []const u8, rgb: u8 };
    const inks = [_]Ink{
        .{ .name = "intro", .rgb = 0x0B },     .{ .name = "outro", .rgb = 0x0B },
        .{ .name = "verse", .rgb = 0x23 },     .{ .name = "buildup", .rgb = 0x23 },
        .{ .name = "chorus", .rgb = 0x3C },    .{ .name = "drop", .rgb = 0x3C },
        .{ .name = "break", .rgb = 0x36 },     .{ .name = "breakdown", .rgb = 0x36 },
        .{ .name = "inst", .rgb = 0x0D },      .{ .name = "cooldown", .rgb = 0x0D },
        .{ .name = "bridge", .rgb = 0x38 },    .{ .name = "solo", .rgb = 0x3D },
    };
    for (inks) |x| if (std.mem.eql(u8, x.name, l)) return x.rgb;
    return 0x2A;
}
/// The FX section: ARM 1-6 and the joystick on this channel, the HW/SW
/// button, PARAMETER and DEPTH on 16 (15 here), the paddles on 9 and 10.
const fx_ch = 14;
const fx_paddle = 16;
const fx_hw_sw = 41;
const fx_parameter = 3;
const fx_depth = 4;
const joystick_n = 81;
const joystick_s = 85;

/// The motor's speed command per unit of rate (measured: 8192 ± 2048 is ±0.2).
const speed_units = 10000.0;

/// The first note of each page of pads; the Rane picks the page with its pad
/// mode buttons (Serato lights all of them).
const pad_pages = [_]u8{ 20, 28, 80, 90, 100 };
/// Pad mode buttons, on the pads' channel.
const mode_hot_cue = 0;
/// SAVED LOOP: the sections.
const mode_sections = 13;
const mode_stems = 12;
/// Stems mode, pads 1-4 and their colours (as the page draws them, COL).
const pad_stems = [4]djinn.engine.Stem{ .vocals, .other, .bass, .drums };
const stem_colours = [4]u8{ 0x36, 0x0E, 0x17, 0x3D };
/// Pads 5-8.
const pad_presets = [4]djinn.engine.StemPreset{ .acapella, .instrumental, .beat, .all };
const dim = 0x40;

/// Pad `n` of any page.
fn padSlot(n: u8) ?u3 {
    for (pad_pages) |base| if (n >= base and n < base + 8) return @intCast(n - base);
    return null;
}

fn stemPadColour(k: *const djinn.engine.Deck, slot: u3, preset: ?djinn.engine.StemPreset) u8 {
    if (slot < 4) {
        const on = k.stems[@intFromEnum(pad_stems[slot])].load(.monotonic) > 0.5;
        return stem_colours[slot] | @as(u8, if (on) 0 else dim);
    }
    return if (preset == pad_presets[slot - 4]) 0x3F else dim | 0x3F;
}

pub const Rane = struct {
    gpa: Allocator,
    io: Io,
    engine: *Engine,
    server: *Server,
    library: ?*Library,
    dev: *midi.Device = undefined,
    task: ?Io.Future(void) = null,
    /// Set to hand the Rane back and stop.
    quit: std.atomic.Value(bool) = .init(false),
    /// Messages for the controller's thread from CoreMIDI's.
    inbox: djinn.ring.Ring([3]u8, 1024) = .{},
    /// The rate each motor turns its platter at, 0 when off (f64 bits): read
    /// on CoreMIDI's thread.
    target: [2]std.atomic.Value(u64) = @splat(.init(0)),

    // CoreMIDI's thread
    platters: [2]Platter = .{ .{}, .{} },
    count: [2]?u7 = .{ null, null },

    // The controller's thread
    shift: bool = false,
    cue_held: [2]bool = .{ false, false },
    /// When each deck's knob was last pushed (ns, awake clock).
    pushed: [2]i96 = .{ 0, 0 },
    tempo: [2][2]u8 = @splat(.{ 64, 0 }),
    range: [2]usize = .{ 0, 0 },
    /// Where each tempo fader puts the pitch.
    fader: [2]?f32 = .{ null, null },
    /// The fader moves the pitch; once sync has moved it, not until the
    /// fader reaches it.
    caught: [2]bool = .{ true, true },
    bent: [2]f32 = .{ 0, 0 },
    loop_beats: [2]f32 = .{ 4, 4 },
    /// CFX lit: the filter knob filters the deck.
    cfx: [2]bool = .{ false, false },
    filter_knob: [2]u7 = .{ 64, 64 },
    motor: [2]?bool = .{ null, null },
    speed: [2]?u14 = .{ null, null },
    /// Last value sent to each channel's notes, -1 for none.
    leds: [16][128]i16 = @splat(@splat(-1)),
    display: ?[20]u8 = null,
    batch: Batch = .{},
    tick: u64 = 0,
    /// The FX section drives djinn's rack (HW/SW at 127, taken for SW);
    /// null until the Rane says.
    fx_sw: ?bool = null,
    arm_held: [djinn.rack.slots]bool = @splat(false),
    /// PARAMETER turned while ARM was held: the slot's effect changed, so
    /// letting go does not arm it.
    arm_turned: [djinn.rack.slots]bool = @splat(false),
    paddle: [2]bool = .{ false, false },
    /// DEPTH, applied a tick later: a paddle move sends it too, as 64.
    depth: ?u7 = null,
    depth_tick: u64 = 0,

    fn start(r: *Rane) !void {
        r.dev = try midi.Device.open(r.gpa, name, .{ .ctx = r, .on = onMidi });
        errdefer r.dev.close();
        for (&r.engine.decks) |*k| k.vinyl.on.store(true, .monotonic);
        r.engine.split.store(true, .monotonic);
        r.engine.exact_cues.store(true, .monotonic);
        r.task = try r.io.concurrent(run, .{r});
    }

    /// Hands the Rane back: LEDs off, motors stopped, out of host mode.
    fn stop(r: *Rane) void {
        r.quit.store(true, .release);
        if (r.task) |*t| t.await(r.io);
        r.task = null;
        for (&r.engine.decks) |*k| k.vinyl.on.store(false, .monotonic);
        r.engine.split.store(false, .monotonic);
        r.engine.exact_cues.store(false, .monotonic);
        r.dev.close();
    }

    fn onMidi(ctx: *anyopaque, msg: []const u8, t: i64) void {
        const r: *Rane = @ptrCast(@alignCast(ctx));
        if (msg[0] == 0xF0 or msg.len < 2) return;
        const kind = msg[0] & 0xF0;
        const ch = msg[0] & 0x0F;
        if (ch < 2 and msg.len == 3) {
            const d: u1 = @intCast(ch);
            if (kind == 0xB0 and msg[1] == 6) {
                r.count[d] = @intCast(msg[2]);
                return;
            }
            if (kind == 0xE0) {
                const c = r.count[d] orelse return;
                r.count[d] = null;
                const p = &r.platters[d];
                p.target = @bitCast(r.target[d].load(.monotonic));
                r.engine.decks[d].vinyl.set(p.update(c, @intCast(@as(u16, msg[1]) | @as(u16, msg[2]) << 7), t));
                return;
            }
            if (kind == 0xB0 and msg[1] == 69) r.platters[d].nominal = if (msg[2] != 0) 2700 else 2000;
        }
        _ = r.inbox.push(.{ msg[0], msg[1], if (msg.len > 2) msg[2] else 0 });
    }

    fn run(r: *Rane) void {
        r.hello();
        var tick: u64 = 0;
        while (!r.quit.load(.acquire)) : (tick += 1) {
            r.tick = tick;
            while (r.inbox.pop()) |m| r.handle(m);
            if (r.depth) |v| if (tick > r.depth_tick) {
                r.depth = null;
                r.server.rack.setAmount(r.io, &r.engine.decks, null, @as(f32, @floatFromInt(v)) / 127);
            };
            if (tick % 10 == 0) r.update(tick);
            if (tick % 250 == 0) r.dev.send(&.{ 0xF0, 0x00, 0x20, 0x7F, 0x05, 0xF7 });
            r.io.sleep(.fromMilliseconds(1), .awake) catch break;
        }
        r.goodbye();
    }

    fn hello(r: *Rane) void {
        r.dev.send(&.{ 0xF0, 0x00, 0x20, 0x7F, 0x13, 0xF7 });
        // Every control's position, as if each moved.
        r.dev.send(&.{ 0xF0, 0x00, 0x20, 0x7F, 0x00, 0xF7 });
        log.info("controller: {s}", .{name});
    }

    fn goodbye(r: *Rane) void {
        r.releasePaddles();
        for (0..2) |d| r.batch.add(&.{ 0xB0 | @as(u8, @intCast(d)), 68, 127 });
        for (&r.leds, 0..) |*notes, ch| for (notes, 0..) |v, n| if (v > 0) r.batch.add(&.{ 0x90 | @as(u8, @intCast(ch)), @intCast(n), 0 });
        r.flush();
        r.dev.send(&.{ 0xF0, 0x00, 0x20, 0x7F, 0x04, 0xF7 });
        r.dev.send(&.{ 0xF0, 0x00, 0x20, 0x7F, 0x14, 0xF7 });
    }

    fn handle(r: *Rane, m: [3]u8) void {
        const kind = m[0] & 0xF0;
        const ch = m[0] & 0x0F;
        const note = kind == 0x90 or kind == 0x80;
        const down = kind == 0x90 and m[2] != 0;
        const e = r.engine;
        switch (ch) {
            0, 1 => {
                const d: u1 = @intCast(ch);
                if (note) switch (m[1]) {
                    // START while CUE is held keeps the preview playing.
                    0 => if (down and r.loaded(d)) e.play(d, r.cue_held[d] or !e.decks[d].playing.load(.monotonic)),
                    1 => {
                        r.cue_held[d] = down;
                        if (r.loaded(d)) e.cue(d, down);
                    },
                    2 => if (down) r.toggleSync(d),
                    6 => if (down) r.push(d),
                    11 => r.bent[d] = if (down) bend else 0,
                    12 => r.bent[d] = if (down) -bend else 0,
                    43 => if (down) {
                        r.range[d] = (r.range[d] + 1) % ranges.len;
                        log.info("deck {c}: tempo range ±{d}%", .{ deckName(d), ranges[r.range[d]] * 100 });
                        r.tempoFader(d);
                    },
                    71 => if (down) e.decks[d].toggleStemPreset(.acapella),
                    73 => if (down) e.decks[d].toggleStemPreset(.instrumental),
                    82 => if (down) {
                        r.cfx[d] = !r.cfx[d];
                        r.filter(d);
                    },
                    else => {},
                } else if (kind == 0xB0) switch (m[1]) {
                    0 => r.browse(if (m[2] < 64) @as(i32, m[2]) else @as(i32, m[2]) - 128),
                    9, 41 => {
                        r.tempo[d][@intFromBool(m[1] == 41)] = m[2];
                        r.tempoFader(d);
                    },
                    26 => {
                        r.filter_knob[d] = @intCast(m[2]);
                        r.filter(d);
                    },
                    else => {},
                };
            },
            4, 5 => {
                const d: u1 = @intCast(ch - 4);
                if (down) if (padSlot(m[1])) |slot| {
                    switch (r.server.pad_mode[d].load(.monotonic)) {
                        .stems => r.stemPad(d, slot),
                        .cues => if (r.loaded(d)) r.cuePad(d, slot),
                        .sections => r.sectionPad(d, slot),
                    }
                } else switch (m[1]) {
                    mode_stems => r.server.pad_mode[d].store(if (r.server.pad_mode[d].load(.monotonic) == .stems) .cues else .stems, .monotonic),
                    mode_sections => r.server.pad_mode[d].store(.sections, .monotonic),
                    // HOT CUE, and the modes djinn has not: the pads cue.
                    mode_hot_cue, 7, 11 => r.server.pad_mode[d].store(.cues, .monotonic),
                    63 => e.loop(d, r.loop_beats[d]),
                    52 => r.resizeLoop(d, 0.5),
                    53 => r.resizeLoop(d, 2),
                    // SHIFT + PARAM ◂ / ▸: bar 1 a beat earlier / later.
                    40, 41 => if (r.shift and r.loaded(d)) e.shiftBar(d, if (m[1] == 40) -1 else 1),
                    else => {},
                };
            },
            8, 9 => if (note and m[1] == fx_paddle and r.fx_sw == true) {
                const d: u1 = @intCast(ch - 8);
                r.depth = null;
                r.paddle[d] = down;
                r.server.rack.engage(r.io, &e.decks, d, down);
            },
            fx_ch => if (note and r.fx_sw == true) switch (m[1]) {
                0...djinn.rack.slots - 1 => r.armButton(m[1], down),
                joystick_n, joystick_s => if (down) r.server.rack.stepBeats(r.io, &e.decks, null, if (m[1] == joystick_n) 1 else -1),
                else => {},
            },
            15 => if (note) switch (m[1]) {
                50 => r.shift = down,
                fx_hw_sw => r.fxMode(down),
                else => {},
            } else if (kind == 0xB0 and r.fx_sw == true) switch (m[1]) {
                fx_depth => {
                    r.depth = @intCast(m[2]);
                    r.depth_tick = r.tick;
                },
                fx_parameter => r.turnParameter(if (m[2] < 64) @as(i32, m[2]) else @as(i32, m[2]) - 128),
                else => {},
            },
            else => {},
        }
    }

    /// ARM arms or disarms its slot when let go, unless PARAMETER turned
    /// meanwhile. Some presses send a note-off first.
    fn armButton(r: *Rane, i: usize, down: bool) void {
        if (down) {
            r.arm_held[i] = true;
            r.arm_turned[i] = false;
            return;
        }
        if (!r.arm_held[i]) return;
        r.arm_held[i] = false;
        if (r.arm_turned[i]) return;
        r.server.rack.toggleArm(r.io, &r.engine.decks, i);
        r.server.keepRack();
    }

    /// While ARM is held: its slot's effect, the next or the one before.
    fn turnParameter(r: *Rane, by: i32) void {
        var turned = false;
        for (&r.arm_held, &r.arm_turned, 0..) |held, *t, i| if (held) {
            r.server.rack.turnKind(r.io, &r.engine.decks, i, by);
            t.* = true;
            turned = true;
        };
        if (turned) r.server.keepRack();
    }

    fn fxMode(r: *Rane, sw: bool) void {
        if (r.fx_sw == sw) return;
        r.fx_sw = sw;
        log.info("FX: {s} (HW/SW at {d})", .{ if (sw) "djinn's" else "the Rane's own", @as(u8, if (sw) 127 else 0) });
        @memset(r.leds[fx_ch][0..djinn.rack.slots], -1);
        if (!sw) r.releasePaddles();
    }

    fn releasePaddles(r: *Rane) void {
        for (&r.paddle, 0..) |*p, d| if (p.*) {
            p.* = false;
            r.server.rack.engage(r.io, &r.engine.decks, @intCast(d), false);
        };
    }

    /// Stems mode: pads 1-4 turn a stem off or back on, 5-8 set a preset.
    fn stemPad(r: *Rane, d: u1, slot: u3) void {
        const k = &r.engine.decks[d];
        if (slot < 4) k.toggleStem(pad_stems[slot]) else k.toggleStemPreset(pad_presets[slot - 4]);
    }

    /// A hot cue pad: the cue there, or one set here. SHIFT clears it.
    fn cuePad(r: *Rane, d: u1, slot: u3) void {
        r.engine.hotCue(d, slot, r.shift);
    }

    /// A section pad: that section's start, at once (`Server.padsLocked`).
    fn sectionPad(r: *Rane, d: u1, slot: u3) void {
        const e = r.engine;
        const beat = b: {
            e.lock.lockUncancelable(r.io);
            defer e.lock.unlock(r.io);
            if (e.loaded[d] == null) return;
            var buf: [8]sectioncache.Pad = undefined;
            const ps = r.server.padsLocked(d, &buf);
            if (slot >= ps.len) return;
            break :b ps[slot].beat;
        };
        e.barJump(d, beat, true);
    }

    fn loaded(r: *Rane, d: u1) bool {
        r.engine.lock.lockUncancelable(r.io);
        defer r.engine.lock.unlock(r.io);
        return r.engine.loaded[d] != null;
    }

    fn tempoFader(r: *Rane, d: u1) void {
        const v: i32 = @as(i32, r.tempo[d][0]) << 7 | r.tempo[d][1];
        // Top (0) is slowest; the centre detent reads 8192 give or take.
        const x: f32 = if (@abs(v - 8192) < 48) 0 else @as(f32, @floatFromInt(v - 8192)) / 8192;
        const before = r.fader[d];
        const now = x * ranges[r.range[d]];
        r.fader[d] = now;
        const k = &r.engine.decks[d];
        if (k.sync.load(.monotonic)) return;
        if (!r.caught[d]) {
            const p = k.pitch.load(.monotonic);
            const crossed = if (before) |b| (b - p) * (now - p) <= 0 else false;
            if (!crossed and @abs(now - p) > 0.002) return;
            r.caught[d] = true;
        }
        k.setPitch(now);
    }

    fn filter(r: *Rane, d: u1) void {
        const v: f32 = @floatFromInt(@as(i32, r.filter_knob[d]) - 64);
        const x: f32 = if (!r.filtering(d)) 0 else if (v < 0) v / 64 else v / 63;
        r.engine.decks[d].setFilter(x);
    }

    // The centre detent reads 63 or 64.
    fn filtering(r: *const Rane, d: u1) bool {
        return r.cfx[d] and @abs(@as(i32, r.filter_knob[d]) - 64) > 1;
    }

    fn toggleSync(r: *Rane, d: u1) void {
        const e = r.engine;
        const on = !e.decks[d].sync.load(.monotonic);
        // The deck that followed until now keeps its tempo, not its fader's.
        for (0..2) |i| if (e.decks[i].sync.load(.monotonic)) {
            r.caught[i] = false;
        };
        e.setSync(d, on);
    }

    fn resizeLoop(r: *Rane, d: u1, by: f32) void {
        r.loop_beats[d] = std.math.clamp(r.loop_beats[d] * by, 1.0 / 32.0, 64);
        const looping = blk: {
            r.engine.lock.lockUncancelable(r.io);
            defer r.engine.lock.unlock(r.io);
            const t = r.engine.loaded[d] orelse return;
            break :blk t.marks.looping.load(.monotonic);
        };
        if (looping) r.engine.loop(d, r.loop_beats[d]);
    }

    fn browse(r: *Rane, by: i32) void {
        const lib = r.library orelse return;
        const at = lib.browse(by) orelse return;
        log.info("[{d}/{d}] {s}", .{ lib.cursor_row.load(.monotonic) +% 1, lib.view_count.load(.monotonic), lib.name(at) });
    }

    /// A deck's knob pushed: the track the knobs are on loads; pushed again
    /// at once, the deck doubles the other.
    fn push(r: *Rane, d: u1) void {
        const now = Io.Timestamp.now(r.io, .awake).nanoseconds;
        if (now - r.pushed[d] < double_push_ns) {
            r.pushed[d] = 0;
            // Its fader takes the pitch back once it gets there.
            if (r.server.double(d)) r.caught[d] = false;
            return;
        }
        r.pushed[d] = now;
        r.load(d);
    }

    fn load(r: *Rane, d: u1) void {
        const lib = r.library orelse return;
        const at = lib.cursor.load(.monotonic);
        if (at >= lib.len()) return;
        if (r.engine.decks[d].playing.load(.monotonic)) return log.warn("deck {c} is playing: stop it to load", .{deckName(d)});
        log.info("deck {c} ← {s}", .{ deckName(d), lib.name(at) });
        r.server.loadFile(d, lib.path(at));
    }

    /// Motors, LEDs and the display, from the engine.
    fn update(r: *Rane, tick: u64) void {
        const e = r.engine;
        const blink = tick / 250 % 2 == 1;
        var bpm: [2]f64 = .{ 0, 0 };
        for (0..2) |i| {
            const d: u1 = @intCast(i);
            const k = &e.decks[d];
            const playing = k.playing.load(.monotonic);
            const rate = 1 + k.pitch.load(.monotonic) + r.bent[d];
            r.target[d].store(@bitCast(@as(f64, if (playing) rate else 0)), .monotonic);
            const units: u14 = @intFromFloat(std.math.clamp(8192 + @round((rate - 1) * speed_units), 0, 16383));
            if (r.speed[d] != units) {
                r.batch.add(&.{ 0xB0 | @as(u8, d), 106, @intCast(units >> 7) });
                r.batch.add(&.{ 0xB0 | @as(u8, d), 74, @intCast(units & 127) });
                r.speed[d] = units;
            }
            if (r.motor[d] != playing) {
                r.batch.add(&.{ 0xB0 | @as(u8, d), if (playing) 67 else 68, 127 });
                r.motor[d] = playing;
            }

            var hot: [8]bool = @splat(false);
            var pads: [8]sectioncache.Pad = undefined;
            var n_pads: usize = 0;
            var at_cue = false;
            var looping = false;
            var has = false;
            {
                e.lock.lockUncancelable(r.io);
                defer e.lock.unlock(r.io);
                if (e.loaded[d]) |t| {
                    has = true;
                    for (&hot, &t.marks.hot) |*h, *m| h.* = m.load(.monotonic) != djinn.engine.unset;
                    n_pads = r.server.padsLocked(d, &pads).len;
                    const cue = t.marks.cue.load(.monotonic) >> djinn.engine.fp_shift;
                    at_cue = @abs(@as(i64, @intCast(k.frame())) - @as(i64, @intCast(cue))) < t.sample_rate / 50;
                    looping = t.marks.looping.load(.monotonic);
                    bpm[d] = t.analysis.bpm * rate;
                }
            }
            const play_led: u8 = if (!has) 16 else if (playing or blink) 12 else 4;
            const cue_led: u8 = if (!has) 1 else if (playing or at_cue or blink) 127 else 1;
            r.led(d, 0, play_led);
            r.led(d, 4, play_led);
            r.led(d, 1, cue_led);
            r.led(d, 5, cue_led);
            r.led(d, 2, if (k.sync.load(.monotonic)) 127 else 1);
            r.led(d, 11, if (r.bent[d] > 0) 127 else 1);
            r.led(d, 12, if (r.bent[d] < 0) 127 else 1);
            r.led(d, 43, 1);
            const preset = k.stemPreset();
            r.led(d, 71, if (preset == .acapella) 127 else 1);
            r.led(d, 73, if (preset == .instrumental) 127 else 1);
            r.led(d, 82, if (r.cfx[d] and !(r.filtering(d) and blink)) 127 else 1);
            const pc: u8 = 4 + @as(u8, d);
            const mode = r.server.pad_mode[d].load(.monotonic);
            r.led(pc, mode_hot_cue, if (mode == .cues) 127 else 1);
            r.led(pc, mode_sections, if (mode == .sections) 127 else 1);
            r.led(pc, mode_stems, if (mode == .stems) 127 else 1);
            for (0..8) |slot| {
                const v: u8 = switch (mode) {
                    .stems => stemPadColour(k, @intCast(slot), preset),
                    .cues => if (hot[slot]) cue_colours[slot] else 0,
                    .sections => if (slot < n_pads) sectionColour(pads[slot].label) else 0,
                };
                // On every page: which one the Rane shows is its own.
                for (pad_pages) |base| r.led(pc, base + @as(u8, @intCast(slot)), v);
            }
            r.led(pc, 63, if (looping) 127 else 1);
        }
        if (r.fx_sw == true) {
            const v = r.server.rack.view(r.io);
            for (v.armed, 0..) |a, i| r.led(fx_ch, @intCast(i), if (a) 127 else 1);
        }
        r.flush();
        r.showBpm(bpm);
    }

    fn led(r: *Rane, ch: u8, n: u8, v: u8) void {
        if (r.leds[ch][n] == v) return;
        r.leds[ch][n] = v;
        r.batch.add(&.{ 0x90 | ch, n, v });
    }

    /// Each deck's tempo (BPM × 100 in hex nibbles); flags 3 shows deck A's,
    /// 12 deck B's (from Serato's messages).
    fn showBpm(r: *Rane, bpm: [2]f64) void {
        var msg: [26]u8 = @splat(0);
        msg[0..5].* = .{ 0xF0, 0x00, 0x00, 0x17, 0x53 };
        msg[25] = 0xF7;
        const body = msg[5..25];
        for (bpm, 0..) |b, d| {
            if (b <= 0) continue;
            body[0] |= @as(u8, 3) << @intCast(2 * d);
            const v: u16 = @intFromFloat(@min(@round(b * 100), 0xFFFF));
            for (0..4) |i| body[12 + 4 * d + i] = @intCast(v >> @intCast(12 - 4 * i) & 0xF);
        }
        if (r.display) |prev| if (std.mem.eql(u8, &prev, body)) return;
        r.display = body.*;
        r.dev.send(&msg);
    }

    fn flush(r: *Rane) void {
        if (r.batch.len == 0) return;
        r.dev.send(r.batch.buf[0..r.batch.len]);
        r.batch.len = 0;
    }
};

/// Takes the Rane once it is plugged in: its sound card becomes the output
/// and it plays the decks. Unplugged, the decks pause and the output goes
/// back to the one before.
pub const Watcher = struct {
    gpa: Allocator,
    io: Io,
    engine: *Engine,
    server: *Server,
    library: ?*Library = null,
    /// Set by SIGINT or SIGTERM: hand the Rane back, then exit.
    interrupted: *const std.atomic.Value(bool),
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = .init(false),
    /// Guards `rane` against the exit handler.
    lock: Io.Mutex = .init,
    rane: ?*Rane = null,
    /// The output before the Rane's, null for the default.
    before: ?[]const u8 = null,
    before_buf: [256]u8 = undefined,
    before_period: u32 = 0,

    var exiting: ?*Watcher = null;

    pub fn start(w: *Watcher) !void {
        // Its MIDI goes through CoreMIDI only.
        if (builtin.os.tag != .macos) return;
        output.follow();
        w.thread = try std.Thread.spawn(.{}, watch, .{w});
        if (exiting == null) _ = atexit(onExit);
        exiting = w;
    }

    pub fn stop(w: *Watcher) void {
        const t = w.thread orelse return;
        w.done.store(true, .release);
        t.join();
        w.thread = null;
        exiting = null;
    }

    /// The app's Quit ends in exit(): the Rane is handed back all the same.
    fn onExit() callconv(.c) void {
        if (exiting) |w| w.handBack();
    }

    fn watch(w: *Watcher) void {
        var midi_watch = midi.Watch.open() catch |err| return log.warn("{s} not watched for: {t}", .{ name, err });
        defer midi_watch.close();
        var state: enum { away, waiting, failed, on } = .away;
        while (!w.done.load(.acquire)) {
            if (w.interrupted.load(.acquire)) {
                w.handBack();
                std.process.exit(130);
            }
            const here = midi_watch.has(name);
            switch (state) {
                .away, .waiting => if (here) {
                    // Its sound card may come up after its MIDI.
                    if (!output.has(name)) {
                        if (state == .away) log.info("{s}: waiting for its sound card", .{name});
                        state = .waiting;
                    } else state = if (w.join()) .on else .failed;
                } else {
                    state = .away;
                },
                .failed => if (!here) {
                    state = .away;
                },
                .on => if (!here) {
                    w.leave();
                    state = .away;
                },
            }
            midi_watch.wait(0.25);
        }
        w.handBack();
    }

    fn join(w: *Watcher) bool {
        const o = w.server.out;
        w.before = if (o.cfg.device) |d| blk: {
            const n = @min(std.mem.len(d), w.before_buf.len);
            @memcpy(w.before_buf[0..n], d[0..n]);
            break :blk w.before_buf[0..n];
        } else null;
        w.before_period = o.cfg.period_frames;
        o.switchDevice(name, period) catch |err| {
            log.warn("{s}: no sound: {t}", .{ name, err });
            w.back();
            return false;
        };
        var buf: [256]u8 = undefined;
        if (std.ascii.findIgnoreCase(o.deviceName(&buf), name) == null) {
            log.warn("{s}: its sound card did not open", .{name});
            w.back();
            return false;
        }
        const r = w.gpa.create(Rane) catch {
            w.back();
            return false;
        };
        r.* = .{ .gpa = w.gpa, .io = w.io, .engine = w.engine, .server = w.server, .library = w.library };
        r.start() catch |err| {
            log.warn("{s}: {t}", .{ name, err });
            w.gpa.destroy(r);
            w.back();
            return false;
        };
        w.lock.lockUncancelable(w.io);
        w.rane = r;
        w.lock.unlock(w.io);
        w.server.controller.store(name.ptr, .monotonic);
        return true;
    }

    /// Unplugged: decks paused rather than heard on the output before.
    fn leave(w: *Watcher) void {
        for (&w.engine.decks, 0..) |*k, d| if (k.playing.load(.monotonic)) w.engine.play(@intCast(d), false);
        w.handBack();
        w.back();
        log.info("{s} unplugged: decks paused, output back to {s}", .{ name, w.before orelse "the default" });
    }

    fn back(w: *Watcher) void {
        w.server.out.switchDevice(w.before, w.before_period) catch |err| log.warn("output: {t}", .{err});
    }

    fn handBack(w: *Watcher) void {
        w.lock.lockUncancelable(w.io);
        defer w.lock.unlock(w.io);
        const r = w.rane orelse return;
        w.server.controller.store(null, .monotonic);
        r.stop();
        w.gpa.destroy(r);
        w.rane = null;
    }
};

extern "c" fn atexit(f: *const fn () callconv(.c) void) c_int;

/// Short messages sent together.
const Batch = struct {
    buf: [1024]u8 = undefined,
    len: usize = 0,

    fn add(b: *Batch, msg: []const u8) void {
        if (b.len + msg.len > b.buf.len) return;
        @memcpy(b.buf[b.len..][0..msg.len], msg);
        b.len += msg.len;
    }
};

fn deckName(d: u1) u8 {
    return @as(u8, 'A') + d;
}
