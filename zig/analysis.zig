//! Track perception: tempo and beats, key (Camelot), loudness, waveform.
//! Works on mono f32 and knows nothing of files. Loudness and waveform are
//! crates/dsp/src/lib.rs's; tempo, beats and key were rewritten and scored
//! against madmom (zig/README.md).

const std = @import("std");
const fft = @import("fft.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const note_names = [12][]const u8{ "C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B" };
const camelot_major = [12][]const u8{ "8B", "3B", "10B", "5B", "12B", "7B", "2B", "9B", "4B", "11B", "6B", "1B" };
const camelot_minor = [12][]const u8{ "5A", "12A", "7A", "2A", "9A", "4A", "11A", "6A", "1A", "8A", "3A", "10A" };

pub const KeyResult = struct {
    tonic: []const u8,
    mode: []const u8,
    camelot: []const u8,
    confidence: f32,
};

pub const WavePoint = struct { min: f32, max: f32, rms: f32 };

pub const Analysis = struct {
    sample_rate: u32,
    duration_secs: f32,
    bpm: f32,
    beat_offset_secs: f32,
    /// Whether `beats` is a constant grid at `bpm`; if not, it follows the
    /// track's drift and `bpm` is the average.
    steady: bool,
    beats: []f32,
    key: KeyResult,
    loudness_dbfs: f32,
    peak_dbfs: f32,
    waveform: []WavePoint,

    pub fn deinit(a: *Analysis, gpa: Allocator) void {
        gpa.free(a.beats);
        gpa.free(a.waveform);
    }
};

pub const Options = struct {
    waveform_buckets: usize = 6000,
    bpm_min: f32 = 60.0,
    bpm_max: f32 = 200.0,
};

pub fn analyzeInterleaved(gpa: Allocator, io: Io, interleaved: []const f32, channels: u16, sample_rate: u32, opts: Options) !Analysis {
    const ch: usize = @max(channels, 1);
    if (ch == 1) return analyzeMono(gpa, io, interleaved, sample_rate, opts);
    const mono = try gpa.alloc(f32, interleaved.len / ch);
    defer gpa.free(mono);
    for (mono, 0..) |*o, f| {
        var acc: f32 = 0;
        for (0..ch) |c| acc += interleaved[f * ch + c];
        o.* = acc / @as(f32, @floatFromInt(ch));
    }
    return analyzeMono(gpa, io, mono, sample_rate, opts);
}

pub fn analyzeMono(gpa: Allocator, io: Io, mono: []const f32, sample_rate: u32, opts: Options) !Analysis {
    const sr: f32 = @floatFromInt(sample_rate);
    const duration_secs = @as(f32, @floatFromInt(mono.len)) / sr;

    var key_task = io.async(estimateKey, .{ gpa, io, mono, sr });
    defer if (key_task.cancel(io)) |_| {} else |_| {};

    const on = try onsetEnvelope(gpa, io, mono, sr);
    defer gpa.free(on.env);
    defer gpa.free(on.body);
    const grid = try beatGrid(gpa, on, try estimateTempo(gpa, on.env, on.rate, opts.bpm_min, opts.bpm_max), duration_secs);
    errdefer gpa.free(grid.beats);

    const key = try key_task.await(io);
    const loud = loudness(mono);
    const waveform = try waveformPeaks(gpa, mono, opts.waveform_buckets);

    return .{
        .sample_rate = sample_rate,
        .duration_secs = duration_secs,
        .bpm = grid.bpm,
        .beat_offset_secs = grid.offset,
        .steady = grid.steady,
        .beats = grid.beats,
        .key = key,
        .loudness_dbfs = loud[0],
        .peak_dbfs = loud[1],
        .waveform = waveform,
    };
}

fn hann(gpa: Allocator, n: usize) ![]f32 {
    const w = try gpa.alloc(f32, n);
    for (w, 0..) |*v, i| {
        const x = std.math.pi * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n - 1));
        const s = @sin(x);
        v.* = s * s;
    }
    return w;
}

const Onsets = struct {
    env: []f32,
    /// The same below 2.5 kHz: kicks, snares and claps without the hi-hats,
    /// which often sit between the beats.
    body: []f32,
    /// Frames per second.
    rate: f64,
    /// Time of frame 0, s.
    t0: f64,
};

const onset_fft = 1024;
const onset_hop = 128;
const max_bands = 64;

