//! MAEST (Alonso-Jiménez et al. 2023, MTG, github.com/palonso/MAEST): music
//! styles from 30 s of log-mel spectrogram, inference only, on MLX. Weights:
//! the authors' Hugging Face export, discogs-maest-30s-pw-129e-519l
//! (model.safetensors and config.json, 519 Discogs styles), an Audio
//! Spectrogram Transformer: 16×16 patches every 10 bins and 10 frames, a CLS
//! and a distillation token, 12 pre-norm layers, their two outputs averaged.

const std = @import("std");
const mlx = @import("mlx.zig");
const store = @import("store.zig");
const torch = @import("torch.zig");
const safetensors = @import("safetensors.zig");
const Allocator = std.mem.Allocator;
const Array = mlx.Array;
const Ctx = mlx.Ctx;
const Error = mlx.Error;

pub const sample_rate = 16000;
pub const n_fft = 512;
pub const hop = 256;
pub const n_bins = n_fft / 2 + 1;
pub const n_mels = 96;
/// Frames per window: the training excerpt, 30 s.
pub const frames = 1876;
pub const window_samples = frames * hop;
/// A track's last window counts only when this long.
const min_samples = 10 * sample_rate;
/// The training set's log-mel statistics (Discogs20), as the feature extractor uses them.
pub const mel_mean = 2.06755686098554;
pub const mel_std = 1.268292820667291;
const heads = 12;
const embedding_layer = 7;
pub const embedding_size = 3 * 768;
const ln_eps = 1e-6;

const Lin = struct { w: Array, b: Array };
const Norm = struct { w: Array, b: Array };
const Layer = struct { ln1: Norm, qkv: Lin, out: Lin, ln2: Norm, fc1: Lin, fc2: Lin };

