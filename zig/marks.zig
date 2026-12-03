//! Cue points and loops kept between sessions: a small JSON file per track,
//! named after a hash of its audio, so a track keeps them when it is renamed
//! or retagged.

const std = @import("std");
const xxh3 = @import("xxh3.zig");
const engine = @import("engine.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Track = engine.Track;

/// A track's marks in seconds, null where unset. The loop is kept, not
/// whether it was on.
pub const Saved = struct {
    cue: ?f64 = null,
    hot: [engine.hot_cues]?f64 = @splat(null),
    loop_in: ?f64 = null,
    loop_out: ?f64 = null,
    /// Marks.bar_shift.
    bar_shift: u8 = 0,
    /// Marks.bar_one.
    bar_one: [engine.bar_ones]?f64 = @splat(null),

    /// Off a loaded track: the caller holds `Engine.lock`.
    pub fn of(t: *const Track) Saved {
        const m = &t.marks;
        var s: Saved = .{
            .cue = secs(t, m.cue.load(.monotonic)),
            .loop_in = secs(t, m.loop_in.load(.monotonic)),
            .loop_out = secs(t, m.loop_out.load(.monotonic)),
            .bar_shift = m.bar_shift.load(.monotonic),
        };
        for (&s.hot, &m.hot) |*h, *x| h.* = secs(t, x.load(.monotonic));
        for (&s.bar_one, &m.bar_one) |*h, *x| h.* = secs(t, x.load(.monotonic));
        return s;
    }

    /// Onto a track not loaded yet, leaving out marks past its end.
    pub fn apply(s: Saved, t: *Track) void {
        const m = &t.marks;
        if (s.cue) |v| if (mark(t, v)) |x| m.cue.store(x, .monotonic);
        for (&m.hot, s.hot) |*h, v| h.store(if (v) |x| mark(t, x) orelse engine.unset else engine.unset, .monotonic);
        const in = if (s.loop_in) |v| mark(t, v) else null;
        const out = if (s.loop_out) |v| mark(t, v) else null;
        m.loop_in.store(in orelse engine.unset, .monotonic);
        m.loop_out.store(if (in != null and out != null and out.? > in.?) out.? else engine.unset, .monotonic);
        m.bar_shift.store(s.bar_shift % 12, .monotonic);
        for (&m.bar_one, s.bar_one) |*h, v| h.store(if (v) |x| mark(t, x) orelse engine.unset else engine.unset, .monotonic);
    }

    pub fn eql(a: Saved, b: Saved) bool {
        return std.meta.eql(a, b);
    }

    /// Equal but for the rounding of a rate switch.
    pub fn near(a: Saved, b: Saved) bool {
        if (a.bar_shift != b.bar_shift) return false;
        const xs = [_]?f64{ a.cue, a.loop_in, a.loop_out } ++ a.hot ++ a.bar_one;
        const ys = [_]?f64{ b.cue, b.loop_in, b.loop_out } ++ b.hot ++ b.bar_one;
        for (xs, ys) |x, y| if (!nearMark(x, y)) return false;
        return true;
    }
};

/// Equal but for the rounding of a rate switch.
pub fn nearMark(x: ?f64, y: ?f64) bool {
    if (x == null or y == null) return x == null and y == null;
    return @abs(x.? - y.?) <= 1e-6;
}

fn secs(t: *const Track, v: u64) ?f64 {
    if (v == engine.unset) return null;
    return @as(f64, @floatFromInt(v)) / @as(f64, @floatFromInt(engine.fp_one)) / @as(f64, @floatFromInt(t.sample_rate));
}

fn mark(t: *const Track, s: f64) ?u64 {
    const f = s * @as(f64, @floatFromInt(t.sample_rate));
    if (!(f >= 0 and f <= @as(f64, @floatFromInt(t.frames)))) return null;
    return @intFromFloat(f * @as(f64, @floatFromInt(engine.fp_one)));
}

/// What a track's marks are saved under: its decoded audio.
pub fn trackId(samples: []const f32, channels: u16, sample_rate: u32) u64 {
    return xxh3.hash(@as(u64, sample_rate) << 16 | channels, std.mem.sliceAsBytes(samples));
}

fn fileName(buf: *[21]u8, id: u64) []const u8 {
    return std.fmt.bufPrint(buf, "{x:0>16}.json", .{id}) catch unreachable;
}

/// The marks saved for track `id` in `dir`, if any (and readable).
pub fn load(gpa: Allocator, io: Io, dir: Io.Dir, id: u64) ?Saved {
    var name: [21]u8 = undefined;
    const bytes = dir.readFileAlloc(io, fileName(&name, id), gpa, .limited(64 << 10)) catch return null;
    defer gpa.free(bytes);
    var buf: [4096]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&buf);
    return std.json.parseFromSliceLeaky(Saved, fba.allocator(), bytes, .{ .ignore_unknown_fields = true }) catch null;
}

pub fn save(io: Io, dir: Io.Dir, id: u64, s: Saved) !void {
    var name: [21]u8 = undefined;
    var f = try dir.createFileAtomic(io, fileName(&name, id), .{ .replace = true });
    defer f.deinit(io);
    var buf: [1024]u8 = undefined;
    var w = f.file.writer(io, &buf);
    try std.json.Stringify.value(s, .{}, &w.interface);
    try w.interface.flush();
    try f.replace(io);
}

test "marks survive a save and a load, without the ones past the track's end" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var t: Track = undefined;
    t.sample_rate = 44100;
    t.frames = 10 * 44100;
    t.marks = .{};
    var s: Saved = .{ .cue = 1.25, .loop_in = 2, .loop_out = 4, .bar_shift = 2 };
    s.hot[0] = 0.5;
    s.hot[7] = 11;
    s.bar_one[3] = 6.5;
    s.bar_one[4] = 12;
    try save(io, tmp.dir, 42, s);
    const back = load(gpa, io, tmp.dir, 42).?;
    try std.testing.expect(back.eql(s));
    try std.testing.expect(load(gpa, io, tmp.dir, 43) == null);

    back.apply(&t);
    const again = Saved.of(&t);
    try std.testing.expectApproxEqAbs(@as(f64, 1.25), again.cue.?, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), again.hot[0].?, 1e-9);
    try std.testing.expect(again.hot[7] == null);
    try std.testing.expectApproxEqAbs(@as(f64, 4), again.loop_out.?, 1e-9);
    try std.testing.expectEqual(2, again.bar_shift);
    try std.testing.expectApproxEqAbs(@as(f64, 6.5), again.bar_one[3].?, 1e-9);
    try std.testing.expect(again.bar_one[4] == null);
}

test "near: equal but for a rate switch's rounding" {
    const a: Saved = .{ .cue = 1.5, .hot = .{ 2.0, null, null, null, null, null, null, null } };
    var b = a;
    b.cue = 1.5 + 1e-9;
    try std.testing.expect(a.near(b));
    b.hot[0] = null;
    try std.testing.expect(!a.near(b));
    b = a;
    b.cue = 1.501;
    try std.testing.expect(!a.near(b));
}