/// Six bands per octave from 30 Hz to 16 kHz, those holding at least one bin.
const Bands = struct {
    /// Band b sums bins first[b] until first[b + 1].
    first: [max_bands + 1]u16 = undefined,
    n: usize = 0,
    /// The first `body` bands lie below 2.5 kHz.
    body: usize = 0,

    fn init(sr: f32) Bands {
        var bs: Bands = .{};
        var last: i32 = -1;
        for (0..onset_fft / 2 + 1) |k| {
            const f = @as(f32, @floatFromInt(k)) * sr / onset_fft;
            if (f < 30) continue;
            if (f > 16000) break;
            const b: i32 = @intFromFloat(6 * @log2(f / 30));
            if (b != last) {
                bs.first[bs.n] = @intCast(k);
                bs.n += 1;
                if (f < 2500) bs.body = bs.n;
                last = b;
            }
            bs.first[bs.n] = @intCast(k + 1);
        }
        return bs;
    }
};

/// Onset strength: positive flux of log band energies, six bands per octave
/// from 30 Hz so that a kick weighs as much as a hi-hat. Frame n is the
/// change from window n-1 to window n; its mean is removed.
fn onsetEnvelope(gpa: Allocator, io: Io, mono: []const f32, sr: f32) !Onsets {
    const t0 = @as(f64, onset_fft / 2 - onset_hop / 2) / sr;
    const rate = @as(f64, sr) / onset_hop;
    const frames = if (mono.len >= onset_fft) (mono.len - onset_fft) / onset_hop + 1 else 0;
    const env = try gpa.alloc(f32, frames);
    errdefer gpa.free(env);
    const body = try gpa.alloc(f32, frames);
    errdefer gpa.free(body);
    if (frames == 0) return .{ .env = env, .body = body, .rate = rate, .t0 = t0 };

    const bands: Bands = .init(sr);
    const window = try hann(gpa, onset_fft);
    defer gpa.free(window);
    const parts = std.math.clamp(frames / 8192, 1, 4);
    var plans: [4]fft.Real = undefined;
    var made: usize = 0;
    defer for (plans[0..made]) |*p| p.deinit(gpa);
    while (made < parts) : (made += 1) plans[made] = try fft.Real.init(gpa, onset_fft);
    {
        var g: Io.Group = .init;
        defer g.cancel(io);
        for (plans[0..parts], 0..) |*p, i| g.async(io, onsetPart, .{ p, window, mono, &bands, env, body, frames * i / parts, frames * (i + 1) / parts });
        try g.await(io);
    }
    env[0] = 0;
    body[0] = 0;
    removeMean(env);
    removeMean(body);
    return .{ .env = env, .body = body, .rate = rate, .t0 = t0 };
}

/// Frames lo..hi of the onset envelopes.
fn onsetPart(plan: *fft.Real, window: []const f32, mono: []const f32, bands: *const Bands, env: []f32, body: []f32, lo: usize, hi: usize) void {
    const V = @Vector(max_bands, f32);
    var pw: [onset_fft / 2 + 1]f32 = undefined;
    var prev: V = if (lo == 0) @splat(0) else bandLog(plan, window, mono[(lo - 1) * onset_hop ..][0..onset_fft], bands, &pw);
    const below_body = std.simd.iota(u32, max_bands) < @as(@Vector(max_bands, u32), @splat(@intCast(bands.body)));
    for (lo..hi) |i| {
        const cur = bandLog(plan, window, mono[i * onset_hop ..][0..onset_fft], bands, &pw);
        const rise = @max(cur - prev, @as(V, @splat(0)));
        env[i] = @reduce(.Add, rise);
        body[i] = @reduce(.Add, @select(f32, below_body, rise, @as(V, @splat(0))));
        prev = cur;
    }
}

/// log2(1 + g·E) of each band's energy E; unused bands are 0. The knee g
/// sits 70 dB below a full-scale sine (|X| = n/4).
fn bandLog(plan: *fft.Real, window: []const f32, frame: []const f32, bands: *const Bands, pw: *[onset_fft / 2 + 1]f32) @Vector(max_bands, f32) {
    const g: f32 = 1e7 / @as(f32, (onset_fft / 4) * (onset_fft / 4));
    plan.power(frame, window, pw);
    var e: [max_bands]f32 = @splat(0);
    for (e[0..bands.n], bands.first[0..bands.n], bands.first[1 .. bands.n + 1]) |*o, a, b| {
        var acc: f32 = 0;
        for (pw[a..b]) |v| acc += v;
        o.* = 1 + g * acc;
    }
    for (e[bands.n..]) |*o| o.* = 1;
    return fastLog2(@as(@Vector(max_bands, f32), e));
}

/// log2 for x ≥ 1, to about 1e-4.
fn fastLog2(x: anytype) @TypeOf(x) {
    const V = @TypeOf(x);
    const n = @typeInfo(V).vector.len;
    const U = @Vector(n, u32);
    const bits: U = @bitCast(x);
    const e: V = @floatFromInt(@as(@Vector(n, i32), @intCast(bits >> @splat(23))) - @as(@Vector(n, i32), @splat(127)));
    const m: V = @bitCast((bits & @as(U, @splat(0x7FFFFF))) | @as(U, @splat(0x3F800000)));
    const s = struct {
        fn c(v: f32) V {
            return @splat(v);
        }
    };
    const p = s.c(-1.7417939) + (s.c(2.8212026) + (s.c(-1.4699568) + (s.c(0.44717955) - s.c(0.056570851) * m) * m) * m) * m;
    return e + p;
}

