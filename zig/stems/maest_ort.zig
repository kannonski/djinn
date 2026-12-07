//! MAEST on ONNX Runtime: the network as scripts/onnx/maest.py exports it
//! (normalized log-mel windows in, logits and the layer-7 embedding out), its
//! spectrogram made here on the CPU as maest.zig makes it on MLX.

const std = @import("std");
const djinn = @import("djinn");
const ort = @import("ort.zig");
const store = @import("store.zig");
const maest = @import("maest.zig");
const fft = djinn.fft;
const Allocator = std.mem.Allocator;

/// Beside model.safetensors and config.json.
pub const file = "model.onnx";

pub const Model = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    labels: []const []const u8,
    net: ort.Session,
    real: fft.Real,
    window: [maest.n_fft]f32,
    /// (n_bins × n_mels)
    mel: []f32,

    /// `dir` holds config.json (the labels); `path` is the graph.
    pub fn load(gpa: Allocator, io: std.Io, rt: *ort.Runtime, dir: []const u8, path: []const u8, provider: ort.Provider, threads: u32) !*Model {
        const m = try gpa.create(Model);
        errdefer gpa.destroy(m);
        m.* = .{ .gpa = gpa, .arena = .init(gpa), .labels = undefined, .net = undefined, .real = undefined, .window = maest.window(), .mel = undefined };
        errdefer m.arena.deinit();
        m.labels = try maest.readLabels(m.arena.allocator(), io, dir);
        const bytes = try store.read(io, gpa, path, .limited(1 << 30));
        defer bytes.deinit(gpa);
        m.net = try ort.Session.load(rt, bytes.bytes, provider, threads);
        errdefer m.net.deinit();
        m.real = try fft.Real.init(gpa, maest.n_fft);
        errdefer m.real.deinit(gpa);
        m.mel = try maest.melBank(gpa);
        return m;
    }

    pub fn deinit(m: *Model) void {
        m.net.deinit();
        m.real.deinit(m.gpa);
        m.gpa.free(m.mel);
        m.arena.deinit();
        m.gpa.destroy(m);
    }

    /// As maest.zig's: one window's normalized log-mel spectrogram into
    /// `out` (1876 × 96), frames after a short window's end zero before
    /// normalizing.
    fn spectrogram(m: *Model, chunk: []const f32, out: []f32) void {
        const pad = maest.n_fft / 2;
        const n = @min(maest.frames, 1 + chunk.len / maest.hop);
        var frame: [maest.n_fft]f32 = undefined;
        var power: [maest.n_bins]f32 = undefined;
        const scale: f32 = 0.5 / maest.mel_std;
        for (0..maest.frames) |f| {
            const row = out[f * maest.n_mels ..][0..maest.n_mels];
            if (f >= n) {
                @memset(row, @floatCast(-maest.mel_mean * scale));
                continue;
            }
            for (&frame, 0..) |*x, i| {
                const at = @as(isize, @intCast(f * maest.hop + i)) - pad;
                x.* = if (at >= 0 and at < chunk.len) chunk[@intCast(at)] else 0;
            }
            m.real.power(&frame, &m.window, &power);
            @memset(row, 0);
            for (power, 0..) |p, i| {
                if (p == 0) continue;
                for (row, m.mel[i * maest.n_mels ..][0..maest.n_mels]) |*r, w| r.* += p * w;
            }
            for (row) |*r| r.* = (std.math.log10(1 + 1e4 * r.*) - @as(f32, maest.mel_mean)) * scale;
        }
    }
};

/// As maest.classify, on ONNX Runtime.
pub fn classify(m: *Model, gpa: Allocator, mono: []const f32, batch: usize, max_windows: usize, dump: ?*maest.Dump) !maest.Scores {
    const starts = try maest.windows(gpa, mono.len, max_windows);
    defer gpa.free(starts);
    const n_labels = m.labels.len;
    const mean = try gpa.alloc(f32, n_labels);
    errdefer gpa.free(mean);
    @memset(mean, 0);
    const emb = try gpa.alloc(f32, maest.embedding_size);
    errdefer gpa.free(emb);
    @memset(emb, 0);
    const win = maest.frames * maest.n_mels;
    const spect = try gpa.alloc(f32, batch * win);
    defer gpa.free(spect);
    const logits = try gpa.alloc(f32, batch * n_labels);
    defer gpa.free(logits);
    const e = try gpa.alloc(f32, batch * maest.embedding_size);
    defer gpa.free(e);
    var i: usize = 0;
    while (i < starts.len) : (i += batch) {
        const n = @min(batch, starts.len - i);
        for (starts[i..][0..n], 0..) |s, k| m.spectrogram(mono[s..@min(mono.len, s + maest.window_samples)], spect[k * win ..][0..win]);
        try m.net.run(
            &.{.{ .name = "mel", .data = spect[0 .. n * win], .shape = &.{ @intCast(n), maest.frames, maest.n_mels } }},
            &.{ .{ .name = "logits", .data = logits[0 .. n * n_labels] }, .{ .name = "embedding", .data = e[0 .. n * maest.embedding_size] } },
        );
        if (dump) |d| {
            try d.spect.appendSlice(gpa, spect[0 .. n * win]);
            try d.logits.appendSlice(gpa, logits[0 .. n * n_labels]);
            try d.embedding.appendSlice(gpa, e[0 .. n * maest.embedding_size]);
        }
        for (0..n) |k| {
            for (mean, logits[k * n_labels ..][0..n_labels]) |*acc, x| acc.* += 1 / (1 + @exp(-x));
            for (emb, e[k * maest.embedding_size ..][0..maest.embedding_size]) |*acc, x| acc.* += x;
        }
    }
    for (mean) |*x| x.* /= @floatFromInt(starts.len);
    for (emb) |*x| x.* /= @floatFromInt(starts.len);
    return .{ .mean = mean, .embedding = emb, .windows = starts.len };
}
