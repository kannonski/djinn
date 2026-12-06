//! FFTs on PFFFT (NEON / SSE): real forward magnitudes, and the half-bin
//! real transform the time stretcher uses.

const std = @import("std");

const Setup = opaque {};
extern fn pffft_new_setup(n: c_int, transform: c_int) ?*Setup;
extern fn pffft_destroy_setup(s: *Setup) void;
extern fn pffft_transform_ordered(s: *const Setup, input: [*]const f32, output: [*]f32, work: [*]f32, direction: c_int) void;
const pffft_real = 0;
const pffft_complex = 1;
const pffft_forward = 0;
const pffft_backward = 1;

pub const Complex = extern struct {
    re: f32,
    im: f32,

    pub inline fn mul(a: Complex, b: Complex) Complex {
        return .{ .re = a.re * b.re - a.im * b.im, .im = a.re * b.im + a.im * b.re };
    }
    /// a × conj(b)
    pub inline fn mulConj(a: Complex, b: Complex) Complex {
        return .{ .re = b.re * a.re + b.im * a.im, .im = b.re * a.im - b.im * a.re };
    }
    pub inline fn add(a: Complex, b: Complex) Complex {
        return .{ .re = a.re + b.re, .im = a.im + b.im };
    }
    pub inline fn sub(a: Complex, b: Complex) Complex {
        return .{ .re = a.re - b.re, .im = a.im - b.im };
    }
    pub inline fn scale(a: Complex, s: f32) Complex {
        return .{ .re = a.re * s, .im = a.im * s };
    }
    pub inline fn norm(a: Complex) f32 {
        return a.re * a.re + a.im * a.im;
    }
    pub inline fn polar(phase: f32) Complex {
        return .{ .re = @cos(phase), .im = @sin(phase) };
    }
};

pub const lanes = 4;
pub const V = @Vector(lanes, f32);

/// Four complex values as real and imaginary vectors: the same arithmetic
/// as `Complex`, lane by lane.
pub const C4 = struct {
    re: V,
    im: V,

    pub inline fn load(x: []const Complex, i: usize) C4 {
        const raw: @Vector(2 * lanes, f32) = @as(*const [2 * lanes]f32, @ptrCast(x[i..][0..lanes])).*;
        return .{ .re = @shuffle(f32, raw, undefined, [_]i32{ 0, 2, 4, 6 }), .im = @shuffle(f32, raw, undefined, [_]i32{ 1, 3, 5, 7 }) };
    }
    pub inline fn store(v: C4, x: []Complex, i: usize) void {
        @as(*[2 * lanes]f32, @ptrCast(x[i..][0..lanes])).* = @shuffle(f32, v.re, v.im, [_]i32{ 0, -1, 1, -2, 2, -3, 3, -4 });
    }
    pub inline fn mul(a: C4, b: C4) C4 {
        return .{ .re = a.re * b.re - a.im * b.im, .im = a.re * b.im + a.im * b.re };
    }
    pub inline fn mulConj(a: C4, b: C4) C4 {
        return .{ .re = b.re * a.re + b.im * a.im, .im = b.re * a.im - b.im * a.re };
    }
    pub inline fn add(a: C4, b: C4) C4 {
        return .{ .re = a.re + b.re, .im = a.im + b.im };
    }
    pub inline fn sub(a: C4, b: C4) C4 {
        return .{ .re = a.re - b.re, .im = a.im - b.im };
    }
    pub inline fn scale(a: C4, k: V) C4 {
        return .{ .re = a.re * k, .im = a.im * k };
    }
    pub inline fn norm(a: C4) V {
        return a.re * a.re + a.im * a.im;
    }
    pub inline fn reverse(a: C4) C4 {
        const r = [_]i32{ 3, 2, 1, 0 };
        return .{ .re = @shuffle(f32, a.re, undefined, r), .im = @shuffle(f32, a.im, undefined, r) };
    }
    pub inline fn select(m: @Vector(lanes, bool), a: C4, b: C4) C4 {
        return .{ .re = @select(f32, m, a.re, b.re), .im = @select(f32, m, a.im, b.im) };
    }
};

pub inline fn vec(x: []const f32, i: usize) V {
    return x[i..][0..lanes].*;
}

fn pairs(x: []const f32) []const Complex {
    return @as([*]const Complex, @ptrCast(x.ptr))[0 .. x.len / 2];
}

