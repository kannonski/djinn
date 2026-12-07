//! Beat This! on ONNX Runtime: the network as scripts/onnx/beatthis.py
//! exports it (a log-mel excerpt in, beat and downbeat logits out), its
//! spectrogram made here on the CPU as beatthis.zig makes it on MLX.

const std = @import("std");
const djinn = @import("djinn");
const ort = @import("ort.zig");
const store = @import("store.zig");
const bt = @import("beatthis.zig");
const fft = djinn.fft;
const Allocator = std.mem.Allocator;

pub const file = "beat_this-final0.onnx";

pub const Model = struct {
    gpa: Allocator,
    net: ort.Session,
    real: fft.Real,
    window: [bt.n_fft]f32,
    /// (n_bins × n_mels)
    mel: []f32,

    pub fn load(gpa: Allocator, io: std.Io, rt: *ort.Runtime, path: []const u8, provider: ort.Provider, threads: u32) !*Model {
        const bytes = try store.read(io, gpa, path, .limited(1 << 30));
        defer bytes.deinit(gpa);
        const m = try gpa.create(Model);
        errdefer gpa.destroy(m);
        m.* = .{ .gpa = gpa, .net = try ort.Session.load(rt, bytes.bytes, provider, threads), .real = undefined, .window = bt.window(), .mel = undefined };
        errdefer m.net.deinit();
        m.real = try fft.Real.init(gpa, bt.n_fft);
        errdefer m.real.deinit(gpa);
        m.mel = try bt.melBank(gpa);
        return m;
    }

    pub fn deinit(m: *Model) void {
        m.net.deinit();
        m.real.deinit(m.gpa);
        m.gpa.free(m.mel);
        m.gpa.destroy(m);
    }

    /// Log-mel spectrogram (T × 128) of mono audio at 22050 Hz, as
    /// beatthis.zig's: centred frames, magnitudes, mel, log1p(1000 x).
    fn spectrogram(m: *Model, gpa: Allocator, mono: []const f32) ![]f32 {
        const padded = try bt.reflectPadded(gpa, mono);
        defer gpa.free(padded);
        const t = bt.frameCount(mono.len);
        const out = try gpa.alloc(f32, t * bt.n_mels);
        errdefer gpa.free(out);
        var mag: [bt.n_bins]f32 = undefined;
        for (0..t) |f| {
            m.real.magnitudes(padded[f * bt.hop ..][0..bt.n_fft], &m.window, &mag);
            const row = out[f * bt.n_mels ..][0..bt.n_mels];
            @memset(row, 0);
            for (mag, 0..) |x, i| {
                if (x == 0) continue;
                for (row, m.mel[i * bt.n_mels ..][0..bt.n_mels]) |*r, w| r.* += x * w;
            }
            for (row) |*r| r.* = std.math.log1p(r.* * 1000);
        }
        return out;
    }

    /// As beatthis.logits: chunks of 1500 frames, each frame from the first
    /// chunk that keeps it.
    pub fn logits(m: *Model, gpa: Allocator, mono: []const f32) !bt.Logits {
        const spect = try m.spectrogram(gpa, mono);
        defer gpa.free(spect);
        const t: i64 = @intCast(spect.len / bt.n_mels);
        var starts = try bt.chunkStarts(gpa, t);
        defer starts.deinit(gpa);
        var agg = try bt.Aggregate.init(gpa, @intCast(t));
        errdefer agg.out.deinit(gpa);
        defer gpa.free(agg.filled);
        const x = try gpa.alloc(f32, bt.chunk * bt.n_mels);
        defer gpa.free(x);
        const y = try gpa.alloc(f32, 2 * bt.chunk);
        defer gpa.free(y);
        for (starts.items) |st| {
            const sp = bt.span(st, t);
            const len = sp.left + (sp.hi - sp.lo) + sp.right;
            @memset(x[0 .. len * bt.n_mels], 0);
            @memcpy(x[sp.left * bt.n_mels ..][0 .. (sp.hi - sp.lo) * bt.n_mels], spect[sp.lo * bt.n_mels .. sp.hi * bt.n_mels]);
            try m.net.run(
                &.{.{ .name = "mel", .data = x[0 .. len * bt.n_mels], .shape = &.{ 1, @intCast(len), bt.n_mels } }},
                &.{.{ .name = "logits", .data = y[0 .. 2 * len] }},
            );
            agg.keep(st, y[0 .. 2 * len], .planar);
        }
        return agg.out;
    }
};
