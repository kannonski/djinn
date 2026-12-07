//! Beat This! (Foscarin, Schlüter and Widmer 2024, github.com/CPJKU/beat_this,
//! MIT): beats and downbeats from a log-mel spectrogram, inference only, on
//! MLX. Weights: the authors' Lightning checkpoint (final0.ckpt; small0.ckpt
//! works too, sizes come from the tensors), read with torch.zig. Channels-last
//! throughout: the frontend as (B, F, T, C), the transformer as (B, T, C).

const std = @import("std");
const mlx = @import("mlx.zig");
const torch = @import("torch.zig");
const Allocator = std.mem.Allocator;
const Array = mlx.Array;
const Ctx = mlx.Ctx;
const Error = mlx.Error;

pub const sample_rate = 22050;
pub const fps = 50;
pub const hop = 441;
pub const n_fft = 1024;
pub const n_bins = n_fft / 2 + 1;
pub const n_mels = 128;
/// Frames per forward pass: the training excerpt, 30 s.
pub const chunk = 1500;
/// Frames at each end of a chunk whose predictions are not kept.
const border = 6;
const head_dim = 32;

const Lin = struct { w: Array, b: ?Array };
const Affine = struct { scale: Array, shift: Array };
const Attn = struct { norm: Array, qkv: Lin, gates: Lin, out: Lin, heads: c_int };
const FF = struct { norm: Array, l1: Lin, l2: Lin };
const Block = struct { attn_f: Attn, ff_f: FF, attn_t: Attn, ff_t: FF, conv: Array, norm: Affine };
const Layer = struct { attn: Attn, ff: FF };

