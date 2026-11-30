//! Per-deck effects timed to the deck's beats: echo, reverb, flanger, phaser
//! and gate. Echo and reverb ring on after they are switched off; an effect
//! that is off and silent costs nothing. Buffers are allocated in `init`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const tau = std.math.tau;
const pi = std.math.pi;

pub const V2 = @Vector(2, f32);

pub const Kind = enum { echo, reverb, flanger, phaser, gate };
pub const kinds = @typeInfo(Kind).@"enum".field_names.len;

/// `amount`: the echo's and the reverb's level, the flanger's and the
/// phaser's depth, the gate's cut. `beats`: the echo's delay, the reverb's
/// decay to -60 dB, one sweep of the flanger or the phaser, the gate's step.
pub const Ctl = struct { on: bool = false, amount: f32, beats: f32 };

pub const defaults = [kinds]Ctl{
    .{ .amount = 0.5, .beats = 0.75 },
    .{ .amount = 0.5, .beats = 4 },
    .{ .amount = 1, .beats = 16 },
    .{ .amount = 1, .beats = 8 },
    .{ .amount = 1, .beats = 0.25 },
};
pub const beats_min = [kinds]f32{ 1.0 / 16.0, 0.5, 1, 1, 1.0 / 32.0 };
pub const beats_max = [kinds]f32{ 4, 32, 64, 64, 4 };

/// Where a deck is in its beats over the next chunk.
pub const Clock = struct {
    /// At the chunk's first frame, counting on across loops.
    beat: f64 = 0,
    /// Beats per output frame; 0 when stopped.
    per_frame: f64 = 0,
    /// Output frames per beat at the last tempo played.
    frames_per_beat: f32,

    /// One cycle of `beats`: the phase just before the chunk's first frame,
    /// and its step per frame.
    fn cycle(c: Clock, beats: f32) [2]f64 {
        const step = c.per_frame / beats;
        return .{ @mod(c.beat / beats, 1) - step, step };
    }
};

/// The share of a control's distance to its target left after a chunk.
const Keep = struct { fast: f32, slow: f32 };

/// A control moving to its target: one-pole from chunk to chunk, straight
/// within one.
const Ramp = struct {
    now: f32 = 0,
    step: f32 = 0,
    end: f32 = 0,

    fn begin(r: *Ramp, target: f32, keep: f32, m: usize) void {
        r.now = r.end;
        var e = target + (r.end - target) * keep;
        if (@abs(e - target) < 1e-4) e = target;
        r.end = e;
        r.step = (e - r.now) / @as(f32, @floatFromInt(m));
    }

    fn set(r: *Ramp, v: f32) void {
        r.* = .{ .now = v, .end = v };
    }

    /// Zero throughout the chunk `begin` set up.
    fn zero(r: Ramp) bool {
        return r.now == 0 and r.end == 0;
    }

    inline fn next(r: *Ramp) f32 {
        r.now += r.step;
        return r.now;
    }
};

inline fn splat(v: f32) V2 {
    return @splat(v);
}

fn onePole(hz: f32, sr: f32) f32 {
    return 1 - @exp(-tau * hz / sr);
}

