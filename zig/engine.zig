//! The engine: two decks, mixer parameters, meters, and the realtime render.
//! Ported from crates/engine/src/{lib,deck,audio}.rs with two changes:
//!
//! - Seek, load and play go through a command queue and the audio thread owns
//!   the playhead. In the Rust engine the callback writes its playhead back at
//!   the end of each block, which drops a seek or load that lands mid-block.
//! - A replaced track is handed back to the control side to be freed; the
//!   audio thread never frees memory.
//!
//! Continuous controls (gain, EQ, pitch...) stay plain atomics: last write wins.

const std = @import("std");
const mixer = @import("mixer.zig");
const Ring = @import("ring.zig").Ring;
const resample = @import("resample.zig");
const interp = @import("interp.zig");
const stretch = @import("stretch.zig");
const sync = @import("sync.zig");
const Analysis = @import("analysis.zig").Analysis;
const Allocator = std.mem.Allocator;
const F32 = std.atomic.Value(f32);
const V4 = mixer.V4;

pub const fp_shift = 32;
pub const fp_one: u64 = 1 << fp_shift;

pub const eq_low = 0;
pub const eq_mid = 1;
pub const eq_high = 2;

/// A decoded track: interleaved stereo f32 at the engine rate.
pub const Track = struct {
    samples: []f32,
    frames: u64,
    sample_rate: u32,
    name: []u8,
    analysis: Analysis,
    /// The analysed beats at `sample_rate`.
    grid: sync.Grid = .{},

    pub fn destroy(t: *Track, gpa: Allocator) void {
        gpa.free(t.samples);
        gpa.free(t.name);
        t.analysis.deinit(gpa);
        t.grid.deinit(gpa);
        gpa.destroy(t);
    }

    pub fn durationSecs(t: *const Track) f32 {
        return @as(f32, @floatFromInt(t.frames)) / @as(f32, @floatFromInt(t.sample_rate));
    }
};

/// Peak since last read. One writer (audio), one reader (control).
pub const Meter = struct {
    bits: std.atomic.Value(u32) = .init(0),

    pub fn bump(self: *Meter, peak: f32) void {
        if (peak > @as(f32, @bitCast(self.bits.load(.monotonic)))) self.bits.store(@bitCast(peak), .monotonic);
    }

    pub fn take(self: *Meter) f32 {
        return @bitCast(self.bits.swap(0, .monotonic));
    }
};

pub const Deck = struct {
    // Written by control, read by audio
    gain: F32 = .init(0.8),
    trim: F32 = .init(1.0),
    pitch: F32 = .init(0.0),
    keylock: std.atomic.Value(bool) = .init(false),
    /// Follow the other deck's tempo and beats. While it does, the audio
    /// thread writes the rate it plays at into `pitch`.
    sync: std.atomic.Value(bool) = .init(false),
    eq: [3]F32 = @splat(.init(1.0)),
    // Published by audio
    playing: std.atomic.Value(bool) = .init(false),
    playhead: std.atomic.Value(u64) = .init(0),

    pub fn setGain(d: *Deck, g: f32) void {
        d.gain.store(mixer.clamp(g, 0, 1), .monotonic);
    }
    pub fn setTrim(d: *Deck, t: f32) void {
        d.trim.store(mixer.clamp(t, 0, 2), .monotonic);
    }
    pub fn setPitch(d: *Deck, p: f32) void {
        d.pitch.store(mixer.clamp(p, -0.5, 0.5), .monotonic);
    }
    pub fn setEq(d: *Deck, band: usize, v: f32) void {
        if (band < 3) d.eq[band].store(mixer.clamp(v, 0, 2), .monotonic);
    }
    pub fn frame(d: *const Deck) u64 {
        return d.playhead.load(.monotonic) >> fp_shift;
    }
};

pub const Cmd = union(enum) {
    load: struct { deck: u1, track: ?*Track },
    seek: struct { deck: u1, frame: u64 },
    play: struct { deck: u1, on: bool },
    handover: struct { to: u1, beats: f32 },
};

