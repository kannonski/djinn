//! Track perception, ported from crates/dsp/src/lib.rs: BPM, beat grid, key
//! (Camelot), loudness, waveform. Works on mono f32 and knows nothing of files.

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
    bpm_min: f32 = 70.0,
    bpm_max: f32 = 180.0,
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

    var key_task = io.async(estimateKey, .{ gpa, mono, sr, 8192, 4096 });
    defer if (key_task.cancel(io)) |_| {} else |_| {};

    const env = try onsetEnvelope(gpa, mono, sr, 1024, 256);
    defer gpa.free(env);
    const onset_rate = sr / 256.0;
    const bpm = estimateTempo(env, onset_rate, opts.bpm_min, opts.bpm_max);
    const grid = try beatGrid(gpa, env, onset_rate, bpm, duration_secs);
    errdefer gpa.free(grid.beats);

    const key = try key_task.await(io);
    const loud = loudness(mono);
    const waveform = try waveformPeaks(gpa, mono, opts.waveform_buckets);

    return .{
        .sample_rate = sample_rate,
        .duration_secs = duration_secs,
        .bpm = bpm,
        .beat_offset_secs = grid.offset,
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

/// Spectral-flux onset envelope, DC removed, at sr / hop frames per second.
fn onsetEnvelope(gpa: Allocator, mono: []const f32, sr: f32, fft_size: usize, hop: usize) ![]f32 {
    _ = sr;
    var env: std.ArrayList(f32) = .empty;
    errdefer env.deinit(gpa);
    if (mono.len < fft_size) return env.toOwnedSlice(gpa);

    var plan = try fft.Real.init(gpa, fft_size);
    defer plan.deinit(gpa);
    const window = try hann(gpa, fft_size);
    defer gpa.free(window);
    const bins = fft_size / 2 + 1;
    var prev = try gpa.alloc(f32, bins);
    defer gpa.free(prev);
    @memset(prev, 0);
    var mags = try gpa.alloc(f32, bins);
    defer gpa.free(mags);
    try env.ensureTotalCapacity(gpa, (mono.len - fft_size) / hop + 1);

    var pos: usize = 0;
    while (pos + fft_size <= mono.len) : (pos += hop) {
        plan.magnitudes(mono[pos..][0..fft_size], window, mags);
        env.appendAssumeCapacity(positiveFlux(mags, prev));
        std.mem.swap([]f32, &mags, &prev);
    }

    var sum: f32 = -0.0;
    for (env.items) |v| sum += v;
    const mean = sum / @as(f32, @floatFromInt(@max(env.items.len, 1)));
    for (env.items) |*v| v.* = @max(v.* - mean, 0);
    return env.toOwnedSlice(gpa);
}

/// Σ max(cur - prev, 0)
fn positiveFlux(cur: []const f32, prev: []const f32) f32 {
    const L = 8;
    const V = @Vector(L, f32);
    var acc: V = @splat(0);
    var k: usize = 0;
    while (k + L <= cur.len) : (k += L) {
        const c: V = cur[k..][0..L].*;
        const p: V = prev[k..][0..L].*;
        acc += @max(c - p, @as(V, @splat(0)));
    }
    var flux = @reduce(.Add, acc);
    while (k < cur.len) : (k += 1) flux += @max(cur[k] - prev[k], 0);
    return flux;
}

/// Autocorrelation tempo with a log-tempo Gaussian prior around 120 bpm.
fn estimateTempo(env: []const f32, onset_rate: f32, bpm_min: f32, bpm_max: f32) f32 {
    if (env.len < 16) return 0;
    const lag_min: usize = @intFromFloat(@max(@floor(60.0 * onset_rate / bpm_max), 1.0));
    const lag_max: usize = @min(@as(usize, @intFromFloat(@ceil(60.0 * onset_rate / bpm_min))), env.len - 1);

    var best_lag = lag_min;
    var best_score: f32 = -std.math.floatMax(f32);
    var lag = lag_min;
    while (lag <= lag_max) : (lag += 1) {
        const acc = autocorr(env, lag);
        const bpm = 60.0 * onset_rate / @as(f32, @floatFromInt(lag));
        const z = @log2(bpm / 120.0) / 0.9;
        const score = acc * @exp(-0.5 * z * z);
        if (score > best_score) {
            best_score = score;
            best_lag = lag;
        }
    }
    return 60.0 * onset_rate / parabolicPeak(env, best_lag);
}

fn autocorr(env: []const f32, lag: usize) f32 {
    var acc: f32 = 0;
    for (0..env.len - lag) |i| acc += env[i] * env[i + lag];
    return acc;
}

fn parabolicPeak(env: []const f32, lag: usize) f32 {
    const lag_f: f32 = @floatFromInt(lag);
    if (lag == 0 or lag + 1 >= env.len) return lag_f;
    const ym1 = autocorr(env, lag - 1);
    const y0 = autocorr(env, lag);
    const yp1 = autocorr(env, lag + 1);
    const denom = ym1 - 2.0 * y0 + yp1;
    if (@abs(denom) < 1e-9) return lag_f;
    return lag_f + 0.5 * (ym1 - yp1) / denom;
}

const Grid = struct { offset: f32, beats: []f32 };

/// Beat phase that best lines an impulse train up with the onsets, then the
/// beat times across the track.
fn beatGrid(gpa: Allocator, env: []const f32, onset_rate: f32, bpm: f32, duration_secs: f32) !Grid {
    if (bpm <= 0 or env.len == 0) return .{ .offset = 0, .beats = &.{} };
    const period = @max(60.0 * onset_rate / bpm, 1.0);
    const period_i: usize = @intFromFloat(@round(period));

    var best_phase: usize = 0;
    var best_energy: f32 = -std.math.floatMax(f32);
    for (0..period_i) |phase| {
        var acc: f32 = 0;
        var idx: f32 = @floatFromInt(phase);
        while (@as(usize, @intFromFloat(idx)) < env.len) : (idx += period) acc += env[@intFromFloat(idx)];
        if (acc > best_energy) {
            best_energy = acc;
            best_phase = phase;
        }
    }

    const offset = @as(f32, @floatFromInt(best_phase)) / onset_rate;
    const beat_period = 60.0 / bpm;
    var beats: std.ArrayList(f32) = .empty;
    errdefer beats.deinit(gpa);
    var t = offset;
    while (t <= duration_secs) : (t += beat_period) try beats.append(gpa, t);
    return .{ .offset = offset, .beats = try beats.toOwnedSlice(gpa) };
}

// Krumhansl-Schmuckler key profiles.
const ks_major = [12]f32{ 6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88 };
const ks_minor = [12]f32{ 6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17 };

/// Whole-track chromagram (55 Hz to 2 kHz) correlated with the 24 KS profiles.
fn estimateKey(gpa: Allocator, mono: []const f32, sr: f32, fft_size: usize, hop: usize) !KeyResult {
    const bins = fft_size / 2 + 1;
    const bin_pc = try gpa.alloc(i32, bins);
    defer gpa.free(bin_pc);
    for (bin_pc, 0..) |*pc, k| {
        pc.* = -1;
        const freq = @as(f32, @floatFromInt(k)) * sr / @as(f32, @floatFromInt(fft_size));
        if (freq >= 55.0 and freq <= 2000.0) {
            const midi = 69.0 + 12.0 * @log2(freq / 440.0);
            pc.* = @intCast(@mod(@as(i64, @intFromFloat(@round(midi))), 12));
        }
    }

    var chroma: [12]f32 = @splat(0);
    if (mono.len >= fft_size) {
        var plan = try fft.Real.init(gpa, fft_size);
        defer plan.deinit(gpa);
        const window = try hann(gpa, fft_size);
        defer gpa.free(window);
        const mags = try gpa.alloc(f32, bins);
        defer gpa.free(mags);
        var pos: usize = 0;
        while (pos + fft_size <= mono.len) : (pos += hop) {
            plan.magnitudes(mono[pos..][0..fft_size], window, mags);
            for (bin_pc, mags) |pc, mag| {
                if (pc >= 0) chroma[@intCast(pc)] += mag;
            }
        }
    }

    var best_tonic: usize = 0;
    var best_major = true;
    var best_corr: f32 = -std.math.floatMax(f32);
    var second: f32 = -std.math.floatMax(f32);
    for (0..12) |tonic| {
        for ([_]bool{ true, false }) |is_major| {
            const profile = if (is_major) &ks_major else &ks_minor;
            var rotated: [12]f32 = undefined;
            for (&rotated, 0..) |*r, i| r.* = profile[(i + 12 - tonic) % 12];
            const corr = pearson(&chroma, &rotated);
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
