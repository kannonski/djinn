//! All-In-One (Kim and Nam 2023, github.com/mir-aidj/all-in-one, MIT): where a
//! song's sections change and what Harmonix calls them (intro, verse, chorus…),
//! from its four stems, inference only, on MLX. Weights: the authors'
//! eight Harmonix folds, their outputs averaged as their "harmonix-all", and
//! two trained on Raveform's club tracks (intro, buildup, drop, breakdown…)
//! for tracks more like those. The
//! spectrogram is madmom's as allin1 sets it up; the neighborhood attention
//! NATTEN 0.17's: within each dilation group a window of 5 that shifts to stay
//! inside the track, biases by relative position.

const std = @import("std");
const mlx = @import("mlx.zig");
const torch = @import("torch.zig");
const Allocator = std.mem.Allocator;
const Array = mlx.Array;
const Ctx = mlx.Ctx;
const Error = mlx.Error;

pub const sample_rate = 44100;
pub const fps = 100;
pub const hop = 441;
pub const frame = 2048;
/// madmom drops the Nyquist bin.
pub const n_bins = frame / 2;
pub const insts = 4;
const dim = 24;
const heads = 2;
const head_dim = dim / heads;
pub const ks = 5;
pub const depth = 11;
const eps = 1e-5;

pub const labels = [_][]const u8{ "start", "end", "intro", "outro", "break", "bridge", "inst", "solo", "verse", "chorus" };
/// Per frame: beat, downbeat, section change, then the labels.
pub const outputs = 3 + labels.len;

/// Raveform's (Kim et al., TISMIR 2026), in an order the authors don't
/// publish: read off both checkpoints' outputs on 53 club tracks (where each
/// class sits, its stems, its energy rising or falling, what comes before and
/// after). The first intro and outro are the ones without drums.
pub const club_labels = [_][]const u8{ "start", "end", "intro", "outro", "intro", "outro", "breakdown", "buildup", "cooldown", "bridge", "drop" };
pub const club_outputs = 3 + club_labels.len;

pub const folds = [_][]const u8{
    "harmonix-fold0-0vra4ys2.pth", "harmonix-fold1-3ozjhtsj.pth",
    "harmonix-fold2-gmgo0nsy.pth", "harmonix-fold3-i92b7m8p.pth",
    "harmonix-fold4-1bql5qo0.pth", "harmonix-fold5-x4z5zeef.pth",
    "harmonix-fold6-x7t226rq.pth", "harmonix-fold7-qwwskhg6.pth",
};
/// Trained on Raveform; on Raveform and Harmonix, with a head telling which a
/// track is more like.
pub const club_folds = [_][]const u8{ "raveform-fold3-mrkbf2f8.pth", "all-fold0-40pa2vpn.pth" };

const Lin = struct { w: Array, b: Array };
const Norm = struct { w: Array, b: Array };
const Attn = struct { q: Lin, k: Lin, v: Lin, rpb: Array, out: Lin };
/// The time layer attends twice (dilation d and 2d); the instrument layer once.
const Layer = struct { before: Norm, attn: [2]Attn, after: Norm, inter: Lin, out: Lin };
const Fold = struct {
    conv: [3]Lin,
    emb_norm: Norm,
    time: [depth]Layer,
    inst: [depth]Layer,
    norm: Norm,
    /// The heads as one: beat, downbeat, section, labels, and in the joint
    /// checkpoint how much like Harmonix and like Raveform.
    head: Lin,
    outs: usize,
};

pub const Logits = struct {
    /// T × `outputs`: the Harmonix folds' mean.
    harmonix: []f32,
    /// T × `club_outputs`: the Raveform ones'.
    raveform: []f32,
    /// How much the track is like Raveform's club tracks rather than
    /// Harmonix's songs, 0 to 1, over its frames.
    club: f32,

    pub fn deinit(l: Logits, gpa: Allocator) void {
        gpa.free(l.harmonix);
        gpa.free(l.raveform);
    }
};