pub const Engine = struct {
    gpa: Allocator,
    io: std.Io,
    decks: [2]Deck = .{ .{}, .{} },
    xfade: F32 = .init(0.5),
    master: F32 = .init(0.9),
    meters: [3]Meter = .{ .{}, .{}, .{} }, // deck a, deck b, master
    sample_rate: std.atomic.Value(u32) = .init(0),

    /// Guards `loaded`, the producer end of `cmds` and the consumer end of
    /// `retired`. Hold it while reading a loaded track's fields: once
    /// replaced, a track is freed under this lock.
    lock: std.Io.Mutex = .init,
    /// What each deck holds, as seen from the control side.
    loaded: [2]?*Track = .{ null, null },
    cmds: Ring(Cmd, 256) = .{},
    retired: Ring(*Track, 256) = .{},

    pub fn init(gpa: Allocator, io: std.Io) Engine {
        return .{ .gpa = gpa, .io = io };
    }

    /// Frees every track. Call once the audio thread has stopped.
    pub fn deinit(e: *Engine, proc: *Proc) void {
        proc.apply(e);
        e.collectLocked();
        for (&proc.tracks) |*t| if (t.*) |tr| {
            tr.destroy(e.gpa);
            t.* = null;
        };
        e.loaded = .{ null, null };
    }

    fn sendLocked(e: *Engine, cmd: Cmd) void {
        e.collectLocked();
        // The ring outsizes any burst the control plane makes; spinning keeps
        // the command rather than drop it if the audio thread is stalled.
        while (!e.cmds.push(cmd)) std.atomic.spinLoopHint();
    }

    fn collectLocked(e: *Engine) void {
        while (e.retired.pop()) |t| t.destroy(e.gpa);
    }

    /// Free the tracks the audio thread has let go of.
    pub fn collect(e: *Engine) void {
        e.lock.lockUncancelable(e.io);
        defer e.lock.unlock(e.io);
        e.collectLocked();
    }

    /// Takes ownership of `track` unless it was built for another rate than
    /// the engine's: the output may have switched device while it was built.
    pub fn load(e: *Engine, deck: u1, track: *Track) error{SampleRateChanged}!void {
        e.lock.lockUncancelable(e.io);
        defer e.lock.unlock(e.io);
        if (track.sample_rate != e.sample_rate.load(.monotonic)) return error.SampleRateChanged;
        e.loaded[deck] = track;
        e.sendLocked(.{ .load = .{ .deck = deck, .track = track } });
    }

    pub fn play(e: *Engine, deck: u1, on: bool) void {
        e.lock.lockUncancelable(e.io);
        defer e.lock.unlock(e.io);
        e.sendLocked(.{ .play = .{ .deck = deck, .on = on } });
    }

    pub fn seekSecs(e: *Engine, deck: u1, secs: f32) void {
        e.lock.lockUncancelable(e.io);
        defer e.lock.unlock(e.io);
        const t = e.loaded[deck] orelse return;
        const f: u64 = @intFromFloat(@max(secs, 0) * @as(f32, @floatFromInt(t.sample_rate)));
        e.sendLocked(.{ .seek = .{ .deck = deck, .frame = @min(f, t.frames) } });
    }

    /// Deck `deck` follows the other one, which stops following.
    pub fn setSync(e: *Engine, deck: u1, on: bool) void {
        if (on) e.decks[1 - deck].sync.store(false, .monotonic);
        e.decks[deck].sync.store(on, .monotonic);
    }

    /// Glides the tempo from the leader's to that of `to`, its follower, over
    /// `beats` of the leader's, both decks staying locked; then `to` plays at
    /// its own tempo and leads. Ignored unless `to` follows and both play.
    pub fn handover(e: *Engine, to: u1, beats: f32) void {
        e.lock.lockUncancelable(e.io);
        defer e.lock.unlock(e.io);
        e.sendLocked(.{ .handover = .{ .to = to, .beats = @max(beats, 1) } });
    }

    pub fn setXfade(e: *Engine, x: f32) void {
        e.xfade.store(mixer.clamp(x, 0, 1), .monotonic);
    }
    pub fn setMaster(e: *Engine, g: f32) void {
        e.master.store(mixer.clamp(g, 0, 1), .monotonic);
    }

    /// Hands the decks over to a new Proc at `sample_rate`, resampling the
    /// loaded tracks, for a switch to a device with another rate. Call with
    /// the audio thread stopped. On error `p` is still valid.
    pub fn rerate(e: *Engine, p: *Proc, sample_rate: u32) !*Proc {
        e.lock.lockUncancelable(e.io);
        defer e.lock.unlock(e.io);
        p.apply(e);
        const next = try Proc.create(e.gpa, sample_rate);
        errdefer next.destroy(e.gpa);
        for (p.tracks, &p.heads) |maybe, *head| if (maybe) |t| if (t.sample_rate != sample_rate) {
            const samples = try resample.resampleStereo(e.gpa, e.io, t.samples, t.sample_rate, sample_rate);
            const ratio = @as(f64, @floatFromInt(sample_rate)) / @as(f64, @floatFromInt(t.sample_rate));
            e.gpa.free(t.samples);
            t.samples = samples;
            t.frames = samples.len / 2;
            t.sample_rate = sample_rate;
            head.* = @min(@as(u64, @intFromFloat(@as(f64, @floatFromInt(head.*)) * ratio)), t.frames << fp_shift);
            t.grid.rescale(ratio);
        };
        next.tracks = p.tracks;
        next.heads = p.heads;
        next.playing = p.playing;
        e.sample_rate.store(sample_rate, .monotonic);
        p.destroy(e.gpa);
        return next;
    }

    /// Caller holds `lock`.
    pub fn positionSecs(e: *const Engine, deck: u1) f32 {
        const t = e.loaded[deck] orelse return 0;
        return @as(f32, @floatFromInt(e.decks[deck].frame())) / @as(f32, @floatFromInt(t.sample_rate));
    }
};

