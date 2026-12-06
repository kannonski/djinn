//! Six effect slots both decks share, as the Rane ONE's FX section has: each
//! holds an effect and is armed or not, and a deck's paddle turns the armed
//! effects on for that deck. The decks keep each effect's on, amount and
//! beats (`Deck.fx`); the rack only moves them.

const std = @import("std");
const Io = std.Io;
const fx = @import("fx.zig");
const Deck = @import("engine.zig").Deck;

pub const slots = 6;

/// What the beats of an effect step through.
pub const steps = [_]f32{ 1.0 / 32.0, 1.0 / 16.0, 1.0 / 8.0, 1.0 / 4.0, 1.0 / 2.0, 3.0 / 4.0, 1, 2, 4, 8, 16, 32, 64 };

const Set = std.EnumSet(fx.Kind);

pub const Rack = struct {
    lock: Io.Mutex = .init,
    kinds: [slots]fx.Kind = .{ .echo, .reverb, .sweep, .roll, .gate, .dub },
    armed: [slots]bool = @splat(false),
    paddle: [2]bool = .{ false, false },
    /// The DJ's favourites: what the page's menu offers and PARAMETER turns
    /// through. Never empty.
    fav: Set = .full,

    /// `fav` has bit k for the kind numbered k.
    pub const View = struct { kinds: [slots]fx.Kind, armed: [slots]bool, paddle: [2]bool, fav: u32 };

    pub fn view(r: *Rack, io: Io) View {
        r.lock.lockUncancelable(io);
        defer r.lock.unlock(io);
        return .{ .kinds = r.kinds, .armed = r.armed, .paddle = r.paddle, .fav = r.fav.bits.mask };
    }

    /// `kind` among the favourites or not; the last one stays.
    pub fn setFav(r: *Rack, io: Io, kind: fx.Kind, on: bool) void {
        r.lock.lockUncancelable(io);
        defer r.lock.unlock(io);
        if (!on and r.fav.count() == 1) return;
        r.fav.setPresent(kind, on);
    }

    /// Slot `i` holds `kind`; the slot that held it takes `i`'s.
    pub fn setKind(r: *Rack, io: Io, decks: *[2]Deck, i: usize, kind: fx.Kind) void {
        r.lock.lockUncancelable(io);
        defer r.lock.unlock(io);
        const before = r.engagedBoth();
        if (std.mem.findScalar(fx.Kind, &r.kinds, kind)) |j| r.kinds[j] = r.kinds[i];
        r.kinds[i] = kind;
        r.follow(decks, before);
    }

    /// The next favourite (`by` 1) or the one before (-1) not in another slot.
    pub fn turnKind(r: *Rack, io: Io, decks: *[2]Deck, i: usize, by: i32) void {
        r.lock.lockUncancelable(io);
        defer r.lock.unlock(io);
        const before = r.engagedBoth();
        var k: i32 = @intFromEnum(r.kinds[i]);
        for (0..fx.kinds) |_| {
            k = @mod(k + by, @as(i32, fx.kinds));
            if (r.fav.contains(@enumFromInt(k)) and std.mem.findScalar(fx.Kind, &r.kinds, @enumFromInt(k)) == null) break;
        }
        r.kinds[i] = @enumFromInt(k);
        r.follow(decks, before);
    }

    pub fn arm(r: *Rack, io: Io, decks: *[2]Deck, i: usize, on: bool) void {
        r.lock.lockUncancelable(io);
        defer r.lock.unlock(io);
        const before = r.engagedBoth();
        r.armed[i] = on;
        r.follow(decks, before);
    }

    pub fn toggleArm(r: *Rack, io: Io, decks: *[2]Deck, i: usize) void {
        r.lock.lockUncancelable(io);
        defer r.lock.unlock(io);
        const before = r.engagedBoth();
        r.armed[i] = !r.armed[i];
        r.follow(decks, before);
    }

    /// Deck `d`'s paddle: its armed effects on, or back off.
    pub fn engage(r: *Rack, io: Io, decks: *[2]Deck, d: u1, on: bool) void {
        r.lock.lockUncancelable(io);
        defer r.lock.unlock(io);
        const before = r.engagedBoth();
        r.paddle[d] = on;
        r.follow(decks, before);
    }

    /// The amount of slot `i`'s effect, or of every armed one, on both decks.
    pub fn setAmount(r: *Rack, io: Io, decks: *[2]Deck, i: ?usize, v: f32) void {
        r.lock.lockUncancelable(io);
        defer r.lock.unlock(io);
        for (r.kinds, r.armed, 0..) |k, a, j| if (if (i) |x| x == j else a) {
            for (decks) |*d| d.setFx(k, null, v, null);
        };
    }

    /// The beats of slot `i`'s effect, or of every armed one, on both decks:
    /// `by` steps longer, or shorter when negative.
    pub fn stepBeats(r: *Rack, io: Io, decks: *[2]Deck, i: ?usize, by: i32) void {
        r.lock.lockUncancelable(io);
        defer r.lock.unlock(io);
        for (r.kinds, r.armed, 0..) |k, a, j| if (if (i) |x| x == j else a) {
            const b = stepped(decks[0].fx[@intFromEnum(k)].beats.load(.monotonic), by);
            for (decks) |*d| d.setFx(k, null, null, b);
        };
    }

    /// The beats of slot `i`'s effect on both decks.
    pub fn setBeats(r: *Rack, io: Io, decks: *[2]Deck, i: usize, beats: f32) void {
        r.lock.lockUncancelable(io);
        defer r.lock.unlock(io);
        for (decks) |*d| d.setFx(r.kinds[i], null, null, beats);
    }

    /// What `parse` reads back: the effects in order, armed ones marked `*`,
    /// then those not among the favourites marked `-`.
    pub fn line(r: *Rack, io: Io, buf: []u8) []const u8 {
        r.lock.lockUncancelable(io);
        defer r.lock.unlock(io);
        var w: Io.Writer = .fixed(buf);
        for (r.kinds, r.armed, 0..) |k, a, i| w.print("{s}{s}{s}", .{ if (i > 0) " " else "", @tagName(k), if (a) "*" else "" }) catch break;
        var out = r.fav.complement().iterator();
        while (out.next()) |k| w.print(" -{s}", .{@tagName(k)}) catch break;
        return w.buffered();
    }

    /// Leaves out what it does not know, and any effect twice.
    pub fn parse(r: *Rack, s: []const u8) void {
        var it = std.mem.tokenizeAny(u8, s, " \n");
        var i: usize = 0;
        while (it.next()) |word| {
            if (word[0] == '-') {
                const k = std.meta.stringToEnum(fx.Kind, word[1..]) orelse continue;
                if (r.fav.count() > 1) r.fav.remove(k);
                continue;
            }
            if (i == slots) continue;
            const armed = std.mem.endsWith(u8, word, "*");
            const k = std.meta.stringToEnum(fx.Kind, word[0 .. word.len - @intFromBool(armed)]) orelse continue;
            if (std.mem.findScalar(fx.Kind, r.kinds[0..i], k) != null) continue;
            if (std.mem.findScalar(fx.Kind, r.kinds[i..], k)) |j| r.kinds[i + j] = r.kinds[i];
            r.kinds[i] = k;
            r.armed[i] = armed;
            i += 1;
        }
    }

    fn engaged(r: *const Rack, d: usize) Set {
        var s: Set = .empty;
        if (r.paddle[d]) for (r.kinds, r.armed) |k, a| if (a) s.insert(k);
        return s;
    }

    fn engagedBoth(r: *const Rack) [2]Set {
        return .{ r.engaged(0), r.engaged(1) };
    }

    /// Turns on what the paddles now engage and off what they no longer do.
    fn follow(r: *const Rack, decks: *[2]Deck, before: [2]Set) void {
        for (decks, before, 0..) |*d, was, i| {
            const now = r.engaged(i);
            var off = was.differenceWith(now).iterator();
            while (off.next()) |k| d.setFx(k, false, null, null);
            var on = now.differenceWith(was).iterator();
            while (on.next()) |k| d.setFx(k, true, null, null);
        }
    }
};