/// One deck's effects, in the order they run.
pub const Chain = struct {
    gate: Gate,
    flanger: Flanger,
    phaser: Phaser,
    echo: Echo,
    reverb: Reverb,
    decay_fast: f32,
    decay_slow: f32,
    live: [kinds]bool = @splat(false),

    pub fn init(gpa: Allocator, sample_rate: u32) !Chain {
        const sr: f32 = @floatFromInt(sample_rate);
        var echo: Echo = try .init(gpa, sr);
        errdefer echo.deinit(gpa);
        var reverb: Reverb = try .init(gpa, sr);
        errdefer reverb.deinit(gpa);
        const flanger: Flanger = try .init(gpa, sr);
        return .{
            .gate = .init(sr),
            .flanger = flanger,
            .phaser = .{ .sr = sr },
            .echo = echo,
            .reverb = reverb,
            .decay_fast = @exp(-1.0 / (sr * 0.01)),
            .decay_slow = @exp(-1.0 / (sr * 0.02)),
        };
    }

    pub fn deinit(c: *Chain, gpa: Allocator) void {
        c.echo.deinit(gpa);
        c.reverb.deinit(gpa);
        c.flanger.deinit(gpa);
    }

    /// Sets up the next `m` frames. False when no effect sounds in them.
    pub fn begin(c: *Chain, ctl: [kinds]Ctl, clock: Clock, m: usize) bool {
        const mf: f32 = @floatFromInt(m);
        const k: Keep = .{ .fast = std.math.pow(f32, c.decay_fast, mf), .slow = std.math.pow(f32, c.decay_slow, mf) };
        c.live = .{
            c.echo.begin(ctl[@intFromEnum(Kind.echo)], clock, m, k),
            c.reverb.begin(ctl[@intFromEnum(Kind.reverb)], clock, m, k),
            c.flanger.begin(ctl[@intFromEnum(Kind.flanger)], clock, m, k),
            c.phaser.begin(ctl[@intFromEnum(Kind.phaser)], clock, m, k),
            c.gate.begin(ctl[@intFromEnum(Kind.gate)], clock, m, k),
        };
        return std.mem.indexOfScalar(bool, &c.live, true) != null;
    }

    pub inline fn process(c: *Chain, x: V2) V2 {
        var y = x;
        if (c.live[@intFromEnum(Kind.gate)]) y = c.gate.process(y);
        if (c.live[@intFromEnum(Kind.flanger)]) y = c.flanger.process(y);
        if (c.live[@intFromEnum(Kind.phaser)]) y = c.phaser.process(y);
        if (c.live[@intFromEnum(Kind.echo)]) y = c.echo.process(y);
        if (c.live[@intFromEnum(Kind.reverb)]) y = c.reverb.process(y);
        return y;
    }
};

/// Repeats `beats` apart, each darker and thinner than the last.
const Echo = struct {
    buf: []V2,
    w: usize = 0,
    // f64: in f32 the glide stalls frames short of a delay of thousands.
    delay: f64 = 1,
    target: f64 = 1,
    glide: f64,
    send: Ramp = .{},
    wet: Ramp = .{},
    lp: V2 = @splat(0),
    lo: V2 = @splat(0),
    lp_c: f32,
    hp_c: f32,
    /// Frames since anything was written above silence.
    quiet: usize = 0,
    live: bool = false,

    const feedback = 0.6;

    fn init(gpa: Allocator, sr: f32) !Echo {
        const buf = try gpa.alloc(V2, std.math.ceilPowerOfTwoAssert(usize, @intFromFloat(5 * sr)));
        return .{ .buf = buf, .glide = 1 - @exp(-1.0 / (sr * 0.08)), .lp_c = onePole(3000, sr), .hp_c = onePole(150, sr) };
    }

    fn deinit(e: *Echo, gpa: Allocator) void {
        gpa.free(e.buf);
    }

    fn begin(e: *Echo, c: Ctl, clock: Clock, m: usize, k: Keep) bool {
        e.target = std.math.clamp(c.beats * clock.frames_per_beat, 1, @as(f64, @floatFromInt(e.buf.len - 4)));
        if (!e.live) {
            if (!c.on) return false;
            @memset(e.buf, @splat(0));
            e.* = .{ .buf = e.buf, .glide = e.glide, .lp_c = e.lp_c, .hp_c = e.hp_c, .delay = e.target, .target = e.target, .live = true };
            e.wet.set(c.amount);
        }
        e.send.begin(if (c.on) 1 else 0, k.fast, m);
        e.wet.begin(c.amount, k.slow, m);
        if (e.send.zero() and (e.wet.zero() or e.quiet > @as(usize, @intFromFloat(@max(e.delay, e.target))) + 2)) {
            e.live = false;
            return false;
        }
        return true;
    }

    inline fn process(e: *Echo, x: V2) V2 {
        e.delay += e.glide * (e.target - e.delay);
        const mask = e.buf.len - 1;
        const i: usize = @intFromFloat(e.delay);
        const f: f32 = @floatCast(e.delay - @as(f64, @floatFromInt(i)));
        const newer = e.buf[(e.w -% i) & mask];
        const older = e.buf[(e.w -% i -% 1) & mask];
        const d = newer + (older - newer) * splat(f);
        e.lp += (d - e.lp) * splat(e.lp_c);
        e.lo += (e.lp - e.lo) * splat(e.hp_c);
        const in = x * splat(e.send.next()) + (e.lp - e.lo) * splat(feedback);
        e.buf[e.w] = in;
        e.w = (e.w + 1) & mask;
        e.quiet = if (@reduce(.Max, @abs(in)) < 1e-5) e.quiet + 1 else 0;
        return x + d * splat(e.wet.next());
    }
};

