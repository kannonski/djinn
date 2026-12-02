//! HTDemucs (hybrid transformer Demucs, Rouard, Massa and Défossez 2023) on
//! MLX: the 4-source `htdemucs` model, inference only. Follows demucs-mlx's
//! port of Meta's PyTorch code, but keeps tensors channels-last throughout:
//! the spectrogram branch as (B, F, T, C), the waveform branch as (B, L, C).
//! Weights: Meta's checkpoint (955717e8-8726e21a.th), read with torch.zig.

const std = @import("std");
const mlx = @import("mlx.zig");
const torch = @import("torch.zig");
const Allocator = std.mem.Allocator;
const Array = mlx.Array;
const Ctx = mlx.Ctx;
const Error = mlx.Error;

pub const sources = [_][]const u8{ "drums", "bass", "other", "vocals" };
pub const sample_rate = 44100;
/// Samples per forward pass: the training segment, 39/5 s.
pub const segment = 343980;

const nfft = 4096;
const hop = nfft / 4;
const frames = (segment + hop - 1) / hop; // 336
const bins = nfft / 2; // the Nyquist bin is dropped
const spec_pad = hop / 2 * 3; // reflect padding around the STFT input
const spec_len = frames * hop + 2 * spec_pad;
const width = 512; // transformer channels
const heads = 8;
const time_tokens = blk: {
    var l = segment;
    for (0..4) |_| l = (l + 3) / 4;
    break :blk l;
};
const freq_rows = 8; // 2048 bins after four stride-4 layers

const Conv = struct { w: Array, b: Array };
/// Kernel-one convolution or linear layer: x @ m + b.
const Dense = struct { m: Array, b: Array };
const Affine = struct { w: Array, b: Array };

const DBlock = struct { conv1: Conv, dilation: c_int, norm1: Affine, conv2: Dense, norm2: Affine, scale: Array };
const Enc = struct { conv: Conv, dconv: [2]DBlock, rewrite: Dense };
/// conv_tr: the stride-4, kernel-8 transposed convolution as four 2-tap
/// convolutions, one per output phase (see `phased`).
const Dec = struct { conv_tr: Conv, dconv: [2]DBlock, rewrite: Conv };
const Attn = struct { qkv: Dense, q: Dense, kv: Dense, out: Dense };
const Layer = struct {
    cross: bool,
    attn: Attn,
    lin1: Dense,
    lin2: Dense,
    norm1: Affine,
    norm2: Affine,
    norm3: Affine,
    norm_out: Affine,
    gamma1: Array,
    gamma2: Array,
};