const Params = struct {
    playing: [2]bool,
    gain: [2]f32,
    trim: [2]f32,
    pitch: [2]f32,
    keylock: [2]bool,
    eq: [2][3]f32,
    xfade: f32,
    master: f32,

    fn read(e: *const Engine, playing: [2]bool) Params {
        var p: Params = undefined;
        p.playing = playing;
        for (0..2) |d| {
            const k = &e.decks[d];
            p.gain[d] = k.gain.load(.monotonic);
            p.trim[d] = k.trim.load(.monotonic);
            p.pitch[d] = k.pitch.load(.monotonic);
            p.keylock[d] = k.keylock.load(.monotonic);
            for (0..3) |b| p.eq[d][b] = k.eq[b].load(.monotonic);
        }
        p.xfade = e.xfade.load(.monotonic);
        p.master = e.master.load(.monotonic);
        return p;
    }
};

/// Frames the render works through at a time: each deck's stretcher runs once
/// per chunk.
const chunk = 256;

/// Everything the audio thread owns. Allocate once, before audio starts.
pub const Proc = struct {
    iso: mixer.Isolator,
    s_keymix: mixer.Smoother(V4),
    s_gain: mixer.Smoother(V4),
    s_trim: mixer.Smoother(V4),
    s_eq: [3]mixer.Smoother(V4),
    s_pitch: [2]mixer.Smoother(f32),
    s_xfade: mixer.Smoother(f32),
    s_master: mixer.Smoother(f32),
    tracks: [2]?*Track = .{ null, null },
    heads: [2]u64 = .{ 0, 0 },
    playing: [2]bool = .{ false, false },
    kernel: interp.Kernel,
    /// Key lock: time-stretched instead of varispeed.
    stretch: [2]stretch.Stretch,
    /// The source frame each stretcher reads next; null until it is lined
    /// up with the playhead.
    cursor: [2]?i64 = .{ null, null },
    /// Varispeed and stretched frames of the current chunk, per deck.
    dry: [2][2 * chunk]f32,
    wet: [2][2 * chunk]f32,
    /// Whether the follower was locked to the leader in the last chunk.
    locked: bool = false,
    /// Follower beats per leader beat: 1, or 2 or ½ for tempos far apart.
    ratio: f64 = 1,
    /// Started, seeked or loaded since the last chunk: lined up anew.
    moved: [2]bool = .{ false, false },
    glide: ?Glide = null,
    /// A handover not started yet: the deck it ends on, and its length.
    pending_glide: ?struct { to: u1, beats: f32 } = null,

    pub fn create(gpa: Allocator, sample_rate: u32) !*Proc {
        const p = try gpa.create(Proc);
        errdefer gpa.destroy(p);
        const sr: f32 = @floatFromInt(sample_rate);
        const smooth_ms = 8.0;
        p.* = .{
            .iso = .init(sr),
            .s_keymix = .init(0.0, sr, 50.0),
            .s_gain = .init(0.8, sr, smooth_ms),
            .s_trim = .init(1.0, sr, smooth_ms),
            .s_eq = @splat(.init(1.0, sr, smooth_ms)),
            .s_pitch = @splat(.init(0.0, sr, 30.0)),
            .s_xfade = .init(0.5, sr, smooth_ms),
            .s_master = .init(0.9, sr, smooth_ms),
            .kernel = undefined,
            .stretch = undefined,
            .dry = undefined,
            .wet = undefined,
        };
        p.kernel.init();
        p.stretch[0] = try .init(gpa, sample_rate);
        errdefer p.stretch[0].deinit(gpa);
        p.stretch[1] = try .init(gpa, sample_rate);
        return p;
    }

    pub fn destroy(p: *Proc, gpa: Allocator) void {
        for (&p.stretch) |*s| s.deinit(gpa);
        gpa.destroy(p);
    }

    fn apply(p: *Proc, e: *Engine) void {
        while (e.cmds.pop()) |cmd| switch (cmd) {
            .load => |c| {
                if (p.tracks[c.deck]) |old| {
                    // Cannot fail: each load in `cmds` retires at most one track
                    // and both rings have the same capacity.
                    _ = e.retired.push(old);
                }
                p.tracks[c.deck] = c.track;
                p.heads[c.deck] = 0;
                p.cursor[c.deck] = null;
                p.moved[c.deck] = true;
            },
            .seek => |c| if (p.tracks[c.deck]) |t| {
                p.heads[c.deck] = @min(c.frame, t.frames) << fp_shift;
                p.cursor[c.deck] = null;
                p.moved[c.deck] = true;
            },
            .play => |c| {
                if (c.on and !p.playing[c.deck]) p.moved[c.deck] = true;
                p.playing[c.deck] = c.on;
                p.cursor[c.deck] = null;
            },
            .handover => |c| p.pending_glide = .{ .to = c.to, .beats = c.beats },
        };
    }

    /// Render `out.len / channels` frames. Realtime-safe: no allocation, no
    /// locks, no blocking.
    pub fn render(p: *Proc, e: *Engine, out: []f32, channels: usize) void {
        p.apply(e);
        const par = Params.read(e, p.playing);
        const gain = mixer.perDeck(par.gain[0], par.gain[1]);
        const trim = mixer.perDeck(par.trim[0], par.trim[1]);
        var eq: [3]V4 = undefined;
        for (&eq, 0..) |*v, band| v.* = mixer.perDeck(par.eq[0][band], par.eq[1][band]);
        const key = mixer.perDeck(@floatFromInt(@intFromBool(par.keylock[0])), @floatFromInt(@intFromBool(par.keylock[1])));
        var deck_peak: V4 = @splat(0);
        var master_peak: f32 = 0;

        const frames = out.len / channels;
        var at: usize = 0;
        while (at < frames) : (at += chunk) {
            const m = @min(chunk, frames - at);
            // Settle the key-lock crossfade so a deck fully on one side skips the other.
            const km = &p.s_keymix.current;
            km.* = @select(f32, @abs(km.* - key) < @as(V4, @splat(1e-4)), key, km.*);
            const mix_now: [4]f32 = km.*;
            const rates = p.follow(e, &par, m);
            inline for (0..2) |d| p.deck(d, &par, m, rates[d], mix_now[2 * d] < 1 or !par.keylock[d], mix_now[2 * d] > 0 or par.keylock[d]);

            for (0..m) |j| {
                const xg = mixer.xfadeGains(p.s_xfade.next(par.xfade));
                var x: V4 = .{ p.dry[0][2 * j], p.dry[0][2 * j + 1], p.dry[1][2 * j], p.dry[1][2 * j + 1] };
                const w: V4 = .{ p.wet[0][2 * j], p.wet[0][2 * j + 1], p.wet[1][2 * j], p.wet[1][2 * j + 1] };
                x += (w - x) * p.s_keymix.next(key);

                x *= p.s_trim.next(trim);
                x = p.iso.process(x, p.s_eq[0].next(eq[0]), p.s_eq[1].next(eq[1]), p.s_eq[2].next(eq[2]));
                x *= p.s_gain.next(gain);
                deck_peak = @max(deck_peak, @abs(x));

                const y = x * mixer.perDeck(xg[0], xg[1]);
                const mst = p.s_master.next(par.master);
                const out_l = mixer.softClip((y[0] + y[2]) * mst);
                const out_r = mixer.softClip((y[1] + y[3]) * mst);
                master_peak = @max(@max(master_peak, @abs(out_l)), @abs(out_r));
                writeFrame(out[(at + j) * channels ..][0..channels], out_l, out_r);
            }
        }

        const peaks: [4]f32 = deck_peak;
        for (0..2) |d| {
            if (p.tracks[d]) |t| {
                const end = t.frames << fp_shift;
                if (p.heads[d] >= end) {
                    p.heads[d] = end;
                    p.playing[d] = false;
                }
            }
            e.decks[d].playhead.store(p.heads[d], .monotonic);
            e.decks[d].playing.store(p.playing[d], .monotonic);
            e.meters[d].bump(@max(peaks[2 * d], peaks[2 * d + 1]));
        }
        e.meters[2].bump(master_peak);
    }

    /// The rates that put the follower on the leader's beats at the end of
    /// the next `m` frames, and the leader's while the tempo glides; null for
    /// a deck that plays at its pitch fader. Lines the follower up first if it
    /// has just been locked, started or moved.
    fn follow(p: *Proc, e: *Engine, par: *const Params, m: usize) [2]?f32 {
        const out: [2]?f32 = .{ null, null };
        defer p.moved = .{ false, false };
        // Read every chunk: a handover swaps the decks mid-render.
        const f: u1 = if (e.decks[1].sync.load(.monotonic)) 1 else if (e.decks[0].sync.load(.monotonic)) 0 else return p.unlock(out);
        const l = 1 - f;
        const ft = p.tracks[f] orelse return p.unlock(out);
        const lt = p.tracks[l] orelse return p.unlock(out);
        if (!par.playing[f] or !par.playing[l] or !ft.grid.ok() or !lt.grid.ok()) return p.unlock(out);
        const fg = ft.grid;
        const lg = lt.grid;

        var beat: [2]f64 = undefined;
        beat[f] = fg.at(frameOf(p.heads[f]));
        beat[l] = lg.at(frameOf(p.heads[l]));
        if (!p.locked) {
            // Half or double time when that is closer to the leader's tempo.
            const r = (1 + p.s_pitch[l].current) / lg.period(beat[l]) * fg.period(beat[f]);
            p.ratio = if (r > std.math.sqrt2) 0.5 else if (r < std.math.sqrt1_2) 2 else 1;
        }
        if (!p.locked or p.moved[f] or p.moved[l]) {
            // Line up by moving whichever deck just moved, else the follower.
            const err = sync.phase(beat[f] - p.ratio * beat[l]);
            const who: u1 = if (p.moved[l] and !p.moved[f]) l else f;
            const grid = if (who == f) fg else lg;
            const one = if (who == f) 1 else 1 / p.ratio;
            beat[who] += if (who == f) -err else err / p.ratio;
            // A beat later rather than before the track's start.
            while (grid.frameAt(beat[who]) < 0) beat[who] += one;
            p.heads[who] = @intFromFloat(grid.frameAt(beat[who]) * @as(f64, @floatFromInt(fp_one)));
            p.cursor[who] = null;
            p.locked = true;
        }
        if (p.pending_glide) |g| {
            p.pending_glide = null;
            if (g.to == f) p.glide = .{ .start = beat[l], .beats = g.beats, .rate0 = 1 + p.s_pitch[l].current };
        }

        var rates = out;
        var lr: f64 = 1 + p.s_pitch[l].current;
        if (p.glide) |g| {
            // Leader beats per frame, from the leader's tempo to the follower's own.
            const x = sync.smoothstep((beat[l] - g.start) / g.beats);
            const omega = (1 - x) * g.rate0 / lg.period(beat[l]) + x / (fg.period(beat[f]) * p.ratio);
            lr = omega * lg.period(beat[l]);
            if (x >= 1) {
                p.glide = null;
                p.ratio = 1 / p.ratio;
                p.setRate(e, f, 1);
                p.setRate(e, l, @floatCast(lr));
                e.setSync(l, true);
                return out;
            }
            rates[l] = @floatCast(lr);
            p.setRate(e, l, rates[l].?);
        }
        // Where the leader will be, and so the follower should be.
        const mf: f64 = @floatFromInt(m);
        const l_end = lg.at(frameOf(p.heads[l]) + mf * lr);
        const f_end = beat[f] - sync.phase(beat[f] - p.ratio * beat[l]) + p.ratio * (l_end - beat[l]);
        const need = (fg.frameAt(f_end) - frameOf(p.heads[f])) / mf;
        const tempo = p.ratio * lr / lg.period(beat[l]) * fg.period(beat[f]);
        rates[f] = @floatCast(std.math.clamp(need, tempo * (1 - max_nudge), tempo * (1 + max_nudge)));
        p.setRate(e, f, rates[f].?);
        return rates;
    }

    /// Where a deck the engine drives is headed, as if its pitch fader were
    /// there: it stays there when the engine lets go.
    fn setRate(p: *Proc, e: *Engine, d: u1, rate: f32) void {
        p.s_pitch[d].current = rate - 1;
        e.decks[d].pitch.store(rate - 1, .monotonic);
    }

    fn unlock(p: *Proc, out: [2]?f32) [2]?f32 {
        p.locked = false;
        p.glide = null;
        p.pending_glide = null;
        return out;
    }

    /// Advances deck `d` by `m` frames into `dry` (varispeed) and `wet`
    /// (stretched), each zeros when not needed. `follow_rate` overrides the
    /// pitch fader for the whole chunk.
    inline fn deck(p: *Proc, comptime d: usize, par: *const Params, m: usize, follow_rate: ?f32, need_dry: bool, need_wet: bool) void {
        const dry = p.dry[d][0 .. 2 * m];
        const wet = p.wet[d][0 .. 2 * m];
        const track = if (par.playing[d]) p.tracks[d] else null;
        const h0 = p.heads[d];
        var rate: f32 = 1;
        if (track) |t| {
            const end = t.frames << fp_shift;
            for (0..m) |j| {
                rate = follow_rate orelse 1.0 + p.s_pitch[d].next(par.pitch[d]);
                const h = p.heads[d];
                const f = if (need_dry and h < end) p.kernel.read(t.samples, h) else [2]f32{ 0, 0 };
                dry[2 * j] = f[0];
                dry[2 * j + 1] = f[1];
                if (h < end) p.heads[d] +|= @intFromFloat(rate * @as(f32, @floatFromInt(fp_one)));
            }
        } else {
            for (0..m) |_| rate = 1.0 + p.s_pitch[d].next(par.pitch[d]);
            @memset(dry, 0);
        }

        const t = track orelse {
            @memset(wet, 0);
            p.cursor[d] = null;
            return;
        };
        if (!need_wet) {
            @memset(wet, 0);
            p.cursor[d] = null;
            return;
        }
        const s = &p.stretch[d];
        const r: f64 = rate;
        const cursor = p.cursor[d] orelse s.restart(t.samples, frameOf(h0), r);
        // Fed ahead of the playhead by the stretcher's latency, so its output
        // lines up with the varispeed path.
        const target: i64 = @intFromFloat(@floor(frameOf(p.heads[d])) + @round(s.lead(r)));
        const n: usize = @intCast(@max(0, target - cursor));
        s.process(.{ .samples = t.samples, .start = cursor }, n, wet, m);
        p.cursor[d] = cursor + @as(i64, @intCast(n));
    }
};

