//! A controller written as a JSON file instead of code: each button, knob
//! and fader becomes a command, the same JSON the page sends over its
//! WebSocket (web/src/lib/protocol.ts, Server.Command), and its lights
//! follow the decks. Built-in ones live in controllers/, a DJ's own in the
//! config dir's controllers/. docs/controllers.md has the format.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// What a light shows, or what a toggle turns the other way.
pub const Cond = enum { playing, sync, keylock, loop, loaded, hotcue, stem };
pub const Stem = enum { vocals, other, bass, drums };

/// The rest of seyir, as a mapping sees it.
pub const Host = struct {
    ctx: *anyopaque,
    command: *const fn (ctx: *anyopaque, json: []const u8) void,
    /// `arg`: the hot cue (0-7) or the stem.
    state: *const fn (ctx: *anyopaque, c: Cond, deck: u1, arg: u8) bool,
};

/// The file, as written.
const File = struct {
    name: []const u8,
    /// A part of its MIDI ports' names.
    match: []const u8,
    /// A part of its sound card's name: made the output while it is plugged in.
    audio: ?[]const u8 = null,
    inputs: []const In = &.{},
    lights: []const Light = &.{},

    const In = struct {
        midi: []const u8,
        do: ?std.json.Value = null,
        /// "shift": held, the inputs marked `shift` are the ones that count.
        is: ?[]const u8 = null,
        shift: bool = false,
        /// A knob or fader: its 0-127 put in `value`, from the first to the second.
        range: ?[2]f32 = null,
        /// A button held: this field true while down, false when let go.
        hold: ?[]const u8 = null,
        /// A button that turns this the other way: its opposite in `on`.
        toggle: ?Cond = null,
    };
    const Light = struct {
        midi: []const u8,
        deck: enum { a, b },
        when: Cond,
        /// `hotcue`: 1 to 8.
        slot: u8 = 1,
        stem: Stem = .vocals,
        on: u7 = 127,
        off: u7 = 0,
    };
};

