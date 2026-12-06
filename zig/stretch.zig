//! Time-stretch and pitch-shift: Signalsmith Stretch 1.4.0 and the parts of
//! Signalsmith Linear 0.6.4's STFT it uses, ported for two channels without
//! the formant controls, on PFFFT. `restart` and `lead` line the output up
//! with a playhead, which is how the engine drives it.
//!
//! Copyright (c) 2022 Geraint Luff / Signalsmith Audio Ltd. (Stretch),
//! (c) 2025 Signalsmith Audio (Linear). MIT License:
//!
//! Permission is hereby granted, free of charge, to any person obtaining a
//! copy of this software and associated documentation files (the
//! "Software"), to deal in the Software without restriction, including
//! without limitation the rights to use, copy, modify, merge, publish,
//! distribute, sublicense, and/or sell copies of the Software, and to permit
//! persons to whom the Software is furnished to do so, subject to the
//! following conditions:
//!
//! The above copyright notice and this permission notice shall be included
//! in all copies or substantial portions of the Software.
//!
//! THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS
//! OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
//! MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN
//! NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM,
//! DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR
//! OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE
//! USE OR OTHER DEALINGS IN THE SOFTWARE.

const std = @import("std");
const fft = @import("fft.zig");
const C = fft.Complex;
const Allocator = std.mem.Allocator;

const channels = 2;
const noise_floor: f32 = 1e-15;
/// Time-stretch ratio beyond which phases are randomised.
const max_clean_stretch: f32 = 2;
const almost_zero: f32 = 1e-30;
const zero: C = .{ .re = 0, .im = 0 };

/// Interleaved stereo frames, silent outside `samples`.
pub const Source = struct {
    samples: []const f32,
    /// The frame of `samples` that input index 0 is.
    start: i64 = 0,
    mix: ?*const Mix = null,

    inline fn at(s: Source, i: usize, c: usize) f32 {
        const f = s.start + @as(i64, @intCast(i));
        if (f < 0 or f >= @as(i64, @intCast(s.samples.len / 2))) return 0;
        const k = 2 * @as(usize, @intCast(f)) + c;
        const m = s.mix orelse return s.samples[k];
        const g = m.gains(f);
        var y = s.samples[k] * g[0];
        inline for (m.stems, g[1..]) |x, w| y += @as(f32, @floatFromInt(x[k])) * w;
        if (m.throw) |th| if (th.tap(f)) |x| {
            const b = k - 2 * @as(usize, @intCast(x.back));
            y += s.samples[b] * th.w[0] * x.level;
            inline for (m.stems, th.w[1..]) |st, w| y += @as(f32, @floatFromInt(st[b])) * w * x.level;
        };
        return y;
    }
};

/// Stems echoing out of the source itself, so that they stretch as it does:
/// tap n (1 up) plays frames [from, from + len) again n·len frames on, at
/// `level[n]`, weighed as `w` weighs the source and each stem.
pub const Throw = struct {
    from: i64,
    len: i64,
    w: [4]f32,
    /// By tap; 0 for none.
    level: [taps + 1]f32,
    /// Frames each repeat fades in and out over.
    edge: f32,
    /// Stopped early: the frame it has faded out by, over `edge`.
    stop: i64 = std.math.maxInt(i64),

    pub const taps = 12;
    pub const Tap = struct { level: f32, back: i64 };

    pub fn init(from: i64, len: i64, w: [4]f32, fb: f32, floor: f32, edge: f32) Throw {
        var t: Throw = .{ .from = from, .len = @max(len, 1), .w = w, .level = @splat(0), .edge = @min(edge, @as(f32, @floatFromInt(@max(len, 2))) / 2) };
        var v: f32 = 1;
        for (t.level[1..]) |*x| {
            v *= fb;
            if (v < floor) break;
            x.* = v;
        }
        return t;
    }

    /// The tap heard at frame `f`, if one.
    pub inline fn tap(t: *const Throw, f: i64) ?Tap {
        const rel = f - t.from;
        if (rel < t.len) return null;
        const n = @divFloor(rel, t.len);
        if (n > taps) return null;
        const v = t.level[@intCast(n)];
        if (v == 0) return null;
        const pos = rel - n * t.len;
        if (t.from + pos < 0) return null;
        if (f >= t.stop) return null;
        const near: f32 = @floatFromInt(@min(pos, t.len - 1 - pos, t.stop - 1 - f));
        const e = if (near < t.edge) 0.5 - 0.5 * @cos(std.math.pi * (near + 0.5) / t.edge) else 1;
        return .{ .level = v * e, .back = n * t.len };
    }

    /// Fades out from frame `f`.
    pub fn stopAt(t: *Throw, f: i64) void {
        t.stop = @min(t.stop, f + @as(i64, @intFromFloat(@ceil(t.edge))));
    }

    /// The frame past its last repeat's end.
    pub fn end(t: *const Throw) i64 {
        var n: i64 = 0;
        for (t.level[1..], 1..) |v, i| if (v > 0) {
            n = @intCast(i);
        };
        return @min(t.from + (n + 1) * t.len, t.stop);
    }
};

/// Stems mixed into a source as it is read: the source times g[0], plus each
/// stem times its g. Each frame gets the gains it will be heard with: `now`
/// up to frame `head`, which plays now, then on toward `target` by
/// `log_decay` a frame, as long as the target holds.
pub const Mix = struct {
    /// Each sample times its gain, unit included.
    stems: [3][]const i16,
    now: [4]f32,
    target: [4]f32,
    head: f64,
    log_decay: f64,
    throw: ?*const Throw = null,

    inline fn gains(m: *const Mix, f: i64) [4]f32 {
        const ahead = @as(f64, @floatFromInt(f)) - m.head;
        if (ahead <= 0 or std.mem.eql(f32, &m.now, &m.target)) return m.now;
        const k: f32 = @floatCast(@exp(ahead * m.log_decay));
        var g: [4]f32 = undefined;
        for (&g, m.now, m.target) |*x, a, b| x.* = b + (a - b) * k;
        return g;
    }
};

