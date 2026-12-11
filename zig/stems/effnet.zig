//! EffNet-Discogs (MTG, Alonso-Jiménez et al.), inference only, on MLX: an
//! EfficientNet-B0 trained on 400 Discogs styles whose 1280-d embedding feeds
//! Essentia's small classifier heads (voice, timbre, danceability, moods).
//! The graphs are Essentia's ONNX exports, read as they are (onnx.zig). The
//! front end is Essentia's TensorflowPredictEffnetDiscogs, reproduced: 16 kHz
//! mono, 512-sample frames every 256 from −256 (zero-padded both ends), a
//! symmetric Hann window, |FFT|², 96 Slaney mel bands (unit_tri), then
//! log10(1 + 10⁴·x); patches of 128 frames every 62, an incomplete last one
//! dropped.

const std = @import("std");
const seyir = @import("seyir");
const mlx = @import("mlx.zig");
const store = @import("store.zig");
const onnx = @import("onnx.zig");
const Allocator = std.mem.Allocator;
const Array = mlx.Array;
const Ctx = mlx.Ctx;

pub const sample_rate = 16000;
const frame_size = 512;
const hop = 256;
const n_bins = frame_size / 2 + 1;
pub const n_mels = 96;
pub const patch_frames = 128;
pub const patch_hop = 62;
pub const embedding_size = 1280;

pub const net_file = "discogs-effnet-bsdynamic-1";

pub const Head = struct { file: []const u8, positive: []const u8 };

/// The heads in output order, each with the class whose probability is kept.
pub const heads = [_]Head{
    .{ .file = "voice_instrumental", .positive = "voice" },
    .{ .file = "timbre", .positive = "bright" },
    .{ .file = "danceability", .positive = "danceable" },
    .{ .file = "mood_happy", .positive = "happy" },
    .{ .file = "mood_sad", .positive = "sad" },
    .{ .file = "mood_aggressive", .positive = "aggressive" },
    .{ .file = "mood_relaxed", .positive = "relaxed" },
    .{ .file = "mood_party", .positive = "party" },
};
const n_heads = heads.len;

/// Essentia's Discogs label model (same EfficientNet, contrastive on record labels).
pub const label_file = "discogs_label_embeddings-effnet-bs64-1";

// ── front end ───────────────────────────────────────────

/// Frames of `n` samples: Essentia's streaming FrameCutter stops after the
/// first frame whose centre reaches the end.
pub fn frameCount(n: usize) usize {
    return if (n == 0) 0 else (n + hop - 1) / hop + 1;
}

pub fn patchCount(frames: usize) usize {
    return if (frames < patch_frames) 0 else (frames - patch_frames) / patch_hop + 1;
}

/// The first frames of the patches used: all of them, or `max` spread evenly
/// (each the middle of one of `max` equal stretches).
pub fn patchStarts(gpa: Allocator, frames: usize, max: usize) ![]usize {
    const total = patchCount(frames);
    const n = if (max == 0) total else @min(total, max);
    const out = try gpa.alloc(usize, n);
    for (out, 0..) |*s, i| s.* = patch_hop * (if (n == total) i else (2 * i + 1) * total / (2 * n));
    return out;
}

fn hz2mel(hz: f32) f32 {
    if (hz < 1000) return hz * (3.0 / 200.0);
    const step: f32 = @floatCast(@log(6.4) / 27.0);
    return 15 + @as(f32, @floatCast(@log(@as(f64, hz / 1000)))) / step;
}

fn mel2hz(mel: f32) f32 {
    if (mel < 15) return mel / (3.0 / 200.0);
    const step: f32 = @floatCast(@log(6.4) / 27.0);
    return 1000 * @as(f32, @floatCast(@exp(@as(f64, (mel - 15) * step))));
}