pub const Model = struct {
    ctx: Ctx,
    /// Weights and activations; the STFTs and normalization statistics stay float32.
    dtype: mlx.Dtype,
    enc: [4]Enc,
    tenc: [4]Enc,
    dec: [4]Dec,
    tdec: [4]Dec,
    freq_emb: Array,
    up: Dense,
    down: Dense,
    up_t: Dense,
    down_t: Dense,
    norm_in: Affine,
    norm_in_t: Affine,
    layers: [5]Layer,
    layers_t: [5]Layer,
    spec_index: Array,
    window: Array,
    inv_envelope: Array,
    pos2d: Array,
    pos1d: Array,

    pub fn load(gpa: Allocator, io: std.Io, path: []const u8, dtype: mlx.Dtype) !*Model {
        var ck = try torch.Checkpoint.load(gpa, io, path);
        defer ck.deinit();
        const m = try gpa.create(Model);
        errdefer gpa.destroy(m);
        m.ctx = Ctx.init(gpa);
        errdefer m.ctx.deinit();
        m.dtype = dtype;
        var l: Loader = .{ .ctx = &m.ctx, .ck = &ck, .dtype = dtype };
        const ctx = &m.ctx;

        for (0..4) |i| {
            m.enc[i] = .{ .conv = try l.conv("encoder.{d}.conv", .{i}), .dconv = try l.dconv("encoder", i), .rewrite = try l.dense("encoder.{d}.rewrite", .{i}) };
            m.tenc[i] = .{ .conv = try l.conv("tencoder.{d}.conv", .{i}), .dconv = try l.dconv("tencoder", i), .rewrite = try l.dense("tencoder.{d}.rewrite", .{i}) };
            m.dec[i] = .{ .conv_tr = try phased(ctx, try l.convTr("decoder.{d}.conv_tr", .{i})), .dconv = try l.dconv("decoder", i), .rewrite = try l.conv("decoder.{d}.rewrite", .{i}) };
            m.tdec[i] = .{ .conv_tr = try phased(ctx, try l.convTr("tdecoder.{d}.conv_tr", .{i})), .dconv = try l.dconv("tdecoder", i), .rewrite = try l.conv("tdecoder.{d}.rewrite", .{i}) };
        }
        // ScaledEmbedding (scale 10) times freq_emb 0.2, broadcast over (B, F, T, C).
        const emb = try l.get("freq_emb.embedding.weight", .{});
        m.freq_emb = try ctx.mul(try ctx.reshape(emb, &.{ 1, mlx.dim(emb, 0), 1, mlx.dim(emb, 1) }), try ctx.scalarLike(2, emb));
        m.up = try l.dense("channel_upsampler", .{});
        m.down = try l.dense("channel_downsampler", .{});
        m.up_t = try l.dense("channel_upsampler_t", .{});
        m.down_t = try l.dense("channel_downsampler_t", .{});
        m.norm_in = try l.affine("crosstransformer.norm_in", .{});
        m.norm_in_t = try l.affine("crosstransformer.norm_in_t", .{});
        for (0..5) |i| {
            m.layers[i] = try l.layer("layers", i);
            m.layers_t[i] = try l.layer("layers_t", i);
        }

        try m.constants(gpa);
        try mlx.eval(ctx.owned.items);
        return m;
    }

    pub fn deinit(m: *Model) void {
        const gpa = m.ctx.gpa;
        m.ctx.deinit();
        gpa.destroy(m);
    }

    fn constants(m: *Model, gpa: Allocator) !void {
        const ctx = &m.ctx;

        // Reflect padding of the segment around the STFT frames that are kept
        // (upstream pads again for torch.stft's centering, but drops the frames
        // that would read it).
        const index = try gpa.alloc(i32, spec_len);
        defer gpa.free(index);
        for (index, 0..) |*x, i| {
            var j: i64 = @as(i64, @intCast(i)) - spec_pad;
            if (j < 0) j = -j;
            if (j >= segment) j = 2 * (segment - 1) - j;
            x.* = @intCast(j);
        }
        m.spec_index = try ctx.fromSlice(i32, index, &.{spec_len});

        var win: [nfft]f32 = undefined;
        for (&win, 0..) |*x, i| x.* = @floatCast(0.5 - 0.5 * @cos(2 * std.math.pi * @as(f64, @floatFromInt(i)) / nfft));
        m.window = try ctx.fromSlice(f32, &win, &.{nfft});

        // torch.istft divides by the overlap-added squared window, over all
        // frames including the two zero frames padded on each side.
        const inv = try gpa.alloc(f32, segment);
        defer gpa.free(inv);
        for (inv, 0..) |*x, s| {
            const t = s + spec_pad + 2 * hop; // overlap-add position of output sample s
            var env: f64 = 0;
            var f: usize = 0;
            while (f < frames + 4) : (f += 1) {
                const start = f * hop;
                if (t >= start and t < start + nfft) env += @as(f64, win[t - start]) * win[t - start];
            }
            x.* = if (env > 1e-11) @floatCast(1 / env) else 0;
        }
        m.inv_envelope = try ctx.fromSlice(f32, inv, &.{segment});

        // Transformer positions: 2-D sines over (time, frequency) for the
        // spectrogram tokens, taken in (time, frequency) order; 1-D for the waveform.
        const p2 = try gpa.alloc(f32, frames * freq_rows * width);
        defer gpa.free(p2);
        for (0..frames) |t| for (0..freq_rows) |fr| for (0..width) |c| {
            const half = width / 2;
            const pos: f64 = @floatFromInt(if (c < half) t else fr);
            const k = (c % half) / 2;
            const div = @exp(@as(f64, @floatFromInt(2 * k)) * -(@log(10000.0) / @as(f64, half)));
            p2[(t * freq_rows + fr) * width + c] = @floatCast(if (c % 2 == 0) @sin(pos * div) else @cos(pos * div));
        };
        m.pos2d = try ctx.astype(try ctx.fromSlice(f32, p2, &.{ 1, frames * freq_rows, width }), m.dtype);

        const p1 = try gpa.alloc(f32, time_tokens * width);
        defer gpa.free(p1);
        for (0..time_tokens) |t| for (0..width) |c| {
            const half = width / 2;
            const phase = @as(f64, @floatFromInt(t)) / std.math.pow(f64, 10000, @as(f64, @floatFromInt(c % half)) / (half - 1));
            p1[t * width + c] = @floatCast(if (c < half) @cos(phase) else @sin(phase));
        };
        m.pos1d = try ctx.astype(try ctx.fromSlice(f32, p1, &.{ 1, time_tokens, width }), m.dtype);
    }

    /// (B, 2, segment) mixture -> (B, 4, 2, segment) sources.
    pub fn forward(m: *Model, ctx: *Ctx, mix: Array) Error!Array {
        const B = mlx.dim(mix, 0);
        const eps = try ctx.scalar(1e-5);

        const mean_t = try ctx.mean(mix, &.{ 1, 2 });
        const std_t = try ctx.stdDev(mix, &.{ 1, 2 });
        var xt = try ctx.transpose(try ctx.div(try ctx.sub(mix, mean_t), try ctx.add(std_t, eps)), &.{ 0, 2, 1 });
        xt = try ctx.astype(xt, m.dtype);

        // Complex spectrogram as 4 real channels: (left, right) x (re, im).
        const z = try m.stft(ctx, mix);
        const ri = try ctx.stack(&.{ try ctx.real(z), try ctx.imag(z) }, 4);
        var x = try ctx.reshape(try ctx.transpose(ri, &.{ 0, 3, 2, 1, 4 }), &.{ B, bins, frames, 4 });
        const mean = try ctx.mean(x, &.{ 1, 2, 3 });
        const sd = try ctx.stdDev(x, &.{ 1, 2, 3 });
        x = try ctx.astype(try ctx.div(try ctx.sub(x, mean), try ctx.add(sd, eps)), m.dtype);

        var saved: [4]Array = undefined;
        var saved_t: [4]Array = undefined;
        var lengths_t: [4]c_int = undefined;
        for (0..4) |i| {
            x = try encodeFreq(ctx, x, m.enc[i]);
            if (i == 0) x = try ctx.add(x, m.freq_emb);
            saved[i] = x;
            lengths_t[i] = mlx.dim(xt, 1);
            xt = try encodeTime(ctx, xt, m.tenc[i]);
            saved_t[i] = xt;
        }

        x = try dense(ctx, x, m.up);
        xt = try dense(ctx, xt, m.up_t);
        const T = mlx.dim(x, 2);
        x = try ctx.reshape(try ctx.transpose(x, &.{ 0, 2, 1, 3 }), &.{ B, T * freq_rows, width });
        x = try ctx.add(try layerNorm(ctx, x, m.norm_in), m.pos2d);
        xt = try ctx.add(try layerNorm(ctx, xt, m.norm_in_t), m.pos1d);
        for (m.layers, m.layers_t) |layer, layer_t| {
            if (layer.cross) {
                const x0 = x;
                x = try crossLayer(ctx, x, xt, layer);
                xt = try crossLayer(ctx, xt, x0, layer_t);
            } else {
                x = try selfLayer(ctx, x, layer);
                xt = try selfLayer(ctx, xt, layer_t);
            }
        }
        x = try ctx.transpose(try ctx.reshape(x, &.{ B, T, freq_rows, width }), &.{ 0, 2, 1, 3 });
        x = try dense(ctx, x, m.down);
        xt = try dense(ctx, xt, m.down_t);

        for (0..4) |i| {
            x = try decodeFreq(ctx, x, saved[3 - i], m.dec[i], i == 3);
            xt = try decodeTime(ctx, xt, saved_t[3 - i], m.tdec[i], lengths_t[3 - i], i == 3);
        }

        // Spectrogram branch: (B, F, T, source x channel x re/im) -> waveforms.
        x = try ctx.reshape(try ctx.astype(x, .float32), &.{ B, bins, frames, 4, 2, 2 });
        x = try ctx.add(try ctx.mul(x, try ctx.reshape(sd, &.{ B, 1, 1, 1, 1, 1 })), try ctx.reshape(mean, &.{ B, 1, 1, 1, 1, 1 }));
        var parts: [2]Array = undefined;
        for (&parts, 0..) |*p, k| {
            const c: c_int = @intCast(k);
            const one = try ctx.reshape(try ctx.sliceAxis(x, 5, c, c + 1), &.{ B, bins, frames, 8 });
            p.* = try ctx.padAxis(try ctx.reshape(try ctx.transpose(one, &.{ 0, 3, 2, 1 }), &.{ B * 8, frames, bins }), 2, 0, 1);
        }
        const spec = try ctx.add(parts[0], try ctx.mul(parts[1], try ctx.complexScalar(0, 1)));
        const wav = try ctx.reshape(try m.istft(ctx, spec), &.{ B, 4, 2, segment });

        // Waveform branch: (B, L, source x channel).
        xt = try ctx.transpose(try ctx.reshape(try ctx.astype(xt, .float32), &.{ B, segment, 4, 2 }), &.{ 0, 2, 3, 1 });
        xt = try ctx.add(try ctx.mul(xt, try ctx.reshape(std_t, &.{ B, 1, 1, 1 })), try ctx.reshape(mean_t, &.{ B, 1, 1, 1 }));
        return ctx.add(wav, xt);
    }

    /// (B, 2, segment) -> (B, 2, frames, bins) complex: torch.stft (hann,
    /// unnormalized) of the reflect-padded segment, frames 2.. as upstream keeps.
    fn stft(m: *Model, ctx: *Ctx, mix: Array) Error!Array {
        const B = mlx.dim(mix, 0);
        const padded = try ctx.take(try ctx.reshape(mix, &.{ B * 2, segment }), m.spec_index, 1);
        const fr = try ctx.mul(try ctx.asStrided(padded, &.{ B * 2, frames, nfft }, &.{ spec_len, hop, 1 }, 0), m.window);
        const z = try ctx.sliceAxis(try ctx.rfft(fr, nfft, 2), 2, 0, bins);
        return ctx.reshape(z, &.{ B, 2, frames, bins });
    }

    /// (N, frames, bins + 1) complex -> (N, segment): torch.istft over the
    /// frames plus two zero frames on each side, trimmed as upstream.
    fn istft(m: *Model, ctx: *Ctx, spec: Array) Error!Array {
        const N = mlx.dim(spec, 0);
        const fr = try ctx.mul(try ctx.irfft(spec, nfft, 2), m.window);
        const blocks = try ctx.reshape(fr, &.{ N, frames, 4, hop });
        var acc: ?Array = null;
        for (0..4) |k| {
            const c: c_int = @intCast(k);
            const part = try ctx.padAxis(try ctx.reshape(try ctx.sliceAxis(blocks, 2, c, c + 1), &.{ N, frames, hop }), 1, c, 3 - c);
            acc = if (acc) |a| try ctx.add(a, part) else part;
        }
        const flat = try ctx.reshape(acc.?, &.{ N, (frames + 3) * hop });
        return ctx.mul(try ctx.sliceAxis(flat, 1, spec_pad, spec_pad + segment), m.inv_envelope);
    }
};