pub const Model = struct {
    ctx: Ctx,
    arena: std.heap.ArenaAllocator,
    labels: []const []const u8,
    patch: Lin,
    prefix: Array,
    pos: Array,
    layers: [12]Layer,
    norm: Norm,
    head_norm: Norm,
    head: Lin,
    window: Array,
    mel: Array,
    /// `forward` compiled: each window's logits, then its embedding.
    compiled: Compiled,

    /// `dir` holds model.safetensors and config.json (for the labels).
    pub fn load(gpa: Allocator, io: std.Io, dir: []const u8) !*Model {
        const m = try gpa.create(Model);
        errdefer gpa.destroy(m);
        m.arena = .init(gpa);
        errdefer m.arena.deinit();
        m.labels = try readLabels(m.arena.allocator(), io, dir);

        const path = try std.fs.path.join(gpa, &.{ dir, "model.safetensors" });
        defer gpa.free(path);
        var ck = try safetensors.load(gpa, io, path);
        defer ck.deinit();
        m.ctx = Ctx.init(gpa);
        errdefer m.ctx.deinit();
        var l: Loader = .{ .ctx = &m.ctx, .ck = &ck };
        const ctx = &m.ctx;

        const p = "audio_spectrogram_transformer.";
        m.patch = .{
            .w = try ctx.contiguous(try ctx.transpose(try l.get(p ++ "embeddings.patch_embeddings.projection.weight"), &.{ 0, 2, 3, 1 })),
            .b = try l.get(p ++ "embeddings.patch_embeddings.projection.bias"),
        };
        const pos = try l.get(p ++ "embeddings.position_embeddings");
        const tokens = try ctx.concat(&.{ try l.get(p ++ "embeddings.cls_token"), try l.get(p ++ "embeddings.distillation_token") }, 1);
        m.prefix = try ctx.add(tokens, try ctx.sliceAxis(pos, 1, 0, 2));
        m.pos = try ctx.contiguous(try ctx.sliceAxis(pos, 1, 2, mlx.dim(pos, 1)));
        for (&m.layers, 0..) |*layer, i| {
            var b: [96]u8 = undefined;
            const q = std.fmt.bufPrint(&b, p ++ "encoder.layer.{d}.", .{i}) catch unreachable;
            const qw = try l.linear(q, "attention.attention.query");
            const kw = try l.linear(q, "attention.attention.key");
            const vw = try l.linear(q, "attention.attention.value");
            layer.* = .{
                .ln1 = try l.norm(q, "layernorm_before"),
                .qkv = .{ .w = try ctx.concat(&.{ qw.w, kw.w, vw.w }, 1), .b = try ctx.concat(&.{ qw.b, kw.b, vw.b }, 0) },
                .out = try l.linear(q, "attention.output.dense"),
                .ln2 = try l.norm(q, "layernorm_after"),
                .fc1 = try l.linear(q, "intermediate.dense"),
                .fc2 = try l.linear(q, "output.dense"),
            };
        }
        m.norm = try l.norm(p, "layernorm");
        m.head_norm = try l.norm("", "classifier.layernorm");
        m.head = try l.linear("", "classifier.dense");
        if (3 * mlx.dim(m.prefix, 2) != embedding_size) {
            std.log.err("{s}: width {d}, not 768", .{ dir, mlx.dim(m.prefix, 2) });
            return error.Mlx;
        }
        if (mlx.dim(m.head.w, 1) != m.labels.len) {
            std.log.err("{s}: {d} outputs for {d} labels", .{ dir, mlx.dim(m.head.w, 1), m.labels.len });
            return error.Mlx;
        }
        try m.constants();
        try mlx.eval(m.ctx.owned.items);
        m.compiled = try Compiled.init(gpa, m);
        return m;
    }

    pub fn deinit(m: *Model) void {
        const gpa = m.ctx.gpa;
        m.compiled.deinit();
        m.ctx.deinit();
        m.arena.deinit();
        gpa.destroy(m);
    }

    /// The feature extractor's (transformers' audio_utils): periodic Hann
    /// window, power spectrum, Slaney mel scale from 0 to 8 kHz with Slaney
    /// (area) normalization.
    fn constants(m: *Model) !void {
        const win = window();
        m.window = try m.ctx.fromSlice(f32, &win, &.{n_fft});
        const fb = try melBank(m.ctx.gpa);
        defer m.ctx.gpa.free(fb);
        m.mel = try m.ctx.fromSlice(f32, fb, &.{ n_bins, n_mels });
    }

    /// The normalized log-mel spectrogram (1876, 96) of one window of mono
    /// audio at 16 kHz: centred frames with zero padding, log10(1 + 10⁴ x),
    /// zero frames after a short window's end.
    fn spectrogram(m: *const Model, ctx: *Ctx, gpa: Allocator, chunk: []const f32) !Array {
        const pad = n_fft / 2;
        const padded = try gpa.alloc(f32, chunk.len + 2 * pad);
        defer gpa.free(padded);
        @memset(padded, 0);
        @memcpy(padded[pad..][0..chunk.len], chunk);
        const n: c_int = @intCast(@min(frames, 1 + chunk.len / hop));
        const sig = try ctx.fromSlice(f32, padded, &.{@intCast(padded.len)});
        const fr = try ctx.asStrided(sig, &.{ n, n_fft }, &.{ hop, 1 }, 0);
        const spec = try ctx.rfft(try ctx.mul(fr, m.window), n_fft, -1);
        const re = try ctx.real(spec);
        const im = try ctx.imag(spec);
        const power = try ctx.add(try ctx.mul(re, re), try ctx.mul(im, im));
        var x = try ctx.mul(try ctx.log1p(try ctx.mul(try ctx.matmul(power, m.mel), try ctx.scalar(1e4))), try ctx.scalar(1.0 / @log(10.0)));
        if (n < frames) x = try ctx.padAxis(x, 0, 0, frames - n);
        return ctx.mul(try ctx.sub(x, try ctx.scalar(mel_mean)), try ctx.scalar(0.5 / mel_std));
    }

    pub const Out = struct { logits: Array, embedding: Array };

    /// Logits (B, labels) of normalized spectrogram windows (B, 1876, 96),
    /// and their embeddings (B, 3 × 768): after the seventh layer, the CLS
    /// token, the distillation token and the patches' mean, as the authors'
    /// own embeddings for other tasks.
    pub fn forward(m: *const Model, ctx: *Ctx, spect: Array) Error!Out {
        const b = mlx.dim(spect, 0);
        const d = mlx.dim(m.prefix, 2);
        var x = try ctx.reshape(try ctx.transpose(spect, &.{ 0, 2, 1 }), &.{ b, n_mels, frames, 1 });
        x = try ctx.conv2d(x, m.patch.w, .{ 10, 10 }, .{ 0, 0 });
        x = try ctx.add(try ctx.reshape(x, &.{ b, -1, d }), m.patch.b);
        x = try ctx.concat(&.{ try ctx.broadcastTo(m.prefix, &.{ b, 2, d }), try ctx.add(x, m.pos) }, 1);
        var embedding: Array = undefined;
        for (m.layers, 1..) |layer, n| {
            x = try ctx.add(x, try attention(ctx, try layerNorm(ctx, x, layer.ln1), layer));
            const h = try gelu(ctx, try linear(ctx, try layerNorm(ctx, x, layer.ln2), layer.fc1));
            x = try ctx.add(x, try linear(ctx, h, layer.fc2));
            if (n == embedding_layer) {
                const tokens = try ctx.reshape(try ctx.sliceAxis(x, 1, 0, 2), &.{ b, 2 * d });
                const patches = try ctx.reshape(try ctx.mean(try ctx.sliceAxis(x, 1, 2, mlx.dim(x, 1)), &.{1}), &.{ b, d });
                embedding = try ctx.concat(&.{ tokens, patches }, 1);
            }
        }
        // Each token is normalized on its own: only the first two are needed.
        const pooled = try ctx.reshape(try ctx.mean(try layerNorm(ctx, try ctx.sliceAxis(x, 1, 0, 2), m.norm), &.{1}), &.{ b, d });
        return .{ .logits = try linear(ctx, try layerNorm(ctx, pooled, m.head_norm), m.head), .embedding = embedding };
    }

    fn traced(m: *Model, ctx: *Ctx, spect: Array) Error!Array {
        const y = try m.forward(ctx, spect);
        return ctx.concat(&.{ y.logits, y.embedding }, 1);
    }
};

