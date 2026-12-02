//! Beat sync: a track's beats as a clock that the engine can lock another
//! deck to, following the tempo where it drifts, and the beats moved onto
//! the track's kicks so that two decks' kicks land together.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// A track's beats in frames at the engine rate, joined by a curve whose
/// slope, the tempo, has no jumps (cubic Hermite, Catmull-Rom tangents): a
/// follower's rate then changes smoothly while it still meets every beat.
pub const Grid = struct {
    beats: []f64 = &.{},
    /// Frames per beat at each beat.
    tangent: []f64 = &.{},

    pub fn init(gpa: Allocator, beats_secs: []const f64, sample_rate: u32) !Grid {
        if (beats_secs.len < 2) return .{};
        const n = beats_secs.len;
        const beats = try gpa.alloc(f64, n);
        errdefer gpa.free(beats);
        const sr: f64 = @floatFromInt(sample_rate);
        for (beats, beats_secs) |*b, s| b.* = s * sr;
        const tangent = try gpa.alloc(f64, n);
        tangent[0] = beats[1] - beats[0];
        tangent[n - 1] = beats[n - 1] - beats[n - 2];
        for (1..n - 1) |i| tangent[i] = (beats[i + 1] - beats[i - 1]) / 2;
        return .{ .beats = beats, .tangent = tangent };
    }

    pub fn deinit(g: *Grid, gpa: Allocator) void {
        gpa.free(g.beats);
        gpa.free(g.tangent);
        g.* = .{};
    }

    pub fn ok(g: Grid) bool {
        return g.beats.len >= 2;
    }

    /// For the track resampled by `ratio`.
    pub fn rescale(g: *Grid, ratio: f64) void {
        for (g.beats) |*b| b.* *= ratio;
        for (g.tangent) |*t| t.* *= ratio;
    }

    /// Beats since the first at `frame`, straight past either end.
    pub fn at(g: Grid, frame: f64) f64 {
        const b = g.beats;
        const last = b.len - 1;
        if (frame <= b[0]) return (frame - b[0]) / g.tangent[0];
        if (frame >= b[last]) return @as(f64, @floatFromInt(last)) + (frame - b[last]) / g.tangent[last];
        const i = below(b, frame);
        // Newton from the straight line between the two beats.
        var u = (frame - b[i]) / (b[i + 1] - b[i]);
        for (0..3) |_| u = std.math.clamp(u - (g.curve(i, u) - frame) / g.slope(i, u), 0, 1);
        return @as(f64, @floatFromInt(i)) + u;
    }

    /// The frame at `beat`: the inverse of `at`.
    pub fn frameAt(g: Grid, beat: f64) f64 {
        const b = g.beats;
        const last = b.len - 1;
        if (beat <= 0) return b[0] + beat * g.tangent[0];
        const lf: f64 = @floatFromInt(last);
        if (beat >= lf) return b[last] + (beat - lf) * g.tangent[last];
        const i: usize = @intFromFloat(@floor(beat));
        return g.curve(i, beat - @floor(beat));
    }

    /// Frames per beat at `beat`.
    pub fn period(g: Grid, beat: f64) f64 {
        const last = g.beats.len - 1;
        if (beat <= 0) return g.tangent[0];
        if (beat >= @as(f64, @floatFromInt(last))) return g.tangent[last];
        const i: usize = @intFromFloat(@floor(beat));
        return g.slope(i, beat - @floor(beat));
    }

    inline fn curve(g: Grid, i: usize, u: f64) f64 {
        const uu = u * u;
        const uuu = uu * u;
        return (2 * uuu - 3 * uu + 1) * g.beats[i] + (uuu - 2 * uu + u) * g.tangent[i] +
            (3 * uu - 2 * uuu) * g.beats[i + 1] + (uuu - uu) * g.tangent[i + 1];
    }

    inline fn slope(g: Grid, i: usize, u: f64) f64 {
        const uu = u * u;
        return (6 * uu - 6 * u) * (g.beats[i] - g.beats[i + 1]) + (3 * uu - 4 * u + 1) * g.tangent[i] + (3 * uu - 2 * u) * g.tangent[i + 1];
    }
};

