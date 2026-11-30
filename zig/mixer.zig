//! Mixing DSP, ported from crates/engine/src/mixer.rs: 3-band isolator EQ,
//! parameter smoothing, crossfade law, soft clip.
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

pub const filter_lp_lowest_hz: f32 = 50;
pub const filter_hp_highest_hz: f32 = 10_000;
/// Butterworth's first section, a resonant second: a 3.4 dB peak.
const filter_k = [2]f32{ 1.0 / 0.5412, 1.0 / 2.5 };
/// Knob travel from the centre over which the filtered signal fades in.
const filter_zone: f32 = 0.05;

/// The filter knob, one per deck from -1 to 1: below 0 a low-pass closes,
/// above 0 a high-pass opens, both 24 dB/octave; at 0 the deck passes
/// untouched. The two are in series, the one not turned resting where it
/// lets everything through, so crossing the centre switches nothing. Each is
/// two trapezoidal state-variable sections (Simper), whose cutoff can move
/// every frame.
pub const Filter = struct {
    pi_sr: f32,
    lp_top: f32,
    lp_ratio: f32,
    hp_bottom: f32,
    hp_ratio: f32,
    /// Per frame, of the knob's distance to where it is turned.
    decay: f32,
    knob: [2]f32 = .{ 0, 0 },
    lp: [2]Svf = @splat(.{}),
    hp: [2]Svf = @splat(.{}),
    /// Cutoffs move by a constant ratio a frame: evenly in octaves.
    g_lp: V4 = @splat(0),
    rg_lp: V4 = @splat(1),
    g_hp: V4 = @splat(0),
    rg_hp: V4 = @splat(1),
    w: V4 = @splat(0),
    dw: V4 = @splat(0),

    pub fn init(sample_rate: f32, time_ms: f32) Filter {
        const lp_top = 0.49 * sample_rate;
        const hp_bottom = 10.0;
        return .{
            .pi_sr = pi / sample_rate,
            .lp_top = lp_top,
            .lp_ratio = filter_lp_lowest_hz / lp_top,
            .hp_bottom = hp_bottom,
            .hp_ratio = @min(filter_hp_highest_hz, 0.45 * sample_rate) / hp_bottom,
            .decay = @exp(-1.0 / (sample_rate * time_ms * 1e-3)),
        };
    }

    /// Moves the knobs toward `target` over the next `m` frames. False when
    /// both decks pass untouched throughout: `process` is then not needed.
    pub fn begin(f: *Filter, target: [2]f32, m: usize) bool {
        const step = std.math.pow(f32, f.decay, @floatFromInt(m));
        var next = f.knob;
        for (&next, target) |*k, t| {
            k.* = t + (k.* - t) * step;
            if (@abs(k.* - t) < 1e-4) k.* = t;
        }
        const a = f.at(f.knob);
        const b = f.at(next);
        f.knob = next;
        if (@reduce(.Max, a.w) == 0 and @reduce(.Max, b.w) == 0) {
            f.lp = @splat(.{});
            f.hp = @splat(.{});
            return false;
        }
        const inv = 1.0 / @as(f32, @floatFromInt(m));
        f.g_lp, f.rg_lp = .{ a.g_lp, perFrame(a.g_lp, b.g_lp, inv) };
        f.g_hp, f.rg_hp = .{ a.g_hp, perFrame(a.g_hp, b.g_hp, inv) };
        f.w, f.dw = .{ a.w, (b.w - a.w) * @as(V4, @splat(inv)) };
        return true;
    }

    fn perFrame(from: V4, to: V4, inv: f32) V4 {
        const r: [4]f32 = to / from;
        return perDeck(std.math.pow(f32, r[0], inv), std.math.pow(f32, r[2], inv));
    }

    const At = struct { g_lp: V4, g_hp: V4, w: V4 };

    fn at(f: *const Filter, knob: [2]f32) At {
        var g_lp: [2]f32 = undefined;
        var g_hp: [2]f32 = undefined;
        var w: [2]f32 = undefined;
        for (knob, 0..) |k, d| {
            g_lp[d] = @tan(f.pi_sr * f.lp_top * std.math.pow(f32, f.lp_ratio, @max(-k, 0)));
            g_hp[d] = @tan(f.pi_sr * f.hp_bottom * std.math.pow(f32, f.hp_ratio, @max(k, 0)));
            w[d] = @min(@abs(k) / filter_zone, 1);
        }
        return .{ .g_lp = perDeck(g_lp[0], g_lp[1]), .g_hp = perDeck(g_hp[0], g_hp[1]), .w = perDeck(w[0], w[1]) };
    }

    /// The next frame of the chunk `begin` set up.
    pub inline fn process(f: *Filter, x: V4) V4 {
        f.g_lp *= f.rg_lp;
        f.g_hp *= f.rg_hp;
        f.w += f.dw;
        var y = x;
        inline for (&f.lp, filter_k) |*s, k| y = s.low(y, f.g_lp, @splat(k));
        inline for (&f.hp, filter_k) |*s, k| y = s.high(y, f.g_hp, @splat(k));
        return @select(f32, f.w == @as(V4, @splat(0)), x, x + (y - x) * f.w);
    }
};

