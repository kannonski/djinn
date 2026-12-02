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

    pub fn init(gpa: Allocator, src_sr: u32, dst_sr: u32) !Picker {
        const ratio = @as(f64, @floatFromInt(dst_sr)) / @as(f64, @floatFromInt(src_sr));
        const sinc = try gpa.create(Sinc);
        sinc.init(if (ratio >= 1.0) f_cutoff else f_cutoff * @as(f32, @floatCast(ratio)));
        return .{ .sinc = sinc, .ratio = ratio };
    }

    pub fn deinit(p: Picker, gpa: Allocator) void {
        gpa.destroy(p.sinc);
    }

    /// Where the window of output frame `n` starts, with its phase.
    fn index(p: Picker, n: u64) f64 {
        return @as(f64, @floatFromInt(n)) / p.ratio - (sinc_len / 2 - 1) - 1.0 / @as(f64, factor);
    }

    /// The input frames [lo, hi) that output frames [a, b) read.
    pub fn reach(p: Picker, a: u64, b: u64) struct { lo: i64, hi: i64 } {
        return .{ .lo = @intFromFloat(@floor(p.index(a))), .hi = @as(i64, @intFromFloat(@floor(p.index(b)))) + sinc_len + 2 };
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
};

test "a picker reads what the whole resampling gives, anywhere" {
    const gpa = std.testing.allocator;
    const frames = 20_000;
    const stereo = try gpa.alloc(f32, 2 * frames);
    defer gpa.free(stereo);
    var rng = std.Random.DefaultPrng.init(3);
    for (stereo) |*v| v.* = rng.random().float(f32) - 0.5;
    const whole = try resampleStereo(gpa, std.testing.io, stereo, 44_100, 48_000);
    defer gpa.free(whole);
    const p = try Picker.init(gpa, 44_100, 48_000);
    defer p.deinit(gpa);
    for ([_]u64{ 0, 7, 9000, whole.len / 2 - 300 }) |a| {
        const b = a + 300;
        const r = p.reach(a, b);
        const src = try gpa.alloc(f32, @intCast(r.hi - r.lo));
        defer gpa.free(src);
        for (src, 0..) |*v, i| {
            const f = r.lo + @as(i64, @intCast(i));
            v.* = if (f >= 0 and f < frames) stereo[2 * @as(usize, @intCast(f)) + 1] else 0;
        }
        var out: [300]f32 = undefined;
        p.read(src, r.lo, a, &out);
        for (out, 0..) |v, j| try std.testing.expectApproxEqAbs(whole[2 * (a + j) + 1], v, 1e-5);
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
    var right = io.async(resampleChannel, .{ gpa, sinc, stereo, 1, ratio, out });
    defer right.cancel(io) catch {};
    try resampleChannel(gpa, sinc, stereo, 0, ratio, out);
    try right.await(io);
    return out;
}

/// Channel `ch` of interleaved stereo `src` into channel `ch` of `dst`.
fn resampleChannel(gpa: Allocator, sinc: *const Sinc, src: []const f32, ch: usize, ratio: f64, dst: []f32) !void {
    const frames = src.len / 2;
    const expected = dst.len / 2;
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
        for (in[0..take], 0..) |*v, i| v.* = src[2 * (pos + i) + ch];
        @memset(in[take..], 0);
        const n = st.process(&in, raw[len..]);
        if (n == 0) break;
        len += n;
    }

    const end = @min(expected, len);
    for (raw[0..end], 0..) |v, i| dst[2 * i + ch] = v;
    for (end..expected) |i| dst[2 * i + ch] = 0;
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
