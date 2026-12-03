//! Load-time sample-rate conversion: rubato 0.16 `SincFixedIn` with the
//! parameters djinn uses (sinc_len 128, cutoff 0.95, linear interpolation
//! between 128 oversampled sincs, Blackman-Harris² window). Channels run
//! concurrently.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const sinc_len = 128;
const factor = 128;
const f_cutoff: f32 = 0.95;
const chunk = 1024;
const V = @Vector(16, f32);

const Sinc = struct {
    table: [factor][sinc_len]f32,

    fn init(self: *Sinc, cutoff: f32) void {
        const total = sinc_len * factor;
        var y: [total]f32 = undefined;
        const pi2 = 2.0 * @as(f32, std.math.pi);
        const pi4 = 4.0 * @as(f32, std.math.pi);
        const pi6 = 6.0 * @as(f32, std.math.pi);
        const np: f32 = @floatFromInt(total);
        var sum: f32 = 0;
        for (&y, 0..) |*v, x| {
            const xf: f32 = @floatFromInt(x);
            var w = 0.35875 - 0.48829 * @cos(pi2 * xf / np) + 0.14128 * @cos(pi4 * xf / np) - 0.01168 * @cos(pi6 * xf / np);
            w = w * w;
            v.* = w * sinc((xf - @as(f32, @floatFromInt(total / 2))) * cutoff / @as(f32, @floatFromInt(factor)));
            sum += v.*;
        }
        sum /= @floatFromInt(factor);
        for (0..sinc_len) |p| {
            for (0..factor) |n| self.table[factor - n - 1][p] = y[factor * p + n] / sum;
        }
    }

    fn sinc(v: f32) f32 {
        if (v == 0) return 1;
        return @sin(v * std.math.pi) / (v * std.math.pi);
    }

    inline fn interpolate(self: *const Sinc, wave: []const f32, index: usize, subindex: usize) f32 {
        const s = &self.table[subindex];
        const w = wave[index..][0..sinc_len];
        var acc: V = @splat(0);
        inline for (0..sinc_len / 16) |j| acc = @mulAdd(V, w[j * 16 ..][0..16].*, s[j * 16 ..][0..16].*, acc);
        return @reduce(.Add, acc);
    }
};

/// One channel's resampler state, consuming fixed 1024-frame input chunks.
const Channel = struct {
    sinc: *const Sinc,
    ratio: f64,
    last_index: f64 = -(sinc_len / 2),
    buffer: [chunk + 2 * sinc_len]f32 = @splat(0),

    fn outputMax(ratio: f64) usize {
        return @intFromFloat(@as(f64, chunk) * ratio + 10.0);
    }

    /// `in` holds `chunk` frames (zero-padded by the caller when short).
    /// Returns the number of frames written to `out`.
    fn process(self: *Channel, in: *const [chunk]f32, out: []f32) usize {
        const t_ratio = 1.0 / self.ratio;
        const end_idx: isize = chunk - (sinc_len + 1) - @as(isize, @intFromFloat(@ceil(t_ratio)));

        std.mem.copyForwards(f32, self.buffer[0 .. 2 * sinc_len], self.buffer[chunk .. chunk + 2 * sinc_len]);
        @memcpy(self.buffer[2 * sinc_len ..][0..chunk], in);

        var idx = self.last_index;
        var n: usize = 0;
        while (idx < @as(f64, @floatFromInt(end_idx))) : (n += 1) {
            idx += t_ratio;
            // rubato get_nearest_times_2
            var index: isize = @intFromFloat(@floor(idx));
            var sub: isize = @intFromFloat(@floor((idx - @floor(idx)) * @as(f64, factor)));
            const y0 = self.sinc.interpolate(&self.buffer, @intCast(index + 2 * sinc_len), @intCast(sub));
            sub += 1;
            if (sub >= factor) {
                sub -= factor;
                index += 1;
            }
            const y1 = self.sinc.interpolate(&self.buffer, @intCast(index + 2 * sinc_len), @intCast(sub));
            const scaled = idx * @as(f64, factor);
            const frac: f32 = @floatCast(scaled - @floor(scaled));
            out[n] = y0 + frac * (y1 - y0);
        }
        self.last_index = idx - @as(f64, chunk);
        return n;
    }
};