pub const Model = struct {
    ctx: Ctx,
    bn1d: Affine,
    stem: Array,
    bn2d: Affine,
    blocks: [3]Block,
    linear: Lin,
    layers: []Layer,
    norm: Array,
    head: Lin,
    window: Array,
    mel: Array,
    /// `forward` compiled: a third faster, a chunk at a time.
    compiled: Compiled,

    pub fn load(gpa: Allocator, io: std.Io, path: []const u8) !*Model {
        var ck = try torch.Checkpoint.load(gpa, io, path);
        defer ck.deinit();
        const m = try gpa.create(Model);
        errdefer gpa.destroy(m);
        m.ctx = Ctx.init(gpa);
        errdefer m.ctx.deinit();
        var l: Loader = .{ .ctx = &m.ctx, .ck = &ck };

        m.bn1d = try l.batchNorm("frontend.stem.bn1d");
        m.stem = try l.conv("frontend.stem.conv2d");
        m.bn2d = try l.batchNorm("frontend.stem.bn2d");
        for (&m.blocks, 0..) |*b, i| {
            const p = try std.fmt.allocPrint(gpa, "frontend.blocks.{d}.", .{i});
            defer gpa.free(p);
            b.* = .{
                .attn_f = try l.attention(p, "partial.attnF"),
                .ff_f = try l.feedForward(p, "partial.ffF"),
                .attn_t = try l.attention(p, "partial.attnT"),
                .ff_t = try l.feedForward(p, "partial.ffT"),
                .conv = try l.conv2(p, "conv2d"),
                .norm = try l.batchNorm2(p, "norm"),
            };
        }
        m.linear = try l.linear("", "frontend.linear", true);
        var n: usize = 0;
        while (l.has("transformer_blocks.layers.{d}.0.norm.gamma", n)) n += 1;
        if (n == 0) return error.Mlx;
        m.layers = try gpa.alloc(Layer, n);
        errdefer gpa.free(m.layers);
        for (m.layers, 0..) |*layer, i| {
            const p = try std.fmt.allocPrint(gpa, "transformer_blocks.layers.{d}.", .{i});
            defer gpa.free(p);
            layer.* = .{ .attn = try l.attention(p, "0"), .ff = try l.feedForward(p, "1") };
        }
        m.norm = try l.get("", "transformer_blocks.norm.gamma");
        m.head = try l.linear("", "task_heads.beat_downbeat_lin", true);
        try m.constants();
        try mlx.eval(m.ctx.owned.items);
        m.compiled = try Compiled.init(gpa, m);
        return m;
    }

    pub fn deinit(m: *Model) void {
        const gpa = m.ctx.gpa;
        m.compiled.deinit();
        gpa.free(m.layers);
        m.ctx.deinit();
        gpa.destroy(m);
    }

    fn constants(m: *Model) !void {
        const win = window();
        m.window = try m.ctx.fromSlice(f32, &win, &.{n_fft});
        const fb = try melBank(m.ctx.gpa);
        defer m.ctx.gpa.free(fb);
        m.mel = try m.ctx.fromSlice(f32, fb, &.{ n_bins, n_mels });
    }

    /// Log-mel spectrogram (T, 128) of mono audio at 22050 Hz, T = 1 + n/441:
    /// centred frames (reflect padding), then log1p(1000 x).
    fn spectrogram(m: *const Model, ctx: *Ctx, gpa: Allocator, mono: []const f32) !Array {
        const padded = try reflectPadded(gpa, mono);
        defer gpa.free(padded);
        const frames: c_int = @intCast(frameCount(mono.len));
        const sig = try ctx.fromSlice(f32, padded, &.{@intCast(padded.len)});
        const fr = try ctx.asStrided(sig, &.{ frames, n_fft }, &.{ hop, 1 }, 0);
        const spec = try ctx.rfft(try ctx.mul(fr, m.window), n_fft, -1);
        const re = try ctx.real(spec);
        const im = try ctx.imag(spec);
        const mag = try ctx.sqrt(try ctx.add(try ctx.mul(re, re), try ctx.mul(im, im)));
        return ctx.log1p(try ctx.mul(try ctx.matmul(mag, m.mel), try ctx.scalar(1000)));
    }

    /// Logits (B, T, 2) of spectrogram excerpts (B, T, 128): beat (which the
    /// downbeat logit is added to, as Beat This!'s SumHead), downbeat.
    pub fn forward(m: *const Model, ctx: *Ctx, spect: Array) Error!Array {
        const b = mlx.dim(spect, 0);
        const t = mlx.dim(spect, 1);
        var x = try affine(ctx, spect, m.bn1d);
        x = try ctx.reshape(try ctx.transpose(x, &.{ 0, 2, 1 }), &.{ b, n_mels, t, 1 });
        x = try gelu(ctx, try affine(ctx, try ctx.conv2d(x, m.stem, .{ 4, 1 }, .{ 0, 1 }), m.bn2d));
        for (m.blocks) |blk| {
            const f = mlx.dim(x, 1);
            const c = mlx.dim(x, 3);
            var y = try ctx.reshape(try ctx.transpose(x, &.{ 0, 2, 1, 3 }), &.{ b * t, f, c });
            y = try ctx.add(y, try attention(ctx, y, blk.attn_f));
            y = try ctx.add(y, try feedForward(ctx, y, blk.ff_f));
            y = try ctx.reshape(try ctx.transpose(try ctx.reshape(y, &.{ b, t, f, c }), &.{ 0, 2, 1, 3 }), &.{ b * f, t, c });
            y = try ctx.add(y, try attention(ctx, y, blk.attn_t));
            y = try ctx.add(y, try feedForward(ctx, y, blk.ff_t));
            x = try ctx.reshape(y, &.{ b, f, t, c });
            x = try gelu(ctx, try affine(ctx, try ctx.conv2d(x, blk.conv, .{ 2, 1 }, .{ 0, 1 }), blk.norm));
        }
        const f = mlx.dim(x, 1);
        const c = mlx.dim(x, 3);
        x = try linear(ctx, try ctx.reshape(try ctx.transpose(x, &.{ 0, 2, 3, 1 }), &.{ b, t, c * f }), m.linear);
        for (m.layers) |layer| {
            x = try ctx.add(x, try attention(ctx, x, layer.attn));
            x = try ctx.add(x, try feedForward(ctx, x, layer.ff));
        }
        const y = try linear(ctx, try ctx.rmsNorm(x, m.norm, 1e-12), m.head);
        const h = try ctx.halves(y, -1);
        return ctx.concat(&.{ try ctx.add(h[0], h[1]), h[1] }, -1);
    }

    fn traced(m: *Model, ctx: *Ctx, spect: Array) Error!Array {
        return m.forward(ctx, spect);
    }
};

