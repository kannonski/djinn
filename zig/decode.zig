//! Audio files to samples: WAV, FLAC and MP3 with miniaudio's decoders
//! (ma_decode.c), anything else (AAC, ALAC, Ogg...) through ffmpeg when it is
//! on PATH.

const std = @import("std");
const Decoded = @import("track.zig").Decoded;
const wav = @import("wav.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const Dec = opaque {};
extern fn djinn_dec_open(path: ?[*:0]const u8, data: ?[*]const u8, len: usize, out: **Dec, channels: *u32, rate: *u32) c_int;
extern fn djinn_dec_read(d: *Dec, out: [*]f32, frames: u64, read: *u64) c_int;
extern fn djinn_dec_close(d: *Dec) void;
extern fn djinn_dec_length(d: *Dec) u64;

const ma_does_not_exist = -7;
const ma_at_end = -17;

pub const Error = error{ FileNotFound, UnsupportedFormat, DecodeFailed } || Allocator.Error;

pub fn file(gpa: Allocator, io: Io, path: []const u8) !Decoded {
    const z = try gpa.dupeSentinel(u8, path, 0);
    defer gpa.free(z);
    var d: *Dec = undefined;
    var channels: u32 = 0;
    var rate: u32 = 0;
    const r = djinn_dec_open(z, null, 0, &d, &channels, &rate);
    if (r == ma_does_not_exist) return error.FileNotFound;
    if (r != 0) return ffmpeg(gpa, io, path);
    defer djinn_dec_close(d);
    return readAll(gpa, d, channels, rate);
}

/// Decodes a file's contents; `name` only lends its extension to the
/// temporary file ffmpeg reads when miniaudio cannot decode them.
pub fn memory(gpa: Allocator, io: Io, bytes: []const u8, name: []const u8) !Decoded {
    var d: *Dec = undefined;
    var channels: u32 = 0;
    var rate: u32 = 0;
    if (djinn_dec_open(null, bytes.ptr, bytes.len, &d, &channels, &rate) == 0) {
        defer djinn_dec_close(d);
        return readAll(gpa, d, channels, rate);
    }
    var ext = std.fs.path.extension(name);
    for (ext[@min(ext.len, 1)..]) |c| if (!std.ascii.isAlphanumeric(c)) {
        ext = "";
        break;
    };
    var path_buf: [64]u8 = undefined;
    // ffmpeg needs to seek in MP4 files whose index comes last, so not stdin.
    const path = try std.fmt.bufPrint(&path_buf, "/tmp/djinn-{d}{s}", .{ Io.Timestamp.now(io, .real).toNanoseconds(), ext[0..@min(ext.len, 10)] });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
    defer Io.Dir.cwd().deleteFile(io, path) catch {};
    return ffmpeg(gpa, io, path);
}

/// A file decoded a piece at a time, for one miniaudio decodes and knows the
/// length of.
pub const Stream = struct {
    d: *Dec,
    channels: u16,
    sample_rate: u32,
    /// Frames, as the file says; the stream may end a little off it.
    frames: u64,

    /// Null when the file needs ffmpeg or its length is unknown.
    pub fn open(gpa: Allocator, path: []const u8) Error!?Stream {
        const z = try gpa.dupeSentinel(u8, path, 0);
        defer gpa.free(z);
        var d: *Dec = undefined;
        var channels: u32 = 0;
        var rate: u32 = 0;
        const r = djinn_dec_open(z, null, 0, &d, &channels, &rate);
        if (r == ma_does_not_exist) return error.FileNotFound;
        if (r != 0) return null;
        const frames = djinn_dec_length(d);
        if (channels == 0 or channels > 64 or rate == 0 or frames == 0) {
            djinn_dec_close(d);
            return null;
        }
        return .{ .d = d, .channels = @intCast(channels), .sample_rate = rate, .frames = frames };
    }

    pub fn close(s: *Stream) void {
        djinn_dec_close(s.d);
    }

    /// Up to `out.len / channels` frames into `out`, finite; 0 at the end.
    pub fn read(s: *Stream, out: []f32) error{DecodeFailed}!usize {
        var n: u64 = 0;
        const r = djinn_dec_read(s.d, out.ptr, out.len / s.channels, &n);
        if (r != 0 and r != ma_at_end) return error.DecodeFailed;
        _ = finite(out[0 .. n * s.channels]);
        return @intCast(n);
    }
};

fn readAll(gpa: Allocator, d: *Dec, channels: u32, rate: u32) Error!Decoded {
    if (channels == 0 or rate == 0) return error.DecodeFailed;
    var samples: std.ArrayList(f32) = .empty;
    errdefer samples.deinit(gpa);
    while (true) {
        try samples.ensureUnusedCapacity(gpa, 1 << 18);
        const free = samples.unusedCapacitySlice();
        var n: u64 = 0;
        const r = djinn_dec_read(d, free.ptr, free.len / channels, &n);
        samples.items.len += @intCast(n * channels);
        if (r != 0 and r != ma_at_end) return error.DecodeFailed;
        if (n == 0) break;
    }
    return .{ .samples = finite(try samples.toOwnedSlice(gpa)), .channels = @intCast(channels), .sample_rate = rate };
}

/// Zeroes NaN and infinite samples (corrupt float files), which would
/// otherwise poison every filter they pass through.
fn finite(samples: []f32) []f32 {
    for (samples) |*v| {
        if (!std.math.isFinite(v.*)) v.* = 0;
    }
    return samples;
}

/// ffmpeg decodes to float WAV on a pipe, read as it comes: no copy of the
/// whole output besides the samples.
fn ffmpeg(gpa: Allocator, io: Io, path: []const u8) !Decoded {
    var child = std.process.spawn(io, .{
        .argv = &.{ "ffmpeg", "-v", "error", "-nostdin", "-i", path, "-map", "0:a:0", "-f", "wav", "-acodec", "pcm_f32le", "-" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .inherit,
    }) catch |err| switch (err) {
        error.FileNotFound => {
            std.log.err("{s}: not WAV, FLAC or MP3, and no ffmpeg on PATH to decode it", .{path});
            return error.UnsupportedFormat;
        },
        else => return err,
    };
    defer child.kill(io);
    var buf: [1 << 16]u8 = undefined;
    var out = child.stdout.?.readerStreaming(io, &buf);
    var d = readWavStream(gpa, &out.interface);
    const term = try child.wait(io);
    if (!term.success()) {
        if (d) |*x| x.deinit(gpa) else |_| {}
        return error.UnsupportedFormat;
    }
    return d catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.DecodeFailed,
    };
}

/// A float32 WAV read from a stream to its end, whatever its header says the
/// data size is (unknown to a writer that cannot seek back).
fn readWavStream(gpa: Allocator, r: *Io.Reader) !Decoded {
    const riff = try r.takeArray(12);
    if (!std.mem.eql(u8, riff[0..4], "RIFF") or !std.mem.eql(u8, riff[8..12], "WAVE")) return error.NotWav;
    var format: u16 = 0;
    var channels: u16 = 0;
    var rate: u32 = 0;
    var bits: u16 = 0;
    while (true) {
        const h = try r.takeArray(8);
        const size = std.mem.readInt(u32, h[4..8], .little);
        if (std.mem.eql(u8, h[0..4], "data")) break;
        if (std.mem.eql(u8, h[0..4], "fmt ") and size >= 16 and size <= 64) {
            var body: [64]u8 = undefined;
            try r.readSliceAll(body[0 .. size + (size & 1)]);
            format = std.mem.readInt(u16, body[0..2], .little);
            channels = std.mem.readInt(u16, body[2..4], .little);
            rate = std.mem.readInt(u32, body[4..8], .little);
            bits = std.mem.readInt(u16, body[14..16], .little);
            if (format == 0xfffe and size >= 26) format = std.mem.readInt(u16, body[24..26], .little);
        } else {
            try r.discardAll(size + (size & 1));
        }
    }
    if (format != 3 or bits != 32 or channels == 0 or rate == 0) return error.BadFormat;

    var samples: std.ArrayList(f32) = .empty;
    errdefer samples.deinit(gpa);
    while (true) {
        try samples.ensureUnusedCapacity(gpa, 1 << 20);
        const free = std.mem.sliceAsBytes(samples.unusedCapacitySlice());
        const n = try r.readSliceShort(free);
        samples.items.len += n / 4;
        if (n < free.len) break;
    }
    samples.items.len -= samples.items.len % channels;
    return .{ .samples = finite(try samples.toOwnedSlice(gpa)), .channels = channels, .sample_rate = rate };
}

test "non-finite samples decode as silence" {
    const gpa = std.testing.allocator;
    const x = [_]f32{ 0.5, std.math.nan(f32), std.math.inf(f32), -0.25 };
    const bytes = try wav.encodeF32(gpa, &x, 2, 44100);
    defer gpa.free(bytes);
    var d = try memory(gpa, std.testing.io, bytes, "x.wav");
    defer d.deinit(gpa);
    try std.testing.expectEqualSlices(f32, &.{ 0.5, 0, 0, -0.25 }, d.samples);
}

test "float WAV from a stream, data size unknown" {
    const gpa = std.testing.allocator;
    const x = [_]f32{ 0.5, -0.25, 1.0, -1.0, 0.125, 0.0 };
    const plain = try wav.encodeF32(gpa, &x, 2, 48000);
    defer gpa.free(plain);
    // As ffmpeg writes to a pipe: placeholder sizes and a LIST chunk before the data.
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(gpa);
    try bytes.appendSlice(gpa, plain[0..36]);
    try bytes.appendSlice(gpa, "LIST\x05\x00\x00\x00abcde\x00");
    try bytes.appendSlice(gpa, "data\xff\xff\xff\xff");
    try bytes.appendSlice(gpa, plain[44..]);
    try bytes.appendSlice(gpa, "\x01\x02"); // a torn sample at the end
    var r: Io.Reader = .fixed(bytes.items);
    var d = try readWavStream(gpa, &r);
    defer d.deinit(gpa);
    try std.testing.expectEqualSlices(f32, &x, d.samples);
    try std.testing.expectEqual(@as(u32, 48000), d.sample_rate);
    try std.testing.expectEqual(@as(u16, 2), d.channels);
}