const Compiled = mlx.Compiled(Model, Model.traced);

/// The feature extractor's (transformers' audio_utils) periodic Hann window.
pub fn window() [n_fft]f32 {
    var win: [n_fft]f32 = undefined;
    for (&win, 0..) |*w, i| w.* = @floatCast(0.5 - 0.5 * @cos(2 * std.math.pi * @as(f64, @floatFromInt(i)) / n_fft));
    return win;
}

/// Its mel filters (n_bins × n_mels): Slaney mel scale from 0 to 8 kHz,
/// Slaney (area) normalization.
pub fn melBank(gpa: Allocator) ![]f32 {
    const fb = try gpa.alloc(f32, n_bins * n_mels);
    var f_pts: [n_mels + 2]f64 = undefined;
    const hi = hzToMel(sample_rate / 2);
    for (&f_pts, 0..) |*f, k| f.* = melToHz(hi * @as(f64, @floatFromInt(k)) / (n_mels + 1));
    for (0..n_bins) |i| {
        const hz = @as(f64, @floatFromInt(i)) * (sample_rate / 2) / (n_bins - 1);
        for (0..n_mels) |j| {
            const down = (hz - f_pts[j]) / (f_pts[j + 1] - f_pts[j]);
            const up = (f_pts[j + 2] - hz) / (f_pts[j + 2] - f_pts[j + 1]);
            fb[i * n_mels + j] = @floatCast(@max(0, @min(down, up)) * 2 / (f_pts[j + 2] - f_pts[j]));
        }
    }
    return fb;
}

/// Where a track's windows start: every 30 s, the last only when at least
/// 10 s long (or when it is the only one), at most `max` of them spread over
/// the track.
pub fn windows(gpa: Allocator, len: usize, max: usize) ![]usize {
    var n = len / window_samples;
    if (len % window_samples >= min_samples or n == 0) n += 1;
    const k = @min(n, max);
    const out = try gpa.alloc(usize, k);
    for (out, 0..) |*s, i| s.* = (if (k == n) i else i * (n - 1) / @max(k - 1, 1)) * window_samples;
    return out;
}

pub const Dump = struct {
    spect: std.ArrayList(f32) = .empty,
    logits: std.ArrayList(f32) = .empty,
    embedding: std.ArrayList(f32) = .empty,

    pub fn clear(d: *Dump) void {
        d.spect.clearRetainingCapacity();
        d.logits.clearRetainingCapacity();
        d.embedding.clearRetainingCapacity();
    }

    pub fn deinit(d: *Dump, gpa: Allocator) void {
        d.spect.deinit(gpa);
        d.logits.deinit(gpa);
        d.embedding.deinit(gpa);
    }
};