const lanes = fft.lanes;
const V = fft.V;
const C4 = fft.C4;
const vec = fft.vec;

const Peak = struct { input: f32, output: f32 };
const MapPoint = struct { input_bin: f32, freq_grad: f32 };

pub const Stretch = struct {
    arena: std.heap.ArenaAllocator,
    fft: fft.HalfBin,

    // STFT
    block: usize,
    interval: usize,
    /// FFT size; bins = n / 2
    n: usize,
    bands: usize,
    /// The window's peak: centre of analysis and synthesis.
    offset: usize,
    window: []f32,
    /// The window in the transform's order: from its peak on, then the part
    /// before the peak, negated, ending the n samples (zeros between).
    time_window: []f32,
    /// A block of input in the transform's order (the zeros never written).
    time: []f32,
    /// A windowed block of output, in the transform's order.
    synth: []f32,
    in_buf: [channels][]f32,
    in_pos: usize = 0,
    out_buf: [channels][]f32,
    window_products: []f32,
    out_pos: usize = 0,

    input: [channels][]C,
    prev_input: [channels][]C,
    output: [channels][]C,
    input_energy: [channels][]f32,
    pred_energy: [channels][]f32,
    pred_input: [channels][]C,
    energy: []f32,
    smoothed_energy: []f32,
    peaks: []Peak,
    n_peaks: usize = 0,
    map: []MapPoint,
    map_identity: bool = false,
    /// Each bin's phase advance over one interval.
    rot: []C,
    /// Per channel, each bin's prediction against the input one step and
    /// one long step down in frequency, scaled by the time factor.
    twist: [channels][]C,
    long_twist: [channels][]C,
    /// Per bin, what the quieter channel's output is: the louder one's times
    /// this, or (when fixed) this.
    lock: []C,
    lock_fixed: []bool,

    freq_multiplier: f32 = 1,
    tonality_limit: f32 = 0.5,

    samples_since_last: usize = std.math.maxInt(usize),
    prev_input_offset: i64 = -1,
    did_seek: bool = false,
    seek_time_factor: f32 = 1,
    silence_counter: usize = 0,
    silence_first: bool = true,
    rng: std.Random.DefaultPrng,

    /// Signalsmith's default preset: 120 ms blocks every 30 ms.
    pub fn init(gpa: Allocator, sample_rate: u32) !Stretch {
        const sr: f32 = @floatFromInt(sample_rate);
        const block: usize = @intFromFloat(sr * 0.12);
        const interval: usize = @intFromFloat(sr * 0.03);
        const n = fastSizeAbove(((block + 1) / 2 + 1) / 2) * 4;
        const bands = n / 2;
        std.debug.assert(bands % lanes == 0);

        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        var s: Stretch = .{
            .arena = undefined,
            .fft = undefined,
            .block = block,
            .interval = interval,
            .n = n,
            .bands = bands,
            .offset = 0,
            .window = try a.alloc(f32, block),
            .time_window = try a.alloc(f32, n),
            .time = try a.alloc(f32, n),
            .synth = try a.alloc(f32, n),
            .in_buf = undefined,
            .out_buf = undefined,
            .window_products = try a.alloc(f32, block),
            .input = undefined,
            .prev_input = undefined,
            .output = undefined,
            .input_energy = undefined,
            .pred_energy = undefined,
            .pred_input = undefined,
            .twist = undefined,
            .long_twist = undefined,
            .energy = try a.alloc(f32, bands),
            .smoothed_energy = try a.alloc(f32, bands),
            .peaks = try a.alloc(Peak, bands / 2 + 1),
            .map = try a.alloc(MapPoint, bands),
            .rot = try a.alloc(C, bands),
            .lock = try a.alloc(C, bands),
            .lock_fixed = try a.alloc(bool, bands),
            .rng = .init(0x5eed),
        };
        for (0..channels) |c| {
            s.in_buf[c] = try a.alloc(f32, block + interval + 1);
            s.out_buf[c] = try a.alloc(f32, block);
            s.input[c] = try a.alloc(C, bands);
            s.prev_input[c] = try a.alloc(C, bands);
            s.output[c] = try a.alloc(C, bands);
            s.input_energy[c] = try a.alloc(f32, bands);
            s.pred_energy[c] = try a.alloc(f32, bands);
            s.pred_input[c] = try a.alloc(C, bands);
            s.twist[c] = try a.alloc(C, bands);
            s.long_twist[c] = try a.alloc(C, bands);
            @memset(s.pred_energy[c], 0);
            @memset(s.pred_input[c], zero);
        }
        @memset(s.map, .{ .input_bin = 0, .freq_grad = 1 });
        {
            // Upstream steps the rotation bin by bin every block; same values, once.
            const ifl: f32 = @floatFromInt(interval);
            const tau: f32 = 2 * std.math.pi;
            const f0 = s.binToFreq(0);
            const step = C.polar((s.binToFreq(1) - f0) * ifl * tau);
            var rot = C.polar(f0 * ifl * tau);
            for (s.rot) |*r| {
                r.* = rot;
                rot = rot.mul(step);
            }
        }
        s.kaiser();
        @memset(s.time, 0);
        @memset(s.time_window, 0);
        for (s.window[s.offset..], 0..) |w, i| s.time_window[i] = w;
        for (s.window[0..s.offset], n - s.offset..) |w, i| s.time_window[i] = -w;
        s.fft = try .init(gpa, n);
        s.arena = arena;
        s.reset();
        return s;
    }

    pub fn deinit(s: *Stretch, gpa: Allocator) void {
        s.fft.deinit(gpa);
        s.arena.deinit();
    }

    /// Input frames to analysis centre.
    pub fn inputLatency(s: *const Stretch) usize {
        return s.block - s.offset;
    }
    /// Synthesis centre to output.
    pub fn outputLatency(s: *const Stretch) usize {
        return s.offset;
    }
    /// How far ahead of the playhead to feed input, playing at `rate`.
    pub fn lead(s: *const Stretch, rate: f64) f64 {
        return @as(f64, @floatFromInt(s.inputLatency())) + rate * @as(f64, @floatFromInt(s.outputLatency()));
    }

    pub fn setTransposeFactor(s: *Stretch, multiplier: f32, tonality_limit: f32) void {
        s.freq_multiplier = multiplier;
        s.tonality_limit = if (tonality_limit > 0) tonality_limit / @sqrt(multiplier) else 1;
    }

    pub fn reset(s: *Stretch) void {
        s.stftReset(0.1);
        s.prev_input_offset = -1;
        for (0..channels) |c| {
            @memset(s.input[c], zero);
            @memset(s.prev_input[c], zero);
            @memset(s.output[c], zero);
            @memset(s.input_energy[c], 0);
        }
        s.silence_counter = 0;
        s.did_seek = false;
        s.samples_since_last = std.math.maxInt(usize);
    }

    /// Starts over so that the next output frame is source frame `at` played
    /// at `rate`, with the grains before it already overlapped. The pre-roll
    /// costs about four blocks. Returns the source frame to feed from next.
    pub fn restart(s: *Stretch, src: Source, at: f64, rate: f64) i64 {
        s.reset();
        const pre = s.block;
        const back = rate * @as(f64, @floatFromInt(pre - s.outputLatency()));
        const from: i64 = @intFromFloat(@round(at + @as(f64, @floatFromInt(s.inputLatency())) - back));
        const hist = s.block + s.interval;
        s.seek(.{ .samples = src.samples, .mix = src.mix, .start = from - @as(i64, @intCast(hist)) }, hist, rate);
        const n_in: usize = @intFromFloat(@round(rate * @as(f64, @floatFromInt(pre))));
        s.process(.{ .samples = src.samples, .mix = src.mix, .start = from }, n_in, null, pre);
        return from + @as(i64, @intCast(n_in));
    }

    /// Moves the input to the end of `src[0..in_frames]` (its last
    /// block + interval frames), keeping the output.
    pub fn seek(s: *Stretch, src: Source, in_frames: usize, rate: f64) void {
        const len = s.block + s.interval;
        const start = in_frames -| len;
        const pad = len + start - in_frames;
        var total: f32 = 0;
        for (0..channels) |c| {
            for (start..in_frames) |i| {
                const v = src.at(i, c);
                total += v * v;
            }
            var at = s.in_pos;
            for (0..len) |k| {
                s.in_buf[c][at] = if (k < pad) 0 else src.at(start + k - pad, c);
                at += 1;
                if (at == s.in_buf[c].len) at = 0;
            }
        }
        s.in_pos = (s.in_pos + len) % s.in_buf[0].len;
        if (total >= noise_floor) {
            s.silence_counter = 0;
            s.silence_first = true;
        }
        s.did_seek = true;
        const fi: f64 = @floatFromInt(s.interval);
        s.seek_time_factor = if (rate * fi > 1) @floatCast(1 / rate) else @floatCast(fi);
    }

    /// `in_frames` of `src` stretched to `out_frames` of interleaved stereo
    /// `out` (dropped if null).
    pub fn process(s: *Stretch, src: Source, in_frames: usize, out: ?[]f32, out_frames: usize) void {
        if (out) |o| std.debug.assert(o.len >= 2 * out_frames);
        var copied: usize = 0;

        var total: f32 = 0;
        for (0..channels) |c| for (0..in_frames) |i| {
            const v = src.at(i, c);
            total += v * v;
        };
        if (total < noise_floor) {
            if (s.silence_counter >= 2 * s.block) {
                if (s.silence_first) {
                    s.silence_first = false;
                    s.samples_since_last = std.math.maxInt(usize);
                    for (0..channels) |c| {
                        @memset(s.input[c], zero);
                        @memset(s.prev_input[c], zero);
                        @memset(s.output[c], zero);
                        @memset(s.input_energy[c], 0);
                    }
                }
                if (out) |o| for (0..out_frames) |i| for (0..channels) |c| {
                    o[2 * i + c] = if (in_frames > 0) src.at(i % in_frames, c) else 0;
                };
                s.copyInput(src, in_frames, &copied);
                return;
            }
            s.silence_counter += in_frames;
        } else {
            s.silence_counter = 0;
            s.silence_first = true;
        }

        for (0..out_frames) |j| {
            if (s.samples_since_last >= s.interval) {
                s.samples_since_last = 0;
                const pos = @round(@as(f32, @floatFromInt(j)) * @as(f32, @floatFromInt(in_frames)) / @as(f32, @floatFromInt(out_frames)));
                const input_offset: i64 = @intFromFloat(pos);
                const input_interval = input_offset - s.prev_input_offset;
                s.prev_input_offset = input_offset;
                s.copyInput(src, @intCast(input_offset), &copied);

                const new_spectrum = s.did_seek or input_interval > 0;
                const interval: i64 = @intCast(s.interval);
                const time_factor: f32 = if (s.did_seek) s.seek_time_factor else @as(f32, @floatFromInt(s.interval)) / @as(f32, @floatFromInt(@max(1, input_interval)));
                if (new_spectrum) {
                    // The previous input must lie one interval back, give or take a frame.
                    if (s.did_seek or @abs(input_interval - interval) > 1) {
                        for (0..channels) |c| s.analyse(c, s.interval, s.prev_input[c]);
                    }
                    for (0..channels) |c| s.analyse(c, 0, s.input[c]);
                }
                s.did_seek = false;
                s.processSpectrum(new_spectrum, time_factor);
                s.synthesise();
            }
            s.samples_since_last += 1;
            for (0..channels) |c| {
                if (out) |o| o[2 * j + c] = s.out_buf[c][s.out_pos] / s.window_products[s.out_pos];
                s.out_buf[c][s.out_pos] = 0;
            }
            s.window_products[s.out_pos] = almost_zero;
            s.out_pos += 1;
            if (s.out_pos == s.block) s.out_pos = 0;
        }
        s.copyInput(src, in_frames, &copied);
        s.prev_input_offset -= @intCast(in_frames);
    }

    fn copyInput(s: *Stretch, src: Source, to: usize, copied: *usize) void {
        const length = @min(s.block + s.interval, to - copied.*);
        const from = to - length;
        const len = s.in_buf[0].len;
        for (0..channels) |c| {
            var at = s.in_pos;
            for (0..length) |i| {
                s.in_buf[c][at] = src.at(from + i, c);
                at += 1;
                if (at == len) at = 0;
            }
        }
        s.in_pos = (s.in_pos + length) % len;
        copied.* = to;
    }

    fn processSpectrum(s: *Stretch, new_spectrum: bool, time_factor_in: f32) void {
        const bands = s.bands;
        const smoothing_bins = @as(f32, @floatFromInt(s.n)) / @as(f32, @floatFromInt(s.interval));
        const long_step: usize = @intFromFloat(@round(smoothing_bins));
        const time_factor = @max(time_factor_in, 1 / max_clean_stretch);
        const random = time_factor > max_clean_stretch;
        const lo = max_clean_stretch * 2 - time_factor;
        const rand = s.rng.random();

        if (s.freq_multiplier == 1) {
            if (!s.map_identity) for (s.map, 0..) |*m, b| {
                m.* = .{ .input_bin = @floatFromInt(b), .freq_grad = 1 };
            };
            s.map_identity = true;
            if (new_spectrum) s.predictIdentity(true) else s.predictIdentity(false);
        } else {
            if (new_spectrum) for (0..channels) |c| for (s.output[c], s.prev_input[c], s.rot) |*o, *p, r| {
                o.* = o.mul(r);
                p.* = p.mul(r);
            };
            s.smoothEnergy(smoothing_bins);
            s.findPeaks();
            s.updateOutputMap();
            s.map_identity = false;
        }

        // Preliminary prediction from each bin's own phase advance.
        if (!s.map_identity) for (0..channels) |c| for (0..bands) |b| {
            const mp = s.map[b];
            const low_f = @floor(mp.input_bin);
            const low: i64 = @intFromFloat(low_f);
            const frac = mp.input_bin - low_f;
            const prev_energy = s.pred_energy[c][b];
            const e = s.fracEnergy(c, low, frac) * @max(0, mp.freq_grad);
            s.pred_energy[c][b] = e;
            const in = fracAt(s.input[c], low, frac);
            s.pred_input[c][b] = in;
            const twist = C.mulConj(in, fracAt(s.prev_input[c], low, frac));
            s.output[c][b] = s.output[c][b].mul(twist).scale(1 / (@max(prev_energy, e) + noise_floor));
        };

        // Re-predict the loudest channel from its neighbouring bins, and lock the other to it.
        const long_f: f32 = @floatFromInt(long_step);
        if (!random) {
            // Ahead of the chain: the twists, and how the quieter channel locks
            // to the louder. An output's magnitude is sqrt(energy) whatever its
            // phase, so the locked channel's gain is known before the phase.
            for (0..channels) |c| {
                s.twists(c, time_factor, s.twist[c]);
                s.twists(c, long_f * time_factor, s.long_twist[c]);
            }
            s.locks();
            // The chain: each bin's phase needs the bin below's output, which
            // is p·g (or p·g·lock for the other channel).
            var p = zero;
            var g: f32 = 0;
            var prev_m: usize = 0;
            for (0..bands) |b| {
                const m = s.louder(b);
                const out = s.output[m];
                const t = s.twist[m];
                const lt = s.long_twist[m];
                var phase = zero;
                if (b >= long_step) phase = phase.add(out[b - long_step].mul(lt[b]));
                if (b + 1 < bands) phase = phase.add(out[b + 1].mulConj(t[b + 1]));
                if (b + long_step < bands) phase = phase.add(out[b + long_step].mulConj(lt[b + long_step]));
                if (b > 0) {
                    const locked = s.lock[b - 1].mul(t[b]);
                    if (m != prev_m and s.lock_fixed[b - 1]) {
                        phase = phase.add(locked);
                    } else {
                        const same = m == prev_m;
                        const k: C = .{ .re = if (same) t[b].re else locked.re, .im = if (same) t[b].im else locked.im };
                        phase = phase.add(p.mul(k).scale(g));
                    }
                }
                const in = s.pred_input[m][b];
                var pn = phase.norm();
                p = phase;
                if (pn <= noise_floor) {
                    p = in;
                    pn = in.norm() + noise_floor;
                }
                g = @sqrt(s.pred_energy[m][b] / pn);
                const o = p.scale(g);
                out[b] = o;
                s.output[1 - m][b] = if (s.lock_fixed[b]) s.lock[b] else o.mul(s.lock[b]);
                prev_m = m;
            }
        } else for (0..bands) |b| {
            // Upstream's loop, drawing a time factor for each step.
            const mc = s.louder(b);
            const in = s.pred_input[mc][b];
            const out = s.output[mc];
            const input = s.input[mc];
            var phase = zero;
            const mp = s.map[b];
            if (b > 0) {
                const tf = lo + rand.float(f32) * (time_factor - lo);
                phase = phase.add(out[b - 1].mul(in.mulConj(fracAtF(input, mp.input_bin - tf))));
                if (b >= long_step) {
                    phase = phase.add(out[b - long_step].mul(in.mulConj(fracAtF(input, mp.input_bin - long_f * tf))));
                }
            }
            if (b < bands - 1) {
                const tf = lo + rand.float(f32) * (time_factor - lo);
                const up = C.mulConj(s.pred_input[mc][b + 1], fracAtF(input, s.map[b + 1].input_bin - tf));
                phase = phase.add(out[b + 1].mulConj(up));
                if (b + long_step < bands) {
                    const lu = C.mulConj(s.pred_input[mc][b + long_step], fracAtF(input, s.map[b + long_step].input_bin - long_f * tf));
                    phase = phase.add(out[b + long_step].mulConj(lu));
                }
            }
            out[b] = makeOutput(s.pred_energy[mc][b], in, phase);
            const oc = 1 - mc;
            const twist = C.mulConj(s.pred_input[oc][b], in);
            s.output[oc][b] = makeOutput(s.pred_energy[oc][b], s.pred_input[oc][b], out[b].mul(twist));
        }

        if (new_spectrum) for (0..channels) |c| @memcpy(s.prev_input[c], s.input[c]);
    }

    /// Rotation, energy and the preliminary prediction in one pass, for the
    /// identity map: the general steps with whole bins and unit gradient, to
    /// the bit.
    fn predictIdentity(s: *Stretch, comptime rotate: bool) void {
        for (0..channels) |c| {
            var b: usize = 0;
            while (b < s.bands) : (b += lanes) {
                var out = C4.load(s.output[c], b);
                var prev = C4.load(s.prev_input[c], b);
                if (rotate) {
                    // The rotated previous input is only read here; it is replaced after the block.
                    const r = C4.load(s.rot, b);
                    out = out.mul(r);
                    prev = prev.mul(r);
                }
                const in = C4.load(s.input[c], b);
                const e = in.norm();
                const prev_energy = vec(s.pred_energy[c], b);
                s.input_energy[c][b..][0..lanes].* = e;
                s.pred_energy[c][b..][0..lanes].* = e;
                in.store(s.pred_input[c], b);
                const k = @as(V, @splat(1)) / (@max(prev_energy, e) + @as(V, @splat(noise_floor)));
                out.mul(in.mulConj(prev)).scale(k).store(s.output[c], b);
            }
        }
    }

    /// How the quieter channel's output follows the louder one's, per bin.
    fn locks(s: *Stretch) void {
        var b: usize = 0;
        while (b < s.bands) : (b += lanes) {
            const e0 = vec(s.pred_energy[0], b);
            const e1 = vec(s.pred_energy[1], b);
            const one = e1 > e0;
            const p0 = C4.load(s.pred_input[0], b);
            const p1 = C4.load(s.pred_input[1], b);
            const quiet = C4.select(one, p0, p1);
            const twist = quiet.mulConj(C4.select(one, p1, p0));
            const pn = @select(f32, one, e1, e0) * twist.norm();
            const fixed = pn <= @as(V, @splat(noise_floor));
            s.lock_fixed[b..][0..lanes].* = fixed;
            const g = @sqrt(@select(f32, one, e0, e1) / @select(f32, fixed, quiet.norm() + @as(V, @splat(noise_floor)), pn));
            C4.select(fixed, quiet, twist).scale(g).store(s.lock, b);
        }
    }

    /// Each bin's prediction against the input `shift` bins below it, for
    /// channel `c`. With the identity map, bin b interpolates input b - k and
    /// b - k + 1 for a fixed k, so the loop reads straight through.
    fn twists(s: *Stretch, c: usize, shift: f32, dst: []C) void {
        const in = s.input[c];
        const pred = s.pred_input[c];
        if (!s.map_identity) {
            for (s.map, pred, dst) |mp, p, *d| d.* = p.mulConj(fracAtF(in, mp.input_bin - shift));
            return;
        }
        const kf = @ceil(shift);
        const k: usize = @intFromFloat(kf);
        const lo = @min(k, s.bands);
        const end = @max(lo, @min(s.bands, s.bands + k - 1));
        for (0..lo) |b| dst[b] = pred[b].mulConj(fracAtF(in, @as(f32, @floatFromInt(b)) - shift));
        // Upstream's arithmetic: b - shift rounded to f32. Rounding up onto the
        // next whole bin makes that bin the value.
        var b = lo;
        while (b + lanes <= end) : (b += lanes) {
            const bf = @as(V, @splat(@floatFromInt(b))) + std.simd.iota(f32, lanes);
            const frac = (bf - @as(V, @splat(shift))) - (bf - @as(V, @splat(kf)));
            const a = C4.load(in, b - k);
            const n = C4.load(in, b - k + 1);
            const v = C4.select(frac == @as(V, @splat(1)), n, a.add(n.sub(a).scale(frac)));
            C4.load(pred, b).mulConj(v).store(dst, b);
        }
        while (b < end) : (b += 1) {
            const bf: f32 = @floatFromInt(b);
            const frac = (bf - shift) - (bf - kf);
            const a = in[b - k];
            const n = in[b - k + 1];
            dst[b] = pred[b].mulConj(if (frac == 1) n else a.add(n.sub(a).scale(frac)));
        }
        for (end..s.bands) |i| dst[i] = pred[i].mulConj(fracAtF(in, @as(f32, @floatFromInt(i)) - shift));
    }

    inline fn louder(s: *const Stretch, b: usize) usize {
        return if (s.pred_energy[1][b] > s.pred_energy[0][b]) 1 else 0;
    }

    fn makeOutput(energy: f32, input: C, phase: C) C {
        var p = phase;
        var pn = phase.norm();
        if (pn <= noise_floor) {
            p = input;
            pn = input.norm() + noise_floor;
        }
        return p.scale(@sqrt(energy / pn));
    }

    fn fracEnergy(s: *const Stretch, c: usize, low: i64, frac: f32) f32 {
        const e = s.input_energy[c];
        const a = if (low >= 0 and low < e.len) e[@intCast(low)] else 0;
        const h = low + 1;
        const b = if (h >= 0 and h < e.len) e[@intCast(h)] else 0;
        return a + (b - a) * frac;
    }

    inline fn fracAt(x: []const C, low: i64, frac: f32) C {
        const a = if (low >= 0 and low < x.len) x[@intCast(low)] else zero;
        const h = low + 1;
        const b = if (h >= 0 and h < x.len) x[@intCast(h)] else zero;
        return a.add(b.sub(a).scale(frac));
    }

    inline fn fracAtF(x: []const C, index: f32) C {
        const low_f = @floor(index);
        return fracAt(x, @intFromFloat(low_f), index - low_f);
    }

    /// Energy across channels, and a smoothed copy to find peaks against.
    fn smoothEnergy(s: *Stretch, smoothing_bins: f32) void {
        const slew = 1 / (1 + smoothing_bins * 0.5);
        @memset(s.energy, 0);
        for (0..channels) |c| for (s.input[c], s.input_energy[c], s.energy) |x, *ie, *e| {
            const v = x.norm();
            ie.* = v;
            e.* += v;
        };
        @memcpy(s.smoothed_energy, s.energy);
        var e: f32 = 0;
        for (0..2) |_| {
            var b = s.bands;
            while (b > 0) {
                b -= 1;
                e += (s.smoothed_energy[b] - e) * slew;
                s.smoothed_energy[b] = e;
            }
            for (s.smoothed_energy) |*v| {
                e += (v.* - e) * slew;
                v.* = e;
            }
        }
    }

    fn mapFreq(s: *const Stretch, freq: f32) f32 {
        if (freq > s.tonality_limit) return freq + (s.freq_multiplier - 1) * s.tonality_limit;
        return freq * s.freq_multiplier;
    }

    fn findPeaks(s: *Stretch) void {
        s.n_peaks = 0;
        var start: usize = 0;
        while (start < s.bands) : (start += 1) {
            if (s.energy[start] > s.smoothed_energy[start]) {
                var end = start;
                var band_sum: f32 = 0;
                var energy_sum: f32 = 0;
                while (end < s.bands and s.energy[end] > s.smoothed_energy[end]) : (end += 1) {
                    band_sum += @as(f32, @floatFromInt(end)) * s.energy[end];
                    energy_sum += s.energy[end];
                }
                const avg = band_sum / energy_sum;
                s.peaks[s.n_peaks] = .{ .input = avg, .output = s.freqToBin(s.mapFreq(s.binToFreq(avg))) };
                s.n_peaks += 1;
                start = end;
            }
        }
    }

    fn updateOutputMap(s: *Stretch) void {
        const bands: i64 = @intCast(s.bands);
        const peaks = s.peaks[0..s.n_peaks];
        if (peaks.len == 0) {
            for (s.map, 0..) |*m, b| m.* = .{ .input_bin = @floatFromInt(b), .freq_grad = 1 };
            return;
        }
        const bottom = peaks[0].input - peaks[0].output;
        var b: i64 = 0;
        while (b < @min(bands, ceilInt(peaks[0].output))) : (b += 1) {
            s.map[@intCast(b)] = .{ .input_bin = @as(f32, @floatFromInt(b)) + bottom, .freq_grad = 1 };
        }
        for (peaks[0 .. peaks.len - 1], peaks[1..]) |prev, next| {
            const range_scale = 1 / (next.output - prev.output);
            const out_offset = prev.input - prev.output;
            const out_scale = next.input - next.output - prev.input + prev.output;
            const grad_scale = out_scale * range_scale;
            b = @max(0, ceilInt(prev.output));
            while (b < @min(bands, ceilInt(next.output))) : (b += 1) {
                const bf: f32 = @floatFromInt(b);
                const r = (bf - prev.output) * range_scale;
                const h = r * r * (3 - 2 * r);
                const grad_h = 6 * r * (1 - r);
                s.map[@intCast(b)] = .{ .input_bin = bf + out_offset + h * out_scale, .freq_grad = 1 + grad_h * grad_scale };
            }
        }
        const last = peaks[peaks.len - 1];
        const top = last.input - last.output;
        b = @max(0, @as(i64, @intFromFloat(@max(last.output, -1e9))));
        while (b < bands) : (b += 1) {
            s.map[@intCast(b)] = .{ .input_bin = @as(f32, @floatFromInt(b)) + top, .freq_grad = 1 };
        }
    }

    fn ceilInt(x: f32) i64 {
        return @intFromFloat(std.math.clamp(@ceil(x), -1e9, 1e9));
    }

    fn binToFreq(s: *const Stretch, b: f32) f32 {
        return (b + 0.5) / @as(f32, @floatFromInt(s.n));
    }
    fn freqToBin(s: *const Stretch, f: f32) f32 {
        return f * @as(f32, @floatFromInt(s.n)) - 0.5;
    }

    // STFT

    /// Kaiser synthesis window, bandwidth from the block/interval ratio,
    /// normalised for perfect reconstruction; the analysis window is the same.
    fn kaiser(s: *Stretch) void {
        var bw = @as(f64, @floatFromInt(s.block)) / @as(f64, @floatFromInt(s.interval));
        bw = bw + 8 / ((bw + 3) * (bw + 3)) + 0.25 * @max(3 - bw, 0);
        bw = @max(bw, 2);
        const beta = @sqrt(bw * bw * 0.25 - 1) * std.math.pi;
        const inv_b0 = 1 / bessel0(beta);
        const inv_size = 1.0 / @as(f64, @floatFromInt(s.block));
        const odd: f64 = if (s.block & 1 == 1) 1 else 0;
        for (s.window, 0..) |*w, i| {
            const r = (2 * @as(f64, @floatFromInt(i)) + odd) * inv_size - 1;
            w.* = @floatCast(bessel0(beta * @sqrt(1 - r * r)) * inv_b0);
        }
        for (0..s.interval) |i| {
            var sum2: f64 = 0;
            var k = i;
            while (k < s.block) : (k += s.interval) sum2 += s.window[k] * s.window[k];
            const factor = 1 / @sqrt(sum2);
            k = i;
            while (k < s.block) : (k += s.interval) s.window[k] = @floatCast(s.window[k] * factor);
        }
        s.offset = s.block / 2;
        for (s.window, 0..) |w, i| {
            if (w > s.window[s.offset]) s.offset = i;
        }
    }

    fn bessel0(x: f64) f64 {
        var result: f64 = 0;
        var term: f64 = 1;
        var m: f64 = 0;
        while (term > 1e-4) {
            result += term;
            m += 1;
            term *= (x * x) / (4 * m * m);
        }
        return result;
    }

    fn stftReset(s: *Stretch, product_weight: f32) void {
        s.in_pos = s.block;
        s.out_pos = 0;
        for (0..channels) |c| {
            @memset(s.in_buf[c], 0);
            @memset(s.out_buf[c], 0);
        }
        @memset(s.window_products, 0);
        s.addWindowProduct();
        // As if blocks had been synthesised all along.
        var j = s.block;
        while (j > s.interval) {
            j -= 1;
            s.window_products[j - s.interval] += s.window_products[j];
        }
        for (s.window_products) |*v| v.* = v.* * product_weight + almost_zero;
        for (0..s.interval) |_| {
            for (0..channels) |c| s.out_buf[c][s.out_pos] = 0;
            s.window_products[s.out_pos] = almost_zero;
            s.out_pos = (s.out_pos + 1) % s.block;
        }
    }

    fn addWindowProduct(s: *Stretch) void {
        const scaling: f32 = @floatFromInt(s.n);
        const wp = s.window_products;
        const first = s.block - s.out_pos;
        for (wp[s.out_pos..], s.window[0..first]) |*p, w| p.* += w * w * scaling;
        for (wp[0..s.out_pos], s.window[first..]) |*p, w| p.* += w * w * scaling;
    }

    /// The block ending `past` frames before the newest input, centred on
    /// the window's peak.
    fn analyse(s: *Stretch, c: usize, past: usize, dst: []C) void {
        const buf = s.in_buf[c];
        const from = (2 * buf.len + s.in_pos - s.block - past) % buf.len;
        ringRead(s.time[0 .. s.block - s.offset], buf, (from + s.offset) % buf.len);
        ringRead(s.time[s.n - s.offset ..], buf, from);
        s.fft.forward(s.time, s.time_window, dst);
    }

    fn synthesise(s: *Stretch) void {
        s.addWindowProduct();
        for (0..channels) |c| {
            s.fft.inverse(s.output[c], s.time_window, s.synth);
            ringAdd(s.out_buf[c], s.out_pos, s.synth[s.n - s.offset ..]);
            ringAdd(s.out_buf[c], (s.out_pos + s.offset) % s.block, s.synth[0 .. s.block - s.offset]);
        }
    }
};