pub const Model = struct {
    ctx: Ctx,
    folds: []Fold,
    club: []Fold,
    /// (n_bins, bands)
    filters: Array,
    window: Array,

    pub fn load(gpa: Allocator, io: std.Io, paths: []const []const u8, club_paths: []const []const u8) !*Model {
        const m = try gpa.create(Model);
        errdefer gpa.destroy(m);
        m.ctx = Ctx.init(gpa);
        errdefer m.ctx.deinit();
        m.folds = try gpa.alloc(Fold, paths.len);
        errdefer gpa.free(m.folds);
        m.club = try gpa.alloc(Fold, club_paths.len);
        errdefer gpa.free(m.club);
        for (m.folds, paths) |*f, p| f.* = try m.fold(gpa, io, p, outputs);
        for (m.club, club_paths) |*f, p| f.* = try m.fold(gpa, io, p, club_outputs);
        if (m.club.len > 0 and for (m.club) |f| {
            if (f.outs == club_outputs + 2) break false;
        } else true) return error.NoClubHead;
        try m.constants(gpa);
        try mlx.eval(m.ctx.owned.items);
        return m;
    }

    fn fold(m: *Model, gpa: Allocator, io: std.Io, path: []const u8, n: usize) !Fold {
        var ck = try torch.Checkpoint.load(gpa, io, path);
        defer ck.deinit();
        var l: Loader = .{ .ctx = &m.ctx, .ck = &ck };
        const f = try l.fold();
        if (f.outs != n and f.outs != n + 2) {
            std.log.err("{s}: {d} outputs a frame, not {d}", .{ path, f.outs, n });
            return error.Mlx;
        }
        return f;
    }

    pub fn deinit(m: *Model) void {
        const gpa = m.ctx.gpa;
        gpa.free(m.folds);
        gpa.free(m.club);
        m.ctx.deinit();
        gpa.destroy(m);
    }

    fn constants(m: *Model, gpa: Allocator) !void {
        var win: [frame]f32 = undefined;
        // np.hanning: symmetric.
        for (&win, 0..) |*w, i| w.* = @floatCast(0.5 - 0.5 * @cos(2 * std.math.pi * @as(f64, @floatFromInt(i)) / (frame - 1)));
        m.window = try m.ctx.fromSlice(f32, &win, &.{frame});
        const fb = try filterbank(gpa);
        defer gpa.free(fb.data);
        m.filters = try m.ctx.fromSlice(f32, fb.data, &.{ n_bins, @intCast(fb.bands) });
    }

    /// madmom's log-filtered spectrogram (T, 81) of mono audio at 44.1 kHz,
    /// T = ceil(n / 441): frames of 2048 centred on every 441st sample, zeros
    /// beyond the ends, symmetric Hann, magnitudes, log10(1 + x).
    pub fn spectrogram(m: *const Model, ctx: *Ctx, gpa: Allocator, mono: []const f32) !Array {
        if (mono.len < frame) return error.TooShort;
        const t = (mono.len + hop - 1) / hop;
        const half = frame / 2;
        const padded = try gpa.alloc(f32, (t - 1) * hop + frame);
        defer gpa.free(padded);
        @memset(padded, 0);
        const n = @min(mono.len, padded.len - half);
        @memcpy(padded[half..][0..n], mono[0..n]);
        // A chunk at a time, each one's buffers freed before the next.
        var cc = Ctx.init(gpa);
        defer cc.deinit();
        const sig = try cc.fromSlice(f32, padded, &.{@intCast(padded.len)});
        const bands: usize = @intCast(mlx.dim(m.filters, 1));
        const out = try gpa.alloc(f32, t * bands);
        defer gpa.free(out);
        const chunk = 8192;
        var s: usize = 0;
        while (s < t) : (s += chunk) {
            const c: c_int = @intCast(@min(chunk, t - s));
            const fr = try cc.asStrided(sig, &.{ c, frame }, &.{ hop, 1 }, s * hop);
            const spec = try cc.sliceAxis(try cc.rfft(try cc.mul(fr, m.window), frame, -1), -1, 0, n_bins);
            const re = try cc.real(spec);
            const im = try cc.imag(spec);
            const mag = try cc.sqrt(try cc.add(try cc.mul(re, re), try cc.mul(im, im)));
            const y = try cc.mul(try cc.log1p(try cc.matmul(mag, m.filters)), try cc.scalar(1.0 / std.math.ln10));
            cc.releaseAllButThese(&.{ sig, y });
            try mlx.eval(&.{y});
            @memcpy(out[s * bands ..][0 .. @as(usize, @intCast(c)) * bands], mlx.dataF32(y));
            cc.releaseAllBut(sig);
        }
        return ctx.fromSlice(f32, out, &.{ @intCast(t), @intCast(bands) });
    }

    /// Frame outputs of the stems' spectrograms (4, T, 81) in allin1's order:
    /// bass, drums, other, vocals. Logits, each set of folds' mean; the
    /// Harmonix ones empty for a club track unless `all`.
    pub fn logits(m: *const Model, gpa: Allocator, spec: Array, all: bool) !Logits {
        const t: usize = @intCast(mlx.dim(spec, 1));
        if (t < ks) return error.TooShort;
        var ctx = Ctx.init(gpa);
        defer ctx.deinit();
        const ix = try Index.init(&ctx, gpa, t);
        var club: f64 = 0;
        var seen: usize = 0;
        const r = try mean(gpa, m.club, spec, &ix, club_outputs, &club, &seen);
        errdefer gpa.free(r);
        const c: f32 = if (seen > 0) @floatCast(club / @as(f64, @floatFromInt(seen))) else 0;
        const h = if (all or c < 0.5) try mean(gpa, m.folds, spec, &ix, outputs, &club, &seen) else try gpa.alloc(f32, 0);
        return .{ .harmonix = h, .raveform = r, .club = c };
    }

    /// The first `n` outputs a frame, `folds`' mean; and each frame's
    /// Raveform-ness summed into `club` where a fold has the head for it.
    fn mean(gpa: Allocator, folds_: []const Fold, spec: Array, ix: *const Index, n: usize, club: *f64, seen: *usize) ![]f32 {
        const t: usize = @intCast(mlx.dim(spec, 1));
        const acc = try gpa.alloc(f32, t * n);
        errdefer gpa.free(acc);
        @memset(acc, 0);
        for (folds_) |*f| {
            var fc = Ctx.init(gpa);
            defer fc.deinit();
            var run: FoldRun = .{ .f = f, .ix = ix };
            const compiled = try FoldRun.C.init(gpa, &run);
            defer compiled.deinit();
            const y = try compiled.apply(&fc, spec);
            fc.releaseAllBut(y);
            try mlx.eval(&.{y});
            const d = mlx.dataF32(y);
            for (0..t) |i| {
                const row = d[i * f.outs ..][0..f.outs];
                for (acc[i * n ..][0..n], row[0..n]) |*a, v| a.* += v;
                if (f.outs == n + 2) {
                    // softmax over (Harmonix, Raveform): Raveform's share
                    club.* += 1 / (1 + @exp(row[n] - row[n + 1]));
                    seen.* += 1;
                }
            }
        }
        const k: f32 = @floatFromInt(@max(folds_.len, 1));
        for (acc) |*a| a.* /= k;
        return acc;
    }
};