/// A feedback delay network: eight lines through a Householder matrix, fed
/// through four allpass diffusers, high frequencies dying first.
const Reverb = struct {
    const n = 8;
    const V8 = @Vector(n, f32);
    /// Lines and diffusers at 44.1 and 29.761 kHz (Dattorro's input diffusers).
    const line_frames = [n]f32{ 1399, 1637, 1847, 1997, 2357, 2609, 2963, 3251 };
    const diff_frames = [4]f32{ 142, 107, 379, 277 };
    const diff_g = [4]f32{ 0.75, 0.75, 0.625, 0.625 };
    const sign_l: V8 = .{ 1, 1, -1, -1, 1, 1, -1, -1 };
    const sign_r: V8 = .{ 1, -1, -1, 1, 1, -1, -1, 1 };
    /// About -3 dB under the dry signal at full amount, whatever the decay.
    const level = 0.194;
    /// The damping shortens the decay, broadband, by about this much.
    const damp_loss = 0.85;

    lines: []f32,
    diff: []V2,
    start: [n]usize,
    len: [n]usize,
    pos: [n]usize = @splat(0),
    d_start: [4]usize,
    d_len: [4]usize,
    d_pos: [4]usize = @splat(0),
    lp: V8 = @splat(0),
    damp: f32,
    sr: f32,
    gain: V8 = @splat(0),
    send: Ramp = .{},
    wet: Ramp = .{},
    quiet: usize = 0,
    /// Frames of silence after which nothing is left inside.
    settle: usize,
    live: bool = false,

    fn init(gpa: Allocator, sr: f32) !Reverb {
        var r: Reverb = undefined;
        var total: usize = 0;
        for (line_frames, &r.start, &r.len) |f, *s, *l| {
            s.* = total;
            l.* = @intFromFloat(@round(f * sr / 44100));
            total += l.*;
        }
        var d_total: usize = 0;
        for (diff_frames, &r.d_start, &r.d_len) |f, *s, *l| {
            s.* = d_total;
            l.* = @intFromFloat(@round(f * sr / 29761));
            d_total += l.*;
        }
        const lines = try gpa.alloc(f32, total);
        errdefer gpa.free(lines);
        const diff = try gpa.alloc(V2, d_total);
        return .{ .lines = lines, .diff = diff, .start = r.start, .len = r.len, .d_start = r.d_start, .d_len = r.d_len, .damp = onePole(5000, sr), .sr = sr, .settle = r.len[n - 1] + d_total };
    }

    fn deinit(r: *Reverb, gpa: Allocator) void {
        gpa.free(r.lines);
        gpa.free(r.diff);
    }

    fn begin(r: *Reverb, c: Ctl, clock: Clock, m: usize, k: Keep) bool {
        if (!r.live) {
            if (!c.on) return false;
            @memset(r.lines, 0);
            @memset(r.diff, @splat(0));
            r.pos = @splat(0);
            r.d_pos = @splat(0);
            r.lp = @splat(0);
            r.quiet = 0;
            r.send = .{};
            r.wet = .{};
            r.live = true;
        }
        const rt60 = @max(c.beats * clock.frames_per_beat, 0.05 * r.sr);
        var g: [n]f32 = undefined;
        for (&g, r.len) |*x, l| x.* = @exp(-3 * std.math.ln10 * @as(f32, @floatFromInt(l)) / (rt60 / damp_loss));
        r.gain = g;
        // A longer tail holds more energy: as loud at any decay.
        const norm = level * @sqrt(2 * r.sr / @max(rt60, 0.5 * r.sr));
        r.send.begin(if (c.on) 1 else 0, k.fast, m);
        r.wet.begin(c.amount * norm, k.slow, m);
        if (r.send.zero() and (r.wet.zero() or r.quiet > r.settle)) {
            r.live = false;
            return false;
        }
        return true;
    }

    inline fn process(r: *Reverb, x: V2) V2 {
        var v = x * splat(r.send.next());
        inline for (0..4) |i| {
            const at = r.d_start[i] + r.d_pos[i];
            const old = r.diff[at];
            const u = v - old * splat(diff_g[i]);
            r.diff[at] = u;
            v = old + u * splat(diff_g[i]);
            r.d_pos[i] = if (r.d_pos[i] + 1 == r.d_len[i]) 0 else r.d_pos[i] + 1;
        }
        var o: V8 = undefined;
        inline for (0..n) |i| o[i] = r.lines[r.start[i] + r.pos[i]];
        r.lp += (o - r.lp) * @as(V8, @splat(r.damp));
        o = r.lp * r.gain;
        const back = o - @as(V8, @splat(@reduce(.Add, o) * (2.0 / @as(f32, n))));
        const in: V8 = .{ v[0], v[1], v[0], v[1], v[0], v[1], v[0], v[1] };
        const next = back + in;
        inline for (0..n) |i| {
            r.lines[r.start[i] + r.pos[i]] = next[i];
            r.pos[i] = if (r.pos[i] + 1 == r.len[i]) 0 else r.pos[i] + 1;
        }
        r.quiet = if (@max(@reduce(.Max, @abs(o)), @reduce(.Max, @abs(v))) < 1e-5) r.quiet + 1 else 0;
        const out: V2 = .{ @reduce(.Add, o * sign_l), @reduce(.Add, o * sign_r) };
        return x + out * splat(r.wet.next());
    }
};