const Compiled = mlx.Compiled(Model, Model.traced);

pub const Logits = struct {
    beat: []f32,
    downbeat: []f32,

    pub fn deinit(l: Logits, gpa: Allocator) void {
        gpa.free(l.beat);
        gpa.free(l.downbeat);
    }
};

/// Frame logits (50 a second) of a whole piece, as Beat This!'s
/// split_predict_aggregate: chunks of 1500 frames overlapping by 2 × 6, each
/// frame from the first chunk that keeps it; `batch` chunks per pass.
pub fn logits(m: *const Model, gpa: Allocator, mono: []const f32, batch: usize) !Logits {
    var ctx = Ctx.init(gpa);
    defer ctx.deinit();
    const spect = try m.spectrogram(&ctx, gpa, mono);
    try mlx.eval(&.{spect});
    const t: i64 = mlx.dim(spect, 0);

    var starts = try chunkStarts(gpa, t);
    defer starts.deinit(gpa);
    var agg = try Aggregate.init(gpa, @intCast(t));
    errdefer agg.out.deinit(gpa);
    defer gpa.free(agg.filled);

    var i: usize = 0;
    while (i < starts.items.len) {
        const n = @min(batch, starts.items.len - i);
        var parts: [64]Array = undefined;
        for (starts.items[i .. i + n], 0..) |st, k| {
            const lo = @max(st, 0);
            const hi = @min(st + chunk, t);
            var p = try ctx.sliceAxis(spect, 0, @intCast(lo), @intCast(hi));
            const left = @max(0, -st);
            const right = @max(0, @min(border, st + chunk - t));
            if (left > 0 or right > 0) p = try ctx.padAxis(p, 0, @intCast(left), @intCast(right));
            parts[k] = p;
        }
        const y = try m.compiled.apply(&ctx, try ctx.stack(parts[0..n], 0));
        ctx.releaseAllButThese(&.{ spect, y });
        try mlx.eval(&.{y});
        const v = mlx.dataF32(y);
        const len: i64 = mlx.dim(y, 1);
        for (starts.items[i .. i + n], 0..) |st, k| agg.keep(st, v[k * @as(usize, @intCast(len)) * 2 ..][0 .. @as(usize, @intCast(len)) * 2], .interleaved);
        ctx.releaseAllBut(spect);
        i += n;
    }
    return agg.out;
}

/// torchaudio's MelSpectrogram window as Beat This! sets it up: periodic Hann,
/// frames scaled by 1/sqrt(n_fft) ("frame_length", which torch.stft applies,
/// not the window's energy).
pub fn window() [n_fft]f32 {
    var win: [n_fft]f32 = undefined;
    for (&win, 0..) |*w, i| w.* = @floatCast((0.5 - 0.5 * @cos(2 * std.math.pi * @as(f64, @floatFromInt(i)) / n_fft)) / @sqrt(@as(f64, n_fft)));
    return win;
}

/// Slaney mel scale from 30 Hz to 11 kHz, filters not area-normalized:
/// (n_bins × n_mels), row-major.
pub fn melBank(gpa: Allocator) ![]f32 {
    const fb = try gpa.alloc(f32, n_bins * n_mels);
    var f_pts: [n_mels + 2]f64 = undefined;
    const lo = hzToMel(30);
    const hi = hzToMel(11000);
    for (&f_pts, 0..) |*f, k| f.* = melToHz(lo + (hi - lo) * @as(f64, @floatFromInt(k)) / (n_mels + 1));
    for (0..n_bins) |i| {
        const hz = @as(f64, @floatFromInt(i)) * (sample_rate / 2) / (n_bins - 1);
        for (0..n_mels) |j| {
            const down = (hz - f_pts[j]) / (f_pts[j + 1] - f_pts[j]);
            const up = (f_pts[j + 2] - hz) / (f_pts[j + 2] - f_pts[j + 1]);
            fb[i * n_mels + j] = @floatCast(@max(0, @min(down, up)));
        }
    }
    return fb;
}

