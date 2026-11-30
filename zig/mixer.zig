//! Mixing DSP, ported from crates/engine/src/mixer.rs: 3-band isolator EQ,
//! key-lock pitch shifter, parameter smoothing, crossfade law, soft clip.
//! Allocation-free after construction; safe for the audio thread.
//!
//! Per-deck stages work on four lanes at once: deck A left and right, then
//! deck B left and right (`V4`).

const std = @import("std");

pub const xover_low_hz: f32 = 250.0;
pub const xover_high_hz: f32 = 2500.0;
const butterworth_q: f32 = std.math.sqrt1_2;
const tau: f32 = std.math.tau;
const pi: f32 = std.math.pi;

pub const V4 = @Vector(4, f32);

/// One value per deck, on both of its channels.
pub inline fn perDeck(a: f32, b: f32) V4 {
    return .{ a, a, b, b };
}

const Coeffs = struct {
    b0: f32 = 0,
    b1: f32 = 0,
    b2: f32 = 0,
    a1: f32 = 0,
    a2: f32 = 0,

    fn normalized(b0: f32, b1: f32, b2: f32, a0: f32, a1: f32, a2: f32) Coeffs {
        return .{ .b0 = b0 / a0, .b1 = b1 / a0, .b2 = b2 / a0, .a1 = a1 / a0, .a2 = a2 / a0 };
    }

    fn lowpass(sr: f32, freq: f32, q: f32) Coeffs {
        const w0 = tau * freq / sr;
        const sw, const cw = .{ @sin(w0), @cos(w0) };
        const alpha = sw / (2.0 * q);
        return normalized((1.0 - cw) / 2.0, 1.0 - cw, (1.0 - cw) / 2.0, 1.0 + alpha, -2.0 * cw, 1.0 - alpha);
    }

    fn highpass(sr: f32, freq: f32, q: f32) Coeffs {
        const w0 = tau * freq / sr;
        const sw, const cw = .{ @sin(w0), @cos(w0) };
        const alpha = sw / (2.0 * q);
        return normalized((1.0 + cw) / 2.0, -(1.0 + cw), (1.0 + cw) / 2.0, 1.0 + alpha, -2.0 * cw, 1.0 - alpha);
    }

    fn allpass(sr: f32, freq: f32, q: f32) Coeffs {
        const w0 = tau * freq / sr;
        const sw, const cw = .{ @sin(w0), @cos(w0) };
        const alpha = sw / (2.0 * q);
        return normalized(1.0 - alpha, -2.0 * cw, 1.0 + alpha, 1.0 + alpha, -2.0 * cw, 1.0 - alpha);
    }
};

/// Transposed direct-form-II biquad on four lanes.
const Biquad = struct {
    b0: V4,
    b1: V4,
    b2: V4,
    na1: V4,
    na2: V4,
    z1: V4 = @splat(0),
    z2: V4 = @splat(0),

    fn init(c: Coeffs) Biquad {
        return .{ .b0 = @splat(c.b0), .b1 = @splat(c.b1), .b2 = @splat(c.b2), .na1 = @splat(-c.a1), .na2 = @splat(-c.a2) };
    }

    inline fn process(self: *Biquad, x: V4) V4 {
        const y = @mulAdd(V4, self.b0, x, self.z1);
        self.z1 = @mulAdd(V4, self.na1, y, @mulAdd(V4, self.b1, x, self.z2));
        self.z2 = @mulAdd(V4, self.na2, y, self.b2 * x);
        return y;
    }
};

/// 3-band Linkwitz-Riley (LR4) isolator: gains of 0 kill a band, gains of 1
/// sum back flat (the low branch carries a matching allpass).
pub const Isolator = struct {
    lp1: [2]Biquad,
    ap2: [2]Biquad,
    hp1: [2]Biquad,
    lp2: [2]Biquad,
    hp2: [2]Biquad,

    pub fn init(sample_rate: f32) Isolator {
        const lp1: Biquad = .init(.lowpass(sample_rate, xover_low_hz, butterworth_q));
        const hp1: Biquad = .init(.highpass(sample_rate, xover_low_hz, butterworth_q));
        const lp2: Biquad = .init(.lowpass(sample_rate, xover_high_hz, butterworth_q));
        const hp2: Biquad = .init(.highpass(sample_rate, xover_high_hz, butterworth_q));
        const ap2: Biquad = .init(.allpass(sample_rate, xover_high_hz, butterworth_q));
        return .{ .lp1 = @splat(lp1), .ap2 = @splat(ap2), .hp1 = @splat(hp1), .lp2 = @splat(lp2), .hp2 = @splat(hp2) };
    }

    pub inline fn process(self: *Isolator, x: V4, g_low: V4, g_mid: V4, g_high: V4) V4 {
        var low = x;
        for (&self.lp1) |*b| low = b.process(low);
        for (&self.ap2) |*b| low = b.process(low);
        var rest = x;
        for (&self.hp1) |*b| rest = b.process(rest);
        var mid = rest;
        for (&self.lp2) |*b| mid = b.process(mid);
        var high = rest;
        for (&self.hp2) |*b| high = b.process(high);
        return low * g_low + mid * g_mid + high * g_high;
    }
};

