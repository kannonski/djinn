//! SCNet Roformer on MLX, inference only: SCNet (Tong et al. 2024) with
//! dual-path RoPE transformers in place of its LSTMs, as trained in ZFTurbo's
//! Music-Source-Separation-Training (scnet_roformer, MUSDB18-HQ + MoisesDB).
//! Tensors are channels-last throughout: (B, F, T, C).

const std = @import("std");
const mlx = @import("mlx.zig");
const torch = @import("torch.zig");
const Allocator = std.mem.Allocator;
const Array = mlx.Array;
const Ctx = mlx.Ctx;
const Error = mlx.Error;

/// As the model's output has them; "other" is the mixture less the rest.
pub const sources = [_][]const u8{ "drums", "bass", "other", "vocals" };
pub const sample_rate = 44100;
/// Samples per forward pass, 8 s as trained.
pub const segment = 352800;
/// Samples a segment fades in and out over where it meets its neighbours.
const fade = segment / 10;

const nfft = 4096;
const hop = 1024;
const frames = blk: {
    const f = (segment + hop - 1) / hop + nfft / hop - 1;
    break :blk f + f % 2;
};
const bins = nfft / 2; // the Nyquist bin is dropped
const pad_left = nfft - hop;
const spec_len = (frames - 1) * hop + nfft;
const heads = 8;
const head_dim = 64;
const strides = [5]c_int{ 1, 2, 4, 6, 10 };
const kernels = [5]c_int{ 3, 2, 4, 6, 10 };
/// Each level's band edges over its rows, as SDlayer's ceilings give them
/// for 2048 bins (shares 0.05, 0.2, 0.2, 0.2, 0.35).
const edges = [3][6]c_int{
    .{ 0, 103, 512, 922, 1332, 2048 },
    .{ 0, 28, 138, 249, 359, 552 },
    .{ 0, 8, 38, 68, 98, 150 },
};
/// Each band's rows after its strided convolution.
const rows = [3][5]c_int{ .{ 103, 205, 103, 69, 72 }, .{ 28, 55, 28, 19, 20 }, .{ 8, 15, 8, 5, 6 } };
/// The decoders run, of the checkpoint's four (vocals, bass, drums, other):
/// the rest of the mixture stands for "other", a quarter of the decoding less.
const names = [3][]const u8{ "drums", "bass", "vocals" };

const Conv = struct { w: Array, b: ?Array };
/// Linear layer: x @ m + b.
const Lin = struct { m: Array, b: ?Array };
const Affine = struct { w: Array, b: Array };
/// dw: the depthwise kernel's three taps along time, (C,) each.
const Block = struct { dw: [3]Array, dw_b: Array, norm: Affine, pw1: Lin, pw2: Lin, gamma: Array };
const Enc = struct { band: [5]Conv, blocks: [5][3]Block, global: Conv };
const Tf = struct { attn_norm: Array, qkv: Array, gates: Lin, out: Array, ff_norm: Array, ff1: Lin, ff2: Lin, norm: Array };
const DualPath = struct { gn: [2]Affine, freq: Tf, time: Tf };
/// One source's decoder, deepest level first. Its convolutions as matrices
/// over their unfolded input, but the deepest, which MLX's Winograd kernel takes.
const Dec = struct { deep: Conv, fusion: [2]Lin, up: [3][5]Lin };