fn ringRead(dst: []f32, ring: []const f32, from: usize) void {
    const first = @min(dst.len, ring.len - from);
    @memcpy(dst[0..first], ring[from..][0..first]);
    @memcpy(dst[first..], ring[0 .. dst.len - first]);
}

fn ringAdd(ring: []f32, at: usize, src: []const f32) void {
    const first = @min(src.len, ring.len - at);
    for (ring[at..][0..first], src[0..first]) |*o, v| o.* += v;
    for (ring[0 .. src.len - first], src[first..]) |*o, v| o.* += v;
}

/// Signalsmith Linear's choice of FFT size: 2^k times 1-6 or 8.
fn fastSizeAbove(size: usize) usize {
    var pow2: usize = 1;
    while (pow2 < 16 and pow2 < size) pow2 *= 2;
    while (pow2 * 8 < size) pow2 *= 2;
    var multiple = (size + pow2 - 1) / pow2;
    if (multiple == 7) multiple += 1;
    return multiple * pow2;
}

const testing = std.testing;

/// Level of the fitted `hz` sinusoid (dB re amplitude 1) and of the rest
/// (dB re the sinusoid) in `y`.
fn toneAndRest(y: []const f32, hz: f64, sr: f64) [2]f64 {
    var c: f64 = 0;
    var q: f64 = 0;
    for (y, 0..) |v, i| {
        const ph = 2 * std.math.pi * hz * @as(f64, @floatFromInt(i)) / sr;
        c += v * @cos(ph);
        q += v * @sin(ph);
    }
    const n: f64 = @floatFromInt(y.len);
    c *= 2 / n;
    q *= 2 / n;
    var rest: f64 = 0;
    for (y, 0..) |v, i| {
        const ph = 2 * std.math.pi * hz * @as(f64, @floatFromInt(i)) / sr;
        const e = v - (c * @cos(ph) + q * @sin(ph));
        rest += e * e;
    }
    const amp = @sqrt(c * c + q * q);
    return .{ 20 * @log10(amp), 10 * @log10(rest / n / (amp * amp / 2)) };
}