/// Parameters by their PyTorch names, converted to the layouts used here.
const Loader = struct {
    ctx: *Ctx,
    ck: *const torch.Checkpoint,
    dtype: mlx.Dtype,
    buf: [192]u8 = undefined,

    /// A tensor as stored, in the model's dtype.
    fn get(l: *Loader, comptime fmt: []const u8, args: anytype) Error!Array {
        const key = std.fmt.bufPrint(&l.buf, fmt, args) catch return error.Mlx;
        const t = l.ck.tensors.get(key) orelse {
            std.log.err("the checkpoint has no {s}: not Meta's htdemucs?", .{key});
            return error.Mlx;
        };
        const a = try l.ctx.fromBytes(switch (t.dtype) {
            .float16 => .float16,
            .bfloat16 => .bfloat16,
            .float32 => .float32,
        }, t.data, t.shape);
        return if (mlx.dtype(a) == l.dtype) a else l.ctx.astype(a, l.dtype);
    }

    fn permuted(l: *Loader, a: Array, comptime p3: [3]c_int, comptime p4: [4]c_int) Error!Array {
        return l.ctx.contiguous(try l.ctx.transpose(a, if (mlx.shape(a).len == 3) &p3 else &p4));
    }

    /// Convolution, weight (O, I, K...) as (O, K..., I).
    fn conv(l: *Loader, comptime fmt: []const u8, args: anytype) Error!Conv {
        return .{ .w = try l.permuted(try l.get(fmt ++ ".weight", args), .{ 0, 2, 1 }, .{ 0, 2, 3, 1 }), .b = try l.get(fmt ++ ".bias", args) };
    }

    /// Transposed convolution, weight (I, O, K...) as (O, K..., I).
    fn convTr(l: *Loader, comptime fmt: []const u8, args: anytype) Error!Conv {
        return .{ .w = try l.permuted(try l.get(fmt ++ ".weight", args), .{ 1, 2, 0 }, .{ 1, 2, 3, 0 }), .b = try l.get(fmt ++ ".bias", args) };
    }

    fn affine(l: *Loader, comptime fmt: []const u8, args: anytype) Error!Affine {
        return .{ .w = try l.get(fmt ++ ".weight", args), .b = try l.get(fmt ++ ".bias", args) };
    }

    /// Linear layer or kernel-one convolution, weight (O, I[, 1...]) as an (I, O) matrix.
    fn dense(l: *Loader, comptime fmt: []const u8, args: anytype) Error!Dense {
        const w = try l.get(fmt ++ ".weight", args);
        return .{ .m = try matrix(l.ctx, w), .b = try l.get(fmt ++ ".bias", args) };
    }

    fn dconv(l: *Loader, branch: []const u8, i: usize) Error![2]DBlock {
        var out: [2]DBlock = undefined;
        for (&out, 0..) |*d, j| {
            const p = "{s}.{d}.dconv.layers.{d}.";
            const args = .{ branch, i, j };
            d.* = .{
                .conv1 = try l.conv(p ++ "0", args),
                .dilation = @as(c_int, 1) << @intCast(j),
                .norm1 = try l.affine(p ++ "1", args),
                .conv2 = try l.dense(p ++ "3", args),
                .norm2 = try l.affine(p ++ "4", args),
                .scale = try l.get(p ++ "6.scale", args),
            };
        }
        return out;
    }

    fn layer(l: *Loader, branch: []const u8, i: usize) Error!Layer {
        const ctx = l.ctx;
        const cross = i % 2 == 1;
        const p = "crosstransformer.{s}.{d}.";
        const args = .{ branch, i };
        const aa = .{ branch, i, if (cross) "cross_attn" else "self_attn" };
        // nn.MultiheadAttention: query, key and value projections stacked.
        const w = try l.get(p ++ "{s}.in_proj_weight", aa);
        const b = try l.get(p ++ "{s}.in_proj_bias", aa);
        return .{
            .cross = cross,
            .attn = .{
                .qkv = .{ .m = try matrix(ctx, w), .b = b },
                .q = .{ .m = try matrix(ctx, try ctx.sliceAxis(w, 0, 0, width)), .b = try ctx.sliceAxis(b, 0, 0, width) },
                .kv = .{ .m = try matrix(ctx, try ctx.sliceAxis(w, 0, width, 3 * width)), .b = try ctx.sliceAxis(b, 0, width, 3 * width) },
                .out = try l.dense(p ++ "{s}.out_proj", aa),
            },
            .lin1 = try l.dense(p ++ "linear1", args),
            .lin2 = try l.dense(p ++ "linear2", args),
            .norm1 = try l.affine(p ++ "norm1", args),
            .norm2 = try l.affine(p ++ "norm2", args),
            .norm3 = if (cross) try l.affine(p ++ "norm3", args) else undefined,
            .norm_out = try l.affine(p ++ "norm_out", args),
            .gamma1 = try l.get(p ++ "gamma_1.scale", args),
            .gamma2 = try l.get(p ++ "gamma_2.scale", args),
        };
    }
};

