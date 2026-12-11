//! All-In-One on ONNX Runtime: each fold as scripts/onnx/allin1.py exports it
//! (the stems' spectrograms and the attention's masks in, frame logits out),
//! the spectrogram and the masks made here on the CPU as allin1.zig makes
//! them on MLX, the folds' outputs averaged as there.

const std = @import("std");
const seyir = @import("seyir");
const ort = @import("ort.zig");
const store = @import("store.zig");
const a1 = @import("allin1.zig");
const fft = seyir.fft;
const Allocator = std.mem.Allocator;

pub const Model = struct {
    gpa: Allocator,
    folds: []ort.Session,
    club: []ort.Session,
    real: fft.Real,
    window: [a1.frame]f32,
    /// (n_bins × bands)
    filters: []f32,
    bands: usize,

    /// `paths` and `club_paths`: the graphs, as allin1.Model.load's checkpoints.
    pub fn load(gpa: Allocator, io: std.Io, rt: *ort.Runtime, paths: []const []const u8, club_paths: []const []const u8, provider: ort.Provider, threads: u32) !*Model {
        const m = try gpa.create(Model);
        errdefer gpa.destroy(m);
        m.* = .{ .gpa = gpa, .folds = &.{}, .club = &.{}, .real = undefined, .window = undefined, .filters = &.{}, .bands = 0 };
        errdefer m.free();
        m.folds = try loadAll(gpa, io, rt, paths, provider, threads);
        m.club = try loadAll(gpa, io, rt, club_paths, provider, threads);
        // np.hanning: symmetric.
        for (&m.window, 0..) |*w, i| w.* = @floatCast(0.5 - 0.5 * @cos(2 * std.math.pi * @as(f64, @floatFromInt(i)) / (a1.frame - 1)));
        const fb = try a1.filterbank(gpa);
        m.filters = fb.data;
        m.bands = fb.bands;
        m.real = try fft.Real.init(gpa, a1.frame);
        return m;
    }

    fn loadAll(gpa: Allocator, io: std.Io, rt: *ort.Runtime, paths: []const []const u8, provider: ort.Provider, threads: u32) ![]ort.Session {
        const out = try gpa.alloc(ort.Session, paths.len);
        var n: usize = 0;
        errdefer {
            for (out[0..n]) |*s| s.deinit();
            gpa.free(out);
        }
        for (out, paths) |*s, p| {
            const bytes = try store.read(io, gpa, p, .limited(1 << 30));
            defer bytes.deinit(gpa);
            s.* = try ort.Session.load(rt, bytes.bytes, provider, threads);
            n += 1;
        }
        return out;
    }

    fn free(m: *Model) void {
        for (m.folds) |*s| s.deinit();
        for (m.club) |*s| s.deinit();
        m.gpa.free(m.folds);
        m.gpa.free(m.club);
        m.gpa.free(m.filters);
    }

    pub fn deinit(m: *Model) void {
        m.free();
        m.real.deinit(m.gpa);
        m.gpa.destroy(m);
    }

    /// As allin1.Model.spectrogram: madmom's log-filtered spectrogram (T × 81)
    /// of mono audio at 44.1 kHz, T = ceil(n / 441).
    pub fn spectrogram(m: *Model, gpa: Allocator, mono: []const f32) ![]f32 {
        if (mono.len < a1.frame) return error.TooShort;
        const t = (mono.len + a1.hop - 1) / a1.hop;
        const half = a1.frame / 2;
        const padded = try gpa.alloc(f32, (t - 1) * a1.hop + a1.frame);
        defer gpa.free(padded);
        @memset(padded, 0);
        const n = @min(mono.len, padded.len - half);
        @memcpy(padded[half..][0..n], mono[0..n]);
        const out = try gpa.alloc(f32, t * m.bands);
        errdefer gpa.free(out);
        var mag: [a1.frame / 2 + 1]f32 = undefined;
        for (0..t) |f| {
            m.real.magnitudes(padded[f * a1.hop ..][0..a1.frame], &m.window, &mag);
            const row = out[f * m.bands ..][0..m.bands];
            @memset(row, 0);
            // madmom drops the Nyquist bin.
            for (mag[0..a1.n_bins], 0..) |x, i| {
                if (x == 0) continue;
                for (row, m.filters[i * m.bands ..][0..m.bands]) |*r, w| r.* += x * w;
            }
            for (row) |*r| r.* = std.math.log1p(r.*) / std.math.ln10;
        }
        return out;
    }

    /// As allin1.Model.logits, from the stems' spectrograms (4 × T × 81).
    pub fn logits(m: *Model, gpa: Allocator, spec: []f32, all: bool) !a1.Logits {
        const t = spec.len / (a1.insts * m.bands);
        if (t < a1.ks) return error.TooShort;
        var masks = try Masks.init(gpa, t);
        defer masks.deinit(gpa);
        var club: f64 = 0;
        var seen: usize = 0;
        const r = try mean(gpa, m.club, spec, m.bands, t, &masks, a1.club_outputs, &club, &seen);
        errdefer gpa.free(r);
        const c: f32 = if (seen > 0) @floatCast(club / @as(f64, @floatFromInt(seen))) else 0;
        const h = if (all or c < 0.5) try mean(gpa, m.folds, spec, m.bands, t, &masks, a1.outputs, &club, &seen) else try gpa.alloc(f32, 0);
        return .{ .harmonix = h, .raveform = r, .club = c };
    }

    fn mean(gpa: Allocator, folds: []ort.Session, spec: []f32, bands: usize, t: usize, masks: *Masks, n: usize, club: *f64, seen: *usize) ![]f32 {
        const acc = try gpa.alloc(f32, t * n);
        errdefer gpa.free(acc);
        @memset(acc, 0);
        var ins: [2 + a1.depth]ort.In = undefined;
        ins[0] = .{ .name = "spec", .data = spec, .shape = &.{ 1, a1.insts, @intCast(t), @intCast(bands) } };
        for (0..a1.depth) |i| ins[1 + i] = .{ .name = mask_names[i], .data = masks.time[i], .shape = &masks.shapes[i] };
        ins[1 + a1.depth] = .{ .name = "inst", .data = masks.inst, .shape = &masks.inst_shape };
        for (folds) |*f| {
            const d = try f.runAlloc(gpa, &ins, "logits");
            defer gpa.free(d);
            const outs = d.len / t;
            if (outs * t != d.len or (outs != n and outs != n + 2)) return error.Shape;
            for (0..t) |i| {
                const row = d[i * outs ..][0..outs];
                for (acc[i * n ..][0..n], row[0..n]) |*a, v| a.* += v;
                if (outs == n + 2) {
                    // softmax over (Harmonix, Raveform): Raveform's share
                    club.* += 1 / (1 + @exp(row[n] - row[n + 1]));
                    seen.* += 1;
                }
            }
        }
        const k: f32 = @floatFromInt(@max(folds.len, 1));
        for (acc) |*a| a.* /= k;
        return acc;
    }
};