/// The deck against itself 0.25-7 ms later, the delay swept once every
/// `beats`, with feedback.
const Flanger = struct {
    buf: []V2,
    w: usize = 0,
    min: f32,
    ratio: f32,
    delay: f32 = 0,
    step: f32 = 0,
    mix: Ramp = .{},
    live: bool = false,

    const feedback = 0.45;

    fn init(gpa: Allocator, sr: f32) !Flanger {
        const min = 0.00025 * sr;
        return .{
            .buf = try gpa.alloc(V2, std.math.ceilPowerOfTwoAssert(usize, @intFromFloat(0.01 * sr))),
            .min = @max(min, 2),
            .ratio = 0.007 * sr / @max(min, 2),
        };
    }

    fn deinit(f: *Flanger, gpa: Allocator) void {
        gpa.free(f.buf);
    }

    fn delayAt(f: *const Flanger, phase: f64) f32 {
        const sweep: f32 = @floatCast(0.5 - 0.5 * @cos(tau * phase));
        return f.min * std.math.pow(f32, f.ratio, sweep);
    }

    fn begin(f: *Flanger, c: Ctl, clock: Clock, m: usize, k: Keep) bool {
        if (!f.live) {
            if (!c.on) return false;
            @memset(f.buf, @splat(0));
            f.mix = .{};
            f.live = true;
        }
        f.mix.begin(if (c.on) c.amount else 0, k.slow, m);
        if (f.mix.zero()) {
            f.live = false;
            return false;
        }
        const ph, const step = clock.cycle(c.beats);
        f.delay = f.delayAt(ph);
        f.step = (f.delayAt(ph + step * @as(f64, @floatFromInt(m))) - f.delay) / @as(f32, @floatFromInt(m));
        return true;
    }

    inline fn process(f: *Flanger, x: V2) V2 {
        f.delay += f.step;
        const mask = f.buf.len - 1;
        const i: usize = @intFromFloat(f.delay);
        const t = splat(f.delay - @as(f32, @floatFromInt(i)));
        const xm1 = f.buf[(f.w -% i +% 1) & mask];
        const x0 = f.buf[(f.w -% i) & mask];
        const x1 = f.buf[(f.w -% i -% 1) & mask];
        const x2 = f.buf[(f.w -% i -% 2) & mask];
        const c1 = (x1 - xm1) * splat(0.5);
        const c2 = xm1 - x0 * splat(2.5) + x1 * splat(2) - x2 * splat(0.5);
        const c3 = (x2 - xm1) * splat(0.5) + (x0 - x1) * splat(1.5);
        const d = ((c3 * t + c2) * t + c1) * t + x0;
        f.buf[f.w] = x + d * splat(feedback);
        f.w = (f.w + 1) & mask;
        return x + ((x + d) * splat(0.5) - x) * splat(f.mix.next());
    }
};