/// Where each frame looks, shared by every fold.
const Index = struct {
    /// Per block: the time layer's two attentions, at dilation d and 2d.
    time: [depth][2]Na1,
    /// The instrument layer's: keys along time (T × 5), and each query's
    /// biases (T × 5 rows × 25 keys) into the flattened 9 × 9 table.
    inst_keys: Array,
    inst_bias: Array,

    const Na1 = struct { len: c_int, keys: Array, bias: Array };

    fn init(ctx: *Ctx, gpa: Allocator, t: usize) !Index {
        var ix: Index = undefined;
        for (0..depth) |i| {
            const d = @as(usize, 1) << @intCast(i);
            // Padded up to the window, as allin1 does for short tracks.
            const len = @max(t, ks * d * 2);
            for (0..2) |a| ix.time[i][a] = try na1(ctx, gpa, len, d << @intCast(a));
        }
        const keys = try gpa.alloc(i32, t * ks);
        defer gpa.free(keys);
        const rel = try gpa.alloc(i32, t * ks);
        defer gpa.free(rel);
        window(t, 1, keys, rel);
        const bias = try gpa.alloc(i32, t * ks * ks * ks);
        defer gpa.free(bias);
        for (0..t) |x| for (0..ks) |r| for (0..ks) |kr| for (0..ks) |kc| {
            const row: i32 = @as(i32, @intCast(kr)) - @as(i32, @intCast(r)) + ks - 1;
            bias[((x * ks + r) * ks + kr) * ks + kc] = row * (2 * ks - 1) + rel[x * ks + kc];
        };
        ix.inst_keys = try ctx.fromSlice(i32, keys, &.{@intCast(t * ks)});
        ix.inst_bias = try ctx.fromSlice(i32, bias, &.{@intCast(bias.len)});
        return ix;
    }

    fn na1(ctx: *Ctx, gpa: Allocator, len: usize, d: usize) !Na1 {
        const keys = try gpa.alloc(i32, len * ks);
        defer gpa.free(keys);
        const rel = try gpa.alloc(i32, len * ks);
        defer gpa.free(rel);
        window(len, d, keys, rel);
        return .{
            .len = @intCast(len),
            .keys = try ctx.fromSlice(i32, keys, &.{@intCast(len * ks)}),
            .bias = try ctx.fromSlice(i32, rel, &.{@intCast(len * ks)}),
        };
    }
};