fn sine(gpa: Allocator, frames: usize, hz: f64, sr: f64) ![]f32 {
    const x = try gpa.alloc(f32, 2 * frames);
    for (0..frames) |i| {
        const v: f32 = @floatCast(0.5 * @sin(2 * std.math.pi * hz * @as(f64, @floatFromInt(i)) / sr));
        x[2 * i] = v;
        x[2 * i + 1] = v;
    }
    return x;
}

/// Plays `src` from frame `at` at `rate` the way the engine does, in blocks
/// of 256; returns the left channel.
fn play(gpa: Allocator, s: *Stretch, src: []const f32, at: f64, rate: f64, frames: usize) ![]f32 {
    const y = try gpa.alloc(f32, frames);
    var buf: [512]f32 = undefined;
    var cursor = s.restart(.{ .samples = src }, at, rate);
    var head = at;
    var done: usize = 0;
    while (done < frames) : (done += 256) {
        head += rate * 256;
        const target: i64 = @intFromFloat(@floor(head) + @round(s.lead(rate)));
        const n_in: usize = @intCast(@max(0, target - cursor));
        s.process(.{ .samples = src, .start = cursor }, n_in, &buf, 256);
        cursor += @intCast(n_in);
        for (0..@min(256, frames - done)) |i| y[done + i] = buf[2 * i];
    }
    return y;
}