/// Resampling read at any output frame, as `resampleStereo` gives it: for
/// audio that comes in pieces, in any order.
pub const Picker = struct {
    sinc: *Sinc,
    ratio: f64,
    /// Rates in a small whole ratio (44.1 to 48 kHz: 147 input frames to 160
    /// output frames) repeat their phases every `period` output frames: each
    /// phase's window start and its two sincs blended into one kernel, ahead.
    period: u64 = 0,
    advance: u64 = 0,
    starts: []i64 = &.{},
    kernels: []f32 = &.{},

    /// A kernel: the last phase's second sinc starts a frame on, then whole
    /// vectors.
    const taps = sinc_len + 8;
    const max_period = 1024;
    const K = @Vector(8, f32);

    pub fn init(gpa: Allocator, src_sr: u32, dst_sr: u32) !Picker {
        const ratio = @as(f64, @floatFromInt(dst_sr)) / @as(f64, @floatFromInt(src_sr));
        const sinc = try gpa.create(Sinc);
        errdefer gpa.destroy(sinc);
        sinc.init(if (ratio >= 1.0) f_cutoff else f_cutoff * @as(f32, @floatCast(ratio)));
        var p: Picker = .{ .sinc = sinc, .ratio = ratio };
        const g = std.math.gcd(src_sr, dst_sr);
        if (dst_sr / g > max_period) return p;
        p.period = dst_sr / g;
        p.advance = src_sr / g;
        p.starts = try gpa.alloc(i64, p.period);
        errdefer gpa.free(p.starts);
        p.kernels = try gpa.alloc(f32, p.period * taps);
        for (0..p.period) |r| {
            const idx = p.index(r);
            const fl = @floor(idx);
            p.starts[r] = @intFromFloat(fl);
            const sub: usize = @intFromFloat(@floor((idx - fl) * factor));
            const scaled = idx * factor;
            const frac: f32 = @floatCast(scaled - @floor(scaled));
            const k = p.kernels[r * taps ..][0..taps];
            @memset(k, 0);
            for (k[0..sinc_len], sinc.table[sub]) |*v, w| v.* = (1 - frac) * w;
            const on: usize = if (sub + 1 < factor) 0 else 1;
            for (k[on..][0..sinc_len], sinc.table[if (on == 0) sub + 1 else 0]) |*v, w| v.* += frac * w;
        }
        return p;
    }

    pub fn deinit(p: Picker, gpa: Allocator) void {
        gpa.free(p.starts);
        gpa.free(p.kernels);
        gpa.destroy(p.sinc);
    }

    /// Output frame `n`'s kernel and where its window starts.
    inline fn phase(p: Picker, m: u64, r: u64) struct { *const [taps]f32, i64 } {
        return .{ p.kernels[r * taps ..][0..taps], @as(i64, @intCast(m * p.advance)) + p.starts[r] };
    }

    inline fn dot(k: *const [taps]f32, x: *const [taps]f32) f32 {
        var a: [2]K = @splat(@splat(0));
        inline for (0..taps / 8) |j| a[j % 2] = @mulAdd(K, x[j * 8 ..][0..8].*, k[j * 8 ..][0..8].*, a[j % 2]);
        return @reduce(.Add, a[0] + a[1]);
    }

    /// Where the window of output frame `n` starts, with its phase.
    fn index(p: Picker, n: u64) f64 {
        return @as(f64, @floatFromInt(n)) / p.ratio - (sinc_len / 2 - 1) - 1.0 / @as(f64, factor);
    }

    /// The input frames [lo, hi) that output frames [a, b) read.
    pub fn reach(p: Picker, a: u64, b: u64) struct { lo: i64, hi: i64 } {
        return .{ .lo = @intFromFloat(@floor(p.index(a))), .hi = @as(i64, @intFromFloat(@floor(p.index(b)))) + taps + 2 };
    }

    /// How many output frames the first `frames` input frames make.
    pub fn upTo(p: Picker, frames: u64) u64 {
        const in: i64 = @intCast(frames);
        var b: u64 = @intFromFloat(@max(0, (@as(f64, @floatFromInt(frames)) - (sinc_len / 2 + 3)) * p.ratio));
        while (b > 0 and p.reach(0, b).hi > in) b -= 1;
        while (p.reach(0, b + 1).hi <= in) b += 1;
        return b;
    }

    /// Output frames from `a` on, one channel, into `out`, from `src`: that
    /// channel's input frames reach(a, a + out.len) from its `lo` on.
    pub fn read(p: Picker, src: []const f32, lo: i64, a: u64, out: []f32) void {
        if (p.period == 0) return p.readEach(src, lo, a, out);
        var m = a / p.period;
        var r = a % p.period;
        for (out) |*o| {
            const k, const at = p.phase(m, r);
            o.* = dot(k, src[@intCast(at - lo)..][0..taps]);
            r += 1;
            if (r == p.period) {
                r = 0;
                m += 1;
            }
        }
    }

    /// `read` for both channels at once, into interleaved stereo `out`.
    pub fn readStereo(p: Picker, left: []const f32, right: []const f32, lo: i64, a: u64, out: []f32) void {
        if (p.period == 0) return p.readStereoEach(left, right, lo, a, out);
        var m = a / p.period;
        var r = a % p.period;
        for (0..out.len / 2) |j| {
            const k, const at = p.phase(m, r);
            const i: usize = @intCast(at - lo);
            out[2 * j] = dot(k, left[i..][0..taps]);
            out[2 * j + 1] = dot(k, right[i..][0..taps]);
            r += 1;
            if (r == p.period) {
                r = 0;
                m += 1;
            }
        }
    }

    /// `read` working out each frame's phase: other rates.
    fn readEach(p: Picker, src: []const f32, lo: i64, a: u64, out: []f32) void {
        for (out, 0..) |*o, j| {
            const idx = p.index(a + j);
            const fl = @floor(idx);
            const at: usize = @intCast(@as(i64, @intFromFloat(fl)) - lo);
            const sub: usize = @intFromFloat(@floor((idx - fl) * factor));
            const y0 = p.sinc.interpolate(src, at, sub);
            const y1 = if (sub + 1 < factor) p.sinc.interpolate(src, at, sub + 1) else p.sinc.interpolate(src, at + 1, 0);
            const scaled = idx * factor;
            o.* = y0 + @as(f32, @floatCast(scaled - @floor(scaled))) * (y1 - y0);
        }
    }

    /// `readEach` for both channels at once: four sums side by side, as one
    /// is a chain of dependent adds.
    fn readStereoEach(p: Picker, left: []const f32, right: []const f32, lo: i64, a: u64, out: []f32) void {
        for (0..out.len / 2) |j| {
            const idx = p.index(a + j);
            const fl = @floor(idx);
            const at: usize = @intCast(@as(i64, @intFromFloat(fl)) - lo);
            const sub: usize = @intFromFloat(@floor((idx - fl) * factor));
            const at1: usize, const sub1: usize = if (sub + 1 < factor) .{ at, sub + 1 } else .{ at + 1, 0 };
            const s0 = &p.sinc.table[sub];
            const s1 = &p.sinc.table[sub1];
            const l0 = left[at..][0..sinc_len];
            const l1 = left[at1..][0..sinc_len];
            const r0 = right[at..][0..sinc_len];
            const r1 = right[at1..][0..sinc_len];
            var al0: V = @splat(0);
            var al1: V = @splat(0);
            var ar0: V = @splat(0);
            var ar1: V = @splat(0);
            inline for (0..sinc_len / 16) |k| {
                const w0: V = s0[k * 16 ..][0..16].*;
                const w1: V = s1[k * 16 ..][0..16].*;
                al0 = @mulAdd(V, l0[k * 16 ..][0..16].*, w0, al0);
                al1 = @mulAdd(V, l1[k * 16 ..][0..16].*, w1, al1);
                ar0 = @mulAdd(V, r0[k * 16 ..][0..16].*, w0, ar0);
                ar1 = @mulAdd(V, r1[k * 16 ..][0..16].*, w1, ar1);
            }
            const scaled = idx * factor;
            const frac: f32 = @floatCast(scaled - @floor(scaled));
            const yl0 = @reduce(.Add, al0);
            const yr0 = @reduce(.Add, ar0);
            out[2 * j] = yl0 + frac * (@reduce(.Add, al1) - yl0);
            out[2 * j + 1] = yr0 + frac * (@reduce(.Add, ar1) - yr0);
        }
    }
};