/// Essentia's MelBands(96, 16 kHz, 0-8000 Hz, slaneyMel, linear weighting,
/// unit_tri) over 257 bins, built the same way in f32.
pub const MelBank = struct {
    first: [n_mels]u16,
    last: [n_mels]u16,
    w: [n_mels][n_bins]f32,

    pub fn init() MelBank {
        var b: MelBank = .{ .first = undefined, .last = undefined, .w = @splat(@splat(0)) };
        var f: [n_mels + 2]f32 = undefined;
        const lo = hz2mel(0);
        const inc = (hz2mel(sample_rate / 2) - lo) / @as(f32, n_mels + 1);
        var mel = lo;
        for (&f) |*x| {
            x.* = mel2hz(mel);
            mel += inc;
        }
        const scale: f32 = (sample_rate / 2.0) / @as(f32, n_bins - 1);
        for (0..n_mels) |i| {
            const step1 = f[i + 1] - f[i];
            const step2 = f[i + 2] - f[i + 1];
            const j0: usize = @intFromFloat(@ceil(f[i] / scale));
            const j1: usize = @min(n_bins - 1, @as(usize, @intFromFloat(@floor(f[i + 2] / scale))));
            const area = (step1 + step2) / 2;
            for (j0..j1 + 1) |j| {
                const bin = @as(f32, @floatFromInt(j)) * scale;
                const c = if (bin < f[i + 1]) (bin - f[i]) / step1 else (f[i + 2] - bin) / step2;
                b.w[i][j] = c / area;
            }
            b.first[i] = @intCast(j0);
            b.last[i] = @intCast(j1);
        }
        return b;
    }
};

/// The log-mel frames of `mono` (16 kHz), frame-major: frameCount × 96. With
/// `max_patches` (0: all frames), only those its patches read; the rest zero.
pub fn melFrames(gpa: Allocator, mono: []const f32, max_patches: usize) ![]f32 {
    var fft = try seyir.fft.Real.init(gpa, frame_size);
    defer fft.deinit(gpa);
    const bank = MelBank.init();
    var window: [frame_size]f32 = undefined;
    for (&window, 0..) |*w, i| w.* = @floatCast(0.5 - 0.5 * @cos(2 * std.math.pi * @as(f64, @floatFromInt(i)) / (frame_size - 1)));
    const n = frameCount(mono.len);
    const starts: []const usize = if (max_patches == 0) &.{} else try patchStarts(gpa, n, max_patches);
    defer gpa.free(starts);
    const out = try gpa.alloc(f32, n * n_mels);
    errdefer gpa.free(out);
    if (max_patches != 0) @memset(out, 0);
    var frame: [frame_size]f32 = undefined;
    var power: [n_bins]f32 = undefined;
    var made: usize = 0;
    var p: usize = 0;
    while (true) : (p += 1) {
        const from = if (max_patches == 0) 0 else if (p < starts.len) @max(starts[p], made) else break;
        const to = if (max_patches == 0) n else starts[p] + patch_frames;
        for (from..to) |k| {
            const start = @as(isize, @intCast(k * hop)) - hop;
            for (&frame, 0..) |*x, i| {
                const at = start + @as(isize, @intCast(i));
                x.* = if (at >= 0 and at < mono.len) mono[@intCast(at)] else 0;
            }
            fft.power(&frame, &window, &power);
            for (out[k * n_mels ..][0..n_mels], 0..) |*o, i| {
                var s: f32 = 0;
                for (bank.first[i]..@as(usize, bank.last[i]) + 1) |j| s += power[j] * bank.w[i][j];
                o.* = std.math.log10(1 + 10000 * s);
            }
        }
        made = to;
        if (max_patches == 0) break;
    }
    return out;
}

// ── model ───────────────────────────────────────────────