test "a tone keeps its pitch and level when played 6% fast or slow" {
    const gpa = testing.allocator;
    const sr = 44100.0;
    var s = try Stretch.init(gpa, 44100);
    defer s.deinit(gpa);
    const x = try sine(gpa, 3 * 44100, 440, sr);
    defer gpa.free(x);
    for ([_]f64{ 1.06, 0.94 }) |rate| {
        const y = try play(gpa, &s, x, 10000, rate, 44100);
        defer gpa.free(y);
        const r = toneAndRest(y, 440, sr);
        try testing.expect(@abs(r[0] - 20 * @log10(0.5)) < 0.1);
        try testing.expect(r[1] < -50);
    }
}

test "transposing moves a tone" {
    const gpa = testing.allocator;
    const sr = 44100.0;
    var s = try Stretch.init(gpa, 44100);
    defer s.deinit(gpa);
    s.setTransposeFactor(std.math.pow(f32, 2, 2.0 / 12.0), 0);
    const x = try sine(gpa, 3 * 44100, 440, sr);
    defer gpa.free(x);
    const y = try play(gpa, &s, x, 10000, 1, 44100);
    defer gpa.free(y);
    // Upstream lands 3 cents sharp: the peak's frequency is its bins' energy centroid.
    const cents = 1200 * std.math.log2(risingFreq(y, sr) / 440);
    try testing.expect(@abs(cents - 200) < 5);
    var sq: f64 = 0;
    for (y) |v| sq += v * v;
    const db = 20 * @log10(@sqrt(2 * sq / @as(f64, @floatFromInt(y.len))));
    try testing.expect(@abs(db - 20 * @log10(0.5)) < 0.5);
}