test "a picker reads what the whole resampling gives, anywhere" {
    const gpa = std.testing.allocator;
    const frames = 20_000;
    const stereo = try gpa.alloc(f32, 2 * frames);
    defer gpa.free(stereo);
    var rng = std.Random.DefaultPrng.init(3);
    for (stereo) |*v| v.* = rng.random().float(f32) - 0.5;
    // Kernels ahead for the first three, each frame's phase for the last.
    for ([_][2]u32{ .{ 44_100, 48_000 }, .{ 48_000, 44_100 }, .{ 96_000, 48_000 }, .{ 44_100, 47_999 } }) |rates| {
        const whole = try resampleStereo(gpa, std.testing.io, stereo, rates[0], rates[1]);
        defer gpa.free(whole);
        const p = try Picker.init(gpa, rates[0], rates[1]);
        defer p.deinit(gpa);
        for ([_]u64{ 0, 7, 9000, whole.len / 2 - 300 }) |a| {
            const b = a + 300;
            const r = p.reach(a, b);
            var src: [2][]f32 = undefined;
            for (&src, 0..) |*x, c| {
                x.* = try gpa.alloc(f32, @intCast(r.hi - r.lo));
                for (x.*, 0..) |*v, i| {
                    const f = r.lo + @as(i64, @intCast(i));
                    v.* = if (f >= 0 and f < frames) stereo[2 * @as(usize, @intCast(f)) + c] else 0;
                }
            }
            defer for (src) |x| gpa.free(x);
            var out: [300]f32 = undefined;
            var both: [600]f32 = undefined;
            p.read(src[1], r.lo, a, &out);
            p.readStereo(src[0], src[1], r.lo, a, &both);
            for (out, 0..) |v, j| {
                try std.testing.expectApproxEqAbs(whole[2 * (a + j) + 1], v, 1e-5);
                try std.testing.expectApproxEqAbs(whole[2 * (a + j)], both[2 * j], 1e-5);
                try std.testing.expectEqual(v, both[2 * j + 1]);
            }
        }
    }
}