/// Index of the last beat at or before `frame`, for b[0] <= frame < b[last].
fn below(b: []const f64, frame: f64) usize {
    var lo: usize = 0;
    var hi: usize = b.len - 1;
    while (hi - lo > 1) {
        const mid = (lo + hi) / 2;
        if (b[mid] <= frame) lo = mid else hi = mid;
    }
    return lo;
}

/// A track's low end (below 150 Hz, where the kick is) as an energy
/// envelope, filtered both ways so that it does not lag.
pub const KickEnvelope = struct {
    env: []f32,
    /// Envelope samples per second.
    rate: f64,

    pub fn init(gpa: Allocator, io: Io, interleaved: []const f32, channels: u16, sample_rate: u32) !KickEnvelope {
        const ch: usize = @max(channels, 1);
        const sr: f64 = @floatFromInt(sample_rate);
        const down: usize = @max(1, sample_rate / 5000);
        const rate = sr / @as(f64, @floatFromInt(down));
        const env = try gpa.alloc(f32, interleaved.len / ch / down);
        errdefer gpa.free(env);
        // Fourth-order Butterworth, both ways, then squared.
        const lp = [_]Biquad{ .lowpass(150, sr, 0.5412), .lowpass(150, sr, 1.3066) };
        try filtered(gpa, io, interleaved, ch, env, down, &lp, true, sample_rate / 5);
        const sq = try gpa.dupe(f32, env);
        defer gpa.free(sq);
        try filtered(gpa, io, sq, 1, env, 1, &.{.lowpass(40, rate, std.math.sqrt1_2)}, false, @intFromFloat(rate / 5));
        for (env) |*e| e.* = @sqrt(@max(e.*, 0));
        return .{ .env = env, .rate = rate };
    }

    pub fn deinit(k: *KickEnvelope, gpa: Allocator) void {
        gpa.free(k.env);
    }

    /// Where the kick in `before`..`after` s around `t` starts: the
    /// envelope's rise to half its peak there. Null without a clear rise.
    fn attack(k: KickEnvelope, t: f64, before: f64, after: f64, loud: f32) ?f64 {
        const e = k.env;
        const lo: usize = @intFromFloat(@max(0, (t - before) * k.rate));
        const hi: usize = @intFromFloat(@min(@as(f64, @floatFromInt(e.len)), (t + after) * k.rate));
        if (hi <= lo + 2) return null;
        const p = lo + std.mem.indexOfMax(f32, e[lo..hi]);
        const floor = std.mem.min(f32, e[lo .. p + 1]);
        if (e[p] < loud or e[p] < 2 * floor) return null;
        const half = e[p] / 2;
        var j = p;
        while (j > lo and e[j] > half) j -= 1;
        if (e[j] > half) return null;
        const frac = (half - e[j]) / (e[j + 1] - e[j]);
        return (@as(f64, @floatFromInt(j)) + frac) / k.rate;
    }
};

/// Every `down`th frame of `x` (`ch` channels, mixed down) through `qs` both
/// ways into `out`, squared or not; in parts at once, each `warm` frames
/// longer at both ends than its share, by when the filters have forgotten
/// how they started: as in one go but for float rounding.
fn filtered(gpa: Allocator, io: Io, x: []const f32, ch: usize, out: []f32, down: usize, qs: []const Biquad, square: bool, warm: usize) !void {
    const parts = std.math.clamp(out.len / (1 << 14), 1, 8);
    const span = (out.len / parts + 1) * down + 2 * warm;
    const buf = try gpa.alloc(f32, parts * span);
    defer gpa.free(buf);
    var g: Io.Group = .init;
    defer g.cancel(io);
    for (0..parts) |i| g.async(io, filteredPart, .{ x, ch, out, down, qs, square, warm, buf[i * span ..][0..span], out.len * i / parts, out.len * (i + 1) / parts });
    try g.await(io);
}

fn filteredPart(x: []const f32, ch: usize, out: []f32, down: usize, qs: []const Biquad, square: bool, warm: usize, buf: []f32, a: usize, b: usize) void {
    const n = x.len / ch;
    const lo = (a * down) -| warm;
    const hi = @min(n, b * down + warm);
    const y = buf[0 .. hi - lo];
    const inv: f32 = 1 / @as(f32, @floatFromInt(ch));
    for (y, lo..) |*v, f| {
        var sum: f32 = 0;
        for (x[f * ch ..][0..ch]) |c| sum += c;
        v.* = sum * inv;
    }
    for (qs) |q| q.both(y);
    for (out[a..b], a..) |*o, j| {
        const v = y[j * down - lo];
        o.* = if (square) v * v else v;
    }
}