/// Frequency from the first and last rising zero crossings.
fn risingFreq(y: []const f32, sr: f64) f64 {
    var first: ?f64 = null;
    var last: f64 = 0;
    var count: f64 = 0;
    for (y[0 .. y.len - 1], y[1..], 0..) |a, b, i| {
        if (a < 0 and b >= 0) {
            const t = @as(f64, @floatFromInt(i)) + a / (a - b);
            if (first == null) first = t;
            last = t;
            count += 1;
        }
    }
    return (count - 1) / (last - first.?) * sr;
}

test "output lines up with the playhead" {
    const gpa = testing.allocator;
    var s = try Stretch.init(gpa, 44100);
    defer s.deinit(gpa);
    // A click every 0.5 s.
    const x = try gpa.alloc(f32, 2 * 10 * 44100);
    defer gpa.free(x);
    @memset(x, 0);
    var k: usize = 0;
    while (k < 10 * 44100) : (k += 22050) {
        x[2 * k] = 1;
        x[2 * k + 1] = 1;
    }
    for ([_]f64{ 1.0, 1.08, 0.92 }) |rate| {
        const at = 30000.0;
        const y = try play(gpa, &s, x, at, rate, 3 * 44100);
        defer gpa.free(y);
        // Each click should come out where the playhead passes it.
        var click: f64 = 44100;
        while (click < at + rate * 2.8 * 44100) : (click += 22050) {
            if (click < at + rate * 0.2 * 44100) continue;
            const expect = (click - at) / rate;
            const lo: usize = @intFromFloat(expect - 2000);
            var peak = lo;
            for (lo..lo + 4000) |i| {
                if (@abs(y[i]) > @abs(y[peak])) peak = i;
            }
            try testing.expect(@abs(@as(f64, @floatFromInt(peak)) - expect) < 0.001 * 44100);
        }
    }
}