/// A stride-4, kernel-8 transposed convolution (weight (O, 8, [1,] I)) as one
/// convolution with 4 x O outputs and 2 taps: output 4m + p is
/// x[m] W[p] + x[m - 1] W[p + 4]. MLX's general transposed convolution
/// dilates the input and takes gigabytes at these sizes.
fn phased(ctx: *Ctx, c: Conv) Error!Conv {
    var ph: [4]Array = undefined;
    for (&ph, 0..) |*p, k| {
        const i: c_int = @intCast(k);
        p.* = try ctx.concat(&.{ try ctx.sliceAxis(c.w, 1, i + 4, i + 5), try ctx.sliceAxis(c.w, 1, i, i + 1) }, 1);
    }
    return .{ .w = try ctx.concat(&ph, 0), .b = c.b };
}

/// An (O, I[, 1...]) weight as an (I, O) matrix.
fn matrix(ctx: *Ctx, w: Array) Error!Array {
    return ctx.transpose(try ctx.reshape(w, &.{ mlx.dim(w, 0), mlx.dim(w, 1) }), &.{ 1, 0 });
}

fn dense(ctx: *Ctx, x: Array, d: Dense) Error!Array {
    return ctx.addmm(d.b, x, d.m);
}

/// Exact GELU, as nn.gelu.
fn gelu(ctx: *Ctx, x: Array) Error!Array {
    const e = try ctx.erf(try ctx.mul(x, try ctx.scalarLike(std.math.sqrt1_2, x)));
    return ctx.mul(try ctx.mul(x, try ctx.add(e, try ctx.scalarLike(1, x))), try ctx.scalarLike(0.5, x));
}

/// Gated linear unit over the channels (last axis).
fn glu(ctx: *Ctx, x: Array) Error!Array {
    const h = try ctx.halves(x, -1);
    return ctx.mul(h[0], try ctx.sigmoid(h[1]));
}

fn layerNorm(ctx: *Ctx, x: Array, a: Affine) Error!Array {
    return ctx.layerNorm(x, a.w, a.b, 1e-5);
}