/// Resample interleaved stereo; output length is round(frames × dst/src).
pub fn resampleStereo(gpa: Allocator, io: Io, stereo: []const f32, src_sr: u32, dst_sr: u32) ![]f32 {
    if (src_sr == dst_sr or stereo.len == 0) return gpa.dupe(f32, stereo);

    const frames = stereo.len / 2;
    const ratio = @as(f64, @floatFromInt(dst_sr)) / @as(f64, @floatFromInt(src_sr));
    const expected: usize = @intFromFloat(@round(@as(f64, @floatFromInt(frames)) * ratio));

    const sinc = try gpa.create(Sinc);
    defer gpa.destroy(sinc);
    sinc.init(if (ratio >= 1.0) f_cutoff else f_cutoff * @as(f32, @floatCast(ratio)));

    const out = try gpa.alloc(f32, expected * 2);
    errdefer gpa.free(out);
    var right = io.async(resampleChannel, .{ gpa, sinc, stereo, 2, 1, ratio, out });
    defer right.cancel(io) catch {};
    try resampleChannel(gpa, sinc, stereo, 2, 0, ratio, out);
    try right.await(io);
    return out;
}

/// Resample mono: as either channel of `resampleStereo`.
pub fn resampleMono(gpa: Allocator, mono: []const f32, src_sr: u32, dst_sr: u32) ![]f32 {
    if (src_sr == dst_sr or mono.len == 0) return gpa.dupe(f32, mono);
    const ratio = @as(f64, @floatFromInt(dst_sr)) / @as(f64, @floatFromInt(src_sr));
    const sinc = try gpa.create(Sinc);
    defer gpa.destroy(sinc);
    sinc.init(if (ratio >= 1.0) f_cutoff else f_cutoff * @as(f32, @floatCast(ratio)));
    const out = try gpa.alloc(f32, @intFromFloat(@round(@as(f64, @floatFromInt(mono.len)) * ratio)));
    errdefer gpa.free(out);
    try resampleChannel(gpa, sinc, mono, 1, 0, ratio, out);
    return out;
}

