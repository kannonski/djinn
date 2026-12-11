//! Per-deck effects timed to the deck's beats: delays, a reverb, sweeps,
//! repeats, pitch and distortion. Delays and the reverb ring on after they
//! are switched off; an effect off and silent costs nothing. A chain runs
//! over a block of frames at a time; its buffers are allocated in `init`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const tau = std.math.tau;
const pi = std.math.pi;

pub const V2 = @Vector(2, f32);

/// In the order a DJ looks for them; the chain runs them in `order`.
pub const Kind = enum { echo, ping, dub, spiral, reverb, flanger, phaser, chorus, sweep, gate, pan, roll, reverse, brake, pitch, crush, drive, noise };
pub const kinds = @typeInfo(Kind).@"enum".field_names.len;

/// Repeats and pitch first, as they replace the deck; delays and the
/// reverb last, so they take in the rest.
const order = [kinds]Kind{ .roll, .reverse, .brake, .pitch, .gate, .crush, .drive, .sweep, .flanger, .phaser, .chorus, .pan, .noise, .echo, .ping, .dub, .spiral, .reverb };

pub const Ctl = struct { on: bool = false, amount: f32, beats: f32 };

const Spec = struct { amount: f32, beats: f32, lo: f32, hi: f32 };

/// Each effect's `amount` (0-1) and `beats`, their defaults and the range
/// of `beats`; one with `lo == hi` has no beats.
const specs = [kinds]Spec{
    // echo: level; the delay, each repeat darker.
    .{ .amount = 0.5, .beats = 0.75, .lo = 1.0 / 16.0, .hi = 4 },
    // ping: level; the delay, each repeat on the other side.
    .{ .amount = 0.5, .beats = 0.5, .lo = 1.0 / 16.0, .hi = 4 },
    // dub: level; the delay of a tape echo, long and saturated.
    .{ .amount = 0.6, .beats = 0.75, .lo = 1.0 / 8.0, .hi = 4 },
    // spiral: level; the delay, each repeat a tone higher.
    .{ .amount = 0.6, .beats = 0.5, .lo = 1.0 / 8.0, .hi = 2 },
    // reverb: level; the decay to -60 dB.
    .{ .amount = 0.5, .beats = 4, .lo = 0.5, .hi = 32 },
    // flanger: depth; one sweep.
    .{ .amount = 1, .beats = 16, .lo = 1, .hi = 64 },
    // phaser: depth; one sweep.
    .{ .amount = 1, .beats = 8, .lo = 1, .hi = 64 },
    // chorus: mix; one sweep.
    .{ .amount = 0.6, .beats = 8, .lo = 1, .hi = 64 },
    // sweep: how far a low-pass closes; one sweep, closed on the beat.
    .{ .amount = 1, .beats = 4, .lo = 0.25, .hi = 64 },
    // gate: the cut; one step, open on the beat.
    .{ .amount = 1, .beats = 0.25, .lo = 1.0 / 32.0, .hi = 4 },
    // pan: depth; one swing left and right.
    .{ .amount = 1, .beats = 2, .lo = 0.25, .hi = 32 },
    // roll: mix; the slice repeated, from the beat.
    .{ .amount = 1, .beats = 0.5, .lo = 1.0 / 32.0, .hi = 4 },
    // reverse: mix; each stretch, played backwards in the next.
    .{ .amount = 1, .beats = 1, .lo = 0.25, .hi = 4 },
    // brake: mix; the time to a stop.
    .{ .amount = 1, .beats = 2, .lo = 0.25, .hi = 16 },
    // pitch: -12 to +12 semitones, none at 0.5 (the deck's stretcher).
    .{ .amount = 1, .beats = 1, .lo = 1, .hi = 1 },
    // crush: fewer bits and a lower rate.
    .{ .amount = 0.6, .beats = 1, .lo = 1, .hi = 1 },
    // drive: saturation, as loud.
    .{ .amount = 0.5, .beats = 1, .lo = 1, .hi = 1 },
    // noise: level; the rise of a high-passed noise.
    .{ .amount = 0.5, .beats = 8, .lo = 1, .hi = 64 },
};