/// GroupNorm with one group: normalized over everything but the batch,
/// then a per-channel affine on the last axis.
fn groupNorm1(ctx: *Ctx, x: Array, a: Affine) Error!Array {
    const sh = mlx.shape(x);
    var rest: c_int = 1;
    for (sh[1..]) |d| rest *= d;
    var keep: [6]c_int = undefined;
    @memcpy(keep[0..sh.len], sh);
    const n = try ctx.layerNorm(try ctx.reshape(x, &.{ sh[0], 1, rest }), null, null, 1e-5);
    return ctx.add(try ctx.mul(try ctx.reshape(n, keep[0..sh.len]), a.w), a.b);
}

/// Residual dilated convolutions over (N, L, C).
fn dconv(ctx: *Ctx, x_in: Array, blocks: [2]DBlock) Error!Array {
    var x = x_in;
    for (blocks) |b| {
        var h = try ctx.add(try ctx.conv1d(x, b.conv1.w, 1, b.dilation, b.dilation), b.conv1.b);
        h = try gelu(ctx, try groupNorm1(ctx, h, b.norm1));
        const o = try glu(ctx, try groupNorm1(ctx, try dense(ctx, h, b.conv2), b.norm2));
        x = try ctx.add(x, try ctx.mul(o, b.scale));
    }
    return x;
}

/// dconv over each frequency row of (B, F, T, C).
fn dconvRows(ctx: *Ctx, x: Array, blocks: [2]DBlock) Error!Array {
    const sh = mlx.shape(x);
    const B = sh[0];
    const F = sh[1];
    const T = sh[2];
    const C = sh[3];
    const y = try dconv(ctx, try ctx.reshape(x, &.{ B * F, T, C }), blocks);
    return ctx.reshape(y, &.{ B, F, T, C });
}

fn encodeFreq(ctx: *Ctx, x: Array, e: Enc) Error!Array {
    var y = try ctx.add(try ctx.conv2d(x, e.conv.w, .{ 4, 1 }, .{ 2, 0 }), e.conv.b);
    y = try dconvRows(ctx, try gelu(ctx, y), e.dconv);
    return glu(ctx, try dense(ctx, y, e.rewrite));
}

fn encodeTime(ctx: *Ctx, x_in: Array, e: Enc) Error!Array {
    var x = x_in;
    const L = mlx.dim(x, 1);
    if (@rem(L, 4) != 0) x = try ctx.padAxis(x, 1, 0, 4 - @rem(L, 4));
    var y = try ctx.add(try ctx.conv1d(x, e.conv.w, 4, 2, 1), e.conv.b);
    y = try dconv(ctx, try gelu(ctx, y), e.dconv);
    return glu(ctx, try dense(ctx, y, e.rewrite));
}

fn decodeFreq(ctx: *Ctx, x: Array, skip: Array, d: Dec, last: bool) Error!Array {
    var y = try ctx.add(x, skip);
    y = try glu(ctx, try ctx.add(try ctx.conv2d(y, d.rewrite.w, .{ 1, 1 }, .{ 1, 1 }), d.rewrite.b));
    y = try dconvRows(ctx, y, d.dconv);
    const B = mlx.dim(y, 0);
    const F = mlx.dim(y, 1);
    const T = mlx.dim(y, 2);
    const O = @divExact(mlx.dim(d.conv_tr.w, 0), 4);
    var z = try ctx.conv2d(try ctx.padAxis(y, 1, 1, 1), d.conv_tr.w, .{ 1, 1 }, .{ 0, 0 });
    z = try ctx.transpose(try ctx.reshape(z, &.{ B, F + 1, T, 4, O }), &.{ 0, 1, 3, 2, 4 });
    z = try ctx.add(try ctx.reshape(z, &.{ B, 4 * (F + 1), T, O }), d.conv_tr.b);
    z = try ctx.sliceAxis(z, 1, 2, 4 * F + 2);
    return if (last) z else gelu(ctx, z);
}

fn decodeTime(ctx: *Ctx, x: Array, skip: Array, d: Dec, length: c_int, last: bool) Error!Array {
    var y = try ctx.add(x, skip);
    y = try glu(ctx, try ctx.add(try ctx.conv1d(y, d.rewrite.w, 1, 1, 1), d.rewrite.b));
    y = try dconv(ctx, y, d.dconv);
    const B = mlx.dim(y, 0);
    const L = mlx.dim(y, 1);
    const O = @divExact(mlx.dim(d.conv_tr.w, 0), 4);
    var z = try ctx.conv1d(try ctx.padAxis(y, 1, 1, 1), d.conv_tr.w, 1, 0, 1);
    z = try ctx.add(try ctx.reshape(z, &.{ B, 4 * (L + 1), O }), d.conv_tr.b);
    z = try ctx.sliceAxis(z, 1, 2, 2 + length);
    return if (last) z else gelu(ctx, z);
}

/// Multi-head attention; the projections in float32, the attention kernel in
/// float16, as demucs-mlx.
fn attention(ctx: *Ctx, xq: Array, xkv: Array, a: Attn, self_attn: bool) Error!Array {
    var q: Array = undefined;
    var k: Array = undefined;
    var v: Array = undefined;
    if (self_attn) {
        const qkv = try dense(ctx, xq, a.qkv);
        q = try ctx.sliceAxis(qkv, -1, 0, width);
        k = try ctx.sliceAxis(qkv, -1, width, 2 * width);
        v = try ctx.sliceAxis(qkv, -1, 2 * width, 3 * width);
    } else {
        q = try dense(ctx, xq, a.q);
        const kv = try ctx.halves(try dense(ctx, xkv, a.kv), -1);
        k = kv[0];
        v = kv[1];
    }
    const B = mlx.dim(xq, 0);
    const Tq = mlx.dim(xq, 1);
    const qh = try splitHeads(ctx, q);
    const o = try ctx.attention(qh, try splitHeads(ctx, k), try splitHeads(ctx, v), 1 / @sqrt(@as(f32, width / heads)));
    const merged = try ctx.reshape(try ctx.transpose(try ctx.astype(o, mlx.dtype(xq)), &.{ 0, 2, 1, 3 }), &.{ B, Tq, width });
    return dense(ctx, merged, a.out);
}