pub const Model = struct {
    ctx: Ctx,
    dtype: mlx.Dtype,
    first: Array,
    enc: [3]Enc,
    dp: [6]DualPath,
    dec: [3]Dec,
    window: Array,
    inv_envelope: Array,

    pub fn load(gpa: Allocator, io: std.Io, path: []const u8, dtype: mlx.Dtype) !*Model {
        var ck = try torch.Checkpoint.load(gpa, io, path);
        defer ck.deinit();
        const m = try gpa.create(Model);
        errdefer gpa.destroy(m);
        m.ctx = Ctx.init(gpa);
        errdefer m.ctx.deinit();
        // Most CPUs emulate float16, ten times slower.
        m.dtype = if (mlx.onCpu()) .float32 else dtype;
        var l: Loader = .{ .ctx = &m.ctx, .ck = &ck, .dtype = m.dtype };

        m.first = try matrix(&m.ctx, try l.get("first_conv.weight", .{}));
        for (&m.enc, 0..) |*e, i| {
            for (0..5) |b| {
                e.band[b] = try l.conv("encoder.{d}.SDlayer.convs.{d}", .{ i, b });
                for (0..3) |k| e.blocks[b][k] = .{
                    .dw = try l.taps("encoder.{d}.conv_modules.{d}.layers.{d}.dwconv.weight", .{ i, b, k }),
                    .dw_b = try l.get("encoder.{d}.conv_modules.{d}.layers.{d}.dwconv.bias", .{ i, b, k }),
                    .norm = try l.affine("encoder.{d}.conv_modules.{d}.layers.{d}.norm", .{ i, b, k }),
                    .pw1 = try l.lin("encoder.{d}.conv_modules.{d}.layers.{d}.pwconv1", .{ i, b, k }, true),
                    .pw2 = try l.lin("encoder.{d}.conv_modules.{d}.layers.{d}.pwconv2", .{ i, b, k }, true),
                    .gamma = try l.get("encoder.{d}.conv_modules.{d}.layers.{d}.gamma", .{ i, b, k }),
                };
            }
            e.global = try l.conv("encoder.{d}.globalconv", .{i});
        }
        for (&m.dp, 0..) |*d, i| d.* = .{
            .gn = .{ try l.affine("separation_net.dp_modules.{d}.norm_layers.0", .{i}), try l.affine("separation_net.dp_modules.{d}.norm_layers.1", .{i}) },
            .freq = try l.tf("separation_net.dp_modules.{d}.freq_layer", i),
            .time = try l.tf("separation_net.dp_modules.{d}.time_layer", i),
        };
        for (&m.dec, names) |*d, name| {
            d.deep = try l.conv("decoders.{s}.{d}.0.conv", .{ name, 0 });
            for (0..3) |lv| {
                if (lv > 0) d.fusion[lv - 1] = try l.unfolded("decoders.{s}.{d}.0.conv", .{ name, lv });
                for (0..5) |b| d.up[lv][b] = try l.unfolded("decoders.{s}.{d}.1.up_convs.{d}", .{ name, lv, b });
            }
        }
        try m.constants(gpa);
        try mlx.eval(m.ctx.owned.items);
        return m;
    }

    pub fn deinit(m: *Model) void {
        const gpa = m.ctx.gpa;
        m.ctx.deinit();
        gpa.destroy(m);
    }

    fn constants(m: *Model, gpa: Allocator) !void {
        var win: [nfft]f32 = undefined;
        for (&win, 0..) |*x, i| x.* = @floatCast(0.5 * (1 - @cos(2 * std.math.pi * @as(f64, @floatFromInt(i + 1)) / (nfft + 1))));
        m.window = try m.ctx.fromSlice(f32, &win, &.{nfft});
        // The overlap-added squared window, inverted, over the segment's samples.
        const inv = try gpa.alloc(f32, segment);
        defer gpa.free(inv);
        for (inv, 0..) |*x, s| {
            const t = s + pad_left;
            var env: f64 = 0;
            for (0..frames) |f| {
                const start = f * hop;
                if (t >= start and t < start + nfft) env += @as(f64, win[t - start]) * win[t - start];
            }
            x.* = @floatCast(1 / env);
        }
        m.inv_envelope = try m.ctx.fromSlice(f32, inv, &.{segment});
    }

    /// (B, 2, segment) mixture -> (B, 4, 2, segment) sources, as `sources`.
    pub fn forward(m: *Model, ctx: *Ctx, mix: Array) Error!Array {
        const B = mlx.dim(mix, 0);
        const z = try m.stft(ctx, mix); // (B, 2, T, F) complex
        const ri = try ctx.stack(&.{ try ctx.real(z), try ctx.imag(z) }, 4);
        var x = try ctx.reshape(try ctx.transpose(ri, &.{ 0, 3, 2, 1, 4 }), &.{ B, bins, frames, 4 });
        x = try ctx.matmul(try ctx.astype(x, m.dtype), m.first);

        var skips: [3]Array = undefined;
        for (m.enc, 0..) |e, lv| {
            const r = try encode(ctx, x, e, lv);
            x = r.out;
            skips[lv] = r.skip;
        }
        for (m.dp, 0..) |d, i| {
            x = try dualPath(ctx, x, d);
            x = try convert(ctx, x, i % 2 == 1);
        }

        var outs: [3]Array = undefined;
        for (m.dec, &outs) |d, *o| {
            var y = x;
            for (0..3) |lv| {
                const depth = 2 - lv;
                const in = try ctx.add(y, skips[depth]);
                y = try glu(ctx, if (lv == 0) try conv(ctx, in, d.deep, .{ 1, 1 }, .{ 1, 1 }) else try conv3(ctx, in, d.fusion[lv - 1]));
                y = try up(ctx, y, d.up[lv], depth);
            }
            // (B, F, T, channel x re/im) complex mask over the mixture.
            const mask = try ctx.reshape(try ctx.astype(try glu(ctx, y), .float32), &.{ B, bins, frames, 2, 2 });
            const re = try ctx.reshape(try ctx.sliceAxis(mask, 4, 0, 1), &.{ B, bins, frames, 2 });
            const im = try ctx.reshape(try ctx.sliceAxis(mask, 4, 1, 2), &.{ B, bins, frames, 2 });
            const cm = try ctx.add(re, try ctx.mul(im, try ctx.complexScalar(0, 1)));
            o.* = try ctx.mul(z, try ctx.transpose(cm, &.{ 0, 3, 2, 1 }));
        }
        const spec = try ctx.padAxis(try ctx.reshape(try ctx.stack(&outs, 1), &.{ B * 6, frames, bins }), 2, 0, 1);
        const y = try ctx.reshape(try m.istft(ctx, spec), &.{ B, 3, 2, segment });
        const other = try ctx.sub(mix, try ctx.sum(y, &.{1}));
        return ctx.concat(&.{ try ctx.sliceAxis(y, 1, 0, 2), try ctx.reshape(other, &.{ B, 1, 2, segment }), try ctx.sliceAxis(y, 1, 2, 3) }, 1);
    }

    /// (B, 2, segment) -> (B, 2, frames, bins) complex: zero-padded so that the
    /// first frame ends one hop in, no centering, the Nyquist bin dropped.
    fn stft(m: *Model, ctx: *Ctx, mix: Array) Error!Array {
        const B = mlx.dim(mix, 0);
        const padded = try ctx.padAxis(try ctx.reshape(mix, &.{ B * 2, segment }), 1, pad_left, spec_len - pad_left - segment);
        const fr = try ctx.mul(try ctx.asStrided(padded, &.{ B * 2, frames, nfft }, &.{ spec_len, hop, 1 }, 0), m.window);
        const zz = try ctx.sliceAxis(try ctx.rfft(fr, nfft, 2), 2, 0, bins);
        return ctx.reshape(zz, &.{ B, 2, frames, bins });
    }

    /// (N, frames, bins + 1) complex -> (N, segment).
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
        return ctx.mul(try ctx.sliceAxis(flat, 1, pad_left, pad_left + segment), m.inv_envelope);
    }
};