/// The most a follower's rate strays from the leader's tempo to close a
/// phase error.
const max_nudge = 0.02;

const Glide = struct {
    /// The leader's beat where it starts.
    start: f64,
    beats: f64,
    /// That deck's rate when it started.
    rate0: f64,
};

inline fn frameOf(head: u64) f64 {
    return @as(f64, @floatFromInt(head)) / @as(f64, @floatFromInt(fp_one));
}

/// A stereo frame into an output frame of any channel count.
inline fn writeFrame(frame: []f32, l: f32, r: f32) void {
    switch (frame.len) {
        0 => {},
        1 => frame[0] = (l + r) * 0.5,
        else => {
            frame[0] = l;
            frame[1] = r;
            @memset(frame[2..], 0);
        },
    }
}

test "seek clamps to the track and survives a render" {
    const gpa = std.testing.allocator;
    var e: Engine = .init(gpa, std.testing.io);
    const proc = try Proc.create(gpa, 44100);
    defer proc.destroy(gpa);
    defer e.deinit(proc);

    const t = try gpa.create(Track);
    t.* = .{
        .samples = try gpa.alloc(f32, 44100 * 2),
        .frames = 44100,
        .sample_rate = 44100,
        .name = try gpa.dupe(u8, "test"),
        .analysis = .{ .sample_rate = 44100, .duration_secs = 1, .bpm = 0, .beat_offset_secs = 0, .steady = true, .beats = &.{}, .key = .{ .tonic = "C", .mode = "major", .camelot = "8B", .confidence = 0 }, .loudness_dbfs = 0, .peak_dbfs = 0, .waveform = &.{} },
    };
    @memset(t.samples, 0);
    e.sample_rate.store(44100, .monotonic);
    try e.load(0, t);

    var buf: [64 * 2]f32 = undefined;
    e.seekSecs(0, 0.5);
    proc.render(&e, &buf, 2);
    try std.testing.expectEqual(@as(u64, 22050), e.decks[0].frame());
    e.seekSecs(0, 99);
    proc.render(&e, &buf, 2);
    try std.testing.expectEqual(@as(u64, 44100), e.decks[0].frame());
    e.seekSecs(0, -3);
    e.play(0, true);
    proc.render(&e, &buf, 2);
    try std.testing.expectEqual(@as(u64, 64), e.decks[0].frame());
}