pub const defaults = blk: {
    var a: [kinds]Ctl = undefined;
    for (&a, specs) |*c, s| c.* = .{ .amount = s.amount, .beats = s.beats };
    break :blk a;
};
pub const beats_min = blk: {
    var a: [kinds]f32 = undefined;
    for (&a, specs) |*x, s| x.* = s.lo;
    break :blk a;
};
pub const beats_max = blk: {
    var a: [kinds]f32 = undefined;
    for (&a, specs) |*x, s| x.* = s.hi;
    break :blk a;
};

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

    /// Frames since the last multiple of `beats`, and `beats` in frames.
    fn into(c: Clock, beats: f32) [2]usize {
        const fpb: f64 = c.frames_per_beat;
        const since = @mod(c.beat, beats) * fpb;
        const len = beats * fpb;
        if (!std.math.isFinite(since) or !std.math.isFinite(len)) return .{ 0, 1 };
        return .{ @intFromFloat(@round(@min(since, 1e12))), @intFromFloat(@round(std.math.clamp(len, 1, 1e12))) };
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

fn pow2(sr: f32, secs: f32) usize {
    return std.math.ceilPowerOfTwoAssert(usize, @intFromFloat(@ceil(secs * sr)));
}

/// tanh within 2.5%, ±1 beyond ±3.
inline fn sat(x: V2) V2 {
    const u = std.math.clamp(x, splat(-3), splat(3));
    return u * (splat(27) + u * u) / (splat(27) + splat(9) * u * u);
}

/// One sample of a delay line `d` frames back from `w` (d >= 1), between
/// samples by straight lines.
inline fn tap(buf: []const V2, w: usize, d: f32) V2 {
    const mask = buf.len - 1;
    const i: usize = @intFromFloat(d);
    const f = splat(d - @as(f32, @floatFromInt(i)));
    const a = buf[(w -% i) & mask];
    const b = buf[(w -% i -% 1) & mask];
    return a + (b - a) * f;
}

/// What came into the chain, the last seconds of it: what repeats play.
pub const Hist = struct {
    buf: []V2,
    /// Frames written.
    n: u64 = 0,

    fn record(h: *Hist, x: []const V2) void {
        const w: usize = @intCast(h.n & (h.buf.len - 1));
        const first = @min(x.len, h.buf.len - w);
        @memcpy(h.buf[w..][0..first], x[0..first]);
        @memcpy(h.buf[0 .. x.len - first], x[first..]);
        h.n += x.len;
    }

    inline fn at(h: *const Hist, i: u64) V2 {
        return h.buf[@intCast(i & (h.buf.len - 1))];
    }

    inline fn lerp(h: *const Hist, pos: f64) V2 {
        const i: u64 = @intFromFloat(pos);
        const f = splat(@floatCast(pos - @as(f64, @floatFromInt(i))));
        const a = h.at(i);
        return a + (h.at(i + 1) - a) * f;
    }
};

/// Pitch by a delay read faster or slower than written: two taps half a
/// window apart, each faded out where it jumps.
const Shifter = struct {
    buf: []V2,
    w: usize = 0,
    phase: f32 = 0,
    win: f32,

    fn reset(s: *Shifter) void {
        @memset(s.buf, @splat(0));
        s.w = 0;
        s.phase = 0;
    }

    inline fn step(s: *Shifter, x: V2, ratio: f32) V2 {
        s.buf[s.w] = x;
        var ph = s.phase - (ratio - 1) / s.win;
        ph -= @floor(ph);
        s.phase = ph;
        var ph2 = ph + 0.5;
        if (ph2 >= 1) ph2 -= 1;
        const a = tap(s.buf, s.w, 1 + ph * s.win);
        const b = tap(s.buf, s.w, 1 + ph2 * s.win);
        s.w = (s.w + 1) & (s.buf.len - 1);
        const t = 1 - @abs(2 * ph - 1);
        return b + (a - b) * splat(t * t * (3 - 2 * t));
    }
};

/// One deck's effects.
pub const Chain = struct {
    slab: []V2,
    hist: Hist,
    echo: Echo,
    ping: Ping,
    dub: Dub,
    spiral: Spiral,
    reverb: Reverb,
    flanger: Flanger,
    phaser: Phaser,
    chorus: Chorus,
    sweep: Sweep,
    gate: Gate,
    pan: Pan = .{},
    roll: Roll,
    reverse: Reverse = .{},
    brake: Brake = .{},
    pitch: Pitch = .{},
    crush: Crush = .{},
    drive: Drive = .{},
    noise: Noise,
    decay_fast: f32,
    decay_slow: f32,
    live: [kinds]bool = @splat(false),
    any: bool = false,

    const Part = enum { hist, roll, echo, ping, dub, spiral, spiral_shift, flanger, chorus };

    pub fn init(gpa: Allocator, sample_rate: u32) !Chain {
        const sr: f32 = @floatFromInt(sample_rate);
        const sizes = std.enums.EnumArray(Part, usize).init(.{
            .hist = pow2(sr, 10.5),
            .roll = pow2(sr, 4.5),
            .echo = pow2(sr, 5),
            .ping = pow2(sr, 5),
            .dub = pow2(sr, 5),
            .spiral = pow2(sr, 2.5),
            .spiral_shift = pow2(sr, 0.03),
            .flanger = pow2(sr, 0.01),
            .chorus = pow2(sr, 0.03),
        });
        var total: usize = 0;
        for (sizes.values) |n| total += n;
        const slab = try gpa.alloc(V2, total);
        errdefer gpa.free(slab);
        @memset(slab, @splat(0));
        var parts = std.enums.EnumArray(Part, []V2).initUndefined();
        var at: usize = 0;
        for (&parts.values, sizes.values) |*p, n| {
            p.* = slab[at..][0..n];
            at += n;
        }
        const reverb: Reverb = try .init(gpa, sr);
        return .{
            .slab = slab,
            .hist = .{ .buf = parts.get(.hist) },
            .echo = .init(parts.get(.echo), parts.get(.echo)[0..0], sr),
            .ping = .init(parts.get(.ping), parts.get(.ping)[0..0], sr),
            .dub = .init(parts.get(.dub), parts.get(.dub)[0..0], sr),
            .spiral = .init(parts.get(.spiral), parts.get(.spiral_shift), sr),
            .reverb = reverb,
            .flanger = .init(parts.get(.flanger), sr),
            .phaser = .{ .sr = sr },
            .chorus = .init(parts.get(.chorus), sr),
            .sweep = .{ .sr = sr },
            .gate = .init(sr),
            .roll = .{ .buf = parts.get(.roll) },
            .noise = .{ .sr = sr },
            .decay_fast = @exp(-1.0 / (sr * 0.01)),
            .decay_slow = @exp(-1.0 / (sr * 0.02)),
        };
    }

    pub fn deinit(c: *Chain, gpa: Allocator) void {
        c.reverb.deinit(gpa);
        gpa.free(c.slab);
    }

    /// Sets up the next `m` frames. False when no effect sounds in them.
    pub fn begin(c: *Chain, ctl: [kinds]Ctl, clock: Clock, m: usize) bool {
        const mf: f32 = @floatFromInt(m);
        const k: Keep = .{ .fast = std.math.pow(f32, c.decay_fast, mf), .slow = std.math.pow(f32, c.decay_slow, mf) };
        inline for (@typeInfo(Kind).@"enum".field_names, 0..) |name, i| c.live[i] = @field(c, name).begin(ctl[i], clock, &c.hist, m, k);
        c.any = std.mem.indexOfScalar(bool, &c.live, true) != null;
        return c.any;
    }

    /// Keeps `x` for the repeats, then runs the effects over it.
    pub fn run(c: *Chain, x: []V2) void {
        c.hist.record(x);
        if (!c.any) return;
        inline for (order) |kind| if (c.live[@intFromEnum(kind)]) @field(c, @tagName(kind)).run(&c.hist, x);
    }
};

const DelayCfg = struct {
    feedback: f32,
    lp_hz: f32,
    hp_hz: f32,
    /// Each repeat on the other side.
    cross: bool = false,
    /// Saturated in the loop, its delay wobbling a little.
    tape: bool = false,
    /// Semitones each repeat goes up.
    rise: f32 = 0,
};

const Echo = Delay(.{ .feedback = 0.6, .lp_hz = 3000, .hp_hz = 150 });
const Ping = Delay(.{ .feedback = 0.6, .lp_hz = 4500, .hp_hz = 150, .cross = true });
const Dub = Delay(.{ .feedback = 0.8, .lp_hz = 2200, .hp_hz = 300, .tape = true });
const Spiral = Delay(.{ .feedback = 0.7, .lp_hz = 6000, .hp_hz = 200, .rise = 2 });

/// Repeats `beats` apart, each through the loop's filters.
fn Delay(comptime cfg: DelayCfg) type {
    return struct {
        const Self = @This();
        const shifts = cfg.rise != 0;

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
        /// The tape's wobble: a turning unit vector, and its turn per frame.
        wow: [2]f32 = .{ 1, 0 },
        wow_turn: [2]f32,
        wow_depth: f32,
        shift: if (shifts) Shifter else void,

        fn init(buf: []V2, shift_buf: []V2, sr: f32) Self {
            const a = tau * 0.6 / sr;
            return .{
                .buf = buf,
                .glide = 1 - @exp(-1.0 / (sr * 0.08)),
                .lp_c = onePole(cfg.lp_hz, sr),
                .hp_c = onePole(cfg.hp_hz, sr),
                .wow_turn = .{ @cos(a), @sin(a) },
                .wow_depth = 0.0004 * sr,
                .shift = if (shifts) .{ .buf = shift_buf, .win = @floor(0.02 * sr) } else {},
            };
        }

        fn begin(e: *Self, c: Ctl, clock: Clock, _: *const Hist, m: usize, k: Keep) bool {
            // The shifter's own delay comes off the loop's.
            const lag: f64 = if (shifts) e.shift.win / 2 else 0;
            const top: f64 = @floatFromInt(e.buf.len - 4);
            e.target = std.math.clamp(c.beats * clock.frames_per_beat - lag, 1, top - e.wow_depth);
            if (!e.live) {
                if (!c.on) return false;
                @memset(e.buf, @splat(0));
                if (shifts) e.shift.reset();
                e.w = 0;
                e.delay = e.target;
                e.lp = @splat(0);
                e.lo = @splat(0);
                e.quiet = 0;
                e.wow = .{ 1, 0 };
                e.send = .{};
                e.wet.set(c.amount);
                e.live = true;
            }
            e.send.begin(if (c.on) 1 else 0, k.fast, m);
            e.wet.begin(c.amount, k.slow, m);
            if (e.send.zero() and (e.wet.zero() or e.quiet > @as(usize, @intFromFloat(@max(e.delay, e.target) + lag)) + 2)) {
                e.live = false;
                return false;
            }
            return true;
        }

        fn run(e: *Self, _: *const Hist, x: []V2) void {
            const ratio: f32 = comptime std.math.pow(f32, 2, cfg.rise / 12);
            // In registers: through `e`, every store to `buf` could be its state.
            const buf = e.buf;
            const mask = buf.len - 1;
            var w = e.w;
            var delay = e.delay;
            const target = e.target;
            const glide = e.glide;
            var lp = e.lp;
            var lo = e.lo;
            const lp_c = splat(e.lp_c);
            const hp_c = splat(e.hp_c);
            var quiet = e.quiet;
            var send = e.send.now;
            const send_step = e.send.step;
            var wet = e.wet.now;
            const wet_step = e.wet.step;
            var wow = e.wow;
            const turn = e.wow_turn;
            const depth = e.wow_depth;
            for (x) |*v| {
                delay += glide * (target - delay);
                var at: f32 = @floatCast(delay);
                if (cfg.tape) {
                    const c = wow[0] * turn[0] - wow[1] * turn[1];
                    const sn = wow[0] * turn[1] + wow[1] * turn[0];
                    // Kept on the circle: rounding would drift it off.
                    const g = 1.5 - 0.5 * (c * c + sn * sn);
                    wow = .{ c * g, sn * g };
                    at += depth * (1 + sn);
                }
                const d = tap(buf, w, at);
                lp += (d - lp) * lp_c;
                lo += (lp - lo) * hp_c;
                var fb = lp - lo;
                if (cfg.tape) fb = sat(fb * splat(1.4)) * splat(1.0 / 1.4);
                if (shifts) fb = e.shift.step(fb, ratio);
                send += send_step;
                const in = if (cfg.cross)
                    V2{ (v[0] + v[1]) * 0.5 * send, 0 } + @shuffle(f32, fb, undefined, [2]i32{ 1, 0 }) * splat(cfg.feedback)
                else
                    v.* * splat(send) + fb * splat(cfg.feedback);
                buf[w] = in;
                w = (w + 1) & mask;
                quiet = if (@reduce(.Max, @abs(in)) < 1e-5) quiet + 1 else 0;
                wet += wet_step;
                v.* += d * splat(wet);
            }
            e.w = w;
            e.delay = delay;
            e.lp = lp;
            e.lo = lo;
            e.quiet = quiet;
            e.send.now = send;
            e.wet.now = wet;
            e.wow = wow;
        }
    };
}

/// A feedback delay network: eight lines through a Householder matrix, fed
/// through four allpass diffusers, high frequencies dying first. All lines
/// and diffusers move on one write position, each reading its length back.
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

    lines: []V8,
    diff: [4][]V2,
    len: [n]usize,
    d_len: [4]usize,
    w: usize = 0,
    dw: usize = 0,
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
        var len: [n]usize = undefined;
        for (line_frames, &len) |f, *l| l.* = @intFromFloat(@round(f * sr / 44100));
        var d_len: [4]usize = undefined;
        var d_total: usize = 0;
        for (diff_frames, &d_len) |f, *l| {
            l.* = @intFromFloat(@round(f * sr / 29761));
            d_total += l.*;
        }
        const lines = try gpa.alloc(V8, std.math.ceilPowerOfTwoAssert(usize, len[n - 1] + 1));
        errdefer gpa.free(lines);
        const dn = std.math.ceilPowerOfTwoAssert(usize, d_len[2] + 1);
        const diff = try gpa.alloc(V2, 4 * dn);
        return .{
            .lines = lines,
            .diff = .{ diff[0..dn], diff[dn..][0..dn], diff[2 * dn ..][0..dn], diff[3 * dn ..][0..dn] },
            .len = len,
            .d_len = d_len,
            .damp = onePole(5000, sr),
            .sr = sr,
            .settle = len[n - 1] + d_total,
        };
    }

    fn deinit(r: *Reverb, gpa: Allocator) void {
        gpa.free(r.lines);
        gpa.free(r.diff[0].ptr[0 .. 4 * r.diff[0].len]);
    }

    fn begin(r: *Reverb, c: Ctl, clock: Clock, _: *const Hist, m: usize, k: Keep) bool {
        if (!r.live) {
            if (!c.on) return false;
            @memset(r.lines, @splat(0));
            @memset(r.diff[0].ptr[0 .. 4 * r.diff[0].len], @splat(0));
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

    fn run(r: *Reverb, _: *const Hist, x: []V2) void {
        const mask = r.lines.len - 1;
        const dmask = r.diff[0].len - 1;
        var w = r.w;
        var dw = r.dw;
        var lp = r.lp;
        var quiet = r.quiet;
        const damp: V8 = @splat(r.damp);
        for (x) |*xv| {
            var v = xv.* * splat(r.send.next());
            inline for (0..4) |i| {
                const old = r.diff[i][(dw -% r.d_len[i]) & dmask];
                const u = v - old * splat(diff_g[i]);
                r.diff[i][dw] = u;
                v = old + u * splat(diff_g[i]);
            }
            dw = (dw + 1) & dmask;
            var o: V8 = undefined;
            inline for (0..n) |i| o[i] = r.lines[(w -% r.len[i]) & mask][i];
            lp += (o - lp) * damp;
            o = lp * r.gain;
            const back = o - @as(V8, @splat(@reduce(.Add, o) * (2.0 / @as(f32, n))));
            const in: V8 = .{ v[0], v[1], v[0], v[1], v[0], v[1], v[0], v[1] };
            r.lines[w] = back + in;
            w = (w + 1) & mask;
            quiet = if (@max(@reduce(.Max, @abs(o)), @reduce(.Max, @abs(v))) < 1e-5) quiet + 1 else 0;
            const out: V2 = .{ @reduce(.Add, o * sign_l), @reduce(.Add, o * sign_r) };
            xv.* += out * splat(r.wet.next());
        }
        r.w = w;
        r.dw = dw;
        r.lp = lp;
        r.quiet = quiet;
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

    fn init(buf: []V2, sr: f32) Flanger {
        const min = 0.00025 * sr;
        return .{ .buf = buf, .min = @max(min, 2), .ratio = 0.007 * sr / @max(min, 2) };
    }

    fn delayAt(f: *const Flanger, phase: f64) f32 {
        const sweep: f32 = @floatCast(0.5 - 0.5 * @cos(tau * phase));
        return f.min * std.math.pow(f32, f.ratio, sweep);
    }

    fn begin(f: *Flanger, c: Ctl, clock: Clock, _: *const Hist, m: usize, k: Keep) bool {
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

    fn run(f: *Flanger, _: *const Hist, x: []V2) void {
        const mask = f.buf.len - 1;
        for (x) |*v| {
            f.delay += f.step;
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
            f.buf[f.w] = v.* + d * splat(feedback);
            f.w = (f.w + 1) & mask;
            v.* += ((v.* + d) * splat(0.5) - v.*) * splat(f.mix.next());
        }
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

    fn begin(p: *Phaser, c: Ctl, clock: Clock, _: *const Hist, m: usize, k: Keep) bool {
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

    fn run(p: *Phaser, _: *const Hist, x: []V2) void {
        var s = p.s;
        var last = p.last;
        var a = p.a;
        const step = p.step;
        var mix = p.mix.now;
        const mix_step = p.mix.step;
        for (x) |*v| {
            a += step;
            const av = splat(a);
            var u = v.* + last * splat(feedback);
            inline for (&s) |*st| {
                const y = av * u + st.*;
                st.* = u - av * y;
                u = y;
            }
            last = u;
            mix += mix_step;
            v.* += ((v.* + u) * splat(0.5) - v.*) * splat(mix);
        }
        p.s = s;
        p.last = last;
        p.a = a;
        p.mix.now = mix;
    }
};

/// Three voices 11-21 ms late, each delay swept ±2.5 ms once every `beats`,
/// a third of a sweep apart; the third voice on both sides.
const Chorus = struct {
    buf: []V2,
    w: usize = 0,
    base: [3]f32,
    depth: f32,
    d: [3]f32 = @splat(0),
    step: [3]f32 = @splat(0),
    mix: Ramp = .{},
    live: bool = false,

    fn init(buf: []V2, sr: f32) Chorus {
        return .{ .buf = buf, .base = .{ 0.011 * sr, 0.016 * sr, 0.021 * sr }, .depth = 0.0025 * sr };
    }

    fn delayAt(c: *const Chorus, i: usize, phase: f64) f32 {
        return c.base[i] + c.depth * @as(f32, @floatCast(@sin(tau * (phase + @as(f64, @floatFromInt(i)) / 3))));
    }

    fn begin(ch: *Chorus, c: Ctl, clock: Clock, _: *const Hist, m: usize, k: Keep) bool {
        if (!ch.live) {
            if (!c.on) return false;
            @memset(ch.buf, @splat(0));
            ch.mix = .{};
            ch.live = true;
        }
        ch.mix.begin(if (c.on) c.amount else 0, k.slow, m);
        if (ch.mix.zero()) {
            ch.live = false;
            return false;
        }
        const ph, const step = clock.cycle(c.beats);
        const mf: f32 = @floatFromInt(m);
        for (0..3) |i| {
            ch.d[i] = ch.delayAt(i, ph);
            ch.step[i] = (ch.delayAt(i, ph + step * mf) - ch.d[i]) / mf;
        }
        return true;
    }

    fn run(ch: *Chorus, _: *const Hist, x: []V2) void {
        const mask = ch.buf.len - 1;
        for (x) |*v| {
            ch.buf[ch.w] = v.*;
            inline for (0..3) |i| ch.d[i] += ch.step[i];
            const a = tap(ch.buf, ch.w, ch.d[0]);
            const b = tap(ch.buf, ch.w, ch.d[1]);
            const c = tap(ch.buf, ch.w, ch.d[2]);
            ch.w = (ch.w + 1) & mask;
            const wet: V2 = .{ (a[0] + c[1]) * 0.5, (b[1] + c[0]) * 0.5 };
            v.* += (wet - v.*) * splat(0.5 * ch.mix.next());
        }
    }
};

/// A resonant low-pass (state variable, trapezoidal) closing from 18 kHz
/// down to 150 Hz at full amount, once every `beats`, closed on the beat.
const Sweep = struct {
    sr: f32,
    s1: V2 = @splat(0),
    s2: V2 = @splat(0),
    g: f32 = 0,
    g_step: f32 = 0,
    k: f32 = 0,
    k_step: f32 = 0,
    depth: Ramp = .{},
    live: bool = false,

    const top: f32 = 18000;
    const bottom: f32 = 150;

    /// Coefficient and damping at a phase of the sweep and a depth.
    fn at(s: *const Sweep, phase: f64, depth: f32) [2]f32 {
        const open: f32 = @floatCast(0.5 - 0.5 * @cos(tau * phase));
        const lo = top * std.math.pow(f32, bottom / top, depth);
        const hz = lo * std.math.pow(f32, top / lo, open);
        return .{ @tan(pi * @min(hz, 0.45 * s.sr) / s.sr), 1.4 - 0.8 * depth };
    }

    fn begin(s: *Sweep, c: Ctl, clock: Clock, _: *const Hist, m: usize, k: Keep) bool {
        if (!s.live) {
            if (!c.on) return false;
            s.s1 = @splat(0);
            s.s2 = @splat(0);
            s.depth = .{};
            s.live = true;
        }
        s.depth.begin(if (c.on) c.amount else 0, k.slow, m);
        if (s.depth.zero()) {
            s.live = false;
            return false;
        }
        const ph, const step = clock.cycle(c.beats);
        const mf: f32 = @floatFromInt(m);
        const a = s.at(ph, s.depth.now);
        const b = s.at(ph + step * mf, s.depth.end);
        s.g, s.k = a;
        s.g_step = (b[0] - a[0]) / mf;
        s.k_step = (b[1] - a[1]) / mf;
        return true;
    }

    fn run(s: *Sweep, _: *const Hist, x: []V2) void {
        var s1 = s.s1;
        var s2 = s.s2;
        for (x) |*v| {
            s.g += s.g_step;
            s.k += s.k_step;
            const a1 = 1 / (1 + s.g * (s.g + s.k));
            const a2 = s.g * a1;
            const a3 = s.g * a2;
            const v3 = v.* - s2;
            const v1 = splat(a1) * s1 + splat(a2) * v3;
            const v2 = s2 + splat(a2) * s1 + splat(a3) * v3;
            s1 = splat(2) * v1 - s1;
            s2 = splat(2) * v2 - s2;
            v.* = v2;
        }
        s.s1 = s1;
        s.s2 = s2;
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

    fn begin(g: *Gate, c: Ctl, clock: Clock, _: *const Hist, m: usize, k: Keep) bool {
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

    fn run(g: *Gate, _: *const Hist, x: []V2) void {
        for (x) |*v| {
            g.phase += g.step;
            const open = g.phase - @floor(g.phase) < 0.5;
            const depth = g.depth.next();
            g.g += ((if (open) 1 else 1 - depth) - g.g) * g.edge;
            v.* *= splat(g.g);
        }
    }
};

/// Turns one side down then the other, once every `beats`: right first.
const Pan = struct {
    g: f32 = 0,
    step: f32 = 0,
    depth: Ramp = .{},
    live: bool = false,

    fn begin(p: *Pan, c: Ctl, clock: Clock, _: *const Hist, m: usize, k: Keep) bool {
        if (!p.live) {
            if (!c.on) return false;
            p.depth = .{};
            p.live = true;
        }
        p.depth.begin(if (c.on) c.amount else 0, k.slow, m);
        if (p.depth.zero()) {
            p.live = false;
            return false;
        }
        const ph, const step = clock.cycle(c.beats);
        const mf: f32 = @floatFromInt(m);
        p.g = p.depth.now * @as(f32, @floatCast(@sin(tau * ph)));
        p.step = (p.depth.end * @as(f32, @floatCast(@sin(tau * (ph + step * mf)))) - p.g) / mf;
        return true;
    }

    fn run(p: *Pan, _: *const Hist, x: []V2) void {
        for (x) |*v| {
            p.g += p.step;
            v.* *= .{ 1 - @max(0, p.g), 1 - @max(0, -p.g) };
        }
    }
};

/// Repeats `beats` from the last beat (or part of one) before it went on,
/// for as long as it is on; shortened, it repeats the start of the slice.
const Roll = struct {
    buf: []V2,
    len: usize = 1,
    /// Frames of the slice kept, up to `len + xf`.
    filled: usize = 0,
    p: usize = 0,
    on: bool = false,
    mix: Ramp = .{},
    live: bool = false,

    /// Frames each repeat fades in over the slice going on.
    const xf = 64;

    fn begin(r: *Roll, c: Ctl, clock: Clock, h: *const Hist, m: usize, k: Keep) bool {
        if (!r.live and !c.on) return false;
        const since = clock.into(grain(c.beats))[0];
        const len = std.math.clamp(clock.into(c.beats)[1], 2 * xf, r.buf.len - xf);
        // Longer than what it kept, past its first pass: a new slice.
        const short = r.filled != r.p and r.filled < len + xf;
        const fresh = c.on and (!r.on or len > r.len and short);
        r.on = c.on;
        if (fresh) {
            const back: usize = @min(since, len - 1, h.n);
            for (r.buf[0..back], 0..) |*b, i| b.* = h.at(h.n - back + i);
            r.filled = back;
            r.p = back;
            r.len = len;
            if (!r.live) r.mix = .{};
            r.live = true;
        }
        if (!r.live) return false;
        if (c.on and len != r.len) {
            r.len = len;
            r.p %= len;
        }
        r.mix.begin(if (c.on) c.amount else 0, k.fast, m);
        if (r.mix.zero()) {
            r.live = false;
            return false;
        }
        return true;
    }

    fn run(r: *Roll, _: *const Hist, x: []V2) void {
        for (x) |*v| {
            if (r.filled < r.len + xf) {
                r.buf[r.filled] = v.*;
                r.filled += 1;
            }
            var y = r.buf[r.p];
            if (r.p < xf and r.filled > r.len + r.p) {
                const t = splat((@as(f32, @floatFromInt(r.p)) + 0.5) / xf);
                y = r.buf[r.len + r.p] + (y - r.buf[r.len + r.p]) * t;
            }
            v.* += (y - v.*) * splat(r.mix.next());
            r.p += 1;
            if (r.p == r.len) r.p = 0;
        }
    }
};

/// Where a slice of `beats` starts: on the last of the beat's halves,
/// quarters… that divides it, a beat at most (3/4: on a quarter).
fn grain(beats: f32) f32 {
    var q: f32 = 1;
    while (q > 1.0 / 64.0 and @mod(beats, q) > 1e-4) q /= 2;
    return q;
}

/// Each stretch of `beats`, from the beat, plays the one before it backwards.
const Reverse = struct {
    len: usize = 1,
    q: usize = 0,
    /// Where the stretch playing began, in the history.
    s: u64 = 0,
    mix: Ramp = .{},
    live: bool = false,

    /// Frames each stretch fades in and out over.
    const xf = 64;

    fn begin(r: *Reverse, c: Ctl, clock: Clock, h: *const Hist, m: usize, k: Keep) bool {
        if (!r.live and !c.on) return false;
        const since, const frames = clock.into(c.beats);
        const len = std.math.clamp(frames, 4 * xf, (h.buf.len - 2 * m) / 2);
        const q = @min(since, len - 1);
        const off = if (q > r.q) q - r.q else r.q - q;
        // On the grid: again after a jump, a loop or a new length.
        if (!r.live or len != r.len or off > xf) {
            r.len = len;
            r.q = q;
            r.s = h.n -% q;
        }
        if (!r.live) {
            r.mix = .{};
            r.live = true;
        }
        r.mix.begin(if (c.on) c.amount else 0, k.fast, m);
        if (r.mix.zero()) {
            r.live = false;
            return false;
        }
        return true;
    }

    fn run(r: *Reverse, h: *const Hist, x: []V2) void {
        const n: f32 = @floatFromInt(r.len);
        for (x) |*v| {
            const q: f32 = @floatFromInt(r.q);
            const g = @min(1, (q + 1) / xf, (n - q) / xf);
            const y = h.at(r.s -% 1 -% r.q) * splat(g);
            v.* += (y - v.*) * splat(r.mix.next());
            r.q += 1;
            if (r.q == r.len) {
                r.q = 0;
                r.s +%= r.len;
            }
        }
    }
};

/// Slows to a stop over `beats` from where it went on, as a record does
/// when its motor stops.
const Brake = struct {
    pos: f64 = 0,
    speed: f64 = 0,
    dv: f64 = 0,
    on: bool = false,
    mix: Ramp = .{},
    live: bool = false,

    fn begin(b: *Brake, c: Ctl, clock: Clock, h: *const Hist, m: usize, k: Keep) bool {
        if (c.on and !b.on) {
            b.pos = @floatFromInt(h.n);
            b.speed = 1;
            if (!b.live) b.mix = .{};
            b.live = true;
        }
        b.on = c.on;
        if (!b.live) return false;
        b.dv = 1 / @max(1, c.beats * clock.frames_per_beat);
        b.mix.begin(if (c.on) c.amount else 0, k.fast, m);
        if (b.mix.zero()) {
            b.live = false;
            return false;
        }
        return true;
    }

    fn run(b: *Brake, h: *const Hist, x: []V2) void {
        for (x) |*v| {
            const y = if (b.speed > 0) h.lerp(b.pos) else splat(0);
            v.* += (y - v.*) * splat(b.mix.next());
            b.pos += b.speed;
            b.speed = @max(0, b.speed - b.dv);
        }
    }
};

/// Pitch is the deck's: its stretcher transposes it as it reads the track
/// ahead (Engine), so in time and in tune; the chain leaves it.
const Pitch = struct {
    fn begin(_: *Pitch, _: Ctl, _: Clock, _: *const Hist, _: usize, _: Keep) bool {
        return false;
    }

    fn run(_: *Pitch, _: *const Hist, _: []V2) void {}
};

/// The factor `pitch` transposes the deck by.
pub fn transpose(c: Ctl) f32 {
    return if (c.on) std.math.pow(f32, 2, c.amount * 2 - 1) else 1;
}

/// 16 bits down to 4 and the rate down to a sixteenth, held between.
const Crush = struct {
    held: V2 = @splat(0),
    acc: f32 = 1,
    q: f32 = 0,
    rate: f32 = 1,
    mix: f32 = 0,
    amt: Ramp = .{},
    live: bool = false,

    fn begin(cr: *Crush, c: Ctl, _: Clock, _: *const Hist, m: usize, k: Keep) bool {
        if (!cr.live) {
            if (!c.on) return false;
            cr.held = @splat(0);
            cr.acc = 1;
            cr.amt = .{};
            cr.live = true;
        }
        cr.amt.begin(if (c.on) c.amount else 0, k.fast, m);
        if (cr.amt.zero()) {
            cr.live = false;
            return false;
        }
        const a = cr.amt.end;
        cr.q = std.math.pow(f32, 2, -(15 - 12 * a));
        cr.rate = 1 / (1 + 15 * a * a);
        cr.mix = @min(1, 4 * a);
        return true;
    }

    fn run(cr: *Crush, _: *const Hist, x: []V2) void {
        const q = splat(cr.q);
        const inv = splat(1 / cr.q);
        for (x) |*v| {
            cr.acc += cr.rate;
            if (cr.acc >= 1) {
                cr.acc -= 1;
                cr.held = @round(v.* * inv) * q;
            }
            v.* += (cr.held - v.*) * splat(cr.mix);
        }
    }
};

/// Up to 25 times into a soft clip, then down to about as loud.
const Drive = struct {
    pre: f32 = 1,
    pre_step: f32 = 0,
    post: f32 = 1,
    post_step: f32 = 0,
    mix: f32 = 0,
    mix_step: f32 = 0,
    amt: Ramp = .{},
    live: bool = false,

    fn gains(a: f32) [3]f32 {
        const pre = 1 + 24 * a;
        return .{ pre, 1 / @sqrt(pre), @min(1, 8 * a) };
    }

    fn begin(d: *Drive, c: Ctl, _: Clock, _: *const Hist, m: usize, k: Keep) bool {
        if (!d.live) {
            if (!c.on) return false;
            d.amt = .{};
            d.live = true;
        }
        d.amt.begin(if (c.on) c.amount else 0, k.fast, m);
        if (d.amt.zero()) {
            d.live = false;
            return false;
        }
        const mf: f32 = @floatFromInt(m);
        const a = gains(d.amt.now);
        const b = gains(d.amt.end);
        d.pre, d.post, d.mix = a;
        d.pre_step = (b[0] - a[0]) / mf;
        d.post_step = (b[1] - a[1]) / mf;
        d.mix_step = (b[2] - a[2]) / mf;
        return true;
    }

    fn run(d: *Drive, _: *const Hist, x: []V2) void {
        for (x) |*v| {
            d.pre += d.pre_step;
            d.post += d.post_step;
            d.mix += d.mix_step;
            const y = sat(v.* * splat(d.pre)) * splat(d.post);
            v.* += (y - v.*) * splat(d.mix);
        }
    }
};

/// White noise through a high-pass rising from 300 Hz to 12 kHz over
/// `beats` from when it went on, louder as it rises; then held there.
const Noise = struct {
    sr: f32,
    seed: u32 = 0x9E3779B9,
    s1: V2 = @splat(0),
    s2: V2 = @splat(0),
    /// Frames since it went on.
    t: f32 = 0,
    g: f32 = 0,
    g_step: f32 = 0,
    lvl: f32 = 0,
    lvl_step: f32 = 0,
    on: bool = false,
    level: Ramp = .{},
    live: bool = false,

    const k = 1.0;

    fn at(n: *const Noise, rise: f32) [2]f32 {
        const hz = 300 * std.math.pow(f32, 40, rise);
        return .{ @tan(pi * @min(hz, 0.45 * n.sr) / n.sr), 0.3 * (0.25 + 0.75 * rise) };
    }

    fn begin(n: *Noise, c: Ctl, clock: Clock, _: *const Hist, m: usize, keep: Keep) bool {
        if (c.on and !n.on) {
            n.t = 0;
            if (!n.live) {
                n.s1 = @splat(0);
                n.s2 = @splat(0);
                n.level = .{};
            }
            n.live = true;
        }
        n.on = c.on;
        if (!n.live) return false;
        n.level.begin(if (c.on) c.amount else 0, keep.fast, m);
        if (n.level.zero()) {
            n.live = false;
            return false;
        }
        const mf: f32 = @floatFromInt(m);
        const rise = @max(1, c.beats * clock.frames_per_beat);
        const a = n.at(@min(1, n.t / rise));
        const b = n.at(@min(1, (n.t + mf) / rise));
        n.t += mf;
        n.g = a[0];
        n.g_step = (b[0] - a[0]) / mf;
        n.lvl = a[1] * n.level.now;
        n.lvl_step = (b[1] * n.level.end - n.lvl) / mf;
        return true;
    }

    fn run(n: *Noise, _: *const Hist, x: []V2) void {
        var s1 = n.s1;
        var s2 = n.s2;
        var seed = n.seed;
        for (x) |*v| {
            n.g += n.g_step;
            n.lvl += n.lvl_step;
            var w: V2 = undefined;
            inline for (0..2) |i| {
                seed ^= seed << 13;
                seed ^= seed >> 17;
                seed ^= seed << 5;
                w[i] = @as(f32, @floatFromInt(@as(i32, @bitCast(seed)))) * (1.0 / 2147483648.0);
            }
            const a1 = 1 / (1 + n.g * (n.g + k));
            const a2 = n.g * a1;
            const a3 = n.g * a2;
            const v3 = w - s2;
            const v1 = splat(a1) * s1 + splat(a2) * v3;
            const v2 = s2 + splat(a2) * s1 + splat(a3) * v3;
            s1 = splat(2) * v1 - s1;
            s2 = splat(2) * v2 - s2;
            v.* += (w - splat(k) * v1 - v2) * splat(n.lvl);
        }
        n.s1 = s1;
        n.s2 = s2;
        n.seed = seed;
    }
};

const testing = std.testing;
const sr_test = 44100;

const Run = struct {
    chain: Chain,
    ctl: [kinds]Ctl = defaults,
    /// 120 bpm.
    clock: Clock = .{ .per_frame = 1.0 / 22050.0, .frames_per_beat = 22050 },

    fn init(gpa: Allocator) !Run {
        return .{ .chain = try .init(gpa, sr_test) };
    }

    fn deinit(r: *Run, gpa: Allocator) void {
        r.chain.deinit(gpa);
    }

    fn set(r: *Run, kind: Kind, on: bool, amount: f32, beats: f32) void {
        r.ctl[@intFromEnum(kind)] = .{ .on = on, .amount = amount, .beats = beats };
    }

    /// Runs `x` (stereo frames) through in chunks of 256; whether any
    /// effect sounded.
    fn run(r: *Run, x: []const V2, y: []V2) bool {
        var any = false;
        var i: usize = 0;
        while (i < x.len) : (i += 256) {
            const m = @min(256, x.len - i);
            any = r.chain.begin(r.ctl, r.clock, m) or any;
            @memcpy(y[i..][0..m], x[i..][0..m]);
            r.chain.run(y[i..][0..m]);
            r.clock.beat += r.clock.per_frame * @as(f64, @floatFromInt(m));
        }
        return any;
    }
};

fn sine(x: []V2, hz: f32, level: f32) void {
    for (x, 0..) |*v, i| v.* = @splat(level * @sin(tau * hz * @as(f32, @floatFromInt(i)) / sr_test));
}

/// Rising zero crossings a second, on the left.
fn pitchOf(y: []const V2) f32 {
    var n: f32 = 0;
    for (y[1..], y[0 .. y.len - 1]) |b, a| {
        if (a[0] <= 0 and b[0] > 0) n += 1;
    }
    return n * sr_test / @as(f32, @floatFromInt(y.len));
}

/// The loudest whole hertz between `lo` and `hi`, on the left (Goertzel).
fn peakHz(y: []const V2, lo: u32, hi: u32) f32 {
    var best: f64 = 0;
    var at: u32 = lo;
    for (lo..hi + 1) |hz| {
        const c = 2 * @cos(tau * @as(f64, @floatFromInt(hz)) / sr_test);
        var s1: f64 = 0;
        var s2: f64 = 0;
        for (y) |v| {
            const s0 = v[0] + c * s1 - s2;
            s2 = s1;
            s1 = s0;
        }
        const p = s1 * s1 + s2 * s2 - c * s1 * s2;
        if (p > best) {
            best = p;
            at = @intCast(hz);
        }
    }
    return @floatFromInt(at);
}

fn rms(y: []const V2, comptime ch: usize) f64 {
    var e: f64 = 0;
    for (y) |v| e += @as(f64, v[ch]) * v[ch];
    return @sqrt(e / @as(f64, @floatFromInt(y.len)));
}

test "an echo repeats on the beat, darker each time, and rings on once off" {
    const gpa = testing.allocator;
    var r: Run = try .init(gpa);
    defer r.deinit(gpa);
    r.set(.echo, true, 1, 0.5);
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

test "a ping-pong echo answers on the left, then the right" {
    const gpa = testing.allocator;
    var r: Run = try .init(gpa);
    defer r.deinit(gpa);
    r.set(.ping, true, 1, 0.5);
    const x = try gpa.alloc(V2, 2 * 44100);
    defer gpa.free(x);
    const y = try gpa.alloc(V2, x.len);
    defer gpa.free(y);
    @memset(x, @splat(0));
    const click = 4096;
    x[click] = .{ 1, 1 };
    _ = r.run(x, y);
    var side: [2][2]f64 = @splat(@splat(0));
    for (0..2) |k| inline for (0..2) |ch| {
        const at = click + (k + 1) * 11025;
        for (y[at - 50 .. at + 200]) |v| side[k][ch] += @as(f64, v[ch]) * v[ch];
    };
    try testing.expect(side[0][0] > 1e-3 and side[0][1] < 1e-9);
    try testing.expect(side[1][1] > 1e-4 and side[1][0] < 1e-9);
}

test "a reverb rings for the beats it is set to, then stops" {
    const gpa = testing.allocator;
    var r: Run = try .init(gpa);
    defer r.deinit(gpa);
    // Two beats at 120 bpm: 1 s to -60 dB.
    r.set(.reverb, true, 1, 2);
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
    r.set(kind, true, 1, 8);
    r.clock = .{ .beat = phase * 8, .per_frame = 0, .frames_per_beat = 22050 };
    const x = try gpa.alloc(V2, 44100);
    defer gpa.free(x);
    const y = try gpa.alloc(V2, x.len);
    defer gpa.free(y);
    sine(x, hz, 1);
    _ = r.run(x, y);
    return @floatCast(rms(y[22050..], 0) / rms(x[22050..], 0));
}

test "a flanger, a phaser and a sweep cut where their sweep is" {
    // Flanger at the top of its sweep: 7 ms, a notch at 1/(2 × 7 ms).
    try testing.expect(try heldGain(.flanger, 1.0 / 0.014, 0.5) < 0.25);
    try testing.expect(try heldGain(.flanger, 1.0 / 0.007, 0.5) > 0.9);
    // Phaser at the bottom of its sweep: six stages at 160 Hz notch there.
    try testing.expect(try heldGain(.phaser, 160, 0) < 0.2);
    try testing.expect(try heldGain(.phaser, 3200, 0) > 0.9);
    // Sweep: closed to 150 Hz on the beat, open half a sweep on.
    try testing.expect(try heldGain(.sweep, 2000, 0) < 0.02);
    try testing.expectApproxEqAbs(@as(f32, 1), try heldGain(.sweep, 2000, 0.5), 0.05);
}

test "a gate cuts the second half of each step, from the beat" {
    const gpa = testing.allocator;
    var r: Run = try .init(gpa);
    defer r.deinit(gpa);
    r.set(.gate, true, 1, 0.25);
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

test "a pan turns the left down, then the right" {
    const gpa = testing.allocator;
    var r: Run = try .init(gpa);
    defer r.deinit(gpa);
    r.set(.pan, true, 1, 2);
    const x = try gpa.alloc(V2, 2 * 44100);
    defer gpa.free(x);
    const y = try gpa.alloc(V2, x.len);
    defer gpa.free(y);
    @memset(x, @splat(0.5));
    _ = r.run(x, y);
    // Two beats a swing: a quarter of it (11025) all right, three quarters all left.
    try testing.expectApproxEqAbs(@as(f32, 0), y[44100 + 11025][0], 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 0.5), y[44100 + 11025][1], 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 0), y[44100 + 33075][1], 1e-3);
}

/// Frames marked by their own number, a little apart, both sides.
fn ramp(x: []V2) void {
    for (x, 0..) |*v, i| v.* = @splat(@as(f32, @floatFromInt(i)) * 1e-6);
}

test "a roll repeats from the beat before it went on" {
    const gpa = testing.allocator;
    var r: Run = try .init(gpa);
    defer r.deinit(gpa);
    const x = try gpa.alloc(V2, 3 * 44100);
    defer gpa.free(x);
    const y = try gpa.alloc(V2, x.len);
    defer gpa.free(y);
    ramp(x);
    // Beat 1 at frame 22050; on a quarter beat later: a quarter beat
    // (5513 frames) from 22050 on.
    _ = r.run(x[0 .. 22050 + 5376], y[0 .. 22050 + 5376]);
    r.set(.roll, true, 1, 0.25);
    _ = r.run(x[22050 + 5376 ..], y[22050 + 5376 ..]);
    const len = 5513;
    for (4..10) |rep| for ([_]usize{ 100, 2000, 5400 }) |j| {
        try testing.expectApproxEqAbs(x[22050 + j][0], y[22050 + rep * len + j][0], 1e-6);
    };
    // Off: the deck as it is, soon.
    r.set(.roll, false, 1, 0.25);
    _ = r.run(x, y);
    try testing.expect(!r.chain.live[@intFromEnum(Kind.roll)]);
}

test "a roll of 3/4 of a beat repeats from the beat it went on just after" {
    const gpa = testing.allocator;
    var r: Run = try .init(gpa);
    defer r.deinit(gpa);
    const x = try gpa.alloc(V2, 4 * 44100);
    defer gpa.free(x);
    const y = try gpa.alloc(V2, x.len);
    defer gpa.free(y);
    ramp(x);
    // Beat 2 at frame 44100, on 256 frames later: 3/4 of a beat (16538
    // frames) from 44100 on, not from the last multiple of 3/4 (beat 1.5).
    _ = r.run(x[0 .. 44100 + 256], y[0 .. 44100 + 256]);
    r.set(.roll, true, 1, 0.75);
    _ = r.run(x[44100 + 256 ..], y[44100 + 256 ..]);
    const len = 16538;
    for (3..7) |rep| for ([_]usize{ 100, 8000, 16400 }) |j| {
        try testing.expectApproxEqAbs(x[44100 + j][0], y[44100 + rep * len + j][0], 1e-6);
    };
}

test "a reverse plays each beat the one before backwards" {
    const gpa = testing.allocator;
    var r: Run = try .init(gpa);
    defer r.deinit(gpa);
    const x = try gpa.alloc(V2, 4 * 44100);
    defer gpa.free(x);
    const y = try gpa.alloc(V2, x.len);
    defer gpa.free(y);
    ramp(x);
    _ = r.run(x[0..30000], y[0..30000]);
    r.set(.reverse, true, 1, 1);
    _ = r.run(x[30000..], y[30000..]);
    // Beats 3 and 4 (from 66150 and 88200) play beats 2 and 3 backwards.
    for ([_]usize{ 66150, 88200, 110250 }) |s| for ([_]usize{ 100, 11000, 21900 }) |q| {
        try testing.expectApproxEqAbs(x[s - 1 - q][0], y[s + q][0], 1e-6);
    };
}

test "a brake slows to a stop over its beats" {
    const gpa = testing.allocator;
    var r: Run = try .init(gpa);
    defer r.deinit(gpa);
    const x = try gpa.alloc(V2, 2 * 44100);
    defer gpa.free(x);
    const y = try gpa.alloc(V2, x.len);
    defer gpa.free(y);
    sine(x, 440, 0.5);
    _ = r.run(x[0..4096], y[0..4096]);
    // One beat: half a second to a stop.
    r.set(.brake, true, 1, 1);
    _ = r.run(x[4096..], y[4096..]);
    const tenth = 4410;
    var last: f32 = 1000;
    for (0..4) |k| {
        const hz = pitchOf(y[4096 + 1024 + k * tenth ..][0..tenth]);
        try testing.expect(hz < last);
        last = hz;
    }
    try testing.expect(last < 200);
    for (y[4096 + 22050 + 512 ..]) |v| try testing.expect(@abs(v[0]) < 1e-6);
}

test "a spiral's repeats climb a tone each" {
    const gpa = testing.allocator;
    // A burst of 440 Hz; a half-beat spiral, each repeat two semitones up.
    var r: Run = try .init(gpa);
    defer r.deinit(gpa);
    r.set(.spiral, true, 1, 0.5);
    const z = try gpa.alloc(V2, 3 * 44100);
    defer gpa.free(z);
    const w = try gpa.alloc(V2, z.len);
    defer gpa.free(w);
    @memset(z, @splat(0));
    sine(z[2048..][0..8192], 440, 0.5);
    _ = r.run(z, w);
    // The wet repeats alone: the deck is silent then.
    const one = peakHz(w[2048 + 11025 + 1500 ..][0..4096], 300, 1000);
    const three = peakHz(w[2048 + 3 * 11025 + 1500 ..][0..4096], 300, 1000);
    try testing.expectApproxEqRel(@as(f32, 440), one, 0.03);
    try testing.expectApproxEqRel(@as(f32, 440 * std.math.pow(f32, 2, 4.0 / 12.0)), three, 0.03);
}

test "a crush keeps few levels, a drive keeps the level" {
    const gpa = testing.allocator;
    const x = try gpa.alloc(V2, 44100);
    defer gpa.free(x);
    const y = try gpa.alloc(V2, x.len);
    defer gpa.free(y);
    sine(x, 100, 0.5);
    {
        var r: Run = try .init(gpa);
        defer r.deinit(gpa);
        r.set(.crush, true, 1, 1);
        _ = r.run(x, y);
        // 4 bits: steps of 1/8.
        for (y[8192..]) |v| try testing.expectApproxEqAbs(@round(v[0] * 8), v[0] * 8, 1e-4);
    }
    var r: Run = try .init(gpa);
    defer r.deinit(gpa);
    r.set(.drive, true, 1, 1);
    _ = r.run(x, y);
    const ratio = rms(y[8192..], 0) / rms(x[8192..], 0);
    try testing.expect(ratio > 0.4 and ratio < 1.6);
    for (y) |v| try testing.expect(@abs(v[0]) <= 1);
}

test "a noise rises over its beats" {
    const gpa = testing.allocator;
    var r: Run = try .init(gpa);
    defer r.deinit(gpa);
    r.set(.noise, true, 1, 2);
    const x = try gpa.alloc(V2, 2 * 44100);
    defer gpa.free(x);
    const y = try gpa.alloc(V2, x.len);
    defer gpa.free(y);
    @memset(x, @splat(0));
    _ = r.run(x, y);
    // Louder at the top than early on, left and right apart.
    const early = rms(y[4096..][0..4096], 0);
    const top = rms(y[48000..][0..4096], 0);
    try testing.expect(early > 0.005 and top > 2 * early);
    var lr: f64 = 0;
    for (y[48000..][0..4096]) |v| lr += @as(f64, v[0]) * v[1];
    try testing.expect(@abs(lr / 4096) < 0.1 * top * top);
}

test "every effect, once off, passes the deck as it is" {
    const gpa = testing.allocator;
    var r: Run = try .init(gpa);
    defer r.deinit(gpa);
    const x = try gpa.alloc(V2, 8192);
    defer gpa.free(x);
    const y = try gpa.alloc(V2, x.len);
    defer gpa.free(y);
    const quiet = try gpa.alloc(V2, 30 * 44100);
    defer gpa.free(quiet);
    const out = try gpa.alloc(V2, quiet.len);
    defer gpa.free(out);
    @memset(quiet, @splat(0));
    for (x, 0..) |*v, i| v.* = @splat(@sin(@as(f32, @floatFromInt(i)) * 0.01));
    try testing.expect(!r.run(x, y));
    for (0..kinds) |i| {
        const k: Kind = @enumFromInt(i);
        if (k == .pitch) continue;
        errdefer std.debug.print("{t}\n", .{k});
        r.ctl[i].on = true;
        try testing.expect(r.run(x, y));
        r.ctl[i].on = false;
        _ = r.run(quiet, out);
        try testing.expect(!r.run(x, y));
        for (x, y) |a, b| try testing.expectEqual(a, b);
    }
}

test "all effects at once on loud noise stay finite and bounded" {
    const gpa = testing.allocator;
    var r: Run = try .init(gpa);
    defer r.deinit(gpa);
    for (&r.ctl) |*c| c.on = true;
    for ([_]Kind{ .echo, .ping, .dub, .spiral, .reverb }) |k| r.ctl[@intFromEnum(k)].amount = 1;
    const x = try gpa.alloc(V2, 10 * 44100);
    defer gpa.free(x);
    const y = try gpa.alloc(V2, x.len);
    defer gpa.free(y);
    var seed: u32 = 1;
    for (x) |*v| {
        seed = seed *% 1664525 +% 1013904223;
        v.* = @splat(@as(f32, @floatFromInt(@as(i32, @bitCast(seed)))) / 2147483648.0);
    }
    _ = r.run(x, y);
    for (y) |v| {
        try testing.expect(std.math.isFinite(v[0]) and std.math.isFinite(v[1]));
        try testing.expect(@abs(v[0]) < 30 and @abs(v[1]) < 30);
    }
}