fn conv(ctx: *Ctx, x: Array, c: Conv, stride: [2]c_int, pad: [2]c_int) Error!Array {
    const y = try ctx.conv2d(x, c.w, stride, pad);
    return if (c.b) |b| ctx.add(y, b) else y;
}

fn lin(ctx: *Ctx, x: Array, l: Lin) Error!Array {
    return if (l.b) |b| ctx.addmm(b, x, l.m) else ctx.matmul(x, l.m);
}

fn gelu(ctx: *Ctx, x: Array) Error!Array {
    const e = try ctx.erf(try ctx.mul(x, try ctx.scalarLike(std.math.sqrt1_2, x)));
    return ctx.mul(try ctx.mul(x, try ctx.add(e, try ctx.scalarLike(1, x))), try ctx.scalarLike(0.5, x));
}

/// Over channels: the first half gated by the second.
fn glu(ctx: *Ctx, x: Array) Error!Array {
    const h = try ctx.halves(x, 3);
    return ctx.mul(h[0], try ctx.sigmoid(h[1]));
}

/// GroupNorm with one group over (F, T, C).
fn groupNorm(ctx: *Ctx, x: Array, a: Affine) Error!Array {
    const y = try ctx.layerNorm(try ctx.reshape(x, &.{ mlx.dim(x, 0), -1 }), null, null, 1e-5);
    return ctx.add(try ctx.mul(try ctx.reshape(y, mlx.shape(x)), a.w), a.b);
}