test "a replaced track is retired, not freed by the audio side" {
    const gpa = std.testing.allocator;
    var e: Engine = .init(gpa, std.testing.io);
    const proc = try Proc.create(gpa, 44100);
    defer proc.destroy(gpa);
    defer e.deinit(proc);
    var buf: [16]f32 = undefined;
    for (0..3) |_| {
        const t = try gpa.create(Track);
        t.* = .{ .samples = try gpa.alloc(f32, 8), .frames = 4, .sample_rate = 44100, .name = try gpa.dupe(u8, "x"), .analysis = .{ .sample_rate = 44100, .duration_secs = 0, .bpm = 0, .beat_offset_secs = 0, .steady = true, .beats = &.{}, .key = .{ .tonic = "C", .mode = "major", .camelot = "8B", .confidence = 0 }, .loudness_dbfs = 0, .peak_dbfs = 0, .waveform = &.{} } };
        @memset(t.samples, 0);
        e.sample_rate.store(44100, .monotonic);
        try e.load(1, t);
        proc.render(&e, &buf, 2);
    }
    // std.testing.allocator reports a leak if any retired track was not freed
}

test "rerate resamples loaded tracks and keeps the playhead's time" {
    const gpa = std.testing.allocator;
    var e: Engine = .init(gpa, std.testing.io);
    var proc = try Proc.create(gpa, 44100);
    defer proc.destroy(gpa);
    defer e.deinit(proc);
    e.sample_rate.store(44100, .monotonic);
    const t = try gpa.create(Track);
    t.* = .{ .samples = try gpa.alloc(f32, 44100 * 2), .frames = 44100, .sample_rate = 44100, .name = try gpa.dupe(u8, "x"), .analysis = .{ .sample_rate = 44100, .duration_secs = 1, .bpm = 0, .beat_offset_secs = 0, .steady = true, .beats = &.{}, .key = .{ .tonic = "C", .mode = "major", .camelot = "8B", .confidence = 0 }, .loudness_dbfs = 0, .peak_dbfs = 0, .waveform = &.{} } };
    @memset(t.samples, 0.25);
    try e.load(0, t);
    e.seekSecs(0, 0.5);
    e.play(0, true);

    proc = try e.rerate(proc, 48000);
    try std.testing.expectEqual(@as(u32, 48000), e.sample_rate.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 48000), t.sample_rate);
    try std.testing.expectEqual(@as(u64, 48000), t.frames);
    var buf: [2]f32 = undefined;
    proc.render(&e, &buf, 2);
    try std.testing.expectEqual(@as(u64, 24001), e.decks[0].frame());
    try std.testing.expect(e.decks[0].playing.load(.monotonic));

    const stale = try gpa.create(Track);
    stale.* = t.*;
    stale.sample_rate = 44100;
    stale.samples = try gpa.dupe(f32, t.samples);
    stale.name = try gpa.dupe(u8, "stale");
    stale.analysis.beats = &.{};
    stale.analysis.waveform = &.{};
    defer stale.destroy(gpa);
    try std.testing.expectError(error.SampleRateChanged, e.load(1, stale));
}