/// NATTEN's neighbourhoods: each position's `ks` keys, and their relative
/// positions (+ ks - 1) as bias indices.
pub fn window(len: usize, d: usize, keys: []i32, rel: []i32) void {
    const nh: isize = ks / 2;
    for (0..len) |i| {
        const g = i % d;
        const j: isize = @intCast(i / d);
        const lg: isize = @intCast((len - g + d - 1) / d);
        const start = @max(j - nh, 0) + if (j + nh >= lg) lg - j - nh - 1 else 0;
        for (0..ks) |k| {
            const kp = start + @as(isize, @intCast(k));
            keys[i * ks + k] = @intCast(kp * @as(isize, @intCast(d)) + @as(isize, @intCast(g)));
            rel[i * ks + k] = @intCast(kp - j + ks - 1);
        }
    }
}

/// One fold's forward on one track's frames, compiled: its elementwise chains
/// fused.
const FoldRun = struct {
    f: *const Fold,
    ix: *const Index,
    const C = mlx.Compiled(FoldRun, run);
    fn run(r: *FoldRun, ctx: *Ctx, spec: Array) Error!Array {
        return forward(ctx, r.f, spec, r.ix);
    }
};

fn forward(ctx: *Ctx, f: *const Fold, spec: Array, ix: *const Index) Error!Array {
    const t = mlx.dim(spec, 1);
    var x = try ctx.reshape(spec, &.{ insts, t, mlx.dim(spec, 2), 1 });
    x = try elu(ctx, try pool3(ctx, try conv(ctx, x, f.conv[0], 1)));
    x = try elu(ctx, try pool3(ctx, try conv(ctx, x, f.conv[1], 0)));
    x = try elu(ctx, try pool3(ctx, try conv(ctx, x, f.conv[2], 1)));
    x = try norm(ctx, try ctx.reshape(x, &.{ insts, t, dim }), f.emb_norm);
    for (0..depth) |i| {
        x = try timeLayer(ctx, x, &f.time[i], ix.time[i]);
        x = try ctx.reshape(try instLayer(ctx, try ctx.reshape(x, &.{ 1, insts, t, dim }), &f.inst[i], ix), &.{ insts, t, dim });
    }
    const h = try ctx.transpose(try norm(ctx, x, f.norm), &.{ 1, 0, 2 });
    return linear(ctx, try ctx.reshape(h, &.{ t, insts * dim }), f.head);
}

fn timeLayer(ctx: *Ctx, x: Array, l: *const Layer, ix: [2]Index.Na1) Error!Array {
    const t = mlx.dim(x, 1);
    var h = try norm(ctx, x, l.before);
    if (ix[0].len > t) h = try ctx.padAxis(h, 1, 0, ix[0].len - t);
    var s: [2]Array = undefined;
    for (&s, l.attn, ix) |*o, a, w| {
        var y = try linear(ctx, try na1d(ctx, h, a, w), a.out);
        if (w.len > t) y = try ctx.sliceAxis(y, 1, 0, t);
        o.* = try ctx.add(x, y);
    }
    const hidden = try ctx.concat(&s, -1);
    const short = try ctx.mul(try ctx.add(s[0], s[1]), try ctx.scalar(0.5));
    return ctx.add(short, try mlp(ctx, hidden, l));
}

fn instLayer(ctx: *Ctx, x: Array, l: *const Layer, ix: *const Index) Error!Array {
    // The four stems and a row of zeros: the window is 5 high.
    const h = try ctx.padAxis(try norm(ctx, x, l.before), 1, 0, ks - insts);
    const y = try ctx.sliceAxis(try linear(ctx, try na2d(ctx, h, l.attn[0], ix), l.attn[0].out), 1, 0, insts);
    const s = try ctx.add(x, y);
    return ctx.add(s, try mlp(ctx, s, l));
}

fn mlp(ctx: *Ctx, x: Array, l: *const Layer) Error!Array {
    return linear(ctx, try gelu(ctx, try linear(ctx, try norm(ctx, x, l.after), l.inter)), l.out);
}

/// (B, L, 24) → (B, 2, L, 12), q scaled.
fn split(ctx: *Ctx, x: Array, l: Lin, scale: bool) Error!Array {
    var y = try linear(ctx, x, l);
    if (scale) y = try ctx.mul(y, try ctx.scalar(1 / @sqrt(@as(f32, head_dim))));
    const b = mlx.dim(x, 0);
    const n = mlx.dim(x, 1);
    return ctx.transpose(try ctx.reshape(y, &.{ b, n, heads, head_dim }), &.{ 0, 2, 1, 3 });
}