/// A padded 3x3 convolution as one product over its nine shifted inputs.
fn conv3(ctx: *Ctx, x: Array, l: Lin) Error!Array {
    const F = mlx.dim(x, 1);
    const T = mlx.dim(x, 2);
    const xp = try ctx.padAxis(try ctx.padAxis(x, 1, 1, 1), 2, 1, 1);
    var parts: [9]Array = undefined;
    for (0..3) |i| for (0..3) |j| {
        const a: c_int = @intCast(i);
        const b: c_int = @intCast(j);
        parts[3 * i + j] = try ctx.sliceAxis(try ctx.sliceAxis(xp, 1, a, a + F), 2, b, b + T);
    };
    return lin(ctx, try ctx.concat(&parts, 3), l);
}

/// SD block: each band down-sampled along frequency and through its ConvNeXt
/// blocks along time; `skip` before the global convolution.
fn encode(ctx: *Ctx, x: Array, e: Enc, lv: usize) Error!struct { out: Array, skip: Array } {
    var bands: [5]Array = undefined;
    for (&bands, 0..) |*o, b| {
        const n = edges[lv][b + 1] - edges[lv][b];
        const s = strides[b];
        const total = if (s == 1) kernels[b] - 1 else @mod(s - @mod(n, s), s);
        var y = try ctx.padAxis(try ctx.sliceAxis(x, 1, edges[lv][b], edges[lv][b + 1]), 1, @divTrunc(total, 2), total - @divTrunc(total, 2));
        y = try conv(ctx, y, e.band[b], .{ s, 1 }, .{ 0, 0 });
        for (e.blocks[b]) |k| y = try convNext(ctx, y, k);
        o.* = try gelu(ctx, y);
    }
    const skip = try ctx.concat(&bands, 1);
    return .{ .out = try conv(ctx, skip, e.global, .{ 1, 1 }, .{ 1, 1 }), .skip = skip };
}

fn convNext(ctx: *Ctx, x: Array, k: Block) Error!Array {
    // Depthwise along time as three shifted products: MLX's grouped
    // convolution is several times slower.
    const T = mlx.dim(x, 2);
    const xp = try ctx.padAxis(x, 2, 1, 1);
    var y = try ctx.add(try ctx.mul(try ctx.sliceAxis(xp, 2, 0, T), k.dw[0]), k.dw_b);
    y = try ctx.add(y, try ctx.mul(try ctx.sliceAxis(xp, 2, 1, T + 1), k.dw[1]));
    y = try ctx.add(y, try ctx.mul(try ctx.sliceAxis(xp, 2, 2, T + 2), k.dw[2]));
    y = try ctx.layerNorm(y, k.norm.w, k.norm.b, 1e-6);
    y = try lin(ctx, try gelu(ctx, try lin(ctx, y, k.pw1)), k.pw2);
    return ctx.add(x, try ctx.mul(y, k.gamma));
}

/// SU layer: each band convolved along frequency (a product over its
/// shifted rows) to `stride` times the channels, shuffled into rows, trimmed
/// to the band's rows before the encoder.
fn up(ctx: *Ctx, x: Array, convs: [5]Lin, depth: usize) Error!Array {
    const B = mlx.dim(x, 0);
    const T = mlx.dim(x, 2);
    var bands: [5]Array = undefined;
    var at: c_int = 0;
    for (&bands, 0..) |*o, b| {
        const n = rows[depth][b];
        const k = kernels[b];
        const s = strides[b];
        const xp = try ctx.padAxis(try ctx.sliceAxis(x, 1, at, at + n), 1, @divTrunc(k - 1, 2), k - 1 - @divTrunc(k - 1, 2));
        at += n;
        var parts: [10]Array = undefined;
        for (parts[0..@intCast(k)], 0..) |*p, i| p.* = try ctx.sliceAxis(xp, 1, @intCast(i), @as(c_int, @intCast(i)) + n);
        var y = try lin(ctx, try ctx.concat(parts[0..@intCast(k)], 3), convs[b]);
        const cout = @divExact(mlx.dim(y, 3), s);
        y = try ctx.reshape(try ctx.transpose(try ctx.reshape(y, &.{ B, n, T, cout, s }), &.{ 0, 1, 4, 2, 3 }), &.{ B, n * s, T, cout });
        const orig = edges[depth][b + 1] - edges[depth][b];
        const dist = @divTrunc(@as(c_int, @intCast(@abs(orig - n * s))), 2);
        o.* = try ctx.sliceAxis(y, 1, dist, dist + orig);
    }
    return ctx.concat(&bands, 1);
}