fn splitHeads(ctx: *Ctx, x: Array) Error!Array {
    const h = try ctx.reshape(x, &.{ mlx.dim(x, 0), mlx.dim(x, 1), heads, width / heads });
    return ctx.astype(try ctx.transpose(h, &.{ 0, 2, 1, 3 }), .float16);
}

fn feedForward(ctx: *Ctx, x: Array, l: Layer, norm: Affine) Error!Array {
    const h = try gelu(ctx, try dense(ctx, try layerNorm(ctx, x, norm), l.lin1));
    return ctx.mul(try dense(ctx, h, l.lin2), l.gamma2);
}

fn selfLayer(ctx: *Ctx, x_in: Array, l: Layer) Error!Array {
    const n = try layerNorm(ctx, x_in, l.norm1);
    var x = try ctx.add(x_in, try ctx.mul(try attention(ctx, n, n, l.attn, true), l.gamma1));
    x = try ctx.add(x, try feedForward(ctx, x, l, l.norm2));
    return groupNorm1(ctx, x, l.norm_out);
}

fn crossLayer(ctx: *Ctx, q: Array, k: Array, l: Layer) Error!Array {
    const kn = try layerNorm(ctx, k, l.norm2);
    var x = try ctx.add(q, try ctx.mul(try attention(ctx, try layerNorm(ctx, q, l.norm1), kn, l.attn, false), l.gamma1));
    x = try ctx.add(x, try feedForward(ctx, x, l, l.norm3));
    return groupNorm1(ctx, x, l.norm_out);
}

/// Runs one batch of silence: compiles the forward for `batch` segments.
pub fn warmUp(m: *Model, gpa: Allocator, compiled: ?*const Compiled, batch: usize) !void {
    var ctx = Ctx.init(gpa);
    defer ctx.deinit();
    const zeros = try gpa.alloc(f32, batch * 2 * segment);
    defer gpa.free(zeros);
    @memset(zeros, 0);
    const x = try ctx.fromSlice(f32, zeros, &.{ @intCast(batch), 2, segment });
    try mlx.eval(&.{if (compiled) |c| try c.apply(&ctx, x) else try m.forward(&ctx, x)});
}

/// Receives the separated track in order: frames [start, start + len) of
/// each source as interleaved stereo (`stems[s].len == 2 * len`).
pub const Sink = struct {
    ptr: *anyopaque,
    write: *const fn (ptr: *anyopaque, start: usize, stems: [4][]const f32) anyerror!void,
};

pub const Options = struct {
    /// Segments per forward pass; the last batch is padded with silence, so
    /// that one compiled shape serves.
    batch: usize = 1,
    /// Fraction of each segment shared with the next.
    overlap: f32 = 0.25,
};

/// Separates interleaved stereo at 44.1 kHz as upstream's apply_model
/// (shifts 0): normalized by the mono mix's mean and deviation, segments
/// cross-faded with triangular weights. Frames go to `sink` once no later
/// segment overlaps them, so memory does not grow with the track.
pub fn separate(m: *Model, gpa: Allocator, compiled: ?*const Compiled, stereo: []const f32, opts: Options, sink: Sink) !void {
    const batch = opts.batch;
    const n = stereo.len / 2;
    if (n == 0) return;
    var sum: f64 = 0;
    for (0..n) |k| sum += 0.5 * (@as(f64, stereo[2 * k]) + stereo[2 * k + 1]);
    const mean64 = sum / @as(f64, @floatFromInt(n));
    var ss: f64 = 0;
    for (0..n) |k| {
        const d = 0.5 * (@as(f64, stereo[2 * k]) + stereo[2 * k + 1]) - mean64;
        ss += d * d;
    }
    const sd64 = @max(@sqrt(ss / @as(f64, @floatFromInt(@max(n, 2) - 1))), 1e-8);
    const mean: f32 = @floatCast(mean64);
    const sd: f32 = @floatCast(sd64);
    const inv_sd: f32 = @floatCast(1 / sd64);

    const stride: usize = @intFromFloat((1 - std.math.clamp(opts.overlap, 0, 0.9)) * segment);
    const chunks = (n + stride - 1) / stride;
    // Frames past the finished ones that one batch can still reach.
    const span = (batch - 1) * stride + segment;

    const acc = try gpa.alloc(f32, 9 * span); // 8 planar outputs, then the weight sum
    defer gpa.free(acc);
    @memset(acc, 0);
    const wsum = acc[8 * span ..];
    const block = try gpa.alloc(f32, 8 * span);
    defer gpa.free(block);
    const weight = try gpa.alloc(f32, segment);
    defer gpa.free(weight);
    for (weight, 0..) |*w, i| w.* = @as(f32, @floatFromInt(if (i < segment / 2) i + 1 else segment - i)) / (segment / 2);
    const input = try gpa.alloc(f32, batch * 2 * segment);
    defer gpa.free(input);

    var ctxs = [2]Ctx{ Ctx.init(gpa), Ctx.init(gpa) };
    defer for (&ctxs) |*c| c.deinit();
    var pending: [2]?struct { y: Array, first: usize, count: usize } = .{ null, null };

    var first: usize = 0;
    var done: usize = 0;
    var slot: usize = 0;
    while (first < chunks or pending[slot ^ 1] != null) : (slot ^= 1) {
        if (first < chunks) {
            const count = @min(batch, chunks - first);
            @memset(input[count * 2 * segment ..], 0);
            for (0..count) |k| {
                const off = (first + k) * stride;
                const len = @min(segment, n - off);
                const start = @as(i64, @intCast(off)) - @as(i64, @intCast((segment - len) / 2));
                for (0..2) |ch| {
                    const dst = input[(k * 2 + ch) * segment ..][0..segment];
                    for (dst, 0..) |*d, i| {
                        const j = start + @as(i64, @intCast(i));
                        d.* = if (j >= 0 and j < n) (stereo[2 * @as(usize, @intCast(j)) + ch] - mean) * inv_sd else 0;
                    }
                }
            }
            const ctx = &ctxs[slot];
            const x = try ctx.fromSlice(f32, input, &.{ @intCast(batch), 2, segment });
            const y = if (compiled) |c| try c.apply(ctx, x) else try m.forward(ctx, x);
            ctx.releaseAllBut(y);
            try mlx.asyncEval(&.{y});
            pending[slot] = .{ .y = y, .first = first, .count = count };
            first += count;
        }
        if (pending[slot ^ 1]) |p| {
            pending[slot ^ 1] = null;
            try mlx.eval(&.{p.y});
            const y = mlx.dataF32(p.y);
            if (!allFinite(y)) return error.NonFinite;
            for (0..p.count) |k| {
                const off = (p.first + k) * stride;
                const len = @min(segment, n - off);
                const trim = (segment - len) / 2;
                const at = off - done;
                for (0..8) |sc| {
                    const src = y[(k * 8 + sc) * segment + trim ..][0..len];
                    for (acc[sc * span + at ..][0..len], src, weight[0..len]) |*d, s, w| d.* += s * w;
                }
                for (wsum[at..][0..len], weight[0..len]) |*d, w| d.* += w;
            }
            ctxs[slot ^ 1].release();

            const end = if (p.first + p.count < chunks) (p.first + p.count) * stride else n;
            const len = end - done;
            var stems: [4][]const f32 = undefined;
            for (&stems, 0..) |*st, s| {
                const out = block[s * 2 * span ..][0 .. 2 * len];
                for (0..2) |ch| {
                    const a = acc[(s * 2 + ch) * span ..][0..len];
                    for (a, wsum[0..len], 0..) |v, w, i| out[2 * i + ch] = v / w * sd + mean;
                }
                st.* = out;
            }
            try sink.write(sink.ptr, done, stems);
            for (0..9) |row| {
                const r = acc[row * span ..][0..span];
                std.mem.copyForwards(f32, r[0 .. span - len], r[len..]);
                @memset(r[span - len ..], 0);
            }
            done = end;
        }
    }
}