const Svf = struct {
    ic1: V4 = @splat(0),
    ic2: V4 = @splat(0),

    inline fn step(s: *Svf, x: V4, g: V4, k: V4) [2]V4 {
        const one: V4 = @splat(1);
        const a1 = one / (one + g * (g + k));
        const a2 = g * a1;
        const v3 = x - s.ic2;
        const v1 = a1 * s.ic1 + a2 * v3;
        const v2 = s.ic2 + a2 * s.ic1 + g * a2 * v3;
        s.ic1 = v1 + v1 - s.ic1;
        s.ic2 = v2 + v2 - s.ic2;
        return .{ v1, v2 };
    }

    inline fn low(s: *Svf, x: V4, g: V4, k: V4) V4 {
        return s.step(x, g, k)[1];
    }

    inline fn high(s: *Svf, x: V4, g: V4, k: V4) V4 {
        const v = s.step(x, g, k);
        return x - k * v[0] - v[1];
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

/// Runs deck A's lanes through the filter turned to `knob` (deck B's stay at
/// the centre); the gain on a sine at `freq`, once settled.
fn filterGain(freq: f32, knob: f32) !f32 {
    var f: Filter = .init(sr_test, 8);
    const n: usize = @intFromFloat(sr_test);
    var in_sq: f64 = 0;
    var out_sq: f64 = 0;
    var i: usize = 0;
    while (i < n) : (i += 256) {
        const on = f.begin(.{ knob, 0 }, 256);
        for (i..i + 256) |j| {
            const x = @sin(tau * freq * @as(f32, @floatFromInt(j)) / sr_test);
            const y = if (on) f.process(@splat(x)) else @as(V4, @splat(x));
            try testing.expectEqual(x, y[2]);
            if (j >= n / 2) {
                in_sq += @as(f64, x) * x;
                out_sq += @as(f64, y[0]) * y[0];
            }
        }
    }
    return @floatCast(@sqrt(out_sq / in_sq));
}

test "the filter knob closes a low-pass below the centre and opens a high-pass above" {
    try testing.expectEqual(@as(f32, 1), try filterGain(1000, 0));
    // -0.5: a low-pass at 1.04 kHz; +0.5: a high-pass at 316 Hz.
    try testing.expect(@abs(db(try filterGain(200, -0.5))) < 1);
    try testing.expect(db(try filterGain(4160, -0.5)) < -40);
    try testing.expect(@abs(db(try filterGain(3000, 0.5))) < 1);
    try testing.expect(db(try filterGain(79, 0.5)) < -40);
    try testing.expect(db(try filterGain(1000, -1)) < -60);
    try testing.expect(db(try filterGain(1000, 1)) < -60);
    try testing.expect(@abs(db(try filterGain(30, -1))) < 1.5);
}

/// Sweeps the knob back and forth between `lo` and `hi`, `secs` each way, on
/// a 100 Hz tone: the largest second difference of the output, over the
/// tone's own. A click or a step in the cutoff is broadband and shows here.
fn sweepRoughness(lo: f32, hi: f32, secs: f32) f32 {
    const freq = 100;
    const w = tau * freq / sr_test;
    var f: Filter = .init(sr_test, 20);
    f.knob = .{ lo, lo };
    var y1: f32 = 0;
    var y2: f32 = 0;
    var worst: f32 = 0;
    var i: usize = 0;
    while (i < 4 * 44100) : (i += 256) {
        const ph = @mod(@as(f32, @floatFromInt(i)) / (secs * sr_test), 2);
        const knob = lo + (hi - lo) * (if (ph < 1) ph else 2 - ph);
        const on = f.begin(.{ knob, knob }, 256);
        for (i..i + 256) |j| {
            const x = @sin(w * @as(f32, @floatFromInt(j)));
            const y = if (on) f.process(@splat(x))[0] else x;
            // Past the filter's start from silence.
            if (j > 4096) worst = @max(worst, @abs(y - 2 * y1 + y2));
            y2, y1 = .{ y1, y };
        }
    }
    return worst / (w * w);
}

test "sweeping the filter, across the centre too, does not click" {
    // 4.5 and 3.8; stepping the cutoff once a chunk instead of every frame: 28.
    try testing.expect(sweepRoughness(-1, 1, 0.5) < 8);
    try testing.expect(sweepRoughness(-0.1, 0.1, 0.05) < 8);
}