/// Attention along frequency, then along time, each with GroupNorm before and
/// the input added after.
fn dualPath(ctx: *Ctx, x0: Array, d: DualPath) Error!Array {
    const B = mlx.dim(x0, 0);
    const F = mlx.dim(x0, 1);
    const T = mlx.dim(x0, 2);
    const C = mlx.dim(x0, 3);
    var y = try ctx.reshape(try ctx.transpose(try groupNorm(ctx, x0, d.gn[0]), &.{ 0, 2, 1, 3 }), &.{ B * T, F, C });
    y = try ctx.transpose(try ctx.reshape(try transformer(ctx, y, d.freq), &.{ B, T, F, C }), &.{ 0, 2, 1, 3 });
    const x = try ctx.add(x0, y);
    y = try ctx.reshape(try groupNorm(ctx, x, d.gn[1]), &.{ B * F, T, C });
    y = try ctx.reshape(try transformer(ctx, y, d.time), &.{ B, F, T, C });
    return ctx.add(x, y);
}

/// One pre-norm block (gated RoPE attention, feed-forward), then RMSNorm.
fn transformer(ctx: *Ctx, x0: Array, t: Tf) Error!Array {
    const N = mlx.dim(x0, 0);
    const S = mlx.dim(x0, 1);
    var h = try ctx.rmsNorm(x0, t.attn_norm, 1e-8);
    const qkv = try ctx.transpose(try ctx.reshape(try ctx.matmul(h, t.qkv), &.{ N, S, 3, heads, head_dim }), &.{ 2, 0, 3, 1, 4 });
    var parts: [3]Array = undefined;
    for (&parts, 0..) |*p, k| {
        const c: c_int = @intCast(k);
        p.* = try ctx.reshape(try ctx.sliceAxis(qkv, 0, c, c + 1), &.{ N, heads, S, head_dim });
    }
    const q = try ctx.rope(parts[0], head_dim, true, 10000);
    const k = try ctx.rope(parts[1], head_dim, true, 10000);
    var o = try ctx.attention(q, k, parts[2], 1 / @sqrt(@as(f32, head_dim)));
    const g = try ctx.sigmoid(try lin(ctx, h, t.gates)); // (N, S, heads)
    o = try ctx.mul(o, try ctx.reshape(try ctx.transpose(g, &.{ 0, 2, 1 }), &.{ N, heads, S, 1 }));
    o = try ctx.matmul(try ctx.reshape(try ctx.transpose(o, &.{ 0, 2, 1, 3 }), &.{ N, S, heads * head_dim }), t.out);
    var x = try ctx.add(x0, o);
    h = try lin(ctx, try gelu(ctx, try lin(ctx, try ctx.rmsNorm(x, t.ff_norm, 1e-8), t.ff1)), t.ff2);
    x = try ctx.add(x, h);
    return ctx.rmsNorm(x, t.norm, 1e-8);
}

/// Between dual-path layers: along time to the spectrum (real and imaginary
/// parts as channels, orthonormal), or back.
fn convert(ctx: *Ctx, x: Array, inverse: bool) Error!Array {
    const t = mlx.dtype(x);
    const x32 = try ctx.astype(x, .float32);
    if (!inverse) {
        const n = mlx.dim(x, 2);
        const z = try ctx.rfft(x32, n, 2);
        const s = try ctx.scalar(1 / @sqrt(@as(f32, @floatFromInt(n))));
        const y = try ctx.concat(&.{ try ctx.mul(try ctx.real(z), s), try ctx.mul(try ctx.imag(z), s) }, 3);
        return ctx.astype(y, t);
    }
    const h = try ctx.halves(x32, 3);
    const n = 2 * (mlx.dim(x, 2) - 1);
    const z = try ctx.add(h[0], try ctx.mul(h[1], try ctx.complexScalar(0, 1)));
    const y = try ctx.mul(try ctx.irfft(z, n, 2), try ctx.scalar(@sqrt(@as(f32, @floatFromInt(n)))));
    return ctx.astype(y, t);
}

/// Linear or kernel-one convolution weight (O, I[, 1, 1]) as an (I, O) matrix.
fn matrix(ctx: *Ctx, w: Array) Error!Array {
    const sh = mlx.shape(w);
    return ctx.contiguous(try ctx.transpose(try ctx.reshape(w, &.{ sh[0], sh[1] }), &.{ 1, 0 }));
}