const key_window: f32 = 2048.0;
const key_buf_len = 8192;

/// Key-lock pitch shifter for both decks: two half-sine-windowed taps sweep a
/// delay line half a period apart (equal power). Feeding a deck s = 1/rate
/// undoes its varispeed pitch.
pub const KeyShifter = struct {
    buf: [key_buf_len]V4 = @splat(@splat(0)),
    write: usize = 0,
    phase: [2]f32 = .{ 0, 0 },

    /// Records `x`; returns the shifted signal, or `x` when `wet` is false
    /// (the caller will not use it, so the taps are skipped).
    pub inline fn process(self: *KeyShifter, x: V4, s: [2]f32, wet: bool) V4 {
        self.buf[self.write] = x;
        var out: V4 = x;
        if (wet) {
            out = @splat(0);
            inline for (.{ 0.0, 0.5 }) |off| {
                const ph: [2]f32 = .{ fract(self.phase[0] + off), fract(self.phase[1] + off) };
                const a = self.tap(ph[0]);
                const b = self.tap(ph[1]);
                const lo = @shuffle(f32, a.lo, b.lo, @Vector(4, i32){ 0, 1, ~@as(i32, 2), ~@as(i32, 3) });
                const hi = @shuffle(f32, a.hi, b.hi, @Vector(4, i32){ 0, 1, ~@as(i32, 2), ~@as(i32, 3) });
                const frac = perDeck(a.frac, b.frac);
                const g = cosNear0(@as(V4, @splat(pi)) * (perDeck(ph[0], ph[1]) - @as(V4, @splat(0.5))));
                out += g * (lo + (hi - lo) * frac);
            }
        }
        for (&self.phase, s) |*p, sd| p.* = remEuclid(p.* + (1.0 - sd) / key_window, 1.0);
        self.write = (self.write + 1) & (key_buf_len - 1);
        return out;
    }

    const Tap = struct { lo: V4, hi: V4, frac: f32 };

    inline fn tap(self: *const KeyShifter, ph: f32) Tap {
        const pos = @as(f32, @floatFromInt(self.write)) - ph * key_window;
        const i = @floor(pos);
        const j0 = @as(usize, @bitCast(@as(isize, @intFromFloat(i)))) & (key_buf_len - 1);
        return .{ .lo = self.buf[j0], .hi = self.buf[(j0 + 1) & (key_buf_len - 1)], .frac = pos - i };
    }
};

/// One-pole parameter smoother, settles in about `time_ms`. `T` is f32 or V4.
pub fn Smoother(T: type) type {
    return struct {
        current: T,
        coeff: T,

        pub fn init(initial: f32, sample_rate: f32, time_ms: f32) @This() {
            const c = 1.0 - @exp(-1.0 / (sample_rate * time_ms * 1e-3));
            return .{ .current = splat(T, initial), .coeff = splat(T, c) };
        }

        pub inline fn next(self: *@This(), target: T) T {
            self.current += self.coeff * (target - self.current);
            return self.current;
        }
    };
}

inline fn splat(T: type, v: f32) T {
    return if (@typeInfo(T) == .vector) @splat(v) else v;
}

/// cos(x) for |x| <= π/2: Taylor series to x¹², error below 1e-8.
pub inline fn cosNear0(x: anytype) @TypeOf(x) {
    const T = @TypeOf(x);
    const x2 = x * x;
    var p = splat(T, 1.0 / 479001600.0);
    inline for ([_]f32{ -1.0 / 3628800.0, 1.0 / 40320.0, -1.0 / 720.0, 1.0 / 24.0, -0.5, 1.0 }) |k| p = p * x2 + splat(T, k);
    return p;
}

/// Constant-power crossfade: (gain_a, gain_b) for x in [0, 1].
pub inline fn xfadeGains(x: f32) [2]f32 {
    const t = clamp(x, 0.0, 1.0) * @as(f32, std.math.pi / 2.0);
    const g = cosNear0(@Vector(2, f32){ t, @as(f32, std.math.pi / 2.0) - t });
    return .{ g[0], g[1] };
}