/// Spectrogram frames of `n` samples: centred, one every hop.
pub fn frameCount(n: usize) usize {
    return 1 + n / hop;
}

/// `mono` with n_fft/2 reflected at each end, as centred frames take it.
pub fn reflectPadded(gpa: Allocator, mono: []const f32) ![]f32 {
    const pad = n_fft / 2;
    if (mono.len <= pad) return error.TooShort;
    const padded = try gpa.alloc(f32, mono.len + 2 * pad);
    const n: i64 = @intCast(mono.len);
    for (padded, 0..) |*x, i| {
        var j: i64 = @as(i64, @intCast(i)) - pad;
        if (j < 0) j = -j;
        if (j >= n) j = 2 * (n - 1) - j;
        x.* = mono[@intCast(j)];
    }
    return padded;
}

/// Where each chunk of `t` frames starts, as split_piece with avoid_short_end:
/// −border, then every chunk − 2·border, the last one ending at the end.
pub fn chunkStarts(gpa: Allocator, t: i64) !std.ArrayList(i64) {
    var starts: std.ArrayList(i64) = .empty;
    errdefer starts.deinit(gpa);
    var s: i64 = -border;
    while (s < t - border) : (s += chunk - 2 * border) try starts.append(gpa, s);
    if (t > chunk - 2 * border) starts.items[starts.items.len - 1] = t - (chunk - border);
    return starts;
}

/// Frames of chunk starting at `st`: from `lo` to `hi` of the spectrogram,
/// with `left` and `right` zero frames around them.
pub const Span = struct { lo: usize, hi: usize, left: usize, right: usize };

pub fn span(st: i64, t: i64) Span {
    return .{
        .lo = @intCast(@max(st, 0)),
        .hi = @intCast(@min(st + chunk, t)),
        .left = @intCast(@max(0, -st)),
        .right = @intCast(@max(0, @min(border, st + chunk - t))),
    };
}

/// The piece's logits from its chunks' (keep_first): each frame from the
/// first chunk that keeps it, `border` frames at each end not kept.
pub const Aggregate = struct {
    out: Logits,
    filled: []bool,

    pub fn init(gpa: Allocator, t: usize) !Aggregate {
        const out: Logits = .{ .beat = try gpa.alloc(f32, t), .downbeat = try gpa.alloc(f32, t) };
        errdefer out.deinit(gpa);
        @memset(out.beat, -1000);
        @memset(out.downbeat, -1000);
        const filled = try gpa.alloc(bool, t);
        @memset(filled, false);
        return .{ .out = out, .filled = filled };
    }

    /// `v`: a chunk's logits, (len, 2) interleaved or (2, len) planar.
    pub fn keep(a: *Aggregate, st: i64, v: []const f32, layout: enum { interleaved, planar }) void {
        const len: i64 = @intCast(v.len / 2);
        const t: i64 = @intCast(a.filled.len);
        var j: i64 = border;
        while (j < len - border) : (j += 1) {
            const at = st + j;
            if (at < 0 or at >= t or a.filled[@intCast(at)]) continue;
            a.filled[@intCast(at)] = true;
            const ju: usize = @intCast(j);
            const lu: usize = @intCast(len);
            const b, const d = switch (layout) {
                .interleaved => .{ v[2 * ju], v[2 * ju + 1] },
                .planar => .{ v[ju], v[lu + ju] },
            };
            a.out.beat[@intCast(at)] = b;
            a.out.downbeat[@intCast(at)] = d;
        }
    }
};

pub const Beats = struct {
    beats: []f64,
    downbeats: []f64,

    pub fn deinit(b: Beats, gpa: Allocator) void {
        gpa.free(b.beats);
        gpa.free(b.downbeats);
    }
};