const Loader = struct {
    ctx: *Ctx,
    ck: *const torch.Checkpoint,
    dtype: mlx.Dtype,
    buf: [192]u8 = undefined,

    fn get(l: *Loader, comptime fmt: []const u8, args: anytype) Error!Array {
        const key = std.fmt.bufPrint(&l.buf, fmt, args) catch return error.Mlx;
        const t = l.ck.tensors.get(key) orelse {
            std.log.err("the checkpoint has no {s}: not SCNet Roformer?", .{key});
            return error.Mlx;
        };
        const a = try l.ctx.fromBytes(switch (t.dtype) {
            .float16 => .float16,
            .bfloat16 => .bfloat16,
            .float32 => .float32,
        }, t.data, t.shape);
        return if (mlx.dtype(a) == l.dtype) a else l.ctx.astype(a, l.dtype);
    }

    /// Conv2d weight (O, I, kh, kw) as (O, kh, kw, I), with its bias if any.
    fn conv(l: *Loader, comptime fmt: []const u8, args: anytype) Error!Conv {
        const w = try l.get(fmt ++ ".weight", args);
        const key = std.fmt.bufPrint(&l.buf, fmt ++ ".bias", args) catch return error.Mlx;
        const has_bias = l.ck.tensors.get(key) != null;
        return .{ .w = try l.ctx.contiguous(try l.ctx.transpose(w, &.{ 0, 2, 3, 1 })), .b = if (has_bias) try l.get(fmt ++ ".bias", args) else null };
    }

    /// Conv2d weight (O, I, kh, kw) as a (kh * kw * I, O) matrix over the
    /// inputs under the kernel, rows first, with its bias if any.
    fn unfolded(l: *Loader, comptime fmt: []const u8, args: anytype) Error!Lin {
        const c = try l.conv(fmt, args);
        const o = mlx.dim(c.w, 0);
        return .{ .m = try l.ctx.contiguous(try l.ctx.transpose(try l.ctx.reshape(c.w, &.{ o, -1 }), &.{ 1, 0 })), .b = c.b };
    }

    /// Depthwise Conv1d weight (C, 1, 3) as its three taps, (C,) each.
    fn taps(l: *Loader, comptime fmt: []const u8, args: anytype) Error![3]Array {
        const w = try l.get(fmt, args);
        const c = mlx.dim(w, 0);
        var out: [3]Array = undefined;
        for (&out, 0..) |*o, k| o.* = try l.ctx.contiguous(try l.ctx.reshape(try l.ctx.sliceAxis(w, 2, @intCast(k), @intCast(k + 1)), &.{c}));
        return out;
    }

    fn affine(l: *Loader, comptime fmt: []const u8, args: anytype) Error!Affine {
        return .{ .w = try l.get(fmt ++ ".weight", args), .b = try l.get(fmt ++ ".bias", args) };
    }

    fn lin(l: *Loader, comptime fmt: []const u8, args: anytype, bias: bool) Error!Lin {
        return .{ .m = try matrix(l.ctx, try l.get(fmt ++ ".weight", args)), .b = if (bias) try l.get(fmt ++ ".bias", args) else null };
    }

    fn tf(l: *Loader, comptime prefix: []const u8, i: usize) Error!Tf {
        return .{
            .attn_norm = try l.get(prefix ++ ".layers.0.0.norm.gamma", .{i}),
            .qkv = try matrix(l.ctx, try l.get(prefix ++ ".layers.0.0.to_qkv.weight", .{i})),
            .gates = try l.lin(prefix ++ ".layers.0.0.to_gates", .{i}, true),
            .out = try matrix(l.ctx, try l.get(prefix ++ ".layers.0.0.to_out.0.weight", .{i})),
            .ff_norm = try l.get(prefix ++ ".layers.0.1.net.0.gamma", .{i}),
            .ff1 = try l.lin(prefix ++ ".layers.0.1.net.1", .{i}, true),
            .ff2 = try l.lin(prefix ++ ".layers.0.1.net.4", .{i}, true),
            .norm = try l.get(prefix ++ ".norm.gamma", .{i}),
        };
    }
};

pub const Compiled = mlx.Compiled(Model, Model.forward);