/// Resample mono where only its spectrogram matters: 32 taps a sample when
/// the rates are in a small ratio (an eighth of `resampleMono`'s work), else
/// as `resampleMono`.
pub fn resampleMonoQuick(gpa: Allocator, mono: []const f32, src_sr: u32, dst_sr: u32) ![]f32 {
    const g = std.math.gcd(src_sr, dst_sr);
    const up = dst_sr / g;
    const down = src_sr / g;
    const half = 16;
    const Q = @Vector(2 * half, f32);
    var kernels: [16][2 * half]f32 = undefined;
    if (src_sr == dst_sr or mono.len == 0 or up > kernels.len) return resampleMono(gpa, mono, src_sr, dst_sr);

    // kernels[p][j] weighs input i - (half - 1) + j for the output at input i + p / up.
    const cutoff: f64 = f_cutoff * @min(1.0, @as(f64, @floatFromInt(dst_sr)) / @as(f64, @floatFromInt(src_sr)));
    for (kernels[0..up], 0..) |*k, p| {
        var w: [2 * half]f64 = undefined;
        var sum: f64 = 0;
        for (&w, 0..) |*v, j| {
            const x = @as(f64, @floatFromInt(j)) - (half - 1) - @as(f64, @floatFromInt(p)) / @as(f64, @floatFromInt(up));
            const a = std.math.pi * cutoff * x;
            v.* = (0.5 + 0.5 * @cos(std.math.pi * x / half)) * (if (x == 0) 1.0 else @sin(a) / a);
            sum += v.*;
        }
        for (k, w) |*o, v| o.* = @floatCast(v / sum);
    }

    const n = mono.len;
    const out = try gpa.alloc(f32, @intFromFloat(@round(@as(f64, @floatFromInt(n)) * @as(f64, @floatFromInt(up)) / @as(f64, @floatFromInt(down)))));
    var i: usize = 0;
    var p: usize = 0;
    for (out) |*o| {
        if (i >= half - 1 and i + half + 1 <= n) {
            const x: Q = mono[i - (half - 1) ..][0 .. 2 * half].*;
            o.* = @reduce(.Add, x * @as(Q, kernels[p]));
        } else {
            var s: f32 = 0;
            for (kernels[p], 0..) |c, j| {
                if (i + j >= half - 1 and i + j - (half - 1) < n) s += c * mono[i + j - (half - 1)];
            }
            o.* = s;
        }
        p += down;
        i += p / up;
        p %= up;
    }
    return out;
}

test "the quick resampling is the long one's, near enough" {
    const gpa = std.testing.allocator;
    var x: [20_000]f32 = undefined;
    for (&x, 0..) |*v, i| v.* = @sin(@as(f32, @floatFromInt(i)) * 0.21) + 0.5 * @sin(@as(f32, @floatFromInt(i)) * 0.6);
    for ([_][2]u32{ .{ 29_400, 44_100 }, .{ 44_100, 29_400 }, .{ 44_100, 22_050 } }) |r| {
        const long = try resampleMono(gpa, &x, r[0], r[1]);
        defer gpa.free(long);
        const quick = try resampleMonoQuick(gpa, &x, r[0], r[1]);
        defer gpa.free(quick);
        try std.testing.expectEqual(long.len, quick.len);
        for (long[200 .. long.len - 200], quick[200 .. quick.len - 200]) |a, b| try std.testing.expectApproxEqAbs(a, b, 0.02);
    }
}