const Biquad = struct {
    b0: f32,
    b1: f32,
    b2: f32,
    a1: f32,
    a2: f32,

    fn lowpass(hz: f64, sr: f64, q: f64) Biquad {
        const w = 2 * std.math.pi * hz / sr;
        const alpha = @sin(w) / (2 * q);
        const c = @cos(w);
        const a0 = 1 + alpha;
        return .{
            .b0 = @floatCast((1 - c) / 2 / a0),
            .b1 = @floatCast((1 - c) / a0),
            .b2 = @floatCast((1 - c) / 2 / a0),
            .a1 = @floatCast(-2 * c / a0),
            .a2 = @floatCast((1 - alpha) / a0),
        };
    }

    /// Forward then backward: no phase shift.
    fn both(q: Biquad, x: []f32) void {
        q.run(x, false);
        q.run(x, true);
    }

    fn run(q: Biquad, x: []f32, backward: bool) void {
        var x1: f32 = 0;
        var x2: f32 = 0;
        var y1: f32 = 0;
        var y2: f32 = 0;
        for (0..x.len) |k| {
            const i = if (backward) x.len - 1 - k else k;
            const v = x[i];
            const y = q.b0 * v + q.b1 * x1 + q.b2 * x2 - q.a1 * y1 - q.a2 * y2;
            x2 = x1;
            x1 = v;
            y2 = y1;
            y1 = y;
            x[i] = y;
        }
    }
};

/// Beats moved onto the kicks (seconds). A steady grid moves as a whole, by
/// how far its kicks start from it; drifting beats follow a line through the
/// kicks of the 17 beats around each, which also drops the jitter of beat
/// tracking. Where there are too few kicks, the beats only move as a whole.
pub fn onKicks(gpa: Allocator, k: KickEnvelope, beats_secs: []const f32, steady: bool) ![]f64 {
    const n = beats_secs.len;
    const out = try gpa.alloc(f64, n);
    errdefer gpa.free(out);
    for (out, beats_secs) |*o, b| o.* = b;
    if (n == 0 or k.env.len == 0) return out;

    const loud = 0.05 * std.mem.max(f32, k.env);
    const kick = try gpa.alloc(?f64, n);
    defer gpa.free(kick);
    var offsets: std.ArrayList(f64) = .empty;
    defer offsets.deinit(gpa);
    // Beat tracking puts the beats up to tens of ms before the kicks' starts:
    // find how far over a wide window, then each kick in a narrow one there.
    var shift: f64 = 0;
    for ([_][2]f64{ .{ 0.08, 0.12 }, .{ 0.04, 0.04 } }) |win| {
        offsets.clearRetainingCapacity();
        for (kick, out) |*kk, b| {
            kk.* = k.attack(b + shift, win[0], win[1], loud);
            if (kk.*) |a| try offsets.append(gpa, a - b);
        }
        if (offsets.items.len < 8) return out;
        std.mem.sort(f64, offsets.items, {}, std.sort.asc(f64));
        shift = offsets.items[offsets.items.len / 2];
    }

    if (steady) {
        for (out) |*o| o.* += shift;
        return out;
    }
    const half = 8;
    const fitted = try gpa.alloc(f64, n);
    defer gpa.free(fitted);
    for (fitted, 0..) |*f, i| {
        // Least squares line through the kicks near beat i, at i.
        var sx: f64 = 0;
        var sy: f64 = 0;
        var sxx: f64 = 0;
        var sxy: f64 = 0;
        var m: f64 = 0;
        for (i -| half..@min(n, i + half + 1)) |j| if (kick[j]) |a| {
            const x = @as(f64, @floatFromInt(j)) - @as(f64, @floatFromInt(i));
            sx += x;
            sy += a;
            sxx += x * x;
            sxy += x * a;
            m += 1;
        };
        const den = m * sxx - sx * sx;
        f.* = if (m >= 6 and den > 0) (sy * sxx - sx * sxy) / den else out[i] + shift;
    }
    @memcpy(out, fitted);
    return out;
}