fn removeMean(x: []f32) void {
    var sum: f64 = 0;
    for (x) |v| sum += v;
    const mean: f32 = @floatCast(sum / @as(f64, @floatFromInt(x.len)));
    for (x) |*v| v.* = @max(v.* - mean, 0);
}

/// Autocorrelation tempo: the lag whose multiples (one, two and four beats)
/// correlate best, under a log-tempo Gaussian prior around 125 bpm.
fn estimateTempo(gpa: Allocator, env: []const f32, rate: f64, bpm_min: f32, bpm_max: f32) !f64 {
    if (env.len < 16) return 0;
    const lag_min: usize = @intFromFloat(@max(@floor(60.0 * rate / bpm_max), 1.0));
    const lag_max: usize = @intFromFloat(@ceil(60.0 * rate / bpm_min));
    if (4 * (lag_max + 1) >= env.len) return 0;
    // Each lag's autocorrelation once: NaN until needed.
    const acf = try gpa.alloc(f64, 4 * (lag_max + 1) + 1);
    defer gpa.free(acf);
    @memset(acf, std.math.nan(f64));
    const Comb = struct {
        env: []const f32,
        acf: []f64,
        fn at(c: @This(), lag: usize) f64 {
            if (std.math.isNan(c.acf[lag])) c.acf[lag] = autocorr(c.env, lag);
            return c.acf[lag];
        }
        fn score(c: @This(), lag: usize) f64 {
            return c.at(lag) + 0.5 * c.at(2 * lag) + 0.25 * c.at(4 * lag);
        }
    };
    const comb: Comb = .{ .env = env, .acf = acf };

    var best_lag = lag_min;
    var best_score: f64 = -std.math.floatMax(f64);
    for (lag_min..lag_max + 1) |lag| {
        const bpm = 60.0 * rate / @as(f64, @floatFromInt(lag));
        const z = @log2(bpm / 125.0) / 0.9;
        const sc = comb.score(lag) * @exp(-0.5 * z * z);
        if (sc > best_score) {
            best_score = sc;
            best_lag = lag;
        }
    }
    var lag: f64 = @floatFromInt(best_lag);
    if (best_lag > 1) {
        const ym1 = comb.score(best_lag - 1);
        const y0 = comb.score(best_lag);
        const yp1 = comb.score(best_lag + 1);
        const den = ym1 - 2 * y0 + yp1;
        if (den < 0) lag += 0.5 * (ym1 - yp1) / den;
    }
    return 60.0 * rate / lag;
}

fn autocorr(env: []const f32, lag: usize) f64 {
    const L = 8;
    const V = @Vector(L, f32);
    const n = env.len - lag;
    var acc: V = @splat(0);
    var i: usize = 0;
    while (i + L <= n) : (i += L) acc += @as(V, env[i..][0..L].*) * @as(V, env[i + lag ..][0..L].*);
    var s: f64 = @reduce(.Add, acc);
    while (i < n) : (i += 1) s += env[i] * env[i + lag];
    return s;
}

const fold_bins = 128;

/// Where in the beat (0..1) the onsets pile up, `period` in frames.
fn fold(env: []const f32, period: f64) f64 {
    var h: [fold_bins]f64 = @splat(0);
    for (env, 0..) |e, n| {
        const ph = @mod(@as(f64, @floatFromInt(n)) / period, 1.0);
        h[@min(@as(usize, @intFromFloat(ph * fold_bins)), fold_bins - 1)] += e;
    }
    return smoothedPeak(&h).pos;
}

