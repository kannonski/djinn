//! A track's audio as the models take it.

const std = @import("std");
const seyir = @import("seyir");

/// The channels' mean of interleaved `samples`, at `to` Hz.
pub fn mono(gpa: std.mem.Allocator, samples: []const f32, channels: usize, rate: u32, to: u32) ![]f32 {
    const m = try average(gpa, samples, channels);
    if (rate == to) return m;
    defer gpa.free(m);
    return seyir.resample.resampleMono(gpa, m, rate, to);
}

/// As `mono`, resampled by soxr at "HQ" as Beat This!'s authors do.
pub fn monoHq(gpa: std.mem.Allocator, samples: []const f32, channels: usize, rate: u32, to: u32) ![]f32 {
    const m = try average(gpa, samples, channels);
    if (rate == to) return m;
    defer gpa.free(m);
    return seyir.soxr.resampleMono(gpa, m, rate, to);
}

fn average(gpa: std.mem.Allocator, samples: []const f32, channels: usize) ![]f32 {
    const m = try gpa.alloc(f32, samples.len / channels);
    for (m, 0..) |*o, k| {
        var s: f32 = 0;
        for (samples[k * channels ..][0..channels]) |x| s += x;
        o.* = s / @as(f32, @floatFromInt(channels));
    }
    return m;
}

/// `path` decoded to mono at `to` Hz.
pub fn file(gpa: std.mem.Allocator, io: std.Io, path: []const u8, to: u32) ![]f32 {
    var d = try seyir.decode.file(gpa, io, path);
    defer d.deinit(gpa);
    return mono(gpa, d.samples, d.channels, d.sample_rate, to);
}