/// Beat This!'s "minimal" post-processing, in seconds: frames that are the
/// largest within ±3 and above logit 0, adjacent ones merged into their mean;
/// each downbeat then moved to the nearest beat.
pub fn peaks(gpa: Allocator, l: Logits) !Beats {
    const beats = try pick(gpa, l.beat);
    errdefer gpa.free(beats);
    const downs = try pick(gpa, l.downbeat);
    errdefer gpa.free(downs);
    if (beats.len > 0) {
        for (downs) |*d| {
            var best: usize = 0;
            for (beats, 0..) |b, k| {
                if (@abs(b - d.*) < @abs(beats[best] - d.*)) best = k;
            }
            d.* = beats[best];
        }
    }
    std.mem.sort(f64, downs, {}, std.sort.asc(f64));
    var n: usize = 0;
    for (downs) |d| {
        if (n == 0 or d != downs[n - 1]) {
            downs[n] = d;
            n += 1;
        }
    }
    return .{ .beats = beats, .downbeats = try gpa.realloc(downs, n) };
}

fn pick(gpa: Allocator, v: []const f32) ![]f64 {
    var out: std.ArrayList(f64) = .empty;
    errdefer out.deinit(gpa);
    var mean: f64 = 0;
    var count: f64 = 0;
    for (v, 0..) |x, i| {
        if (!(x > 0)) continue;
        var top = x;
        for (v[i -| 3..@min(v.len, i + 4)]) |y| top = @max(top, y);
        if (x != top) continue;
        const f: f64 = @floatFromInt(i);
        // As deduplicate_peaks: a peak within one frame of the running mean joins it.
        if (count > 0 and f - mean <= 1) {
            count += 1;
            mean += (f - mean) / count;
        } else {
            if (count > 0) try out.append(gpa, mean / fps);
            mean = f;
            count = 1;
        }
    }
    if (count > 0) try out.append(gpa, mean / fps);
    return out.toOwnedSlice(gpa);
}

fn hzToMel(f: f64) f64 {
    return if (f < 1000) f * 3 / 200 else 15 + @log(f / 1000) * 27 / @log(@as(f64, 6.4));
}

fn melToHz(m: f64) f64 {
    return if (m < 15) m * 200 / 3 else 1000 * @exp(@log(@as(f64, 6.4)) / 27 * (m - 15));
}

/// Exact GELU, as nn.GELU.
fn gelu(ctx: *Ctx, x: Array) Error!Array {
    const e = try ctx.erf(try ctx.mul(x, try ctx.scalar(std.math.sqrt1_2)));
    return ctx.mul(try ctx.mul(x, try ctx.add(e, try ctx.scalar(1))), try ctx.scalar(0.5));
}

fn affine(ctx: *Ctx, x: Array, a: Affine) Error!Array {
    return ctx.add(try ctx.mul(x, a.scale), a.shift);
}

fn linear(ctx: *Ctx, x: Array, l: Lin) Error!Array {
    const y = try ctx.matmul(x, l.w);
    return if (l.b) |b| ctx.add(y, b) else y;
}

/// Beat This!'s RMSNorm, F.normalize(x) · sqrt(dim) · gamma, is MLX's.
fn attention(ctx: *Ctx, x: Array, a: Attn) Error!Array {
    const n = mlx.dim(x, 0);
    const len = mlx.dim(x, 1);
    const xn = try ctx.rmsNorm(x, a.norm, 1e-12);
    const qkv = try ctx.transpose(try ctx.reshape(try linear(ctx, xn, a.qkv), &.{ n, len, 3, a.heads, head_dim }), &.{ 2, 0, 3, 1, 4 });
    var p: [3]Array = undefined;
    for (&p, 0..) |*x3, i| x3.* = try ctx.reshape(try ctx.sliceAxis(qkv, 0, @intCast(i), @intCast(i + 1)), &.{ n, a.heads, len, head_dim });
    // rotary_embedding_torch rotates adjacent pairs: MLX's "traditional" RoPE.
    const q = try ctx.rope(p[0], head_dim, true, 10000);
    const k = try ctx.rope(p[1], head_dim, true, 10000);
    var o = try ctx.attention(q, k, p[2], 1 / @sqrt(@as(f32, head_dim)));
    const g = try ctx.sigmoid(try linear(ctx, xn, a.gates));
    o = try ctx.mul(o, try ctx.reshape(try ctx.transpose(g, &.{ 0, 2, 1 }), &.{ n, a.heads, len, 1 }));
    o = try ctx.reshape(try ctx.transpose(o, &.{ 0, 2, 1, 3 }), &.{ n, len, a.heads * head_dim });
    return linear(ctx, o, a.out);
}