/// `period0` (frames per beat), within 0.6%, made the period whose fold has
/// the highest peak. Folds 8-beat windows once; a candidate tempo shifts each
/// by the phase it drifts by at the window's centre and sums them.
fn refinePeriod(gpa: Allocator, env: []const f32, period0: f64) !f64 {
    const B = fold_bins;
    const win: usize = @max(@as(usize, @intFromFloat(@round(8 * period0))), 1);
    const n_win = (env.len + win - 1) / win;
    const folds = try gpa.alloc([B]f32, n_win);
    defer gpa.free(folds);
    const centres = try gpa.alloc(f64, n_win);
    defer gpa.free(centres);
    for (folds, centres, 0..) |*f, *cb, k| {
        f.* = @splat(0);
        const lo = k * win;
        const hi = @min(lo + win, env.len);
        cb.* = @as(f64, @floatFromInt(lo + hi)) / 2 / period0;
        for (env[lo..hi], lo..) |e, n| {
            const ph = @mod(@as(f64, @floatFromInt(n)) / period0, 1.0);
            f[@min(@as(usize, @intFromFloat(ph * B)), B - 1)] += e;
        }
    }
    const beats = @as(f64, @floatFromInt(env.len)) / period0;
    // A step moves the last window by half a bin; search in 8-step strides, then step by step.
    const step = 0.5 / (beats * B);
    const span = 0.006;
    var best_d: f64 = 0;
    var best: f64 = -1;
    const coarse: usize = @intFromFloat(@ceil(span / (8 * step)));
    for (0..2 * coarse + 1) |i| {
        const d = (@as(f64, @floatFromInt(i)) - @as(f64, @floatFromInt(coarse))) * 8 * step;
        const sc = shiftedPeak(folds, centres, d);
        if (sc > best) {
            best = sc;
            best_d = d;
        }
    }
    var vals: [17]f64 = undefined;
    for (&vals, 0..) |*v, i| v.* = shiftedPeak(folds, centres, best_d + (@as(f64, @floatFromInt(i)) - 8) * step);
    const bk = std.mem.indexOfMax(f64, &vals);
    var d = best_d + (@as(f64, @floatFromInt(bk)) - 8) * step;
    if (bk > 0 and bk < 16) {
        const den = vals[bk - 1] - 2 * vals[bk] + vals[bk + 1];
        if (den < 0) d += 0.5 * (vals[bk - 1] - vals[bk + 1]) / den * step;
    }
    return period0 / (1 + d);
}

/// Peak of the smoothed sum of `folds`, each shifted by centre·d beats.
fn shiftedPeak(folds: []const [fold_bins]f32, centres: []const f64, d: f64) f64 {
    const B = fold_bins;
    var sum: [B]f64 = @splat(0);
    for (folds, centres) |f, cb| {
        const s = @mod(cb * d, 1.0) * B;
        const si: usize = @intFromFloat(@floor(s));
        const fr = s - @floor(s);
        for (f, 0..) |v, j| {
            sum[(j + si) % B] += v * (1 - fr);
            sum[(j + si + 1) % B] += v * fr;
        }
    }
    return smoothedPeak(&sum).height;
}

/// Where the triangle-smoothed fold peaks (0..1) and how high.
fn smoothedPeak(h: *const [fold_bins]f64) struct { pos: f64, height: f64 } {
    const B = fold_bins;
    // ±2 bins: about ±4 ms at 120 bpm.
    var sm: [B]f64 = undefined;
    for (&sm, 0..) |*o, i| o.* = h[(i + B - 2) % B] + 2 * h[(i + B - 1) % B] + 3 * h[i] + 2 * h[(i + 1) % B] + h[(i + 2) % B];
    const best = std.mem.indexOfMax(f64, &sm);
    const a = sm[(best + B - 1) % B];
    const b = sm[best];
    const c = sm[(best + 1) % B];
    const d = a - 2 * b + c;
    const frac: f64 = if (d < 0) 0.5 * (a - c) / d else 0;
    return .{ .pos = (@as(f64, @floatFromInt(best)) + 0.5 + frac) / B, .height = b };
}

const Grid = struct { bpm: f32, offset: f32, steady: bool, beats: []f32 };

/// The constant beat grid that best fits the onsets: the tempo near `bpm0`
/// whose beats line the onsets up most sharply, then the first beat where
/// the onsets below the hi-hats pile up.
fn beatGrid(gpa: Allocator, on: Onsets, bpm0: f64, duration_secs: f32) !Grid {
    if (bpm0 <= 0 or on.env.len == 0) return .{ .bpm = 0, .offset = 0, .steady = true, .beats = &.{} };
    const frames = try refinePeriod(gpa, on.env, 60.0 * on.rate / bpm0);
    const period = frames / on.rate;
    const offset = @mod(on.t0 + fold(on.body, frames) * period, period);
    const bpm: f32 = @floatCast(60.0 / period);

    // Played rather than sequenced, the tempo drifts: then the beats follow it.
    const tracked = try trackBeats(gpa, on.body, frames, 3000);
    defer gpa.free(tracked);
    if (drifts(tracked, on.rate)) {
        const beats = try gpa.alloc(f32, tracked.len);
        for (beats, tracked) |*b, f| b.* = @floatCast(on.t0 + f / on.rate);
        return .{ .bpm = bpm, .offset = beats[0], .steady = false, .beats = beats };
    }

    var beats: std.ArrayList(f32) = .empty;
    errdefer beats.deinit(gpa);
    var k: f64 = 0;
    while (offset + k * period <= duration_secs) : (k += 1) try beats.append(gpa, @floatCast(offset + k * period));
    return .{ .bpm = bpm, .offset = @floatCast(offset), .steady = true, .beats = try beats.toOwnedSlice(gpa) };
}