fn testTrack(gpa: Allocator, samples: []f32) !*Track {
    const t = try gpa.create(Track);
    t.* = .{ .samples = samples, .frames = samples.len / 2, .sample_rate = 44100, .name = try gpa.dupe(u8, "t"), .analysis = .{ .sample_rate = 44100, .duration_secs = 0, .bpm = 0, .beat_offset_secs = 0, .steady = true, .beats = &.{}, .key = .{ .tonic = "C", .mode = "major", .camelot = "8B", .confidence = 0 }, .loudness_dbfs = 0, .peak_dbfs = 0, .waveform = &.{} } };
    return t;
}

/// Renders deck A alone at +6%, keylock on or off, from 1 s in; left channel.
fn renderAt6(gpa: Allocator, samples: []const f32, keylock: bool, frames: usize) ![]f32 {
    var e: Engine = .init(gpa, std.testing.io);
    const proc = try Proc.create(gpa, 44100);
    defer proc.destroy(gpa);
    defer e.deinit(proc);
    e.sample_rate.store(44100, .monotonic);
    try e.load(0, try testTrack(gpa, try gpa.dupe(f32, samples)));
    e.decks[0].setPitch(0.06);
    e.decks[0].keylock.store(keylock, .monotonic);
    e.seekSecs(0, 1);
    e.play(0, true);
    const y = try gpa.alloc(f32, frames);
    var buf: [2 * 512]f32 = undefined;
    var done: usize = 0;
    while (done < frames) : (done += 512) {
        proc.render(&e, &buf, 2);
        for (0..@min(512, frames - done)) |i| y[done + i] = buf[2 * i];
    }
    return y;
}