/// Six allpass stages whose break frequency sweeps 160 Hz-3.2 kHz once
/// every `beats`, with feedback.
const Phaser = struct {
    sr: f32,
    s: [stages]V2 = @splat(@splat(0)),
    last: V2 = @splat(0),
    a: f32 = 0,
    step: f32 = 0,
    mix: Ramp = .{},
    live: bool = false,

    const stages = 6;
    const feedback = 0.3;
    const lo_hz = 160;
    const hi_hz = 3200;

    fn coeffAt(p: *const Phaser, phase: f64) f32 {
        const sweep: f32 = @floatCast(0.5 - 0.5 * @cos(tau * phase));
        const t = @tan(pi * lo_hz * std.math.pow(f32, hi_hz / lo_hz, sweep) / p.sr);
        return (t - 1) / (t + 1);
    }

    fn begin(p: *Phaser, c: Ctl, clock: Clock, m: usize, k: Keep) bool {
        if (!p.live) {
            if (!c.on) return false;
            p.s = @splat(@splat(0));
            p.last = @splat(0);
            p.mix = .{};
            p.live = true;
        }
        p.mix.begin(if (c.on) c.amount else 0, k.slow, m);
        if (p.mix.zero()) {
            p.live = false;
            return false;
        }
        const ph, const step = clock.cycle(c.beats);
        p.a = p.coeffAt(ph);
        p.step = (p.coeffAt(ph + step * @as(f64, @floatFromInt(m))) - p.a) / @as(f32, @floatFromInt(m));
        return true;
    }

    inline fn process(p: *Phaser, x: V2) V2 {
        p.a += p.step;
        const a = splat(p.a);
        var u = x + p.last * splat(feedback);
        inline for (&p.s) |*s| {
            const y = a * u + s.*;
            s.* = u - a * y;
            u = y;
        }
        p.last = u;
        return x + ((x + u) * splat(0.5) - x) * splat(p.mix.next());
    }
};

/// Cuts the second half of every step of `beats`, the steps starting on
/// the beat.
const Gate = struct {
    phase: f64 = 0,
    step: f64 = 0,
    g: f32 = 1,
    edge: f32,
    depth: Ramp = .{},
    live: bool = false,

    fn init(sr: f32) Gate {
        return .{ .edge = 1 - @exp(-1.0 / (sr * 0.001)) };
    }

    fn begin(g: *Gate, c: Ctl, clock: Clock, m: usize, k: Keep) bool {
        if (!g.live) {
            if (!c.on) return false;
            g.g = 1;
            g.depth = .{};
            g.live = true;
        }
        g.depth.begin(if (c.on) c.amount else 0, k.fast, m);
        if (g.depth.zero() and @abs(g.g - 1) < 1e-4) {
            g.g = 1;
            g.live = false;
            return false;
        }
        g.phase, g.step = clock.cycle(c.beats);
        return true;
    }

    inline fn process(g: *Gate, x: V2) V2 {
        g.phase += g.step;
        const open = g.phase - @floor(g.phase) < 0.5;
        const depth = g.depth.next();
        g.g += ((if (open) 1 else 1 - depth) - g.g) * g.edge;
        return x * splat(g.g);
    }
};

const testing = std.testing;
const sr_test = 44100;