pub const Scores = struct {
    /// Per label, the sigmoid of its logit averaged over the windows.
    mean: []f32,
    /// The windows' embeddings averaged.
    embedding: []f32,
    windows: usize,

    pub fn deinit(s: Scores, gpa: Allocator) void {
        gpa.free(s.mean);
        gpa.free(s.embedding);
    }
};

/// Styles of a track, mono at 16 kHz, from at most `max_windows` windows,
/// `batch` per forward pass. `dump`, when given, receives each window's
/// spectrogram (1876 × 96), logits and embedding.
pub fn classify(m: *const Model, gpa: Allocator, mono: []const f32, batch: usize, max_windows: usize, dump: ?*Dump) !Scores {
    const starts = try windows(gpa, mono.len, max_windows);
    defer gpa.free(starts);
    const n_labels = m.labels.len;
    const mean = try gpa.alloc(f32, n_labels);
    errdefer gpa.free(mean);
    @memset(mean, 0);
    const emb = try gpa.alloc(f32, embedding_size);
    errdefer gpa.free(emb);
    @memset(emb, 0);
    var ctx = Ctx.init(gpa);
    defer ctx.deinit();
    var i: usize = 0;
    while (i < starts.len) {
        const n = @min(batch, starts.len - i);
        var parts: [64]Array = undefined;
        for (starts[i .. i + n], 0..) |s, k| parts[k] = try m.spectrogram(&ctx, gpa, mono[s..@min(mono.len, s + window_samples)]);
        const spect = try ctx.stack(parts[0..n], 0);
        // Each row: the window's logits, then its embedding.
        const both = try m.compiled.apply(&ctx, spect);
        const p = try ctx.sigmoid(try ctx.sliceAxis(both, 1, 0, @intCast(n_labels)));
        if (dump != null) ctx.releaseAllButThese(&.{ spect, both, p }) else ctx.releaseAllButThese(&.{ both, p });
        if (dump != null) try mlx.eval(&.{ spect, both, p }) else try mlx.eval(&.{ both, p });
        const v = mlx.dataF32(p);
        const rows = mlx.dataF32(both);
        const row = n_labels + embedding_size;
        if (dump) |out| try out.spect.appendSlice(gpa, mlx.dataF32(spect));
        for (0..n) |k| {
            const e = rows[k * row + n_labels ..][0..embedding_size];
            for (mean, v[k * n_labels ..][0..n_labels]) |*acc, x| acc.* += x;
            for (emb, e) |*acc, x| acc.* += x;
            if (dump) |out| {
                try out.logits.appendSlice(gpa, rows[k * row ..][0..n_labels]);
                try out.embedding.appendSlice(gpa, e);
            }
        }
        ctx.release();
        i += n;
    }
    for (mean) |*x| x.* /= @floatFromInt(starts.len);
    for (emb) |*x| x.* /= @floatFromInt(starts.len);
    return .{ .mean = mean, .embedding = emb, .windows = starts.len };
}

/// config.json's id2label, in label order.
pub fn readLabels(arena: Allocator, io: std.Io, dir: []const u8) ![]const []const u8 {
    const path = try std.fs.path.join(arena, &.{ dir, "config.json" });
    const bytes = (try store.read(io, arena, path, .limited(1 << 22))).bytes;
    const Config = struct { id2label: std.json.ArrayHashMap([]const u8) };
    const c = std.json.parseFromSliceLeaky(Config, arena, bytes, .{ .ignore_unknown_fields = true }) catch {
        std.log.err("{s}: no id2label", .{path});
        return error.BadConfig;
    };
    const out = try arena.alloc([]const u8, c.id2label.map.count());
    var it = c.id2label.map.iterator();
    while (it.next()) |e| {
        const i = std.fmt.parseInt(usize, e.key_ptr.*, 10) catch return error.BadConfig;
        if (i >= out.len) return error.BadConfig;
        out[i] = e.value_ptr.*;
    }
    return out;
}

fn hzToMel(f: f64) f64 {
    return if (f < 1000) f * 3 / 200 else 15 + @log(f / 1000) * 27 / @log(@as(f64, 6.4));
}