fn na1d(ctx: *Ctx, x: Array, a: Attn, w: Index.Na1) Error!Array {
    const b = mlx.dim(x, 0);
    const n = mlx.dim(x, 1);
    const q = try ctx.reshape(try split(ctx, x, a.q, true), &.{ b, heads, n, 1, head_dim });
    const k = try ctx.reshape(try ctx.take(try split(ctx, x, a.k, false), w.keys, 2), &.{ b, heads, n, ks, head_dim });
    const v = try ctx.reshape(try ctx.take(try split(ctx, x, a.v, false), w.keys, 2), &.{ b, heads, n, ks, head_dim });
    const bias = try ctx.reshape(try ctx.take(a.rpb, w.bias, 1), &.{ heads, n, ks });
    const p = try ctx.softmax(try ctx.add(try ctx.sum(try ctx.mul(q, k), &.{-1}), bias), -1);
    const o = try ctx.sum(try ctx.mul(try ctx.reshape(p, &.{ b, heads, n, ks, 1 }), v), &.{3});
    return ctx.reshape(try ctx.transpose(o, &.{ 0, 2, 1, 3 }), &.{ b, n, dim });
}

/// Over (1, 5, T, 24): every query sees all 5 rows and 5 frames around it.
fn na2d(ctx: *Ctx, x: Array, a: Attn, ix: *const Index) Error!Array {
    const t = mlx.dim(x, 2);
    const rows = mlx.dim(x, 1);
    const flat = try ctx.reshape(x, &.{ rows, t, dim });
    // (1, 2, rows, T, 12)
    const per = struct {
        fn heads5(c: *Ctx, y: Array, r: c_int, n: c_int) Error!Array {
            return c.transpose(try c.reshape(y, &.{ 1, r, n, heads, head_dim }), &.{ 0, 3, 1, 2, 4 });
        }
        /// (1, 2, T, 25, 12): for each frame, its keys row by row.
        fn around(c: *Ctx, y: Array, keys: Array, r: c_int, n: c_int) Error!Array {
            const g = try c.reshape(try c.take(y, keys, 3), &.{ 1, heads, r, n, ks, head_dim });
            return c.reshape(try c.transpose(g, &.{ 0, 1, 3, 2, 4, 5 }), &.{ 1, heads, n, r * ks, head_dim });
        }
    };
    var q = try linear(ctx, flat, a.q);
    q = try ctx.mul(q, try ctx.scalar(1 / @sqrt(@as(f32, head_dim))));
    q = try ctx.transpose(try per.heads5(ctx, q, rows, t), &.{ 0, 1, 3, 2, 4 });
    const k = try per.around(ctx, try per.heads5(ctx, try linear(ctx, flat, a.k), rows, t), ix.inst_keys, rows, t);
    const v = try per.around(ctx, try per.heads5(ctx, try linear(ctx, flat, a.v), rows, t), ix.inst_keys, rows, t);
    const bias = try ctx.reshape(try ctx.take(a.rpb, ix.inst_bias, 1), &.{ 1, heads, t, rows, rows * ks });
    const s = try ctx.add(try ctx.matmul(q, try ctx.transpose(k, &.{ 0, 1, 2, 4, 3 })), bias);
    const o = try ctx.matmul(try ctx.softmax(s, -1), v);
    return ctx.reshape(try ctx.transpose(o, &.{ 0, 3, 2, 1, 4 }), &.{ 1, rows, t, dim });
}

fn conv(ctx: *Ctx, x: Array, c: Lin, pad_t: c_int) Error!Array {
    return ctx.add(try ctx.conv2d(x, c.w, .{ 1, 1 }, .{ pad_t, 0 }), c.b);
}

/// Max over 3 along frequency, stride 3.
fn pool3(ctx: *Ctx, x: Array) Error!Array {
    const sh = mlx.shape(x);
    const w = @divFloor(sh[2], 3);
    const y = try ctx.sliceAxis(x, 2, 0, w * 3);
    return ctx.max(try ctx.reshape(y, &.{ sh[0], sh[1], w, 3, sh[3] }), &.{3});
}

fn elu(ctx: *Ctx, x: Array) Error!Array {
    const zero = try ctx.scalar(0);
    return ctx.add(try ctx.maximum(x, zero), try ctx.minimum(try ctx.sub(try ctx.exp(x), try ctx.scalar(1)), zero));
}

fn gelu(ctx: *Ctx, x: Array) Error!Array {
    const e = try ctx.erf(try ctx.mul(x, try ctx.scalar(std.math.sqrt1_2)));
    return ctx.mul(try ctx.mul(x, try ctx.add(e, try ctx.scalar(1))), try ctx.scalar(0.5));
}

fn norm(ctx: *Ctx, x: Array, n: Norm) Error!Array {
    return ctx.layerNorm(x, n.w, n.b, eps);
}