pub const Mapping = struct {
    arena: std.heap.ArenaAllocator,
    name: [:0]const u8,
    match: []const u8,
    audio: ?[]const u8,
    inputs: []const Input,
    lamps: []const Lamp,

    const Input = struct {
        status: u8,
        number: u7,
        shift: bool,
        how: union(enum) { press, shift_key, hold: []const u8, toggle: Cond, range: [2]f32 },
        /// The command up to its closing brace.
        head: []const u8,
        deck: u1,
    };
    const Lamp = struct { status: u8, number: u7, deck: u1, when: Cond, arg: u8, on: u7, off: u7 };

    pub fn parse(gpa: Allocator, json: []const u8) !Mapping {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        // Copied: the caller may free `json` once this returns.
        const f = try std.json.parseFromSliceLeaky(File, a, json, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
        if (f.match.len == 0) return error.NoMatch;
        const inputs = try a.alloc(Input, f.inputs.len);
        for (f.inputs, inputs) |x, *y| {
            const status, const number = try midiOf(x.midi);
            y.* = .{ .status = status, .number = number, .shift = x.shift, .how = .press, .head = "", .deck = 0 };
            if (x.is) |is| {
                if (!std.mem.eql(u8, is, "shift")) return error.UnknownInput;
                y.how = .shift_key;
                continue;
            }
            const do = x.do orelse return error.NoCommand;
            if (do != .object or do.object.get("type") == null) return error.NoCommand;
            if (do.object.get("deck")) |d| y.deck = if (d == .string and std.mem.eql(u8, d.string, "b")) 1 else 0;
            const text = try std.json.Stringify.valueAlloc(a, do, .{});
            y.head = text[0 .. text.len - 1];
            if (x.range) |r| y.how = .{ .range = r } else if (x.hold) |h| y.how = .{ .hold = h } else if (x.toggle) |c| y.how = .{ .toggle = c };
        }
        const lamps = try a.alloc(Lamp, f.lights.len);
        for (f.lights, lamps) |x, *y| {
            const status, const number = try midiOf(x.midi);
            const arg: u8 = switch (x.when) {
                .hotcue => if (x.slot >= 1 and x.slot <= 8) x.slot - 1 else return error.BadSlot,
                .stem => @intFromEnum(x.stem),
                else => 0,
            };
            y.* = .{ .status = status, .number = number, .deck = @intFromEnum(x.deck), .when = x.when, .arg = arg, .on = x.on, .off = x.off };
        }
        return .{
            .arena = arena,
            .name = try a.dupeSentinel(u8, f.name, 0),
            .match = f.match,
            .audio = f.audio,
            .inputs = inputs,
            .lamps = lamps,
        };
    }

    pub fn deinit(m: *Mapping) void {
        m.arena.deinit();
    }

    /// "90 0B": a status (its channel in it) and a note or controller number.
    fn midiOf(s: []const u8) !struct { u8, u7 } {
        var it = std.mem.tokenizeAny(u8, s, " ,");
        const status = try std.fmt.parseInt(u8, it.next() orelse return error.BadMidi, 16);
        const number = try std.fmt.parseInt(u7, it.next() orelse return error.BadMidi, 16);
        if (status < 0x80 or status >= 0xF0 or it.next() != null) return error.BadMidi;
        return .{ status, number };
    }
};

/// A mapping playing: messages in, commands out, lights kept up.
pub const Mapped = struct {
    map: *const Mapping,
    host: Host,
    shift: bool = false,
    /// Last value sent to each lamp, -1 for none.
    lit: []i16,

    pub fn init(gpa: Allocator, map: *const Mapping, host: Host) !Mapped {
        const lit = try gpa.alloc(i16, map.lamps.len);
        @memset(lit, -1);
        return .{ .map = map, .host = host, .lit = lit };
    }

    pub fn deinit(m: *Mapped, gpa: Allocator) void {
        gpa.free(m.lit);
    }

    /// One short message; a note off and a note on at 0 are the same release.
    pub fn input(m: *Mapped, msg: []const u8) void {
        if (msg.len < 3) return;
        var status = msg[0];
        const value: u7 = @intCast(msg[2] & 0x7F);
        if (status & 0xF0 == 0x80) status = 0x90 | (status & 0x0F);
        const down = value > 0 and msg[0] & 0xF0 != 0x80;
        const number: u7 = @intCast(msg[1] & 0x7F);
        const x = m.find(status, number) orelse return;
        var buf: [1024]u8 = undefined;
        const cmd = switch (x.how) {
            .shift_key => {
                m.shift = down;
                return;
            },
            .press => if (down) std.fmt.bufPrint(&buf, "{s}}}", .{x.head}) else return,
            .hold => |field| std.fmt.bufPrint(&buf, "{s},\"{s}\":{s}}}", .{ x.head, field, tf(down) }),
            .toggle => |c| if (down) std.fmt.bufPrint(&buf, "{s},\"on\":{s}}}", .{ x.head, tf(!m.host.state(m.host.ctx, c, x.deck, 0)) }) else return,
            .range => |r| std.fmt.bufPrint(&buf, "{s},\"value\":{d:.4}}}", .{ x.head, r[0] + (r[1] - r[0]) * @as(f32, @floatFromInt(value)) / 127 }),
        } catch return;
        m.host.command(m.host.ctx, cmd);
    }

    fn tf(b: bool) []const u8 {
        return if (b) "true" else "false";
    }

    /// Held, the shifted input wins; else the plain one.
    fn find(m: *const Mapped, status: u8, number: u7) ?*const Mapping.Input {
        var plain: ?*const Mapping.Input = null;
        for (m.map.inputs) |*x| {
            if (x.status != status or x.number != number) continue;
            if (x.how == .shift_key) return x;
            if (x.shift == m.shift) return x;
            if (!x.shift) plain = x;
        }
        return plain;
    }

    /// The lights that changed, as messages for `send`; all of them when
    /// `all`, off when `off`.
    pub fn lights(m: *Mapped, send: anytype, all: bool, off: bool) void {
        for (m.map.lamps, m.lit) |l, *was| {
            const v: u7 = if (off) l.off else if (m.host.state(m.host.ctx, l.when, l.deck, l.arg)) l.on else l.off;
            if (!all and was.* == v) continue;
            was.* = v;
            send.send(&.{ l.status, l.number, v });
        }
    }
};

const testing = std.testing;

const Fake = struct {
    got: [8][256]u8 = undefined,
    lens: [8]usize = @splat(0),
    n: usize = 0,
    playing: bool = false,
    sent: [8][3]u8 = undefined,
    n_sent: usize = 0,

    fn command(ctx: *anyopaque, json: []const u8) void {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        @memcpy(f.got[f.n][0..json.len], json);
        f.lens[f.n] = json.len;
        f.n += 1;
    }
    fn state(ctx: *anyopaque, c: Cond, _: u1, _: u8) bool {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        return c == .playing and f.playing;
    }
    fn send(f: *Fake, msg: []const u8) void {
        @memcpy(&f.sent[f.n_sent], msg[0..3]);
        f.n_sent += 1;
    }
    fn last(f: *const Fake) []const u8 {
        return f.got[f.n - 1][0..f.lens[f.n - 1]];
    }
};

test "a mapping's buttons, knobs, shift and lights" {
    var m = try Mapping.parse(testing.allocator,
        \\{ "name": "Test", "match": "Test MIDI",
        \\  "inputs": [
        \\    { "midi": "90 0B", "do": { "type": "play", "deck": "a" }, "toggle": "playing" },
        \\    { "midi": "90 0C", "do": { "type": "cue", "deck": "b" }, "hold": "on" },
        \\    { "midi": "B0 16", "do": { "type": "eq", "deck": "a", "band": "low" }, "range": [0, 1] },
        \\    { "midi": "90 3F", "is": "shift" },
        \\    { "midi": "90 0B", "shift": true, "do": { "type": "sync", "deck": "a", "on": true } }
        \\  ],
        \\  "lights": [ { "midi": "90 0B", "deck": "a", "when": "playing", "off": 1 } ]
        \\}
    );
    defer m.deinit();
    var f: Fake = .{};
    var p = try Mapped.init(testing.allocator, &m, .{ .ctx = &f, .command = Fake.command, .state = Fake.state });
    defer p.deinit(testing.allocator);

    p.input(&.{ 0x90, 0x0B, 127 });
    try testing.expectEqualStrings("{\"type\":\"play\",\"deck\":\"a\",\"on\":true}", f.last());
    f.playing = true;
    p.input(&.{ 0x80, 0x0B, 0 });
    try testing.expectEqual(1, f.n);
    p.input(&.{ 0x90, 0x0B, 127 });
    try testing.expectEqualStrings("{\"type\":\"play\",\"deck\":\"a\",\"on\":false}", f.last());

    p.input(&.{ 0x90, 0x0C, 127 });
    try testing.expectEqualStrings("{\"type\":\"cue\",\"deck\":\"b\",\"on\":true}", f.last());
    p.input(&.{ 0x90, 0x0C, 0 });
    try testing.expectEqualStrings("{\"type\":\"cue\",\"deck\":\"b\",\"on\":false}", f.last());

    p.input(&.{ 0xB0, 0x16, 127 });
    try testing.expectEqualStrings("{\"type\":\"eq\",\"deck\":\"a\",\"band\":\"low\",\"value\":1.0000}", f.last());

    p.input(&.{ 0x90, 0x3F, 127 });
    p.input(&.{ 0x90, 0x0B, 127 });
    try testing.expectEqualStrings("{\"type\":\"sync\",\"deck\":\"a\",\"on\":true}", f.last());
    p.input(&.{ 0x90, 0x3F, 0 });

    p.lights(&f, true, false);
    try testing.expectEqualSlices(u8, &.{ 0x90, 0x0B, 127 }, &f.sent[0]);
    p.lights(&f, false, false);
    try testing.expectEqual(1, f.n_sent);
    f.playing = false;
    p.lights(&f, false, false);
    try testing.expectEqualSlices(u8, &.{ 0x90, 0x0B, 1 }, &f.sent[1]);
}

test "a mapping keeps its own copy of the file" {
    const json = try testing.allocator.dupe(u8,
        \\{ "name": "x", "match": "Some Device", "audio": "Some Card", "inputs": [] }
    );
    var m = try Mapping.parse(testing.allocator, json);
    defer m.deinit();
    @memset(json, 'z');
    testing.allocator.free(json);
    try testing.expectEqualStrings("Some Device", m.match);
    try testing.expectEqualStrings("Some Card", m.audio.?);
}

test "a mapping that is wrong says so" {
    try testing.expectError(error.BadMidi, Mapping.parse(testing.allocator,
        \\{ "name": "x", "match": "x", "inputs": [ { "midi": "0B", "do": { "type": "play" } } ] }
    ));
    try testing.expectError(error.NoCommand, Mapping.parse(testing.allocator,
        \\{ "name": "x", "match": "x", "inputs": [ { "midi": "90 0B" } ] }
    ));
}
