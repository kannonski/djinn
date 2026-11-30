//! Minimal WAV reader (PCM 16/24/32-bit, IEEE float 32) for tests and tools;
//! the engine decodes everything else elsewhere.

const std = @import("std");
const Decoded = @import("track.zig").Decoded;

pub fn decode(gpa: std.mem.Allocator, bytes: []const u8) !Decoded {
    if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..4], "RIFF") or !std.mem.eql(u8, bytes[8..12], "WAVE"))
        return error.NotWav;
    var pos: usize = 12;
    var format: u16 = 0;
    var channels: u16 = 0;
    var rate: u32 = 0;
    var bits: u16 = 0;
    while (pos + 8 <= bytes.len) {
        const id = bytes[pos..][0..4];
        const size = std.mem.readInt(u32, bytes[pos + 4 ..][0..4], .little);
        const body = bytes[pos + 8 .. @min(pos + 8 + size, bytes.len)];
        if (std.mem.eql(u8, id, "fmt ")) {
            if (body.len < 16) return error.BadFormat;
            format = std.mem.readInt(u16, body[0..2], .little);
            channels = std.mem.readInt(u16, body[2..4], .little);
            rate = std.mem.readInt(u32, body[4..8], .little);
            bits = std.mem.readInt(u16, body[14..16], .little);
            if (format == 0xfffe and body.len >= 26) format = std.mem.readInt(u16, body[24..26], .little);
        } else if (std.mem.eql(u8, id, "data")) {
            if (channels == 0) return error.BadFormat;
            return .{ .samples = try convert(gpa, body, format, bits), .channels = channels, .sample_rate = rate };
        }
        pos += 8 + size + (size & 1);
    }
    return error.NoData;
}

fn convert(gpa: std.mem.Allocator, data: []const u8, format: u16, bits: u16) ![]f32 {
    const width = bits / 8;
    if (width == 0) return error.BadFormat;
    const out = try gpa.alloc(f32, data.len / width);
    errdefer gpa.free(out);
    for (out, 0..) |*o, i| {
        const s = data[i * width ..][0..width];
        o.* = switch (format) {
            3 => if (bits == 32) @bitCast(std.mem.readInt(u32, s[0..4], .little)) else return error.Unsupported,
            1 => switch (bits) {
                16 => @as(f32, @floatFromInt(std.mem.readInt(i16, s[0..2], .little))) / 32768.0,
                24 => @as(f32, @floatFromInt(std.mem.readInt(i24, s[0..3], .little))) / 8388608.0,
                32 => @as(f32, @floatFromInt(std.mem.readInt(i32, s[0..4], .little))) / 2147483648.0,
                else => return error.Unsupported,
            },
            else => return error.Unsupported,
        };
    }
    return out;
}

/// Header of an interleaved float32 WAV holding `frames` frames.
pub fn headerF32(channels: u16, rate: u32, frames: usize) error{TooLong}![44]u8 {
    const data_len = std.math.cast(u32, frames * channels * 4) orelse return error.TooLong;
    if (data_len > std.math.maxInt(u32) - 36) return error.TooLong;
    var out: [44]u8 = undefined;
    var w: std.Io.Writer = .fixed(&out);
    w.writeAll("RIFF") catch unreachable;
    w.writeInt(u32, 36 + data_len, .little) catch unreachable;
    w.writeAll("WAVEfmt ") catch unreachable;
    w.writeInt(u32, 16, .little) catch unreachable;
    w.writeInt(u16, 3, .little) catch unreachable;
    w.writeInt(u16, channels, .little) catch unreachable;
    w.writeInt(u32, rate, .little) catch unreachable;
    w.writeInt(u32, rate * channels * 4, .little) catch unreachable;
    w.writeInt(u16, channels * 4, .little) catch unreachable;
    w.writeInt(u16, 32, .little) catch unreachable;
    w.writeAll("data") catch unreachable;
    w.writeInt(u32, data_len, .little) catch unreachable;
    return out;
}

/// Interleaved float32 WAV, for test fixtures.
pub fn encodeF32(gpa: std.mem.Allocator, samples: []const f32, channels: u16, rate: u32) ![]u8 {
    const header = try headerF32(channels, rate, samples.len / channels);
    const out = try gpa.alloc(u8, 44 + samples.len * 4);
    @memcpy(out[0..44], &header);
    for (samples, 0..) |s, i| std.mem.writeInt(u32, out[44 + 4 * i ..][0..4], @bitCast(s), .little);
    return out;
}

test "float wav round trip" {
    const gpa = std.testing.allocator;
    const x = [_]f32{ 0.5, -0.25, 1.0, -1.0 };
    const bytes = try encodeF32(gpa, &x, 2, 48000);
    defer gpa.free(bytes);
    var d = try decode(gpa, bytes);
    defer d.deinit(gpa);
    try std.testing.expectEqualSlices(f32, &x, d.samples);
    try std.testing.expectEqual(@as(u32, 48000), d.sample_rate);
}