/// Distance in beats from the nearest whole beat, in [-0.5, 0.5).
pub fn phase(beats: f64) f64 {
    return beats - @floor(beats + 0.5);
}

pub fn smoothstep(x: f64) f64 {
    const t = std.math.clamp(x, 0, 1);
    return t * t * (3 - 2 * t);
}

test "a grid maps frames to beats and back, through every beat, with no jump in tempo" {
    const gpa = std.testing.allocator;
    var secs: [32]f64 = undefined;
    for (&secs, 0..) |*s, i| s.* = 0.25 + 0.5 * @as(f64, @floatFromInt(i)) + (if (i % 2 == 1) @as(f64, 0.01) else 0);
    var g = try Grid.init(gpa, &secs, 1000);
    defer g.deinit(gpa);
    try std.testing.expectApproxEqAbs(@as(f64, 0), g.at(250), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 3), g.at(1760), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, -250.0 / 510.0), g.at(0), 1e-6);
    for ([_]f64{ -2, 0.3, 7.75, 12.5, 31, 40.5 }) |b| try std.testing.expectApproxEqAbs(b, g.at(g.frameAt(b)), 1e-6);
    for (1..31) |i| {
        const b: f64 = @floatFromInt(i);
        try std.testing.expectApproxEqAbs(g.period(b - 1e-9), g.period(b + 1e-9), 1e-3);
    }
}

/// Kicks (a 55 Hz burst, 120 ms) at `kicks` seconds, interleaved stereo at 44.1 kHz.
fn kickTrack(gpa: Allocator, kicks: []const f64, secs: f64) ![]f32 {
    const n: usize = @intFromFloat(secs * 44100);
    const x = try gpa.alloc(f32, 2 * n);
    @memset(x, 0);
    for (kicks) |k| {
        const at: usize = @intFromFloat(k * 44100);
        for (0..5292) |i| if (at + i < n) {
            const t = @as(f64, @floatFromInt(i)) / 44100;
            const v: f32 = @floatCast(@sin(2 * std.math.pi * 55 * t) * @exp(-t * 25));
            x[2 * (at + i)] += v;
            x[2 * (at + i) + 1] += v;
        };
    }
    return x;
}

test "beats move onto the kicks: a steady grid as a whole, drifting beats without their jitter" {
    const gpa = std.testing.allocator;
    var kicks: [60]f64 = undefined;
    for (&kicks, 0..) |*k, i| k.* = 1 + 0.5 * @as(f64, @floatFromInt(i)) + 0.004 * @sin(@as(f64, @floatFromInt(i)) / 5);
    const x = try kickTrack(gpa, &kicks, 32);
    defer gpa.free(x);
    var env = try KickEnvelope.init(gpa, std.testing.io, x, 2, 44100);
    defer env.deinit(gpa);
    // Where the detector puts a kick's start: filtered both ways, the
    // envelope rises a few ms early.
    const bias = env.attack(kicks[10], 0.04, 0.04, 0).? - kicks[10];
    try std.testing.expect(@abs(bias) < 0.005);

    // A grid 30 ms early moves by 30 ms.
    var grid: [60]f32 = undefined;
    for (&grid, 0..) |*g, i| g.* = @floatCast(0.97 + 0.5 * @as(f64, @floatFromInt(i)));
    const steady = try onKicks(gpa, env, &grid, true);
    defer gpa.free(steady);
    try std.testing.expectApproxEqAbs(0.03 + bias, steady[20] - grid[20], 0.002);

    // Tracked beats 25 ms early, jittering by 10 ms: within 2 ms of the kicks.
    var tracked: [60]f32 = undefined;
    for (&tracked, kicks, 0..) |*t, k, i| t.* = @floatCast(k - 0.025 + (if (i % 2 == 0) @as(f64, 0.01) else -0.01));
    const moved = try onKicks(gpa, env, &tracked, false);
    defer gpa.free(moved);
    for (moved[10..50], kicks[10..50]) |m, k| try std.testing.expectApproxEqAbs(k + bias, m, 0.002);
}