fn linear(ctx: *Ctx, x: Array, l: Lin) Error!Array {
    return ctx.add(try ctx.matmul(x, l.w), l.b);
}

/// madmom's LogarithmicFilterbank as allin1 uses it: 12 bands an octave from
/// 30 Hz to 17 kHz around A4 = 440 Hz, on the bins of a 2048-point FFT at
/// 44.1 kHz, each frequency on its nearest bin, duplicates dropped, triangles
/// from one bin to the next but one, normalized to sum 1, overlaps kept at
/// their maximum. (n_bins × bands), row-major.
pub fn filterbank(gpa: Allocator) !struct { data: []f32, bands: usize } {
    const bin_hz = @as(f64, sample_rate) / frame;
    var bins: std.ArrayList(usize) = .empty;
    defer bins.deinit(gpa);
    const lo = @floor(@log2(30.0 / 440.0) * 12);
    const hi = @ceil(@log2(17000.0 / 440.0) * 12);
    var k: f64 = lo;
    while (k < hi) : (k += 1) {
        const f = 440 * std.math.pow(f64, 2, k / 12);
        if (f < 30 or f > 17000) continue;
        // The bin at or above, or the one below when nearer.
        var i: usize = @intFromFloat(@ceil(f / bin_hz));
        i = std.math.clamp(i, 1, n_bins - 1);
        const left = @as(f64, @floatFromInt(i - 1)) * bin_hz;
        const right = @as(f64, @floatFromInt(i)) * bin_hz;
        if (f - left < right - f) i -= 1;
        if (bins.items.len == 0 or bins.items[bins.items.len - 1] != i) try bins.append(gpa, i);
    }
    const bands = bins.items.len - 2;
    const fb = try gpa.alloc(f32, n_bins * bands);
    @memset(fb, 0);
    var tri: [n_bins]f32 = undefined;
    for (0..bands) |b| {
        const start = bins.items[b];
        var center = bins.items[b + 1];
        var stop = bins.items[b + 2];
        if (stop - start < 2) {
            center = start;
            stop = start + 1;
        }
        const c = center - start;
        const n = stop - start;
        var total: f32 = 0;
        for (0..n) |j| {
            const v: f64 = if (j < c)
                @as(f64, @floatFromInt(j)) / @as(f64, @floatFromInt(c))
            else
                1 - @as(f64, @floatFromInt(j - c)) / @as(f64, @floatFromInt(n - c));
            tri[j] = @floatCast(v);
            total += tri[j];
        }
        for (0..n) |j| {
            const at = (start + j) * bands + b;
            fb[at] = @max(fb[at], tri[j] / total);
        }
    }
    return .{ .data = fb, .bands = bands };
}

pub const Section = struct {
    /// Seconds.
    start: f64,
    label: []const u8,
    /// The label's mean probability over the section.
    p: f32,
    /// How much the change stands out where the section starts (0 for the first).
    strength: f32,
};