pub fn warmUp(m: *Model, gpa: Allocator, compiled: ?*const Compiled, batch: usize) !void {
    var ctx = Ctx.init(gpa);
    defer ctx.deinit();
    const zeros = try gpa.alloc(f32, batch * 2 * segment);
    defer gpa.free(zeros);
    @memset(zeros, 0);
    const x = try ctx.fromSlice(f32, zeros, &.{ @intCast(batch), 2, segment });
    try mlx.eval(&.{if (compiled) |c| try c.apply(&ctx, x) else try m.forward(&ctx, x)});
}

/// Receives the separated track: frames [start, start + len) of each source
/// as interleaved stereo (`stems[s].len == 2 * len`).
pub const Sink = struct {
    ptr: *anyopaque,
    write: *const fn (ptr: *anyopaque, start: usize, stems: [4][]const f32) anyerror!void,
};

pub const Options = struct {
    /// Segments per forward pass; the last batch is padded with silence, so
    /// that one compiled shape serves.
    batch: usize = 1,
    /// Fraction of each segment shared with the next. MSST's 0.5 is a third
    /// slower for stems 20 to 30 dB under these apart.
    overlap: f32 = 0.25,
};

fn strideOf(overlap: f32) usize {
    return @intFromFloat((1 - std.math.clamp(overlap, 0, 0.9)) * segment);
}

/// What sample `i` of segment `k` of `chunks` weighs: MSST's linear fades,
/// none at the track's ends.
fn weightAt(i: usize, k: usize, chunks: usize) f32 {
    if (i < fade and k > 0) return @as(f32, @floatFromInt(i)) / (fade - 1);
    if (i >= segment - fade and k + 1 < chunks) return @as(f32, @floatFromInt(segment - 1 - i)) / (fade - 1);
    return 1;
}