const Run = struct {
    chain: Chain,
    ctl: [kinds]Ctl = defaults,
    clock: Clock = .{ .per_frame = 1.0 / 22050.0, .frames_per_beat = 22050 },

    fn init(gpa: Allocator) !Run {
        return .{ .chain = try .init(gpa, sr_test) };
    }

    fn deinit(r: *Run, gpa: Allocator) void {
        r.chain.deinit(gpa);
    }

    /// Runs `x` (stereo frames) through in chunks of 256; whether any
    /// effect sounded.
    fn run(r: *Run, x: []const V2, y: []V2) bool {
        var any = false;
        var i: usize = 0;
        while (i < x.len) : (i += 256) {
            const m = @min(256, x.len - i);
            const on = r.chain.begin(r.ctl, r.clock, m);
            any = any or on;
            for (x[i..][0..m], y[i..][0..m]) |a, *b| b.* = if (on) r.chain.process(a) else a;
            r.clock.beat += r.clock.per_frame * @as(f64, @floatFromInt(m));
        }
        return any;
    }
};

test "an echo repeats on the beat, darker each time, and rings on once off" {
    const gpa = testing.allocator;
    var r: Run = try .init(gpa);
    defer r.deinit(gpa);
    r.ctl[@intFromEnum(Kind.echo)] = .{ .on = true, .amount = 1, .beats = 0.5 };
    const x = try gpa.alloc(V2, 4 * 44100);
    defer gpa.free(x);
    const y = try gpa.alloc(V2, x.len);
    defer gpa.free(y);
    @memset(x, @splat(0));
    const click = 4096;
    x[click] = .{ 1, -1 };
    _ = r.run(x[0..8192], y[0..8192]);
    r.ctl[@intFromEnum(Kind.echo)].on = false;
    try testing.expect(r.run(x[8192..], y[8192..]));
    try testing.expectEqual(@as(f32, 1), y[click][0]);
    // Half a beat is 11025 frames; every repeat weaker. Each is smeared a
    // little more, so its energy is what falls steadily, not its peak.
    var last: f64 = 3;
    for (1..5) |k| {
        const at = click + k * 11025;
        var energy: f64 = 0;
        var peak: usize = at;
        for (at - 200..at + 200) |i| {
            energy += @as(f64, y[i][0]) * y[i][0];
            if (@abs(y[i][0]) > @abs(y[peak][0])) peak = i;
        }
        try testing.expect(energy > 1e-3 and energy < 0.5 * last);
        try testing.expect(peak >= at and peak <= at + 3);
        last = energy;
    }
    // Between repeats, nothing.
    for (y[click + 2000 .. click + 9000]) |v| try testing.expect(@abs(v[0]) < 1e-3);
    // The tail dies out, and the echo stops.
    try testing.expect(!r.chain.live[@intFromEnum(Kind.echo)]);
}

test "a reverb rings for the beats it is set to, then stops" {
    const gpa = testing.allocator;
    var r: Run = try .init(gpa);
    defer r.deinit(gpa);
    // Two beats at 120 bpm: 1 s to -60 dB.
    r.ctl[@intFromEnum(Kind.reverb)] = .{ .on = true, .amount = 1, .beats = 2 };
    const x = try gpa.alloc(V2, 3 * 44100);
    defer gpa.free(x);
    const y = try gpa.alloc(V2, x.len);
    defer gpa.free(y);
    @memset(x, @splat(0));
    // A click once the send has opened, then off: the tail rings on.
    const click = 8192;
    x[click] = .{ 1, 1 };
    _ = r.run(x[0 .. click + 256], y[0 .. click + 256]);
    r.ctl[@intFromEnum(Kind.reverb)].on = false;
    _ = r.run(x[click + 256 ..], y[click + 256 ..]);
    y[click] = @splat(0);
    // Decay time from the energy left after each frame (Schroeder), its
    // fall from -5 to -35 dB doubled.
    const left = try gpa.alloc(f64, x.len);
    defer gpa.free(left);
    var acc: f64 = 0;
    var i = x.len;
    while (i > 0) {
        i -= 1;
        acc += @as(f64, y[i][0]) * y[i][0];
        left[i] = acc;
    }
    var t5: usize = 0;
    var t35: usize = 0;
    for (click..x.len) |k| {
        const db = 10 * std.math.log10(left[k] / left[click]);
        if (t5 == 0 and db < -5) t5 = k;
        if (t35 == 0 and db < -35) t35 = k;
    }
    const t60 = 2 * @as(f64, @floatFromInt(t35 - t5)) / sr_test;
    try testing.expectApproxEqRel(@as(f64, 1), t60, 0.1);
    // Left and right differ.
    var lr: f64 = 0;
    var ll: f64 = 0;
    for (y[click + 4410 .. click + 22050]) |v| {
        lr += @as(f64, v[0]) * v[1];
        ll += @as(f64, v[0]) * v[0];
    }
    try testing.expect(@abs(lr / ll) < 0.5);
    // Two seconds on, it has stopped.
    try testing.expect(!r.chain.live[@intFromEnum(Kind.reverb)]);
}