pub const Model = struct {
    ctx: Ctx,
    net: onnx.Graph,
    heads: [n_heads]onnx.Graph,
    /// Per head, the column of its positive class.
    positive: [n_heads]usize,
    /// The label model, if there; its 1280-d embedding (before the 512-d
    /// projection) is taken.
    label: ?onnx.Graph = null,
    label_out: []const u8 = "",
    compiled: Forward,

    const Forward = mlx.Compiled(Model, forward);

    /// `dir` holds the EffNet graph and the heads, each with its .json, and
    /// maybe the label model.
    pub fn load(gpa: Allocator, io: std.Io, dir: []const u8) !*Model {
        const m = try gpa.create(Model);
        errdefer gpa.destroy(m);
        m.* = .{ .ctx = Ctx.init(gpa), .net = undefined, .heads = undefined, .positive = undefined, .compiled = undefined };
        errdefer m.ctx.deinit();
        var loaded: usize = 0;
        m.net = try loadGraph(gpa, io, dir, net_file, &m.ctx);
        errdefer m.net.deinit();
        errdefer for (m.heads[0..loaded]) |*h| h.deinit();
        for (heads, 0..) |h, i| {
            const name = try std.fmt.allocPrint(gpa, "{s}-discogs-effnet-1", .{h.file});
            defer gpa.free(name);
            m.positive[i] = try positiveClass(gpa, io, dir, name, h.positive);
            m.heads[i] = try loadGraph(gpa, io, dir, name, &m.ctx);
            loaded += 1;
        }
        m.label = loadGraph(gpa, io, dir, label_file, &m.ctx) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        errdefer if (m.label) |*g| g.deinit();
        if (m.label) |*g| m.label_out = g.outputOf(.Flatten) orelse return error.BadLabelModel;
        try mlx.eval(m.ctx.owned.items);
        m.compiled = try Forward.init(gpa, m);
        return m;
    }

    pub fn deinit(m: *Model) void {
        const gpa = m.ctx.gpa;
        m.compiled.deinit();
        m.net.deinit();
        for (&m.heads) |*h| h.deinit();
        if (m.label) |*g| g.deinit();
        m.ctx.deinit();
        gpa.destroy(m);
    }

    /// Floats per patch out of `forward`: the embedding, each head's two
    /// class probabilities, then the label model's embedding if there.
    fn width(m: *const Model) usize {
        return embedding_size + 2 * n_heads + @as(usize, if (m.label != null) embedding_size else 0);
    }

    /// Patches (B, 128, 96) → (B, width).
    fn forward(m: *Model, ctx: *Ctx, x: Array) mlx.Error!Array {
        var parts: [2 + n_heads]Array = undefined;
        run(&m.net, ctx, x, "embeddings", &parts[0]) catch |e| return mlxError(e);
        for (&m.heads, parts[1 .. 1 + n_heads]) |*h, *p| run(h, ctx, parts[0], "activations", p) catch |e| return mlxError(e);
        const g = if (m.label) |*g| g else return ctx.concat(parts[0 .. 1 + n_heads], 1);
        run(g, ctx, x, m.label_out, &parts[1 + n_heads]) catch |e| return mlxError(e);
        return ctx.concat(&parts, 1);
    }
};

fn run(g: *const onnx.Graph, ctx: *Ctx, x: Array, want: []const u8, out: *Array) !void {
    try g.run(ctx, ctx.gpa, x, &.{want}, out[0..1]);
}

fn mlxError(e: anyerror) mlx.Error {
    return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Mlx,
    };
}

fn loadGraph(gpa: Allocator, io: std.Io, dir: []const u8, name: []const u8, ctx: *Ctx) !onnx.Graph {
    const path = try std.fmt.allocPrint(gpa, "{s}/{s}.onnx", .{ dir, name });
    defer gpa.free(path);
    return onnx.Graph.load(gpa, io, path, ctx);
}

/// The index of `class` in the head's .json "classes".
pub fn positiveClass(gpa: Allocator, io: std.Io, dir: []const u8, name: []const u8, class: []const u8) !usize {
    const path = try std.fmt.allocPrint(gpa, "{s}/{s}.json", .{ dir, name });
    defer gpa.free(path);
    const f = try store.read(io, gpa, path, .limited(1 << 20));
    defer f.deinit(gpa);
    const meta = try std.json.parseFromSlice(struct { classes: []const []const u8 }, gpa, f.bytes, .{ .ignore_unknown_fields = true });
    defer meta.deinit();
    if (meta.value.classes.len != 2) return error.BadHead;
    for (meta.value.classes, 0..) |c, i| if (std.mem.eql(u8, c, class)) return i;
    std.log.err("{s}: no class {s}", .{ path, class });
    return error.BadHead;
}

/// `v` as float16, little-endian, in base64.
pub fn writeHalves(w: *std.Io.Writer, v: *const [embedding_size]f32) !void {
    var half: [embedding_size]f16 = undefined;
    for (&half, v) |*h, x| h.* = @floatCast(x);
    var b64: [std.base64.standard.Encoder.calcSize(@sizeOf(@TypeOf(half)))]u8 = undefined;
    try w.writeAll(std.base64.standard.Encoder.encode(&b64, std.mem.asBytes(&half)));
}

pub const Scores = struct {
    /// Per head, its positive class's probability averaged over the patches.
    mean: [n_heads]f32,
    embedding: [embedding_size]f32,
    /// The label model's, averaged as well, if it is there.
    label: ?[embedding_size]f32 = null,
    patches: usize,
};

/// Per patch, for checking against a reference: the frames given, the
/// patches' first frames, then each patch's row (embedding and the heads'
/// two probabilities).
pub const Dump = struct {
    starts: std.ArrayList(usize) = .empty,
    rows: std.ArrayList(f32) = .empty,

    pub fn clear(d: *Dump) void {
        d.starts.clearRetainingCapacity();
        d.rows.clearRetainingCapacity();
    }

    pub fn deinit(d: *Dump, gpa: Allocator) void {
        d.starts.deinit(gpa);
        d.rows.deinit(gpa);
    }
};