/// The step `by` from `b`, or `b` past the last.
fn stepped(b: f32, by: i32) f32 {
    if (by > 0) {
        for (steps) |x| if (x > b * 1.001) return x;
    } else if (by < 0) {
        var i = steps.len;
        while (i > 0) : (i -= 1) if (steps[i - 1] < b * 0.999) return steps[i - 1];
    }
    return b;
}

test "a paddle turns on the armed effects of its deck only" {
    const io = std.testing.io;
    var decks: [2]Deck = .{ .{}, .{} };
    var r: Rack = .{};
    r.arm(io, &decks, 0, true);
    r.arm(io, &decks, 2, true);
    try std.testing.expect(!decks[0].fx[@intFromEnum(fx.Kind.echo)].on.load(.monotonic));
    r.engage(io, &decks, 0, true);
    for ([_]fx.Kind{ .echo, .sweep }) |k| {
        try std.testing.expect(decks[0].fx[@intFromEnum(k)].on.load(.monotonic));
        try std.testing.expect(!decks[1].fx[@intFromEnum(k)].on.load(.monotonic));
    }
    try std.testing.expect(!decks[0].fx[@intFromEnum(fx.Kind.reverb)].on.load(.monotonic));
    // Disarmed, or swapped out of its slot, while the paddle is on: off.
    r.arm(io, &decks, 0, false);
    try std.testing.expect(!decks[0].fx[@intFromEnum(fx.Kind.echo)].on.load(.monotonic));
    r.setKind(io, &decks, 2, .gate);
    try std.testing.expect(!decks[0].fx[@intFromEnum(fx.Kind.sweep)].on.load(.monotonic));
    try std.testing.expect(decks[0].fx[@intFromEnum(fx.Kind.gate)].on.load(.monotonic));
    try std.testing.expectEqual(fx.Kind.sweep, r.kinds[4]);
    r.engage(io, &decks, 0, false);
    try std.testing.expect(!decks[0].fx[@intFromEnum(fx.Kind.gate)].on.load(.monotonic));
}

