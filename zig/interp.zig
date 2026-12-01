//! Varispeed playback: stereo frames read at fractional positions through a
//! 32-tap Kaiser-windowed sinc, 256 phases with linear interpolation between
//! them. Linear interpolation lost 1.5 dB at 10 kHz and aliased at -20 dB when
//! playing 6% fast.

const std = @import("std");

pub const taps = 32;
const phases = 256;
/// Of Nyquist: what lies above is filtered whenever the position is fractional.
const cutoff = 0.9;
const beta = 8.0;

const lanes = 2 * taps;
const V = @Vector(lanes, f32);

/// Row p holds the coefficients for the fraction p / phases, each twice
/// (left, right) to match interleaved frames.
pub const Kernel = struct {
    rows: [phases + 1]V,

    pub fn init(k: *Kernel) void {
        for (&k.rows, 0..) |*row, p| {
            const mu = @as(f64, @floatFromInt(p)) / phases;
            var c: [taps]f64 = undefined;
            var sum: f64 = 0;
            for (&c, 0..) |*v, j| {
                // Tap j is frame idx - (taps/2 - 1) + j; the read position is idx + mu.
                const t = @as(f64, @floatFromInt(j)) - (taps / 2 - 1) - mu;
                const x = t / (taps / 2);
                const win = if (@abs(x) < 1) besselI0(beta * @sqrt(1 - x * x)) / besselI0(beta) else 0;
                v.* = win * sinc(cutoff * t);
                sum += v.*;
            }
            var a: [lanes]f32 = undefined;
            for (c, 0..) |v, j| {
                a[2 * j] = @floatCast(v / sum);
                a[2 * j + 1] = a[2 * j];
            }
            row.* = a;
        }
    }

    /// The frame at fixed-point position `fp` (32 fractional bits) of
    /// interleaved stereo `s`, silence beyond its ends.
    pub inline fn read(k: *const Kernel, s: []const f32, fp: u64) [2]f32 {
        const frames = s.len / 2;
        const idx: usize = @intCast(fp >> 32);
        const frac: u32 = @truncate(fp);
        if (frac == 0) return if (idx < frames) .{ s[2 * idx], s[2 * idx + 1] } else .{ 0, 0 };
        return channels(window(f32, s, idx) * k.coeffs(frac));
    }

    /// The same read of `t * g[0] + s[0] * g[1] + ...`, all as long.
    pub inline fn readMix(k: *const Kernel, t: []const f32, s: [3][]const i16, g: [4]f32, fp: u64) [2]f32 {
        const frames = t.len / 2;
        const idx: usize = @intCast(fp >> 32);
        const frac: u32 = @truncate(fp);
        if (frac == 0) {
            if (idx >= frames) return .{ 0, 0 };
            var y: [2]f32 = .{ t[2 * idx] * g[0], t[2 * idx + 1] * g[0] };
            inline for (s, g[1..]) |x, w| {
                y[0] += @as(f32, @floatFromInt(x[2 * idx])) * w;
                y[1] += @as(f32, @floatFromInt(x[2 * idx + 1])) * w;
            }
            return y;
        }
        var w: V = window(f32, t, idx) * @as(V, @splat(g[0]));
        inline for (s, g[1..]) |x, v| w += window(i16, x, idx) * @as(V, @splat(v));
        return channels(w * k.coeffs(frac));
    }

    inline fn coeffs(k: *const Kernel, frac: u32) V {
        const p = frac >> 24;
        const mu: V = @splat(@as(f32, @floatFromInt(frac & 0xFFFFFF)) * (1.0 / 16777216.0));
        return k.rows[p] + (k.rows[p + 1] - k.rows[p]) * mu;
    }
};