fn melToHz(m: f64) f64 {
    return if (m < 15) m * 200 / 3 else 1000 * @exp(@log(@as(f64, 6.4)) / 27 * (m - 15));
}

/// Exact GELU, as transformers' "gelu".
fn gelu(ctx: *Ctx, x: Array) Error!Array {
    const e = try ctx.erf(try ctx.mul(x, try ctx.scalar(std.math.sqrt1_2)));
    return ctx.mul(try ctx.mul(x, try ctx.add(e, try ctx.scalar(1))), try ctx.scalar(0.5));
}

fn linear(ctx: *Ctx, x: Array, l: Lin) Error!Array {
    return ctx.add(try ctx.matmul(x, l.w), l.b);
}

fn layerNorm(ctx: *Ctx, x: Array, n: Norm) Error!Array {
    return ctx.layerNorm(x, n.w, n.b, ln_eps);
}

fn attention(ctx: *Ctx, x: Array, l: Layer) Error!Array {
    const b = mlx.dim(x, 0);
    const len = mlx.dim(x, 1);
    const d = mlx.dim(x, 2);
    const hd = @divExact(d, heads);
    const qkv = try ctx.transpose(try ctx.reshape(try linear(ctx, x, l.qkv), &.{ b, len, 3, heads, hd }), &.{ 2, 0, 3, 1, 4 });
    var p: [3]Array = undefined;
    for (&p, 0..) |*y, i| y.* = try ctx.reshape(try ctx.sliceAxis(qkv, 0, @intCast(i), @intCast(i + 1)), &.{ b, heads, len, hd });
    const o = try ctx.attention(p[0], p[1], p[2], 1 / @sqrt(@as(f32, @floatFromInt(hd))));
    return linear(ctx, try ctx.reshape(try ctx.transpose(o, &.{ 0, 2, 1, 3 }), &.{ b, len, d }), l.out);
}

/// Parameters by name, float32; linear weights (out, in) as (in, out).
const Loader = struct {
    ctx: *Ctx,
    ck: *const torch.Checkpoint,

    fn get(l: *Loader, key: []const u8) Error!Array {
        const t = l.ck.tensors.get(key) orelse {
            std.log.err("the weights have no {s}: not MAEST?", .{key});
            return error.Mlx;
        };
        const a = try l.ctx.fromBytes(switch (t.dtype) {
            .float16 => .float16,
            .bfloat16 => .bfloat16,
            .float32 => .float32,
        }, t.data, t.shape);
        return if (mlx.dtype(a) == .float32) a else l.ctx.astype(a, .float32);
    }

    fn sub(l: *Loader, prefix: []const u8, name: []const u8, field: []const u8) Error!Array {
        var b: [160]u8 = undefined;
        return l.get(std.fmt.bufPrint(&b, "{s}{s}.{s}", .{ prefix, name, field }) catch return error.Mlx);
    }

    fn linear(l: *Loader, prefix: []const u8, name: []const u8) Error!Lin {
        const w = try l.ctx.contiguous(try l.ctx.transpose(try l.sub(prefix, name, "weight"), &.{ 1, 0 }));
        return .{ .w = w, .b = try l.sub(prefix, name, "bias") };
    }

    fn norm(l: *Loader, prefix: []const u8, name: []const u8) Error!Norm {
        return .{ .w = try l.sub(prefix, name, "weight"), .b = try l.sub(prefix, name, "bias") };
    }
};

test "windows every 30 s, a short last one dropped, a long track sampled" {
    const gpa = std.testing.allocator;
    const w = window_samples;
    const cases = [_]struct { len: usize, max: usize, want: []const usize }{
        .{ .len = 5 * sample_rate, .max = 8, .want = &.{0} },
        .{ .len = 2 * w + min_samples - 1, .max = 8, .want = &.{ 0, w } },
        .{ .len = 2 * w + min_samples, .max = 8, .want = &.{ 0, w, 2 * w } },
        .{ .len = 9 * w, .max = 3, .want = &.{ 0, 4 * w, 8 * w } },
    };
    for (cases) |c| {
        const s = try windows(gpa, c.len, c.max);
        defer gpa.free(s);
        try std.testing.expectEqualSlices(usize, c.want, s);
    }
}