/// Transparent up to 0.95, tanh knee above, bounded at ±1.
pub inline fn softClip(x: f32) f32 {
    const t: f32 = 0.95;
    const a = @abs(x);
    if (a <= t) return x;
    const sign: f32 = if (x < 0) -1.0 else 1.0;
    return sign * (t + (1.0 - t) * std.math.tanh((a - t) / (1.0 - t)));
}

/// Rust's f32::clamp: NaN passes through.
pub inline fn clamp(x: f32, lo: f32, hi: f32) f32 {
    var v = x;
    if (v < lo) v = lo;
    if (v > hi) v = hi;
    return v;
}

inline fn fract(x: f32) f32 {
    return x - @trunc(x);
}

/// Rust's f32::rem_euclid.
inline fn remEuclid(a: f32, b: f32) f32 {
    const r = @rem(a, b);
    return if (r < 0.0) r + @abs(b) else r;
}

const testing = std.testing;
const sr_test: f32 = 44_100.0;

fn sineGain(freq: f32, g: [3]f32) f32 {
    var iso: Isolator = .init(sr_test);
    const n: usize = @intFromFloat(sr_test);
    var in_sq: f64 = 0;
    var out_sq: f64 = 0;
    for (0..n) |i| {
        const x = @sin(tau * freq * @as(f32, @floatFromInt(i)) / sr_test);
        const y = iso.process(@splat(x), @splat(g[0]), @splat(g[1]), @splat(g[2]))[3];
        if (i >= n / 2) {
            in_sq += @as(f64, x) * x;
            out_sq += @as(f64, y) * y;
        }
    }
    return @floatCast(@sqrt(out_sq / in_sq));
}

fn db(x: f32) f32 {
    return 20.0 * std.math.log10(x);
}

test "isolator is flat at unity gains" {
    for ([_]f32{ 60, 150, 250, 440, 1000, 2500, 5000, 10000 }) |f| {
        try testing.expect(@abs(db(sineGain(f, .{ 1, 1, 1 }))) < 1.0);
    }
}

test "isolator kills bands" {
    try testing.expect(db(sineGain(60, .{ 0, 1, 1 })) < -20.0);
    try testing.expect(@abs(db(sineGain(8000, .{ 0, 1, 1 }))) < 1.0);
    try testing.expect(db(sineGain(8000, .{ 1, 1, 0 })) < -20.0);
    try testing.expect(@abs(db(sineGain(60, .{ 1, 1, 0 }))) < 1.0);
}

test "crossfade is constant power" {
    for (0..101) |i| {
        const g = xfadeGains(@as(f32, @floatFromInt(i)) / 100.0);
        try testing.expect(@abs(g[0] * g[0] + g[1] * g[1] - 1.0) < 1e-5);
    }
    try testing.expectEqual(@as(f32, 1.0), xfadeGains(0)[0]);
}

test "soft clip is transparent then bounded" {
    for ([_]f32{ -0.9, -0.3, 0.0, 0.5, 0.94 }) |x| try testing.expectEqual(x, softClip(x));
    var prev = softClip(0.95);
    for (1..100) |i| {
        const y = softClip(0.95 + @as(f32, @floatFromInt(i)) * 0.5);
        try testing.expect(y <= 1.0 and y >= prev);
        prev = y;
    }
}

test "key shifter shifts frequency by s" {
    const ks = try testing.allocator.create(KeyShifter);
    defer testing.allocator.destroy(ks);
    ks.* = .{};
    const freq: f32 = 440;
    const s: f32 = 1.05;
    const n: usize = @intFromFloat(sr_test * 1.5);
    const out = try testing.allocator.alloc(f32, n);
    defer testing.allocator.free(out);
    for (out, 0..) |*o, i| {
        const x = @sin(tau * freq * @as(f32, @floatFromInt(i)) / sr_test) * 0.5;
        o.* = ks.process(@splat(x), .{ 1.0, s }, true)[2];
    }
    const settled = out[8192..];
    var crossings: f32 = 0;
    for (settled[0 .. settled.len - 1], settled[1..]) |a, b| {
        if ((a >= 0) != (b >= 0)) crossings += 1;
    }
    const measured = crossings / 2.0 / (@as(f32, @floatFromInt(settled.len)) / sr_test);
    try testing.expect(@abs(measured - freq * s) / (freq * s) < 0.03);
}

test "cosNear0 matches cos" {
    var x: f32 = -pi / 2.0;
    while (x <= pi / 2.0) : (x += 0.001) try testing.expectApproxEqAbs(@cos(x), cosNear0(x), 2e-7);
}

test "smoother settles" {
    var s: Smoother(f32) = .init(0, sr_test, 5);
    var v: f32 = 0;
    for (0..2205) |_| v = s.next(1);
    try testing.expect(@abs(v - 1) < 1e-3);
}