test "key lock keeps the pitch and stays in time with varispeed" {
    const gpa = std.testing.allocator;
    const x = try gpa.alloc(f32, 2 * 4 * 44100);
    defer gpa.free(x);
    for (0..x.len / 2) |i| {
        const v: f32 = @floatCast(0.3 * @sin(2 * std.math.pi * 440 * @as(f64, @floatFromInt(i)) / 44100));
        x[2 * i] = v;
        x[2 * i + 1] = v;
    }
    for ([_]bool{ false, true }) |kl| {
        const y = try renderAt6(gpa, x, kl, 44100);
        defer gpa.free(y);
        // Rising zero crossings over the last half second.
        var first: ?f64 = null;
        var last: f64 = 0;
        var count: f64 = 0;
        for (y[22050 .. y.len - 1], y[22051..], 0..) |a, b, i| if (a < 0 and b >= 0) {
            const t = @as(f64, @floatFromInt(i)) + a / (a - b);
            if (first == null) first = t;
            last = t;
            count += 1;
        };
        const hz = (count - 1) / (last - first.?) * 44100;
        const want: f64 = if (kl) 440 else 440 * 1.06;
        try std.testing.expect(@abs(1200 * std.math.log2(hz / want)) < 3);
    }

    // Clicks every 0.25 s come out at the same frames either way.
    @memset(x, 0);
    var k: usize = 0;
    while (k < x.len / 2) : (k += 11025) {
        x[2 * k] = 1;
        x[2 * k + 1] = 1;
    }
    const dry = try renderAt6(gpa, x, false, 44100);
    defer gpa.free(dry);
    const wet = try renderAt6(gpa, x, true, 44100);
    defer gpa.free(wet);
    var lo: usize = 4000;
    while (lo + 8000 < dry.len) : (lo += 10401) {
        const a = lo + std.mem.indexOfMax(f32, dry[lo .. lo + 8000]);
        var b = lo;
        for (lo..lo + 8000) |i| if (@abs(wet[i]) > @abs(wet[b])) {
            b = i;
        };
        try std.testing.expect(@abs(@as(f64, @floatFromInt(a)) - @as(f64, @floatFromInt(b))) < 44);
    }
}

/// Clicks on channel `c` only, at `beats`, which are also its analysed beats.
fn clickTrack(gpa: Allocator, beats: []const f32, c: usize, secs: f32) !*Track {
    const frames: usize = @intFromFloat(secs * 44100);
    const x = try gpa.alloc(f32, 2 * frames);
    @memset(x, 0);
    for (beats) |b| {
        const i: usize = @intFromFloat(@round(b * 44100));
        if (i < frames) x[2 * i + c] = 1;
    }
    const t = try testTrack(gpa, x);
    t.analysis.beats = try gpa.dupe(f32, beats);
    var at: [128]f64 = undefined;
    for (at[0..beats.len], beats) |*s, b| s.* = b;
    t.grid = try sync.Grid.init(gpa, at[0..beats.len], 44100);
    return t;
}

fn steadyBeats(buf: []f32, first: f32, bpm: f32) []f32 {
    for (buf, 0..) |*b, i| b.* = first + 60 / bpm * @as(f32, @floatFromInt(i));
    return buf;
}

/// Renders `secs` of the master, interleaved stereo.
fn renderSecs(gpa: Allocator, e: *Engine, proc: *Proc, secs: f32) ![]f32 {
    const frames: usize = @intFromFloat(secs * 44100);
    const y = try gpa.alloc(f32, 2 * frames);
    var done: usize = 0;
    while (done < frames) : (done += 256) {
        const n: usize = @min(256, frames - done);
        proc.render(e, y[2 * done ..][0 .. 2 * n], 2);
    }
    return y;
}

/// Frames of the clicks on channel `c` of `y`.
fn clickFrames(gpa: Allocator, y: []const f32, c: usize) ![]f64 {
    var out: std.ArrayList(f64) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < y.len / 2) : (i += 1) {
        if (@abs(y[2 * i + c]) < 0.2) continue;
        var best = i;
        for (i..@min(i + 64, y.len / 2)) |j| {
            if (@abs(y[2 * j + c]) > @abs(y[2 * best + c])) best = j;
        }
        try out.append(gpa, @floatFromInt(best));
        i = best + 2000;
    }
    return out.toOwnedSlice(gpa);
}