/// allin1's functional structure from the frame logits: section-change
/// probabilities kept where they peak within ±48 frames, then within ±12 s
/// and above the mean of the 12 s either side; each section labelled with the
/// label most likely on average over it (labels named alike as one).
pub fn sections(gpa: Allocator, l: []const f32, names: []const []const u8) ![]Section {
    const outputs_ = 3 + names.len;
    const t = l.len / outputs_;
    const sec = try gpa.alloc(f32, t);
    defer gpa.free(sec);
    for (sec, 0..) |*s, i| s.* = 1 / (1 + @exp(-l[i * outputs_ + 2]));
    const lm = try gpa.alloc(f32, t);
    defer gpa.free(lm);
    const r1 = 48;
    for (lm, 0..) |*o, i| {
        var m: f32 = -std.math.inf(f32);
        for (i -| r1..@min(t, i + r1 + 1)) |j| m = @max(m, sec[j]);
        o.* = if (sec[i] == m) sec[i] else 0;
    }
    const w = 12 * fps;
    // Prefix sums of `lm` for the means either side, zeros beyond the ends.
    const pre = try gpa.alloc(f64, t + 1);
    defer gpa.free(pre);
    pre[0] = 0;
    for (lm, 0..) |v, i| pre[i + 1] = pre[i] + v;
    var starts: std.ArrayList(usize) = .empty;
    defer starts.deinit(gpa);
    var strengths: std.ArrayList(f32) = .empty;
    defer strengths.deinit(gpa);
    try starts.append(gpa, 0);
    try strengths.append(gpa, 0);
    for (lm, 0..) |v, i| {
        if (v <= 0) continue;
        var top = true;
        for (i -| w..@min(t, i + w + 1)) |j| if (lm[j] > v) {
            top = false;
            break;
        };
        if (!top) continue;
        const past = (pre[i] - pre[i -| w]) / w;
        const future = (pre[@min(t, i + 1 + w)] - pre[i + 1]) / w;
        const s: f32 = @floatCast(v - (past + future) / 2);
        if (s <= 0) continue;
        if (i == 0) {
            strengths.items[0] = s;
        } else {
            try starts.append(gpa, i);
            try strengths.append(gpa, s);
        }
    }
    const out = try gpa.alloc(Section, starts.items.len);
    errdefer gpa.free(out);
    for (out, starts.items, strengths.items, 0..) |*o, a, s, k| {
        const b = if (k + 1 < starts.items.len) starts.items[k + 1] else t;
        var mean: [16]f64 = @splat(0);
        for (a..b) |i| {
            const row = l[i * outputs_ + 3 ..][0..names.len];
            var mx: f32 = row[0];
            for (row) |x| mx = @max(mx, x);
            var z: f64 = 0;
            for (row) |x| z += @exp(x - mx);
            for (mean[0..names.len], row) |*m, x| m.* += @exp(x - mx) / z;
        }
        var named: [16]f64 = @splat(0);
        for (names, 0..) |x, j| for (names, 0..) |y, c| {
            if (std.mem.eql(u8, x, y)) named[j] += mean[c];
        };
        var best: usize = 0;
        for (named[0..names.len], 0..) |m, j| if (m > named[best]) {
            best = j;
        };
        o.* = .{
            .start = @as(f64, @floatFromInt(a)) * hop / sample_rate,
            .label = names[best],
            .p = @floatCast(named[best] / @as(f64, @floatFromInt(b - a))),
            .strength = s,
        };
    }
    return out;
}

const Loader = struct {
    ctx: *Ctx,
    ck: *const torch.Checkpoint,
    buf: [160]u8 = undefined,

    fn get(l: *Loader, comptime fmt: []const u8, args: anytype) Error!Array {
        const key = std.fmt.bufPrint(&l.buf, fmt, args) catch return error.Mlx;
        const t = l.ck.tensors.get(key) orelse {
            std.log.err("the checkpoint has no {s}: not allin1?", .{key});
            return error.Mlx;
        };
        const a = try l.ctx.fromBytes(switch (t.dtype) {
            .float16 => .float16,
            .bfloat16 => .bfloat16,
            .float32 => .float32,
        }, t.data, t.shape);
        return if (mlx.dtype(a) == .float32) a else l.ctx.astype(a, .float32);
    }

    /// Weight (out, in) as (in, out).
    fn linear(l: *Loader, comptime p: []const u8, args: anytype) Error!Lin {
        return .{
            .w = try l.ctx.contiguous(try l.ctx.transpose(try l.get(p ++ ".weight", args), &.{ 1, 0 })),
            .b = try l.get(p ++ ".bias", args),
        };
    }

    fn norm(l: *Loader, comptime p: []const u8, args: anytype) Error!Norm {
        return .{ .w = try l.get(p ++ ".weight", args), .b = try l.get(p ++ ".bias", args) };
    }

    /// Weight (O, I, kH, kW) as (O, kH, kW, I).
    fn conv(l: *Loader, comptime p: []const u8) Error!Lin {
        return .{
            .w = try l.ctx.contiguous(try l.ctx.transpose(try l.get(p ++ ".weight", .{}), &.{ 0, 2, 3, 1 })),
            .b = try l.get(p ++ ".bias", .{}),
        };
    }

    fn attn(l: *Loader, comptime p: []const u8, args: anytype) Error!Attn {
        const rpb = try l.get(p ++ ".self.rpb", args);
        return .{
            .q = try l.linear(p ++ ".self.query", args),
            .k = try l.linear(p ++ ".self.key", args),
            .v = try l.linear(p ++ ".self.value", args),
            // 2D tables flattened: row × 9 + column.
            .rpb = try l.ctx.reshape(rpb, &.{ heads, -1 }),
            .out = try l.linear(p ++ ".output.dense", args),
        };
    }

    fn layer(l: *Loader, comptime p: []const u8, i: usize, comptime double: bool) Error!Layer {
        const a = try l.attn(p ++ ".attention", .{i});
        return .{
            .before = try l.norm(p ++ ".layernorm_before", .{i}),
            .attn = .{ a, if (double) try l.attn(p ++ ".attention2", .{i}) else a },
            .after = try l.norm(p ++ ".layernorm_after", .{i}),
            .inter = try l.linear(p ++ ".intermediate.dense", .{i}),
            .out = try l.linear(p ++ ".output.dense", .{i}),
        };
    }

    fn fold(l: *Loader) Error!Fold {
        var f: Fold = undefined;
        f.conv = .{ try l.conv("embeddings.conv0"), try l.conv("embeddings.conv1"), try l.conv("embeddings.conv2") };
        f.emb_norm = try l.norm("embeddings.norm", .{});
        for (0..depth) |i| {
            f.time[i] = try l.layer("encoder.layers.{d}.timelayer", i, true);
            f.inst[i] = try l.layer("encoder.layers.{d}.instlayer", i, false);
        }
        f.norm = try l.norm("norm", .{});
        var ws: [5]Array = undefined;
        var bs: [5]Array = undefined;
        inline for (.{ "beat", "downbeat", "section" }, 0..) |h, k| {
            ws[k] = try l.get(h ++ "_classifier.classifier.weight", .{});
            bs[k] = try l.get(h ++ "_classifier.classifier.bias", .{});
        }
        // The joint checkpoint keeps a head per dataset: Raveform's.
        const joint = l.ck.tensors.get("function_classifier.raveform.classifier.weight") != null;
        const function = if (joint) "function_classifier.raveform.classifier" else "function_classifier.classifier";
        ws[3] = try l.get("{s}.weight", .{function});
        bs[3] = try l.get("{s}.bias", .{function});
        var n: usize = 4;
        if (l.ck.tensors.get("dataset_classifier.weight") != null) {
            ws[4] = try l.get("dataset_classifier.weight", .{});
            bs[4] = try l.get("dataset_classifier.bias", .{});
            n = 5;
        }
        f.head = .{
            .w = try l.ctx.contiguous(try l.ctx.transpose(try l.ctx.concat(ws[0..n], 0), &.{ 1, 0 })),
            .b = try l.ctx.concat(bs[0..n], 0),
        };
        f.outs = @intCast(mlx.dim(f.head.w, 1));
        return f;
    }
};

