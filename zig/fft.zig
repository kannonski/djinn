//! Real forward FFT magnitudes, on PFFFT (NEON / SSE).

const std = @import("std");

const Setup = opaque {};
extern fn pffft_new_setup(n: c_int, transform: c_int) ?*Setup;
extern fn pffft_destroy_setup(s: *Setup) void;
extern fn pffft_transform_ordered(s: *const Setup, input: [*]const f32, output: [*]f32, work: [*]f32, direction: c_int) void;
const pffft_real = 0;
const pffft_forward = 0;

const simd: std.mem.Alignment = .@"64";

/// Not thread-safe: one per thread (the setup itself could be shared).
pub const Real = struct {
    setup: *Setup,
    n: usize,
    buf: []align(64) f32,
    work: []align(64) f32,

    /// n: a multiple of 32 whose other factors are 2, 3 or 5.
    pub fn init(gpa: std.mem.Allocator, n: usize) !Real {
        const setup = pffft_new_setup(@intCast(n), pffft_real) orelse return error.UnsupportedFftSize;
        errdefer pffft_destroy_setup(setup);
        const buf = try gpa.alignedAlloc(f32, simd, n);
        errdefer gpa.free(buf);
        return .{ .setup = setup, .n = n, .buf = buf, .work = try gpa.alignedAlloc(f32, simd, n) };
    }

    pub fn deinit(r: *Real, gpa: std.mem.Allocator) void {
        pffft_destroy_setup(r.setup);
        gpa.free(r.buf);
        gpa.free(r.work);
    }

    /// |X[k]| for k in 0..n/2 inclusive of `frame` × `window`.
    pub fn magnitudes(r: *Real, frame: []const f32, window: []const f32, mags: []f32) void {
        const n = r.n;
        std.debug.assert(frame.len == n and window.len == n and mags.len == n / 2 + 1);
        for (r.buf, frame, window) |*b, x, w| b.* = x * w;
        pffft_transform_ordered(r.setup, r.buf.ptr, r.buf.ptr, r.work.ptr, pffft_forward);
        // Ordered real output: [X0.re, X(n/2).re, X1.re, X1.im, X2.re, ...].
        mags[0] = @abs(r.buf[0]);
        mags[n / 2] = @abs(r.buf[1]);
        for (1..n / 2) |k| {
            const re = r.buf[2 * k];
            const im = r.buf[2 * k + 1];
            mags[k] = @sqrt(re * re + im * im);
        }
    }
};

test "magnitudes match a direct DFT" {
    const gpa = std.testing.allocator;
    const n = 64;
    var fft = try Real.init(gpa, n);
    defer fft.deinit(gpa);
    var x: [n]f32 = undefined;
    for (&x, 0..) |*v, i| v.* = @sin(@as(f32, @floatFromInt(i)) * 0.37) + 0.25 * @as(f32, if (i % 2 == 0) 1 else -1);
    const ones: [n]f32 = @splat(1);
    var mags: [n / 2 + 1]f32 = undefined;
    fft.magnitudes(&x, &ones, &mags);
    for (0..n / 2 + 1) |k| {
        var re: f64 = 0;
        var im: f64 = 0;
        for (0..n) |i| {
            const a = -2.0 * std.math.pi * @as(f64, @floatFromInt(k * i)) / n;
            re += x[i] * @cos(a);
            im += x[i] * @sin(a);
        }
        try std.testing.expectApproxEqAbs(@sqrt(re * re + im * im), mags[k], 1e-4);
    }
}