fn feedForward(ctx: *Ctx, x: Array, f: FF) Error!Array {
    return linear(ctx, try gelu(ctx, try linear(ctx, try ctx.rmsNorm(x, f.norm, 1e-12), f.l1)), f.l2);
}

/// Parameters by their PyTorch names ("model." + prefix + name), float32, in
/// the layouts used here.
const Loader = struct {
    ctx: *Ctx,
    ck: *const torch.Checkpoint,
    buf: [192]u8 = undefined,

    fn has(l: *Loader, comptime fmt: []const u8, i: usize) bool {
        const key = std.fmt.bufPrint(&l.buf, "model." ++ fmt, .{i}) catch return false;
        return l.ck.tensors.contains(key);
    }

    fn get(l: *Loader, prefix: []const u8, name: []const u8) Error!Array {
        const key = std.fmt.bufPrint(&l.buf, "model.{s}{s}", .{ prefix, name }) catch return error.Mlx;
        const t = l.ck.tensors.get(key) orelse {
            std.log.err("the checkpoint has no {s}: not Beat This!?", .{key});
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
        var b: [128]u8 = undefined;
        return l.get(prefix, std.fmt.bufPrint(&b, "{s}.{s}", .{ name, field }) catch return error.Mlx);
    }

    /// Linear layer, weight (out, in) as (in, out).
    fn linear(l: *Loader, prefix: []const u8, name: []const u8, bias: bool) Error!Lin {
        const w = try l.ctx.contiguous(try l.ctx.transpose(try l.sub(prefix, name, "weight"), &.{ 1, 0 }));
        return .{ .w = w, .b = if (bias) try l.sub(prefix, name, "bias") else null };
    }

    /// Convolution, weight (O, I, kH, kW) as (O, kH, kW, I).
    fn conv2(l: *Loader, prefix: []const u8, name: []const u8) Error!Array {
        return l.ctx.contiguous(try l.ctx.transpose(try l.sub(prefix, name, "weight"), &.{ 0, 2, 3, 1 }));
    }

    fn conv(l: *Loader, name: []const u8) Error!Array {
        return l.conv2("", name);
    }

    /// Batch norm in eval mode as x · scale + shift.
    fn batchNorm2(l: *Loader, prefix: []const u8, name: []const u8) Error!Affine {
        const ctx = l.ctx;
        const scale = try ctx.div(try l.sub(prefix, name, "weight"), try ctx.sqrt(try ctx.add(try l.sub(prefix, name, "running_var"), try ctx.scalar(1e-5))));
        const shift = try ctx.sub(try l.sub(prefix, name, "bias"), try ctx.mul(try l.sub(prefix, name, "running_mean"), scale));
        return .{ .scale = scale, .shift = shift };
    }

    fn batchNorm(l: *Loader, name: []const u8) Error!Affine {
        return l.batchNorm2("", name);
    }

    fn attention(l: *Loader, prefix: []const u8, name: []const u8) Error!Attn {
        var b: [128]u8 = undefined;
        const p = std.fmt.bufPrint(&b, "{s}{s}.", .{ prefix, name }) catch return error.Mlx;
        const qkv = try l.linear(p, "to_qkv", false);
        return .{
            .norm = try l.get(p, "norm.gamma"),
            .qkv = qkv,
            .gates = try l.linear(p, "to_gates", true),
            .out = try l.linear(p, "to_out.0", false),
            .heads = @divExact(mlx.dim(qkv.w, 1), 3 * head_dim),
        };
    }

    fn feedForward(l: *Loader, prefix: []const u8, name: []const u8) Error!FF {
        var b: [128]u8 = undefined;
        const p = std.fmt.bufPrint(&b, "{s}{s}.", .{ prefix, name }) catch return error.Mlx;
        return .{ .norm = try l.get(p, "net.0.gamma"), .l1 = try l.linear(p, "net.1", true), .l2 = try l.linear(p, "net.4", true) };
    }
};