test "turning a slot skips the effects of the others" {
    const io = std.testing.io;
    var decks: [2]Deck = .{ .{}, .{} };
    var r: Rack = .{};
    r.turnKind(io, &decks, 0, 1);
    try std.testing.expectEqual(fx.Kind.ping, r.kinds[0]);
    r.turnKind(io, &decks, 0, 1);
    try std.testing.expectEqual(fx.Kind.spiral, r.kinds[0]);
    r.turnKind(io, &decks, 0, -1);
    try std.testing.expectEqual(fx.Kind.ping, r.kinds[0]);
    r.turnKind(io, &decks, 0, -1);
    try std.testing.expectEqual(fx.Kind.echo, r.kinds[0]);
    r.turnKind(io, &decks, 0, -1);
    try std.testing.expectEqual(fx.Kind.noise, r.kinds[0]);
}

test "turning a slot keeps to the favourites" {
    const io = std.testing.io;
    var decks: [2]Deck = .{ .{}, .{} };
    var r: Rack = .{};
    for ([_]fx.Kind{ .ping, .dub, .spiral, .flanger, .phaser }) |k| r.setFav(io, k, false);
    r.turnKind(io, &decks, 0, 1);
    try std.testing.expectEqual(fx.Kind.chorus, r.kinds[0]);
    r.turnKind(io, &decks, 0, -1);
    try std.testing.expectEqual(fx.Kind.echo, r.kinds[0]);
    // None left to turn to: it stays.
    r.fav = .initMany(&.{ .echo, .reverb, .sweep, .roll, .gate, .dub });
    r.turnKind(io, &decks, 0, 1);
    try std.testing.expectEqual(fx.Kind.echo, r.kinds[0]);
    // The last favourite stays one.
    r.fav = .initOne(.echo);
    r.setFav(io, .echo, false);
    try std.testing.expect(r.fav.contains(.echo));
}

test "beats step within the effect's range, on both decks" {
    const io = std.testing.io;
    var decks: [2]Deck = .{ .{}, .{} };
    var r: Rack = .{};
    r.arm(io, &decks, 0, true);
    r.stepBeats(io, &decks, null, 1);
    try std.testing.expectEqual(1, decks[1].fx[@intFromEnum(fx.Kind.echo)].beats.load(.monotonic));
    for (0..10) |_| r.stepBeats(io, &decks, null, 1);
    try std.testing.expectEqual(4, decks[0].fx[@intFromEnum(fx.Kind.echo)].beats.load(.monotonic));
    for (0..10) |_| r.stepBeats(io, &decks, null, -1);
    try std.testing.expectEqual(1.0 / 16.0, decks[0].fx[@intFromEnum(fx.Kind.echo)].beats.load(.monotonic));
    // Reverb is not armed.
    try std.testing.expectEqual(fx.defaults[@intFromEnum(fx.Kind.reverb)].beats, decks[0].fx[@intFromEnum(fx.Kind.reverb)].beats.load(.monotonic));
}

test "the rack reads back what it wrote" {
    const io = std.testing.io;
    var decks: [2]Deck = .{ .{}, .{} };
    var r: Rack = .{};
    r.setKind(io, &decks, 1, .pitch);
    r.arm(io, &decks, 3, true);
    r.setFav(io, .noise, false);
    r.setFav(io, .ping, false);
    var buf: [128]u8 = undefined;
    const s = r.line(io, &buf);
    try std.testing.expectEqualStrings("echo pitch sweep roll* gate dub -ping -noise", s);
    var q: Rack = .{};
    q.parse(s);
    try std.testing.expectEqualDeep(r.view(io), q.view(io));
    // Unknown and repeated effects are left out; the rest keep their slots.
    var z: Rack = .{};
    z.parse("crush* bogus crush gate");
    try std.testing.expectEqual([slots]fx.Kind{ .crush, .gate, .sweep, .roll, .reverb, .dub }, z.kinds);
    try std.testing.expectEqual([slots]bool{ true, false, false, false, false, false }, z.armed);
}