/// Whether tracked beats (frames) stray more than 15 ms from a straight line
/// for one beat in ten.
fn drifts(beats: []const f64, rate: f64) bool {
    if (beats.len < 16) return false;
    const n: f64 = @floatFromInt(beats.len);
    var sx: f64 = 0;
    var sy: f64 = 0;
    var sxx: f64 = 0;
    var sxy: f64 = 0;
    for (beats, 0..) |y, i| {
        const x: f64 = @floatFromInt(i);
        sx += x;
        sy += y;
        sxx += x * x;
        sxy += x * y;
    }
    const slope = (n * sxy - sx * sy) / (n * sxx - sx * sx);
    const icpt = (sy - slope * sx) / n;
    var far: usize = 0;
    for (beats, 0..) |y, i| {
        if (@abs(y - icpt - slope * @as(f64, @floatFromInt(i))) > 0.015 * rate) far += 1;
    }
    return far * 10 > beats.len;
}

/// Beats that may drift (Ellis 2007): the frames that maximize the onsets on
/// them less tightness·ln²(gap / period) for each gap. Frame indices.
fn trackBeats(gpa: Allocator, o: []const f32, period: f64, tightness: f32) ![]f64 {
    const n = o.len;
    const lo: usize = @intFromFloat(@floor(period * 0.7));
    const hi: usize = @intFromFloat(@ceil(period * 1.4));
    if (n <= hi or lo == 0) return gpa.alloc(f64, 0);
    var sq: f64 = 0;
    for (o) |v| sq += v * v;
    const inv: f32 = @floatCast(1 / @max(@sqrt(sq / @as(f64, @floatFromInt(n))), 1e-12));
    const pen = try gpa.alloc(f32, hi - lo + 1);
    defer gpa.free(pen);
    for (pen, lo..) |*p, lag| {
        const l = @log(@as(f64, @floatFromInt(lag)) / period);
        p.* = @floatCast(tightness * l * l);
    }
    const score = try gpa.alloc(f32, n);
    defer gpa.free(score);
    const back = try gpa.alloc(u32, n);
    defer gpa.free(back);
    for (0..n) |i| {
        var best: f32 = 0;
        var arg: u32 = std.math.maxInt(u32);
        if (i >= lo) {
            best = -std.math.floatMax(f32);
            for ((if (i > hi) i - hi else 0)..i - lo + 1) |m| {
                const v = score[m] - pen[i - m - lo];
                if (v > best) {
                    best = v;
                    arg = @intCast(m);
                }
            }
        }
        score[i] = o[i] * inv + best;
        back[i] = arg;
    }
    var last = n - hi + std.mem.indexOfMax(f32, score[n - hi ..]);
    var count: usize = 1;
    var j = last;
    while (back[j] != std.math.maxInt(u32)) : (count += 1) j = back[j];
    const out = try gpa.alloc(f64, count);
    var k = count;
    while (true) {
        k -= 1;
        out[k] = @floatFromInt(last);
        if (back[last] == std.math.maxInt(u32)) break;
        last = back[last];
    }
    return out;
}

// Krumhansl-Schmuckler key profiles.
const ks_major = [12]f32{ 6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88 };
const ks_minor = [12]f32{ 6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17 };