test "NATTEN's windows: shifted at the ends, per dilation group" {
    var keys: [12 * ks]i32 = undefined;
    var rel: [12 * ks]i32 = undefined;
    window(12, 2, &keys, &rel);
    // Position 0 (group 0, index 0): group 0 is 0, 2, …, 10; the first five.
    try std.testing.expectEqualSlices(i32, &.{ 0, 2, 4, 6, 8 }, keys[0..ks]);
    try std.testing.expectEqualSlices(i32, &.{ 4, 5, 6, 7, 8 }, rel[0..ks]);
    // Position 11 (group 1, index 5 of 6): the last five of 1, 3, …, 11.
    try std.testing.expectEqualSlices(i32, &.{ 3, 5, 7, 9, 11 }, keys[11 * ks ..][0..ks]);
    try std.testing.expectEqualSlices(i32, &.{ 0, 1, 2, 3, 4 }, rel[11 * ks ..][0..ks]);
    // Position 6 (group 0, index 3): centred.
    try std.testing.expectEqualSlices(i32, &.{ 2, 4, 6, 8, 10 }, keys[6 * ks ..][0..ks]);
    try std.testing.expectEqualSlices(i32, &.{ 2, 3, 4, 5, 6 }, rel[6 * ks ..][0..ks]);
}

test "madmom's log filterbank: 81 bands" {
    const fb = try filterbank(std.testing.allocator);
    defer std.testing.allocator.free(fb.data);
    try std.testing.expectEqual(@as(usize, 81), fb.bands);
    for (0..fb.bands) |b| {
        var s: f32 = 0;
        for (0..n_bins) |i| s += fb.data[i * fb.bands + b];
        try std.testing.expect(s > 0.5 and s <= 1.0001);
    }
}

test "sections: labels named alike count as one" {
    const gpa = std.testing.allocator;
    // Two frames a section, no change: one section. Per frame the two intros
    // each 0.35, drop 0.3: as one, intro wins.
    const n = club_outputs;
    var l: [3 * n]f32 = @splat(-20);
    for (0..3) |i| {
        l[i * n + 2] = -200;
        l[i * n + 3 + 2] = @log(@as(f32, 0.35));
        l[i * n + 3 + 4] = @log(@as(f32, 0.35));
        l[i * n + 3 + 10] = @log(@as(f32, 0.3));
    }
    const s = try sections(gpa, &l, &club_labels);
    defer gpa.free(s);
    try std.testing.expectEqual(@as(usize, 1), s.len);
    try std.testing.expectEqualStrings("intro", s[0].label);
    try std.testing.expectApproxEqAbs(@as(f32, 0.7), s[0].p, 1e-3);
}