/// Each click on the right against the nearest on the left, after `skip`
/// frames: the largest distance in frames.
fn worstOffset(gpa: Allocator, y: []const f32, skip: f64) !f64 {
    const l = try clickFrames(gpa, y, 0);
    defer gpa.free(l);
    const r = try clickFrames(gpa, y, 1);
    defer gpa.free(r);
    var worst: f64 = 0;
    var n: usize = 0;
    for (r) |t| {
        if (t < skip) continue;
        var d: f64 = std.math.inf(f64);
        for (l) |u| d = @min(d, @abs(t - u));
        worst = @max(worst, d);
        n += 1;
    }
    try std.testing.expect(n > 4);
    return worst;
}

test "sync locks a deck to the other's tempo and beats" {
    const gpa = std.testing.allocator;
    var e: Engine = .init(gpa, std.testing.io);
    const proc = try Proc.create(gpa, 44100);
    defer proc.destroy(gpa);
    defer e.deinit(proc);
    e.sample_rate.store(44100, .monotonic);
    var ba: [64]f32 = undefined;
    var bb: [64]f32 = undefined;
    try e.load(0, try clickTrack(gpa, steadyBeats(&ba, 0.1, 120), 0, 30));
    try e.load(1, try clickTrack(gpa, steadyBeats(&bb, 0.3, 126), 1, 30));
    e.decks[0].setPitch(0.03);
    e.play(0, true);
    e.seekSecs(1, 2.05);
    e.setSync(1, true);
    e.play(1, true);
    const y = try renderSecs(gpa, &e, proc, 10);
    defer gpa.free(y);
    try std.testing.expect(try worstOffset(gpa, y, 4410) <= 2);
    try std.testing.expectApproxEqAbs(1.03 * 120.0 / 126.0, 1 + e.decks[1].pitch.load(.monotonic), 1e-4);
}

test "sync follows a deck whose tempo drifts, and plays half time" {
    const gpa = std.testing.allocator;
    var ba: [96]f32 = undefined;
    var bb: [96]f32 = undefined;
    // B speeds up and slows down by 3% every 16 beats.
    var t: f64 = 0.2;
    for (&bb, 0..) |*b, i| {
        b.* = @floatCast(t);
        t += 0.5 * (1 + 0.03 * @sin(2 * std.math.pi * @as(f64, @floatFromInt(i)) / 16));
    }
    for ([_]f32{ 124, 240 }) |bpm| {
        var e: Engine = .init(gpa, std.testing.io);
        const proc = try Proc.create(gpa, 44100);
        defer proc.destroy(gpa);
        defer e.deinit(proc);
        e.sample_rate.store(44100, .monotonic);
        try e.load(0, try clickTrack(gpa, steadyBeats(&ba, 0.1, bpm), 0, 40));
        try e.load(1, try clickTrack(gpa, &bb, 1, 50));
        e.play(0, true);
        e.setSync(0, true);
        e.play(1, true);
        const y = try renderSecs(gpa, &e, proc, 16);
        defer gpa.free(y);
        try std.testing.expect(try worstOffset(gpa, y, 2 * 44100) <= 2);
    }
}

test "a handover glides to the follower's tempo and hands it the lead" {
    const gpa = std.testing.allocator;
    var e: Engine = .init(gpa, std.testing.io);
    const proc = try Proc.create(gpa, 44100);
    defer proc.destroy(gpa);
    defer e.deinit(proc);
    e.sample_rate.store(44100, .monotonic);
    var ba: [64]f32 = undefined;
    var bb: [64]f32 = undefined;
    try e.load(0, try clickTrack(gpa, steadyBeats(&ba, 0.1, 120), 0, 30));
    try e.load(1, try clickTrack(gpa, steadyBeats(&bb, 0.3, 128), 1, 30));
    e.play(0, true);
    e.setSync(1, true);
    e.play(1, true);
    const y0 = try renderSecs(gpa, &e, proc, 2);
    defer gpa.free(y0);
    e.handover(1, 16);
    const y = try renderSecs(gpa, &e, proc, 12);
    defer gpa.free(y);
    try std.testing.expect(try worstOffset(gpa, y, 0) <= 2);
    try std.testing.expectEqual(@as(f32, 0), e.decks[1].pitch.load(.monotonic));
    try std.testing.expect(e.decks[0].sync.load(.monotonic) and !e.decks[1].sync.load(.monotonic));
    try std.testing.expectApproxEqAbs(128.0 / 120.0 - 1.0, e.decks[0].pitch.load(.monotonic), 1e-4);
    // The tempo moves smoothly: 6.7% over 16 beats, eased, is at most 0.63%
    // from one beat to the next.
    const r = try clickFrames(gpa, y, 1);
    defer gpa.free(r);
    for (r[0 .. r.len - 2], r[1 .. r.len - 1], r[2..]) |a, b, c| try std.testing.expect(@abs((c - b) / (b - a) - 1) < 0.0065);
}