/// One thread's share of the key's pitch histogram.
const KeyWork = struct {
    plan: fft.Real,
    pw: []f32,
    peaks: []Peak,
    hist: []f64,

    const Peak = struct { bin: usize, mag: f32 };

    fn init(gpa: Allocator) !KeyWork {
        var plan = try fft.Real.init(gpa, key_fft);
        errdefer plan.deinit(gpa);
        const pw = try gpa.alloc(f32, key_fft / 2 + 1);
        errdefer gpa.free(pw);
        const peaks = try gpa.alloc(Peak, key_fft / 4 + 1);
        errdefer gpa.free(peaks);
        const hist = try gpa.alloc(f64, key_bins);
        @memset(hist, 0);
        return .{ .plan = plan, .pw = pw, .peaks = peaks, .hist = hist };
    }

    fn deinit(w: *KeyWork, gpa: Allocator) void {
        w.plan.deinit(gpa);
        gpa.free(w.pw);
        gpa.free(w.peaks);
        gpa.free(w.hist);
    }

    /// Frames lo..hi: peaks within 60 dB of the frame's loudest bin and above
    /// -90 dBFS, each weighted relative to the frame's loudest peak.
    fn run(w: *KeyWork, window: []const f32, mono: []const f32, sr: f32, lo: usize, hi: usize) void {
        const pw = w.pw;
        const norm = 1.0 / @as(f32, (key_fft / 4) * (key_fft / 4));
        for (lo..hi) |i| {
            w.plan.power(mono[i * key_hop ..][0..key_fft], window, pw);
            const floor = @max(std.mem.max(f32, pw) * norm * 1e-6, 1e-9) / norm;
            var n: usize = 0;
            var frame_max: f32 = 0;
            for (1..pw.len - 1) |k| {
                const b = pw[k];
                if (!(b > floor and b > pw[k - 1] and b >= pw[k + 1])) continue;
                const la = 10 * @log10(pw[k - 1] * norm + 1e-24);
                const lb = 10 * @log10(b * norm);
                const lc = 10 * @log10(pw[k + 1] * norm + 1e-24);
                const den = la - 2 * lb + lc;
                const d: f32 = if (den < 0) 0.5 * (la - lc) / den else 0;
                const midi = 69 + 12 * @log2((@as(f32, @floatFromInt(k)) + d) * sr / key_fft / 440);
                if (midi < key_lo or midi >= 108) continue;
                const mag = std.math.pow(f32, 10, (lb - 0.25 * (la - lc) * d) / 20);
                frame_max = @max(frame_max, mag);
                w.peaks[n] = .{ .bin = @intFromFloat((midi - key_lo) * key_res), .mag = mag };
                n += 1;
            }
            for (w.peaks[0..n]) |p| w.hist[@min(p.bin, key_bins - 1)] += p.mag / frame_max;
        }
    }
};

const key_fft = 8192;
const key_hop = 4096;
/// Pitch histogram: tenths of a semitone from MIDI 24 (C1) to 108 (C8).
const key_lo = 24;
const key_res = 10;
const key_bins = (108 - key_lo) * key_res;

/// Key from the spectral peaks of the whole track: a pitch histogram, tuned
/// to its own reference, folded into a chroma (E2 to C6, plus the bass from
/// E1 to B2 at half weight) and correlated with the 24 KS profiles. Each peak
/// counts relative to the loudest of its frame, so quiet passages weigh as
/// much as drops. Minor keys get a small head start: most dance music is.
fn estimateKey(gpa: Allocator, io: Io, mono: []const f32, sr: f32) !KeyResult {
    const hist = try gpa.alloc(f64, key_bins);
    defer gpa.free(hist);
    @memset(hist, 0);
    const frames = if (mono.len >= key_fft) (mono.len - key_fft) / key_hop + 1 else 0;
    if (frames > 0) {
        const parts = std.math.clamp(frames / 256, 1, 4);
        const window = try hann(gpa, key_fft);
        defer gpa.free(window);
        var work: [4]KeyWork = undefined;
        var made: usize = 0;
        defer for (work[0..made]) |*w| w.deinit(gpa);
        while (made < parts) : (made += 1) work[made] = try .init(gpa);
        {
            var g: Io.Group = .init;
            defer g.cancel(io);
            for (work[0..parts], 0..) |*w, i| g.async(io, KeyWork.run, .{ w, window, mono, sr, frames * i / parts, frames * (i + 1) / parts });
            try g.await(io);
        }
        for (work[0..parts]) |w| for (hist, w.hist) |*h, x| {
            h.* += x;
        };
    }

    // Tuning: where in the semitone the peaks sit, on average.
    var re: f64 = 0;
    var im: f64 = 0;
    for (hist, 0..) |h, i| {
        const a = 2 * std.math.pi * @as(f64, @floatFromInt(i % key_res)) / key_res;
        re += h * @cos(a);
        im += h * @sin(a);
    }
    const shift = std.math.atan2(im, re) / (2 * std.math.pi) * key_res;
    var chroma: [12]f64 = @splat(0);
    var bass: [12]f64 = @splat(0);
    for (0..key_bins / key_res) |m| {
        const centre = @as(f64, @floatFromInt(m * key_res)) + shift;
        var e: f64 = 0;
        const lo: usize = @intFromFloat(@max(@ceil(centre - key_res / 2), 0));
        const hi: usize = @intFromFloat(@min(@floor(centre + key_res / 2), key_bins - 1));
        for (lo..hi + 1) |i| {
            const d = (@as(f64, @floatFromInt(i)) - centre) / key_res;
            if (@abs(d) < 0.5) e += hist[i] * std.math.pow(f64, @cos(std.math.pi * d), 2);
        }
        e = @sqrt(e);
        const midi = m + key_lo;
        if (midi >= 40 and midi < 84) chroma[midi % 12] += e;
        if (midi >= 28 and midi < 52) bass[midi % 12] += e;
    }
    var cs: f64 = 0;
    var bs: f64 = 0;
    for (chroma, bass) |c, b| {
        cs += c;
        bs += b;
    }
    var mix: [12]f32 = undefined;
    for (&mix, chroma, bass) |*o, c, b| o.* = @floatCast(c / @max(cs, 1e-12) + 0.5 * b / @max(bs, 1e-12));

    var best_tonic: usize = 0;
    var best_major = true;
    var best_corr: f32 = -std.math.floatMax(f32);
    var second: f32 = -std.math.floatMax(f32);
    for (0..12) |tonic| {
        for ([_]bool{ true, false }) |is_major| {
            const profile = if (is_major) &ks_major else &ks_minor;
            var rotated: [12]f32 = undefined;
            for (&rotated, 0..) |*r, i| r.* = profile[(i + 12 - tonic) % 12];
            const corr = pearson(&mix, &rotated) + @as(f32, if (is_major) 0 else 0.05);
            if (corr > best_corr) {
                second = best_corr;
                best_tonic = tonic;
                best_major = is_major;
                best_corr = corr;
            } else if (corr > second) {
                second = corr;
            }
        }
    }

    const finite = std.math.isFinite(best_corr) and std.math.isFinite(second);
    return .{
        .tonic = note_names[best_tonic],
        .mode = if (best_major) "major" else "minor",
        .camelot = if (best_major) camelot_major[best_tonic] else camelot_minor[best_tonic],
        .confidence = if (finite) std.math.clamp(best_corr - second, 0, 1) else 0,
    };
}