const mask_names = blk: {
    var names: [a1.depth][:0]const u8 = undefined;
    for (&names, 0..) |*x, i| x.* = std.fmt.comptimePrint("mask{d}", .{i});
    break :blk names;
};

/// The attention's windows as the graphs take them: 0 where a position looks,
/// −10⁴ where not, over the nine offsets −4…4 (in dilation steps). Block i's
/// two time attentions (dilation 2^i and 2^(i+1)) over max(T, 10·2^i) frames,
/// as allin1.zig pads short tracks; the instrument layer's over T.
const Masks = struct {
    time: [a1.depth][]f32,
    shapes: [a1.depth][3]i64,
    inst: []f32,
    inst_shape: [2]i64,

    const neg: f32 = -1e4;
    const span = 2 * a1.ks - 1;

    fn init(gpa: Allocator, t: usize) !Masks {
        var m: Masks = undefined;
        var made: usize = 0;
        errdefer for (m.time[0..made]) |x| gpa.free(x);
        for (0..a1.depth) |i| {
            const d = @as(usize, 1) << @intCast(i);
            const len = @max(t, a1.ks * d * 2);
            m.time[i] = try gpa.alloc(f32, 2 * len * span);
            made += 1;
            for (0..2) |a| try fill(gpa, m.time[i][a * len * span ..][0 .. len * span], len, d << @intCast(a));
            m.shapes[i] = .{ 2, @intCast(len), span };
        }
        m.inst = try gpa.alloc(f32, t * span);
        errdefer gpa.free(m.inst);
        try fill(gpa, m.inst, t, 1);
        m.inst_shape = .{ @intCast(t), span };
        return m;
    }

    fn fill(gpa: Allocator, out: []f32, len: usize, d: usize) !void {
        const keys = try gpa.alloc(i32, len * a1.ks);
        defer gpa.free(keys);
        const rel = try gpa.alloc(i32, len * a1.ks);
        defer gpa.free(rel);
        a1.window(len, d, keys, rel);
        @memset(out, neg);
        // rel = the key's offset + ks − 1, which is its place among the nine.
        for (0..len) |i| for (rel[i * a1.ks ..][0..a1.ks]) |r| {
            out[i * span + @as(usize, @intCast(r))] = 0;
        };
    }

    fn deinit(m: *Masks, gpa: Allocator) void {
        for (m.time) |x| gpa.free(x);
        gpa.free(m.inst);
    }
};