/// Separates interleaved stereo at 44.1 kHz as MSST's demix does: segments
/// weighted by linear fades over a tenth of their length (none at the track's
/// ends). Frames go to `sink` in order once no later segment overlaps them,
/// so memory does not grow with the track.
pub fn separate(m: *Model, gpa: Allocator, compiled: ?*const Compiled, stereo: []const f32, opts: Options, sink: Sink) !void {
    const batch = opts.batch;
    const n = stereo.len / 2;
    if (n == 0) return;
    const stride = strideOf(opts.overlap);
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
            @memset(input, 0);
            for (0..count) |k| {
                const off = (first + k) * stride;
                const len = @min(segment, n - off);
                for (0..2) |ch| {
                    const dst = input[(k * 2 + ch) * segment ..][0..len];
                    for (dst, 0..) |*d, i| d.* = stereo[2 * (off + i) + ch];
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
                const c = p.first + k;
                const off = c * stride;
                const len = @min(segment, n - off);
                for (weight, 0..) |*w, i| w.* = weightAt(i, c, chunks);
                const at = off - done;
                for (0..8) |sc| {
                    const src = y[(k * 8 + sc) * segment ..][0..len];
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
                    for (a, wsum[0..len], 0..) |v, w, i| out[2 * i + ch] = if (w > 0) v / w else 0;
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

/// One segment through the network, whatever runs it: (2, segment) planar
/// stereo in, (8, segment) out, the sources' channels as `sources` orders them.
pub const Segments = struct {
    ptr: *anyopaque,
    run: *const fn (ptr: *anyopaque, input: []const f32, out: []f32) anyerror!void,
};

pub const OnMlx = struct {
    m: *Model,
    compiled: ?*const Compiled,
    gpa: Allocator,

    pub fn segments(o: *OnMlx) Segments {
        return .{ .ptr = o, .run = run };
    }

    fn run(ptr: *anyopaque, input: []const f32, out: []f32) !void {
        const o: *OnMlx = @ptrCast(@alignCast(ptr));
        var ctx = Ctx.init(o.gpa);
        defer ctx.deinit();
        const x = try ctx.fromSlice(f32, input, &.{ 1, 2, segment });
        const y = if (o.compiled) |c| try c.apply(&ctx, x) else try o.m.forward(&ctx, x);
        try mlx.eval(&.{y});
        @memcpy(out, mlx.dataF32(y)[0 .. 8 * segment]);
    }
};

/// A track separated one segment at a time, in any order: the frames around
/// `from` first, for a host that plays them. Each piece of frames between
/// segment edges goes out as soon as every segment over it is done, as
/// `separate` would give it.
pub const Job = struct {
    gpa: Allocator,
    /// Interleaved stereo at 44.1 kHz, owned.
    stereo: []f32,
    n: usize,
    stride: usize,
    /// Each done segment's sources, cut to its frames (8 planar rows), until
    /// every piece over it is out.
    outs: []?[]f32,
    done: []bool,
    /// Piece i is frames [edges[i], edges[i + 1]).
    edges: []usize,
    sent: []bool,
    /// The frame wanted first.
    from: usize = 0,

    pub fn init(gpa: Allocator, stereo: []f32, overlap: f32) !Job {
        const n = stereo.len / 2;
        const stride = strideOf(overlap);
        const chunks = @max(1, (n + stride - 1) / stride);
        var j: Job = .{ .gpa = gpa, .stereo = stereo, .n = n, .stride = stride, .outs = undefined, .done = undefined, .edges = undefined, .sent = undefined };
        j.outs = try gpa.alloc(?[]f32, chunks);
        errdefer gpa.free(j.outs);
        @memset(j.outs, null);
        j.done = try gpa.alloc(bool, chunks);
        errdefer gpa.free(j.done);
        @memset(j.done, false);
        var cuts: std.ArrayList(usize) = .empty;
        defer cuts.deinit(gpa);
        for (0..chunks) |k| try cuts.appendSlice(gpa, &.{ k * stride, @min(k * stride + segment, n) });
        try cuts.append(gpa, n);
        std.mem.sort(usize, cuts.items, {}, std.sort.asc(usize));
        var u: usize = 0;
        for (cuts.items) |e| if (u == 0 or cuts.items[u - 1] != e) {
            cuts.items[u] = e;
            u += 1;
        };
        j.edges = try gpa.dupe(usize, cuts.items[0..u]);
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
        j.gpa.free(j.stereo);
    }

    fn off(j: *const Job, k: usize) usize {
        return k * j.stride;
    }
    fn len(j: *const Job, k: usize) usize {
        return @min(segment, j.n -| j.off(k));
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

    /// Runs segment `k` on MLX and sends every piece it completes to `sink`.
    pub fn run(j: *Job, m: *Model, compiled: ?*const Compiled, k: usize, sink: Sink) !void {
        var on: OnMlx = .{ .m = m, .compiled = compiled, .gpa = j.gpa };
        return j.runWith(on.segments(), k, sink);
    }

    /// Runs segment `k` on `seg` and sends every piece it completes to `sink`.
    pub fn runWith(j: *Job, seg: Segments, k: usize, sink: Sink) !void {
        const o = j.off(k);
        const l = j.len(k);
        const input = try j.gpa.alloc(f32, 2 * segment);
        defer j.gpa.free(input);
        @memset(input, 0);
        for (0..2) |ch| for (input[ch * segment ..][0..l], 0..) |*d, i| {
            d.* = j.stereo[2 * (o + i) + ch];
        };
        const all = try j.gpa.alloc(f32, 8 * segment);
        defer j.gpa.free(all);
        try seg.run(seg.ptr, input, all);
        if (!allFinite(all)) return error.NonFinite;
        const out = try j.gpa.alloc(f32, 8 * l);
        for (0..8) |sc| @memcpy(out[sc * l ..][0..l], all[sc * segment ..][0..l]);
        j.outs[k] = out;
        j.done[k] = true;
        try j.emit(o, o + l, sink);
    }

    /// Sends the pieces within [a, b) whose segments are all done, then lets
    /// go of the segments nothing more needs.
    fn emit(j: *Job, a: usize, b: usize, sink: Sink) !void {
        const chunks = j.done.len;
        var block: std.ArrayList(f32) = .empty;
        defer block.deinit(j.gpa);
        for (j.sent, 0..) |*sent, i| {
            const p0 = j.edges[i];
            const p1 = j.edges[i + 1];
            if (sent.* or p1 <= a or p0 >= b) continue;
            const hi = @min(p0 / j.stride, chunks - 1);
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
                    const wt = weightAt(at, k, chunks);
                    const l = j.len(k);
                    for (&v, 0..) |*x, sc| x.* += j.outs[k].?[sc * l + at] * wt;
                    ws += wt;
                }
                // Interleaved per source: s * 2w + 2 * i + ch.
                for (0..4) |s| for (0..2) |ch| {
                    acc[s * 2 * w + 2 * i_ + ch] = if (ws > 0) v[s * 2 + ch] / ws else 0;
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