fn pearson(a: *const [12]f32, b: *const [12]f32) f32 {
    var sa: f32 = -0.0;
    var sb: f32 = -0.0;
    for (a) |v| sa += v;
    for (b) |v| sb += v;
    const ma = sa / 12.0;
    const mb = sb / 12.0;
    var num: f32 = 0;
    var da: f32 = 0;
    var db: f32 = 0;
    for (0..12) |i| {
        const x = a[i] - ma;
        const y = b[i] - mb;
        num += x * y;
        da += x * x;
        db += y * y;
    }
    const denom = @sqrt(da * db);
    return if (denom < 1e-9) 0 else num / denom;
}

/// (RMS dBFS, peak dBFS)
fn loudness(mono: []const f32) [2]f32 {
    if (mono.len == 0) return .{ -std.math.inf(f32), -std.math.inf(f32) };
    var sum_sq: f64 = 0;
    var peak: f32 = 0;
    for (mono) |s| {
        sum_sq += @as(f64, s) * @as(f64, s);
        if (@abs(s) > peak) peak = @abs(s);
    }
    const rms: f32 = @floatCast(@sqrt(sum_sq / @as(f64, @floatFromInt(mono.len))));
    return .{ toDb(rms), toDb(peak) };
}

fn toDb(x: f32) f32 {
    return if (x > 0) 20.0 * @log10(x) else -120.0;
}

fn waveformPeaks(gpa: Allocator, mono: []const f32, buckets_wanted: usize) ![]WavePoint {
    if (mono.len == 0 or buckets_wanted == 0) return &.{};
    const buckets = @min(buckets_wanted, mono.len);
    const out = try gpa.alloc(WavePoint, buckets);
    const per = @as(f64, @floatFromInt(mono.len)) / @as(f64, @floatFromInt(buckets));
    for (out, 0..) |*o, b| {
        const start: usize = @intFromFloat(@as(f64, @floatFromInt(b)) * per);
        const end = @max(@min(@as(usize, @intFromFloat(@as(f64, @floatFromInt(b + 1)) * per)), mono.len), start + 1);
        const slice = mono[start..end];
        var mn: f32 = std.math.floatMax(f32);
        var mx: f32 = -std.math.floatMax(f32);
        var sq: f32 = 0;
        for (slice) |s| {
            mn = @min(mn, s);
            mx = @max(mx, s);
            sq += s * s;
        }
        o.* = .{ .min = mn, .max = mx, .rms = @sqrt(sq / @as(f32, @floatFromInt(slice.len))) };
    }
    return out;
}

const testing = std.testing;

/// 120 bpm clicks over a C-major triad, like `just gen-test`.
fn synth(gpa: Allocator, sr: u32, secs: f32, bpm: f32) ![]f32 {
    const n: usize = @intFromFloat(@as(f32, @floatFromInt(sr)) * secs);
    const out = try gpa.alloc(f32, n);
    const srf: f32 = @floatFromInt(sr);
    const beat = srf * 60.0 / bpm;
    for (out, 0..) |*o, i| {
        const t = @as(f32, @floatFromInt(i)) / srf;
        var s: f32 = 0;
        for ([_]f32{ 261.63, 329.63, 392.0 }) |f| s += @sin(2 * std.math.pi * f * t);
        s = s / 3.0 * 0.25;
        const ph = @mod(@as(f32, @floatFromInt(i)), beat);
        if (ph < srf * 0.01) s += 0.6 * (1.0 - ph / (srf * 0.01)) * @sin(2 * std.math.pi * 1000 * t);
        o.* = s;
    }
    return out;
}