/// Scores from `mel` (melFrames' output for as many patches), at most
/// `max_patches` patches (0: all), `batch` per forward pass.
pub fn classify(m: *Model, gpa: Allocator, mel: []const f32, batch: usize, max_patches: usize, dump: ?*Dump) !Scores {
    const starts = try patchStarts(gpa, mel.len / n_mels, max_patches);
    defer gpa.free(starts);
    var s: Scores = .{ .mean = @splat(0), .embedding = @splat(0), .label = if (m.label != null) @splat(0) else null, .patches = starts.len };
    if (starts.len == 0) return s;
    const row = m.width();
    if (dump) |d| try d.starts.appendSlice(gpa, starts);
    // Every pass the same shape, the last one zero-padded: the compiled graph
    // and MLX's buffers are reused rather than remade for each length.
    const in = try gpa.alloc(f32, batch * patch_frames * n_mels);
    defer gpa.free(in);
    var ctx = Ctx.init(gpa);
    defer ctx.deinit();
    var i: usize = 0;
    while (i < starts.len) : (i += batch) {
        const n = @min(batch, starts.len - i);
        for (starts[i..][0..n], 0..) |f, k| @memcpy(in[k * patch_frames * n_mels ..][0 .. patch_frames * n_mels], mel[f * n_mels ..][0 .. patch_frames * n_mels]);
        @memset(in[n * patch_frames * n_mels ..], 0);
        const x = try ctx.fromSlice(f32, in, &.{ @intCast(batch), patch_frames, n_mels });
        const y = try m.compiled.apply(&ctx, x);
        try mlx.eval(&.{y});
        const out = mlx.dataF32(y);
        for (0..n) |k| {
            const r = out[k * row ..][0..row];
            for (&s.embedding, r[0..embedding_size]) |*e, v| e.* += v;
            for (&s.mean, m.positive, 0..) |*p, c, h| p.* += r[embedding_size + 2 * h + c];
            if (s.label) |*lab| for (lab, r[embedding_size + 2 * n_heads ..][0..embedding_size]) |*e, v| {
                e.* += v;
            };
        }
        if (dump) |d| try d.rows.appendSlice(gpa, out[0 .. n * row]);
        ctx.release();
    }
    const inv = 1 / @as(f32, @floatFromInt(starts.len));
    for (&s.mean) |*p| p.* *= inv;
    for (&s.embedding) |*e| e.* *= inv;
    if (s.label) |*lab| for (lab) |*e| {
        e.* *= inv;
    };
    return s;
}

test "frames and patches as Essentia cuts them" {
    try std.testing.expectEqual(@as(usize, 0), frameCount(0));
    try std.testing.expectEqual(@as(usize, 2), frameCount(1));
    try std.testing.expectEqual(@as(usize, 3), frameCount(512));
    try std.testing.expectEqual(@as(usize, 4), frameCount(513));
    try std.testing.expectEqual(@as(usize, 0), patchCount(127));
    try std.testing.expectEqual(@as(usize, 1), patchCount(189));
    try std.testing.expectEqual(@as(usize, 2), patchCount(190));
    const gpa = std.testing.allocator;
    const all = try patchStarts(gpa, 190 + 62 * 8, 0);
    defer gpa.free(all);
    try std.testing.expectEqualSlices(usize, &.{ 0, 62, 124, 186, 248, 310, 372, 434, 496, 558 }, all);
    const some = try patchStarts(gpa, 190 + 62 * 8, 3);
    defer gpa.free(some);
    try std.testing.expectEqualSlices(usize, &.{ 62, 310, 496 }, some);
}

test "the mel bank: triangles of unit area over 0-8 kHz" {
    const b = MelBank.init();
    try std.testing.expectEqual(@as(u16, 0), b.first[0]);
    // Accumulated in f32 as Essentia does, the top edge lands just under 8 kHz.
    try std.testing.expectEqual(@as(u16, n_bins - 2), b.last[n_mels - 1]);
    for (0..n_mels) |i| {
        var area: f32 = 0;
        for (b.w[i]) |w| area += w * 31.25;
        // Sampled at a few bins only, the narrow low bands' areas are rough.
        if (b.last[i] - b.first[i] >= 8) try std.testing.expectApproxEqAbs(@as(f32, 1), area, 0.02);
        try std.testing.expect(area > 0);
    }
    try std.testing.expectApproxEqRel(@as(f32, 8000), mel2hz(hz2mel(8000)), 1e-5);
    try std.testing.expectApproxEqRel(@as(f32, 700), mel2hz(hz2mel(700)), 1e-6);
}