/// The taps around frame `idx` of `s`, silence beyond its ends.
inline fn window(comptime T: type, s: []const T, idx: usize) V {
    const frames = s.len / 2;
    if (idx >= taps / 2 - 1 and idx + taps / 2 < frames) {
        const x: @Vector(lanes, T) = s[2 * (idx + 1 - taps / 2) ..][0..lanes].*;
        return if (T == f32) x else @floatFromInt(x);
    }
    var a: [lanes]f32 = undefined;
    for (0..taps) |j| {
        const f = @as(isize, @intCast(idx + j)) - (taps / 2 - 1);
        const inside = f >= 0 and f < frames;
        a[2 * j] = if (inside) toF32(s[2 * @as(usize, @intCast(f))]) else 0;
        a[2 * j + 1] = if (inside) toF32(s[2 * @as(usize, @intCast(f)) + 1]) else 0;
    }
    return a;
}

fn toF32(v: anytype) f32 {
    return if (@TypeOf(v) == f32) v else @floatFromInt(v);
}

inline fn channels(y: V) [2]f32 {
    const even = comptime evens(0);
    const odd = comptime evens(1);
    return .{ @reduce(.Add, @shuffle(f32, y, undefined, even)), @reduce(.Add, @shuffle(f32, y, undefined, odd)) };
}

fn evens(first: i32) @Vector(taps, i32) {
    var m: [taps]i32 = undefined;
    for (&m, 0..) |*v, j| v.* = 2 * @as(i32, @intCast(j)) + first;
    return m;
}

fn sinc(x: f64) f64 {
    if (x == 0) return 1;
    return @sin(std.math.pi * x) / (std.math.pi * x);
}

fn besselI0(x: f64) f64 {
    var sum: f64 = 1;
    var term: f64 = 1;
    var k: f64 = 1;
    while (k < 50) : (k += 1) {
        term *= (x / (2 * k)) * (x / (2 * k));
        sum += term;
        if (term < 1e-12 * sum) break;
    }
    return sum;
}

const testing = std.testing;

/// Amplitude at `hz` and level of everything else (dB re the tone) in `y`.
fn toneAndRest(y: []const f32, hz: f64, sr: f64) [2]f64 {
    var c: f64 = 0;
    var s: f64 = 0;
    for (y, 0..) |v, i| {
        const ph = 2 * std.math.pi * hz * @as(f64, @floatFromInt(i)) / sr;
        c += v * @cos(ph);
        s += v * @sin(ph);
    }
    const n: f64 = @floatFromInt(y.len);
    c *= 2 / n;
    s *= 2 / n;
    var rest: f64 = 0;
    for (y, 0..) |v, i| {
        const ph = 2 * std.math.pi * hz * @as(f64, @floatFromInt(i)) / sr;
        const e = v - (c * @cos(ph) + s * @sin(ph));
        rest += e * e;
    }
    const amp = @sqrt(c * c + s * s);
    return .{ 20 * @log10(amp), 10 * @log10(rest / n / (amp * amp / 2)) };
}

test "10 kHz played 6% fast: flat and clean" {
    const gpa = testing.allocator;
    const sr = 48000.0;
    const x = try gpa.alloc(f32, 2 * 48000);
    defer gpa.free(x);
    for (0..48000) |i| {
        const v: f32 = @floatCast(@sin(2 * std.math.pi * 10000 * @as(f64, @floatFromInt(i)) / sr));
        x[2 * i] = v;
        x[2 * i + 1] = v;
    }
    const k = try gpa.create(Kernel);
    defer gpa.destroy(k);
    k.init();
    const y = try gpa.alloc(f32, 20000);
    defer gpa.free(y);
    const step: u64 = @intFromFloat(1.06 * (1 << 32));
    var fp: u64 = 1000 << 32;
    for (y) |*o| {
        o.* = k.read(x, fp)[1];
        fp += step;
    }
    const r = toneAndRest(y, 10600, sr);
    try testing.expect(@abs(r[0]) < 0.05);
    try testing.expect(r[1] < -70);
}

test "integer positions read the samples as they are" {
    const k = try testing.allocator.create(Kernel);
    defer testing.allocator.destroy(k);
    k.init();
    const s = [_]f32{ 0.1, -0.2, 0.3, -0.4, 0.5, -0.6 };
    try testing.expectEqual([2]f32{ 0.3, -0.4 }, k.read(&s, 1 << 32));
    try testing.expectEqual([2]f32{ 0, 0 }, k.read(&s, 3 << 32));
}
