//! The SoX resampler (libsoxr 0.1.3) at its "HQ" setting, as python-soxr's
//! resample() runs it: how Beat This! brings a track to 22050 Hz, so its
//! beats here are the ones its authors' code finds.

const std = @import("std");

extern fn seyir_soxr_hq(in_rate: f64, out_rate: f64, in: [*]const f32, ilen: usize, out: [*]f32, olen: usize, odone: *usize) ?[*:0]const u8;

pub fn resampleMono(gpa: std.mem.Allocator, x: []const f32, from: u32, to: u32) ![]f32 {
    if (from == to) return gpa.dupe(f32, x);
    const olen: usize = @intFromFloat(@floor(@as(f64, @floatFromInt(x.len)) * @as(f64, @floatFromInt(to)) / @as(f64, @floatFromInt(from)) + 0.5));
    const out = try gpa.alloc(f32, olen);
    errdefer gpa.free(out);
    var done: usize = 0;
    if (seyir_soxr_hq(@floatFromInt(from), @floatFromInt(to), x.ptr, x.len, out.ptr, out.len, &done)) |err| {
        std.log.err("soxr: {s}", .{err});
        return error.ResampleFailed;
    }
    return gpa.realloc(out, done);
}

test "a tone below the new Nyquist passes, one above it is gone" {
    const gpa = std.testing.allocator;
    const n = 44100;
    var x: [n]f32 = undefined;
    inline for (.{ .{ 1000.0, true }, .{ 15000.0, false } }) |c| {
        for (&x, 0..) |*s, i| s.* = @floatCast(@sin(2 * std.math.pi * c[0] * @as(f64, @floatFromInt(i)) / 44100.0));
        const y = try resampleMono(gpa, &x, 44100, 22050);
        defer gpa.free(y);
        try std.testing.expectEqual(@as(usize, 22050), y.len);
        var peak: f32 = 0;
        for (y[2000 .. y.len - 2000]) |s| peak = @max(peak, @abs(s));
        if (c[1]) try std.testing.expect(peak > 0.99 and peak < 1.01) else try std.testing.expect(peak < 1e-4);
    }
}