/// Channel `ch` of `src`, `channels` interleaved, into channel `ch` of `dst`.
fn resampleChannel(gpa: Allocator, sinc: *const Sinc, src: []const f32, channels: usize, ch: usize, ratio: f64, dst: []f32) !void {
    const frames = src.len / channels;
    const expected = dst.len / channels;
    const out_max = Channel.outputMax(ratio);
    // No delay to trim: the first output is centred on the first input frame
    // (djinn trimmed rubato's output_delay too, which put tracks early by it).
    const raw = try gpa.alloc(f32, expected + 2 * out_max);
    defer gpa.free(raw);

    const st = try gpa.create(Channel);
    defer gpa.destroy(st);
    // Output n is centred on input (n + 1) / ratio - 1 + 1 / factor from
    // rubato's start; shift it to n / ratio.
    st.* = .{ .sinc = sinc, .ratio = ratio, .last_index = -(sinc_len / 2) - (1.0 / ratio - 1.0) - 1.0 / @as(f64, factor) };
    var in: [chunk]f32 = undefined;
    var len: usize = 0;
    var pos: usize = 0;
    while (len < expected) : (pos += chunk) {
        const take = if (pos < frames) @min(chunk, frames - pos) else 0;
        for (in[0..take], 0..) |*v, i| v.* = src[channels * (pos + i) + ch];
        @memset(in[take..], 0);
        const n = st.process(&in, raw[len..]);
        if (n == 0) break;
        len += n;
    }

    const end = @min(expected, len);
    for (raw[0..end], 0..) |v, i| dst[channels * i + ch] = v;
    for (end..expected) |i| dst[channels * i + ch] = 0;
}

test "mono resamples as a channel of stereo" {
    const gpa = std.testing.allocator;
    const frames = 5000;
    const mono = try gpa.alloc(f32, frames);
    defer gpa.free(mono);
    const stereo = try gpa.alloc(f32, 2 * frames);
    defer gpa.free(stereo);
    for (mono, 0..) |*m, i| {
        m.* = @sin(@as(f32, @floatFromInt(i)) * 0.07) * 0.5;
        stereo[2 * i] = m.*;
        stereo[2 * i + 1] = -m.*;
    }
    for ([_]u32{ 16_000, 22_050, 48_000 }) |to| {
        const a = try resampleMono(gpa, mono, 44_100, to);
        defer gpa.free(a);
        const b = try resampleStereo(gpa, std.testing.io, stereo, 44_100, to);
        defer gpa.free(b);
        try std.testing.expectEqual(b.len / 2, a.len);
        for (a, 0..) |v, i| try std.testing.expectEqual(b[2 * i], v);
    }
}

test "resample keeps duration and level" {
    const gpa = std.testing.allocator;
    const src_sr = 48_000;
    const frames = src_sr / 10;
    const stereo = try gpa.alloc(f32, frames * 2);
    defer gpa.free(stereo);
    for (0..frames) |i| {
        const s = @sin(2 * std.math.pi * 440.0 * @as(f32, @floatFromInt(i)) / src_sr) * 0.5;
        stereo[2 * i] = s;
        stereo[2 * i + 1] = s;
    }
    const out = try resampleStereo(gpa, std.testing.io, stereo, src_sr, 44_100);
    defer gpa.free(out);
    try std.testing.expect(@abs(@as(f64, @floatFromInt(out.len / 2)) - 4410.0) <= 2.0);
    const mid = out[out.len / 4 .. out.len * 3 / 4];
    var sq: f64 = 0;
    for (mid) |s| sq += @as(f64, s) * s;
    try std.testing.expect(@abs(@sqrt(sq / @as(f64, @floatFromInt(mid.len))) - 0.3536) < 0.01);
}

test "resample keeps timing" {
    const gpa = std.testing.allocator;
    for ([_][2]u32{ .{ 48_000, 44_100 }, .{ 22_050, 44_100 }, .{ 96_000, 44_100 } }) |r| {
        const frames = r[0];
        const stereo = try gpa.alloc(f32, frames * 2);
        defer gpa.free(stereo);
        @memset(stereo, 0);
        const at = frames / 2;
        stereo[2 * at] = 1;
        stereo[2 * at + 1] = 1;
        const out = try resampleStereo(gpa, std.testing.io, stereo, r[0], r[1]);
        defer gpa.free(out);
        var best: usize = 1;
        for (1..out.len / 2 - 1) |i| {
            if (out[2 * i] > out[2 * best]) best = i;
        }
        const a, const b, const c = .{ out[2 * best - 2], out[2 * best], out[2 * best + 2] };
        const peak = @as(f64, @floatFromInt(best)) + 0.5 * (a - c) / (a - 2 * b + c);
        const want = @as(f64, @floatFromInt(at)) * @as(f64, @floatFromInt(r[1])) / @as(f64, @floatFromInt(r[0]));
        try std.testing.expectApproxEqAbs(want, peak, 0.05);
    }
}