test "tempo and key of a 120 bpm C-major click track" {
    const gpa = testing.allocator;
    const x = try synth(gpa, 44100, 12, 120);
    defer gpa.free(x);
    var a = try analyzeMono(gpa, testing.io, x, 44100, .{});
    defer a.deinit(gpa);
    try testing.expect(@abs(a.bpm - 120) < 0.5);
    try testing.expectEqualStrings("C", a.key.tonic);
    try testing.expectEqualStrings("major", a.key.mode);
    try testing.expectEqualStrings("8B", a.key.camelot);
    try testing.expect(a.peak_dbfs <= 0);
}

test "camelot tables" {
    try testing.expectEqualStrings("8A", camelot_minor[9]); // A minor
    try testing.expectEqualStrings("8B", camelot_major[0]); // C major
}

/// Four-on-the-floor over a chord: a kick on each beat and a louder hi-hat
/// (noise through two first differences, so mostly above 5 kHz) between.
/// The tempo goes from `bpm0` to `bpm1` linearly in beats.
fn houseLoop(gpa: Allocator, sr: u32, beats: usize, bpm0: f64, bpm1: f64, first: f64) !struct { x: []f32, kicks: []f64 } {
    const srf: f64 = @floatFromInt(sr);
    const kicks = try gpa.alloc(f64, beats);
    errdefer gpa.free(kicks);
    var t = first;
    for (kicks, 0..) |*k, b| {
        k.* = t;
        const bpm = bpm0 + (bpm1 - bpm0) * @as(f64, @floatFromInt(b)) / @as(f64, @floatFromInt(beats));
        t += 60 / bpm;
    }
    const x = try gpa.alloc(f32, @intFromFloat((t + 1) * srf));
    for (x, 0..) |*v, i| {
        const s = @as(f32, @floatFromInt(i)) / @as(f32, @floatCast(srf));
        v.* = 0;
        for ([_]f32{ 220, 261.63, 329.63 }) |f| v.* += 0.05 * @sin(2 * std.math.pi * f * s);
    }
    var rng: std.Random.DefaultPrng = .init(1);
    for (kicks, 0..) |k, b| {
        const next = if (b + 1 < kicks.len) kicks[b + 1] else t;
        const hat: usize = @intFromFloat((k + next) / 2 * srf);
        var n1: f32 = 0;
        var n2: f32 = 0;
        for (0..@intFromFloat(0.03 * srf)) |i| {
            if (hat + i >= x.len) break;
            const n0 = rng.random().float(f32) * 2 - 1;
            x[hat + i] += 0.4 * (n0 - 2 * n1 + n2) * @exp(-@as(f32, @floatFromInt(i)) / (0.01 * @as(f32, @floatFromInt(sr))));
            n2 = n1;
            n1 = n0;
        }
        const at: usize = @intFromFloat(k * srf);
        var phase: f64 = 0;
        for (0..@intFromFloat(0.25 * srf)) |i| {
            const s = @as(f64, @floatFromInt(i)) / srf;
            phase += 2 * std.math.pi * (50 + 100 * @exp(-s / 0.03)) / srf;
            x[at + i] += @floatCast(0.5 * @sin(phase) * @exp(-s / 0.1));
        }
    }
    return .{ .x = x, .kicks = kicks };
}

test "a constant grid on the kicks, not the hi-hats" {
    const gpa = testing.allocator;
    const loop = try houseLoop(gpa, 44100, 160, 128.37, 128.37, 0.3);
    defer gpa.free(loop.x);
    defer gpa.free(loop.kicks);
    var a = try analyzeMono(gpa, testing.io, loop.x, 44100, .{});
    defer a.deinit(gpa);
    try testing.expect(a.steady);
    try testing.expectApproxEqAbs(128.37, a.bpm, 0.01);
    try testing.expectApproxEqAbs(0.3, a.beat_offset_secs, 0.01);
    try testing.expectApproxEqAbs(loop.kicks[159], a.beats[159], 0.01);
}

test "beats that follow a drifting tempo" {
    const gpa = testing.allocator;
    const loop = try houseLoop(gpa, 44100, 200, 118, 126, 0.5);
    defer gpa.free(loop.x);
    defer gpa.free(loop.kicks);
    var a = try analyzeMono(gpa, testing.io, loop.x, 44100, .{});
    defer a.deinit(gpa);
    try testing.expect(!a.steady);
    var near: usize = 0;
    for (loop.kicks) |k| {
        for (a.beats) |b| {
            if (@abs(b - k) < 0.02) {
                near += 1;
                break;
            }
        }
    }
    try testing.expect(near >= 190);
}
