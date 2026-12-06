//! SCNet Roformer on ONNX Runtime: the network as exported from MSST's
//! PyTorch model (the export is not in the repository yet, docs/porting.md),
//! the STFT around it here, as scnet.zig does it on MLX.

const std = @import("std");
const djinn = @import("djinn");
const ort = @import("ort.zig");
const scnet = @import("scnet.zig");
const store = @import("store.zig");
const fft = djinn.fft;
const Complex = fft.Complex;
const Allocator = std.mem.Allocator;

pub const file = "scnet_roformer.onnx";

const segment = scnet.segment;
const nfft = 4096;
const hop = 1024;
const frames = blk: {
    const f = (segment + hop - 1) / hop + nfft / hop - 1;
    break :blk f + f % 2;
};
const bins = nfft / 2; // the Nyquist bin is dropped
const pad_left = nfft - hop;
const spec_len = (frames - 1) * hop + nfft;
const plane = bins * frames;

pub const Model = struct {
    gpa: Allocator,
    net: ort.Model,
    real: fft.Real,
    window: [nfft]f32,
    inv_envelope: []f32,
    /// The network's input, (4, bins, frames): each channel's re, then im.
    spec: []f32,
    /// Its output, (12, bins, frames): drums, bass, vocals, each a complex
    /// mask per channel over the mixture.
    masks: []f32,
    /// The mixture's spectrum per channel, (2, frames, bins + 1).
    z: []Complex,
    padded: []f32,
    acc: []f32,
    line: []Complex,
    frame: []f32,

    /// `threads`, the CPU's: 0 lets ONNX Runtime choose.
    pub fn load(gpa: Allocator, io: std.Io, rt: *ort.Runtime, path: []const u8, provider: ort.Provider, threads: u32) !*Model {
        const bytes = try store.read(io, gpa, path, .limited(1 << 30));
        defer bytes.deinit(gpa);
        const m = try gpa.create(Model);
        errdefer gpa.destroy(m);
        m.* = .{ .gpa = gpa, .net = undefined, .real = undefined, .window = undefined, .inv_envelope = undefined, .spec = undefined, .masks = undefined, .z = undefined, .padded = undefined, .acc = undefined, .line = undefined, .frame = undefined };
        m.net = try ort.Model.load(rt, bytes.bytes, "spec", "masks", provider, threads);
        errdefer m.net.deinit();
        m.real = try fft.Real.init(gpa, nfft);
        errdefer m.real.deinit(gpa);
        for (&m.window, 0..) |*x, i| x.* = @floatCast(0.5 * (1 - @cos(2 * std.math.pi * @as(f64, @floatFromInt(i + 1)) / (nfft + 1))));
        m.inv_envelope = try gpa.alloc(f32, segment);
        for (m.inv_envelope, 0..) |*x, s| {
            const t = s + pad_left;
            var env: f64 = 0;
            const f_hi = @min(frames - 1, t / hop);
            const f_lo = (t -| (nfft - 1) + hop - 1) / hop;
            for (f_lo..f_hi + 1) |f| env += @as(f64, m.window[t - f * hop]) * m.window[t - f * hop];
            x.* = @floatCast(1 / env);
        }
        m.spec = try gpa.alloc(f32, 4 * plane);
        m.masks = try gpa.alloc(f32, 12 * plane);
        m.z = try gpa.alloc(Complex, 2 * frames * (bins + 1));
        m.padded = try gpa.alloc(f32, spec_len);
        m.acc = try gpa.alloc(f32, spec_len);
        m.line = try gpa.alloc(Complex, bins + 1);
        m.frame = try gpa.alloc(f32, nfft);
        return m;
    }

    pub fn deinit(m: *Model) void {
        const gpa = m.gpa;
        m.net.deinit();
        m.real.deinit(gpa);
        for ([_][]f32{ m.inv_envelope, m.spec, m.masks, m.padded, m.acc, m.frame }) |x| gpa.free(x);
        gpa.free(m.z);
        gpa.free(m.line);
        gpa.destroy(m);
    }

    pub fn segments(m: *Model) scnet.Segments {
        return .{ .ptr = m, .run = run };
    }

    /// (2, segment) mixture -> (8, segment) sources, as `scnet.sources`.
    fn run(ptr: *anyopaque, input: []const f32, out: []f32) !void {
        const m: *Model = @ptrCast(@alignCast(ptr));
        for (0..2) |ch| {
            @memset(m.padded, 0);
            @memcpy(m.padded[pad_left..][0..segment], input[ch * segment ..][0..segment]);
            for (0..frames) |t| {
                const z = m.z[(ch * frames + t) * (bins + 1) ..][0 .. bins + 1];
                m.real.spectrum(m.padded[t * hop ..][0..nfft], &m.window, z);
                for (0..bins) |f| {
                    m.spec[((ch * 2) * bins + f) * frames + t] = z[f].re;
                    m.spec[((ch * 2 + 1) * bins + f) * frames + t] = z[f].im;
                }
            }
        }
        try m.net.run(m.spec, &.{ 1, 4, bins, frames }, m.masks);

        // The network's drums, bass, vocals into rows 0-1, 2-3 and 6-7.
        const rows = [3]usize{ 0, 1, 3 };
        const scale: f32 = 1.0 / @as(f32, nfft);
        for (rows, 0..) |row, s| for (0..2) |ch| {
            @memset(m.acc, 0);
            const re = m.masks[((s * 4 + ch * 2) * bins) * frames ..][0..plane];
            const im = m.masks[((s * 4 + ch * 2 + 1) * bins) * frames ..][0..plane];
            for (0..frames) |t| {
                const z = m.z[(ch * frames + t) * (bins + 1) ..][0 .. bins + 1];
                for (0..bins) |f| m.line[f] = z[f].mul(.{ .re = re[f * frames + t], .im = im[f * frames + t] });
                m.line[bins] = .{ .re = 0, .im = 0 };
                m.real.inverse(m.line, m.frame);
                for (m.acc[t * hop ..][0..nfft], m.frame, &m.window) |*a, x, w| a.* += x * w * scale;
            }
            const dst = out[(row * 2 + ch) * segment ..][0..segment];
            for (dst, m.acc[pad_left..][0..segment], m.inv_envelope) |*d, a, e| d.* = a * e;
        };
        for (0..2) |ch| {
            const other = out[(2 * 2 + ch) * segment ..][0..segment];
            for (other, 0..) |*o, i| {
                var rest: f32 = 0;
                for (rows) |row| rest += out[(row * 2 + ch) * segment + i];
                o.* = input[ch * segment + i] - rest;
            }
        }
    }
};