/// Gain on a sine at `hz` with the sweep held where `phase` puts it.
fn heldGain(kind: Kind, hz: f32, phase: f64) !f32 {
    const gpa = testing.allocator;
    var r: Run = try .init(gpa);
    defer r.deinit(gpa);
    r.ctl[@intFromEnum(kind)] = .{ .on = true, .amount = 1, .beats = 8 };
    r.clock = .{ .beat = phase * 8, .per_frame = 0, .frames_per_beat = 22050 };
    const x = try gpa.alloc(V2, 44100);
    defer gpa.free(x);
    const y = try gpa.alloc(V2, x.len);
    defer gpa.free(y);
    for (x, 0..) |*v, i| v.* = @splat(@sin(tau * hz * @as(f32, @floatFromInt(i)) / sr_test));
    _ = r.run(x, y);
    var in: f64 = 0;
    var out: f64 = 0;
    for (x[22050..], y[22050..]) |a, b| {
        in += @as(f64, a[0]) * a[0];
        out += @as(f64, b[0]) * b[0];
    }
    return @floatCast(@sqrt(out / in));
}

test "a flanger and a phaser notch where their sweep is" {
    // Flanger at the top of its sweep: 7 ms, a notch at 1/(2 × 7 ms).
    try testing.expect(try heldGain(.flanger, 1.0 / 0.014, 0.5) < 0.25);
    try testing.expect(try heldGain(.flanger, 1.0 / 0.007, 0.5) > 0.9);
    // Phaser at the bottom of its sweep: six stages at 160 Hz notch there.
    try testing.expect(try heldGain(.phaser, 160, 0) < 0.2);
    try testing.expect(try heldGain(.phaser, 3200, 0) > 0.9);
}

test "a gate cuts the second half of each step, from the beat" {
    const gpa = testing.allocator;
    var r: Run = try .init(gpa);
    defer r.deinit(gpa);
    r.ctl[@intFromEnum(Kind.gate)] = .{ .on = true, .amount = 1, .beats = 0.25 };
    // Beat 0 at frame 1000.
    r.clock.beat = -1000.0 / 22050.0;
    const x = try gpa.alloc(V2, 44100);
    defer gpa.free(x);
    const y = try gpa.alloc(V2, x.len);
    defer gpa.free(y);
    @memset(x, @splat(0.5));
    _ = r.run(x, y);
    // Quarter beats of 5512.5 frames: open, then cut, each half.
    for (0..6) |k| {
        const start = 1000 + @as(usize, @intFromFloat(5512.5 * @as(f64, @floatFromInt(k))));
        try testing.expectApproxEqAbs(@as(f32, 0.5), y[start + 1000][0], 1e-3);
        try testing.expectApproxEqAbs(@as(f32, 0), y[start + 3756][0], 1e-3);
    }
}

test "effects switched off pass the deck as it is" {
    const gpa = testing.allocator;
    var r: Run = try .init(gpa);
    defer r.deinit(gpa);
    const x = try gpa.alloc(V2, 8192);
    defer gpa.free(x);
    const y = try gpa.alloc(V2, x.len);
    defer gpa.free(y);
    for (x, 0..) |*v, i| v.* = @splat(@sin(@as(f32, @floatFromInt(i)) * 0.01));
    try testing.expect(!r.run(x, y));
    // Insert effects ramp out and stop when turned off.
    for ([_]Kind{ .flanger, .phaser, .gate }) |k| {
        r.ctl[@intFromEnum(k)].on = true;
        try testing.expect(r.run(x, y));
        r.ctl[@intFromEnum(k)].on = false;
        _ = r.run(x, y);
        try testing.expect(!r.run(x, y));
        for (x, y) |a, b| try testing.expectEqual(a, b);
    }
}