/// Real transform of n samples into n/2 bins at frequencies (k + ½)/n: no
/// lone DC or Nyquist bin, windows applied on the way in and out. Unscaled:
/// with unit windows, inverse(forward(x)) = n·x. Computed as
/// one complex FFT of n/2 points.
pub const HalfBin = struct {
    setup: *Setup,
    n: usize,
    z: []align(64) Complex,
    work: []align(64) f32,
    /// e^(-2πi·m/n), m < n/2
    twist: []Complex,
    /// -i·e^(-2πi·(k+½)/n), k < n/4
    twiddle: []Complex,

    /// n/2: a multiple of 16 whose other factors are 2, 3 or 5.
    pub fn init(gpa: std.mem.Allocator, n: usize) !HalfBin {
        const m = n / 2;
        const setup = pffft_new_setup(@intCast(m), pffft_complex) orelse return error.UnsupportedFftSize;
        errdefer pffft_destroy_setup(setup);
        const z = try gpa.alignedAlloc(Complex, simd, m);
        errdefer gpa.free(z);
        const work = try gpa.alignedAlloc(f32, simd, 2 * m);
        errdefer gpa.free(work);
        const twist = try gpa.alloc(Complex, m);
        errdefer gpa.free(twist);
        const twiddle = try gpa.alloc(Complex, m / 2);
        const nf: f64 = @floatFromInt(n);
        for (twist, 0..) |*t, i| {
            const ph = -2 * std.math.pi * @as(f64, @floatFromInt(i)) / nf;
            t.* = .{ .re = @floatCast(@cos(ph)), .im = @floatCast(@sin(ph)) };
        }
        for (twiddle, 0..) |*t, k| {
            const ph = -2 * std.math.pi * (@as(f64, @floatFromInt(k)) + 0.5) / nf - std.math.pi / 2.0;
            t.* = .{ .re = @floatCast(@cos(ph)), .im = @floatCast(@sin(ph)) };
        }
        return .{ .setup = setup, .n = n, .z = z, .work = work, .twist = twist, .twiddle = twiddle };
    }

    pub fn deinit(h: *HalfBin, gpa: std.mem.Allocator) void {
        pffft_destroy_setup(h.setup);
        gpa.free(h.z);
        gpa.free(h.work);
        gpa.free(h.twist);
        gpa.free(h.twiddle);
    }

    /// The spectrum of `x` × `w`.
    pub fn forward(h: *HalfBin, x: []const f32, w: []const f32, out: []Complex) void {
        const m = h.n / 2;
        std.debug.assert(x.len == h.n and w.len == h.n and out.len == m);
        const xs = pairs(x);
        const ws = pairs(w);
        var i: usize = 0;
        while (i < m) : (i += lanes) {
            const a = C4.load(xs, i);
            const b = C4.load(ws, i);
            (C4{ .re = a.re * b.re, .im = a.im * b.im }).mul(C4.load(h.twist, i)).store(h.z, i);
        }
        const f: [*]f32 = @ptrCast(h.z.ptr);
        pffft_transform_ordered(h.setup, f, f, h.work.ptr, pffft_forward);
        // z = E + iO, E and O the half-bin spectra of the even and odd samples.
        const half: V = @splat(0.5);
        var k: usize = 0;
        while (k < m / 2) : (k += lanes) {
            const a = C4.load(h.z, k);
            const b = C4.load(h.z, m - lanes - k).reverse();
            const odd: C4 = .{ .re = (a.re + b.re) * half, .im = (a.im - b.im) * half };
            const even: C4 = .{ .re = (a.re - b.re) * half, .im = (a.im + b.im) * half };
            const r = even.mul(C4.load(h.twiddle, k));
            odd.add(r).store(out, k);
            (C4{ .re = odd.re - r.re, .im = r.im - odd.im }).reverse().store(out, m - lanes - k);
        }
    }

    /// n·x × w, for x the signal whose spectrum is `spec`.
    pub fn inverse(h: *HalfBin, spec: []const Complex, w: []const f32, x: []f32) void {
        const m = h.n / 2;
        std.debug.assert(x.len == h.n and w.len == h.n and spec.len == m);
        var k: usize = 0;
        while (k < m / 2) : (k += lanes) {
            const a = C4.load(spec, k);
            const b = C4.load(spec, m - lanes - k).reverse();
            const odd: C4 = .{ .re = a.re + b.re, .im = a.im - b.im };
            const even = (C4{ .re = a.re - b.re, .im = a.im + b.im }).mulConj(C4.load(h.twiddle, k));
            odd.add(even).store(h.z, k);
            (C4{ .re = odd.re - even.re, .im = even.im - odd.im }).reverse().store(h.z, m - lanes - k);
        }
        const f: [*]f32 = @ptrCast(h.z.ptr);
        pffft_transform_ordered(h.setup, f, f, h.work.ptr, pffft_backward);
        const xs: []Complex = @as([*]Complex, @ptrCast(x.ptr))[0..m];
        const ws = pairs(w);
        var i: usize = 0;
        while (i < m) : (i += lanes) {
            const v = C4.load(h.z, i).mulConj(C4.load(h.twist, i));
            const b = C4.load(ws, i);
            (C4{ .re = v.re * b.re, .im = v.im * b.im }).store(xs, i);
        }
    }
};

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

    /// X[k] for k in 0..n/2 inclusive of `frame` × `window`, unscaled.
    pub fn spectrum(r: *Real, frame: []const f32, window: []const f32, out: []Complex) void {
        const n = r.n;
        std.debug.assert(frame.len == n and window.len == n and out.len == n / 2 + 1);
        for (r.buf, frame, window) |*b, x, w| b.* = x * w;
        pffft_transform_ordered(r.setup, r.buf.ptr, r.buf.ptr, r.work.ptr, pffft_forward);
        out[0] = .{ .re = r.buf[0], .im = 0 };
        out[n / 2] = .{ .re = r.buf[1], .im = 0 };
        for (1..n / 2) |k| out[k] = .{ .re = r.buf[2 * k], .im = r.buf[2 * k + 1] };
    }

    /// n·x for x the real signal whose X[0..n/2] inclusive is `spec`.
    pub fn inverse(r: *Real, spec: []const Complex, x: []f32) void {
        const n = r.n;
        std.debug.assert(spec.len == n / 2 + 1 and x.len == n);
        r.buf[0] = spec[0].re;
        r.buf[1] = spec[n / 2].re;
        for (1..n / 2) |k| {
            r.buf[2 * k] = spec[k].re;
            r.buf[2 * k + 1] = spec[k].im;
        }
        pffft_transform_ordered(r.setup, r.buf.ptr, r.buf.ptr, r.work.ptr, pffft_backward);
        @memcpy(x, r.buf);
    }

    /// |X[k]|² for k in 0..n/2 inclusive of `frame` × `window`.
    pub fn power(r: *Real, frame: []const f32, window: []const f32, out: []f32) void {
        const n = r.n;
        std.debug.assert(frame.len == n and window.len == n and out.len == n / 2 + 1);
        for (r.buf, frame, window) |*b, x, w| b.* = x * w;
        pffft_transform_ordered(r.setup, r.buf.ptr, r.buf.ptr, r.work.ptr, pffft_forward);
        out[0] = r.buf[0] * r.buf[0];
        out[n / 2] = r.buf[1] * r.buf[1];
        for (1..n / 2) |k| out[k] = r.buf[2 * k] * r.buf[2 * k] + r.buf[2 * k + 1] * r.buf[2 * k + 1];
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

test "half-bin transform matches a direct DFT and inverts" {
    const gpa = std.testing.allocator;
    const n = 96;
    var h = try HalfBin.init(gpa, n);
    defer h.deinit(gpa);
    var x: [n]f32 = undefined;
    for (&x, 0..) |*v, i| v.* = @sin(@as(f32, @floatFromInt(i)) * 0.37) + 0.25 * @as(f32, if (i % 3 == 0) 1 else -0.5);
    const ones: [n]f32 = @splat(1);
    var spec: [n / 2]Complex = undefined;
    h.forward(&x, &ones, &spec);
    for (spec, 0..) |s, k| {
        var re: f64 = 0;
        var im: f64 = 0;
        for (x, 0..) |v, i| {
            const a = -2.0 * std.math.pi * (@as(f64, @floatFromInt(k)) + 0.5) * @as(f64, @floatFromInt(i)) / n;
            re += v * @cos(a);
            im += v * @sin(a);
        }
        try std.testing.expectApproxEqAbs(re, s.re, 1e-4);
        try std.testing.expectApproxEqAbs(im, s.im, 1e-4);
    }
    var y: [n]f32 = undefined;
    h.inverse(&spec, &ones, &y);
    for (x, y) |a, b| try std.testing.expectApproxEqAbs(a * n, b, 1e-3);
}