/// A track separated one segment at a time, in any order: the frames around
/// `from` first, for a host that plays them. Each piece of frames between
/// segment edges goes out as soon as every segment over it is done, as
/// `separate` would give it (shifts 0, triangular cross-fades).
pub const Job = struct {
    gpa: Allocator,
    /// Interleaved stereo at 44.1 kHz, owned.
    stereo: []f32,
    n: usize,
    mean: f32,
    sd: f32,
    inv_sd: f32,
    stride: usize,
    /// Each done segment's sources, trimmed to its frames (8 planar rows),
    /// until every piece over it is out.
    outs: []?[]f32,
    done: []bool,
    /// Piece i is frames [edges[i], edges[i + 1]).
    edges: []usize,
    sent: []bool,
    /// The triangular cross-fade over a segment, as `separate` weighs it.
    weight: []f32,
    /// The frame wanted first.
    from: usize = 0,

    pub fn init(gpa: Allocator, stereo: []f32, overlap: f32) !Job {
        const n = stereo.len / 2;
        var sum: f64 = 0;
        for (0..n) |k| sum += 0.5 * (@as(f64, stereo[2 * k]) + stereo[2 * k + 1]);
        const mean64 = sum / @as(f64, @floatFromInt(@max(n, 1)));
        var ss: f64 = 0;
        for (0..n) |k| {
            const d = 0.5 * (@as(f64, stereo[2 * k]) + stereo[2 * k + 1]) - mean64;
            ss += d * d;
        }
        const sd64 = @max(@sqrt(ss / @as(f64, @floatFromInt(@max(n, 2) - 1))), 1e-8);
        const stride: usize = @intFromFloat((1 - std.math.clamp(overlap, 0, 0.9)) * segment);
        const chunks = @max(1, (n + stride - 1) / stride);
        var j: Job = .{
            .gpa = gpa,
            .stereo = stereo,
            .n = n,
            .mean = @floatCast(mean64),
            .sd = @floatCast(sd64),
            .inv_sd = @floatCast(1 / sd64),
            .stride = stride,
            .outs = undefined,
            .done = undefined,
            .edges = undefined,
            .sent = undefined,
            .weight = try gpa.alloc(f32, segment),
        };
        errdefer gpa.free(j.weight);
        for (j.weight, 0..) |*x, i| x.* = @as(f32, @floatFromInt(if (i < segment / 2) i + 1 else segment - i)) / (segment / 2);
        j.outs = try gpa.alloc(?[]f32, chunks);
        errdefer gpa.free(j.outs);
        @memset(j.outs, null);
        j.done = try gpa.alloc(bool, chunks);
        errdefer gpa.free(j.done);
        @memset(j.done, false);
        var edges: std.ArrayList(usize) = .empty;
        defer edges.deinit(gpa);
        for (0..chunks) |k| try edges.appendSlice(gpa, &.{ k * stride, @min(k * stride + segment, n) });
        try edges.append(gpa, n);
        std.mem.sort(usize, edges.items, {}, std.sort.asc(usize));
        var u: usize = 0;
        for (edges.items) |e| if (u == 0 or edges.items[u - 1] != e) {
            edges.items[u] = e;
            u += 1;
        };
        j.edges = try gpa.dupe(usize, edges.items[0..u]);
        errdefer gpa.free(j.edges);
        j.sent = try gpa.alloc(bool, u -| 1);
        @memset(j.sent, false);
        return j;
    }

    pub fn deinit(j: *Job) void {
        for (j.outs) |o| if (o) |x| j.gpa.free(x);
        j.gpa.free(j.outs);
        j.gpa.free(j.done);
        j.gpa.free(j.edges);
        j.gpa.free(j.sent);
        j.gpa.free(j.weight);
        j.gpa.free(j.stereo);
    }

    fn off(j: *const Job, k: usize) usize {
        return k * j.stride;
    }
    fn len(j: *const Job, k: usize) usize {
        return @min(segment, j.n - j.off(k));
    }

    /// The first segment reaching past frame `f`.
    fn first(j: *const Job, f: usize) usize {
        var k = @min(f / j.stride, j.done.len - 1);
        while (k > 0 and j.off(k - 1) + j.len(k - 1) > f) k -= 1;
        return k;
    }

    /// The segment to run next: on from `from`, then back before it.
    pub fn next(j: *const Job) ?usize {
        const k0 = j.first(j.from);
        for (k0..j.done.len) |k| if (!j.done[k]) return k;
        var k = k0;
        while (k > 0) {
            k -= 1;
            if (!j.done[k]) return k;
        }
        return null;
    }

    /// Whether the `ahead` segments from `from` on are not all done yet.
    pub fn urgent(j: *const Job, ahead: usize) bool {
        const k0 = j.first(j.from);
        for (k0..@min(k0 + ahead, j.done.len)) |k| if (!j.done[k]) return true;
        return false;
    }

    pub fn finished(j: *const Job) bool {
        return std.mem.allEqual(bool, j.sent, true);
    }

    /// Runs segment `k` and sends every piece it completes to `sink`.
    pub fn run(j: *Job, m: *Model, compiled: ?*const Compiled, k: usize, sink: Sink) !void {
        const n = j.n;
        const o = j.off(k);
        const l = j.len(k);
        const trim = (segment - l) / 2;
        const input = try j.gpa.alloc(f32, 2 * segment);
        defer j.gpa.free(input);
        const start = @as(i64, @intCast(o)) - @as(i64, @intCast(trim));
        for (0..2) |ch| for (input[ch * segment ..][0..segment], 0..) |*d, i| {
            const at = start + @as(i64, @intCast(i));
            d.* = if (at >= 0 and at < n) (j.stereo[2 * @as(usize, @intCast(at)) + ch] - j.mean) * j.inv_sd else 0;
        };
        var ctx = Ctx.init(j.gpa);
        defer ctx.deinit();
        const x = try ctx.fromSlice(f32, input, &.{ 1, 2, segment });
        const y = if (compiled) |c| try c.apply(&ctx, x) else try m.forward(&ctx, x);
        try mlx.eval(&.{y});
        const all = mlx.dataF32(y);
        if (!allFinite(all)) return error.NonFinite;
        const out = try j.gpa.alloc(f32, 8 * l);
        for (0..8) |sc| @memcpy(out[sc * l ..][0..l], all[sc * segment + trim ..][0..l]);
        j.outs[k] = out;
        j.done[k] = true;
        try j.emit(o, o + l, sink);
    }

    /// Sends the pieces within [a, b) whose segments are all done, then lets
    /// go of the segments nothing more needs.
    fn emit(j: *Job, a: usize, b: usize, sink: Sink) !void {
        var block: std.ArrayList(f32) = .empty;
        defer block.deinit(j.gpa);
        for (j.sent, 0..) |*sent, i| {
            const p0 = j.edges[i];
            const p1 = j.edges[i + 1];
            if (sent.* or p1 <= a or p0 >= b) continue;
            const hi = @min(p0 / j.stride, j.done.len - 1);
            var lo = hi;
            while (lo > 0 and j.off(lo - 1) + j.len(lo - 1) >= p1) lo -= 1;
            if (!std.mem.allEqual(bool, j.done[lo .. hi + 1], true)) continue;
            const w = p1 - p0;
            block.clearRetainingCapacity();
            try block.resize(j.gpa, 8 * w);
            const acc = block.items;
            for (0..w) |i_| {
                const f = p0 + i_;
                var v: [8]f32 = @splat(0);
                var ws: f32 = 0;
                for (lo..hi + 1) |k| {
                    const at = f - j.off(k);
                    const wt = j.weight[at];
                    const l = j.len(k);
                    for (&v, 0..) |*x, sc| x.* += j.outs[k].?[sc * l + at] * wt;
                    ws += wt;
                }
                // Interleaved per source: s * 2w + 2 * i + ch.
                for (0..4) |s| for (0..2) |ch| {
                    acc[s * 2 * w + 2 * i_ + ch] = v[s * 2 + ch] / ws * j.sd + j.mean;
                };
            }
            var stems: [4][]const f32 = undefined;
            for (&stems, 0..) |*st, s| st.* = acc[s * 2 * w ..][0 .. 2 * w];
            try sink.write(sink.ptr, p0, stems);
            sent.* = true;
        }
        for (j.outs, 0..) |*out, k| if (out.*) |x| {
            const o = j.off(k);
            const e = o + j.len(k);
            const needed = for (j.sent, 0..) |sent, i| {
                if (!sent and j.edges[i] < e and j.edges[i + 1] > o) break true;
            } else false;
            if (!needed) {
                j.gpa.free(x);
                out.* = null;
            }
        };
    }
};

fn allFinite(x: []const f32) bool {
    const V = @Vector(16, f32);
    var acc: V = @splat(0);
    var i: usize = 0;
    while (i + 16 <= x.len) : (i += 16) {
        const v: V = x[i..][0..16].*;
        acc += v - v; // NaN for NaN and ±inf, 0 otherwise
    }
    var tail: f32 = 0;
    for (x[i..]) |v| tail += v - v;
    return @reduce(.Add, acc) + tail == 0;
}

pub const Compiled = mlx.Compiled(Model, Model.forward);
