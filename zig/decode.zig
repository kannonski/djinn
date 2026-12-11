//! Audio files to samples: WAV, FLAC and MP3 with miniaudio's decoders
//! (ma_decode.c), anything else (AAC, ALAC, Ogg...) through FFmpeg: its
//! libraries when built in (av.c, zig build bundle), else ffmpeg on PATH.

const std = @import("std");
const builtin = @import("builtin");
const config = @import("config");
const Decoded = @import("track.zig").Decoded;
const wav = @import("wav.zig");
const mp4_file = @import("mp4.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const Dec = opaque {};
extern fn seyir_dec_open(path: ?[*:0]const u8, data: ?[*]const u8, len: usize, out: **Dec, channels: *u32, rate: *u32) c_int;
extern fn seyir_dec_read(d: *Dec, out: [*]f32, frames: u64, read: *u64) c_int;
extern fn seyir_dec_close(d: *Dec) void;
extern fn seyir_dec_length(d: *Dec) u64;
extern fn seyir_at_length(path: [*:0]const u8, frames: *u64, rate: *f64) c_int;

const Av = opaque {};
extern fn seyir_av_open(path: ?[*:0]const u8, data: ?[*]const u8, len: usize, channels: *c_int, rate: *c_int) ?*Av;
extern fn seyir_av_read(a: *Av, out: [*]f32, frames: usize, got: *usize) c_int;
extern fn seyir_av_close(a: *Av) void;
extern fn seyir_av_clean(a: *const Av) c_int;
extern fn seyir_av_noise(a: *const Av) c_int;

const ma_does_not_exist = -7;
const ma_at_end = -17;

pub const Error = error{ FileNotFound, UnsupportedFormat, DecodeFailed } || Allocator.Error;

pub fn file(gpa: Allocator, io: Io, path: []const u8) !Decoded {
    if (isMp4(io, path)) return ffmpeg(gpa, io, path);
    const z = try gpa.dupeSentinel(u8, path, 0);
    defer gpa.free(z);
    var d: *Dec = undefined;
    var channels: u32 = 0;
    var rate: u32 = 0;
    const r = seyir_dec_open(z, null, 0, &d, &channels, &rate);
    if (r == ma_does_not_exist) return error.FileNotFound;
    if (r != 0) return ffmpeg(gpa, io, path);
    defer seyir_dec_close(d);
    return readAll(gpa, d, channels, rate);
}

/// Decodes a file's contents; `name` only lends its extension to the
/// temporary file ffmpeg reads when miniaudio cannot decode them.
pub fn memory(gpa: Allocator, io: Io, bytes: []const u8, name: []const u8) !Decoded {
    var d: *Dec = undefined;
    var channels: u32 = 0;
    var rate: u32 = 0;
    const mp4 = bytes.len >= 8 and std.mem.eql(u8, bytes[4..8], "ftyp");
    if (!mp4 and seyir_dec_open(null, bytes.ptr, bytes.len, &d, &channels, &rate) == 0) {
        defer seyir_dec_close(d);
        return readAll(gpa, d, channels, rate);
    }
    if (config.av) return avAll(gpa, null, bytes);
    var ext = std.fs.path.extension(name);
    for (ext[@min(ext.len, 1)..]) |c| if (!std.ascii.isAlphanumeric(c)) {
        ext = "";
        break;
    };
    var path_buf: [64]u8 = undefined;
    // ffmpeg needs to seek in MP4 files whose index comes last, so not stdin.
    const path = try std.fmt.bufPrint(&path_buf, "/tmp/seyir-{d}{s}", .{ Io.Timestamp.now(io, .real).toNanoseconds(), ext[0..@min(ext.len, 10)] });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
    defer Io.Dir.cwd().deleteFile(io, path) catch {};
    return ffmpeg(gpa, io, path);
}

/// A file decoded a piece at a time: by miniaudio, else by ffmpeg when Core
/// Audio knows its length.
pub const Stream = struct {
    src: union(enum) { ma: *Dec, ffmpeg: *Pipe, av: *Av },
    channels: u16,
    sample_rate: u32,
    /// Frames, as the file says; the stream may end a little off it.
    frames: u64,

    /// Null when the length is unknown or the file cannot be decoded.
    pub fn open(gpa: Allocator, io: Io, path: []const u8) Error!?Stream {
        const z = try gpa.dupeSentinel(u8, path, 0);
        defer gpa.free(z);
        if (isMp4(io, path)) return piped(gpa, io, z);
        var d: *Dec = undefined;
        var channels: u32 = 0;
        var rate: u32 = 0;
        const r = seyir_dec_open(z, null, 0, &d, &channels, &rate);
        if (r == ma_does_not_exist) return error.FileNotFound;
        if (r != 0) return piped(gpa, io, z);
        const frames = seyir_dec_length(d);
        if (channels == 0 or channels > 64 or rate == 0 or frames == 0) {
            seyir_dec_close(d);
            return null;
        }
        return .{ .src = .{ .ma = d }, .channels = @intCast(channels), .sample_rate = rate, .frames = frames };
    }

    /// As `open`, of a whole file in memory, which must outlive it; null
    /// for MP4, whose length only Core Audio tells, from a file.
    pub fn openMemory(bytes: []const u8) ?Stream {
        if (bytes.len >= 8 and std.mem.eql(u8, bytes[4..8], "ftyp")) return null;
        var d: *Dec = undefined;
        var channels: u32 = 0;
        var rate: u32 = 0;
        if (seyir_dec_open(null, bytes.ptr, bytes.len, &d, &channels, &rate) != 0) return null;
        const frames = seyir_dec_length(d);
        if (channels == 0 or channels > 64 or rate == 0 or frames == 0) {
            seyir_dec_close(d);
            return null;
        }
        return .{ .src = .{ .ma = d }, .channels = @intCast(channels), .sample_rate = rate, .frames = frames };
    }

    fn piped(gpa: Allocator, io: Io, path: [:0]const u8) Error!?Stream {
        var frames: u64 = 0;
        var at_rate: f64 = 0;
        if (builtin.os.tag == .macos) {
            if (seyir_at_length(path.ptr, &frames, &at_rate) != 0) return null;
        } else {
            const l = mp4_file.length(gpa, io, path) orelse return null;
            frames = l.frames;
            at_rate = l.rate;
        }
        if (config.av) {
            var channels: c_int = 0;
            var rate: c_int = 0;
            const a = seyir_av_open(path.ptr, null, 0, &channels, &rate) orelse return null;
            if (channels > 64) {
                seyir_av_close(a);
                return null;
            }
            return .{ .src = .{ .av = a }, .channels = @intCast(channels), .sample_rate = @intCast(rate), .frames = scaled(frames, at_rate, @intCast(rate)) };
        }
        const p = try gpa.create(Pipe);
        p.* = .{ .gpa = gpa, .io = io, .child = undefined, .out = undefined };
        // No ffmpeg: the whole decode says so.
        p.child = std.process.spawn(io, .{ .argv = &ffmpegArgs(path), .stdin = .ignore, .stdout = .pipe, .stderr = .inherit }) catch {
            gpa.destroy(p);
            return null;
        };
        p.out = p.child.stdout.?.readerStreaming(io, &p.buf);
        const h = wavHeader(&p.out.interface) catch {
            killNow(&p.child);
            p.child.kill(io);
            gpa.destroy(p);
            return null;
        };
        return .{ .src = .{ .ffmpeg = p }, .channels = h.channels, .sample_rate = h.rate, .frames = scaled(frames, at_rate, h.rate) };
    }

    pub fn close(s: *Stream) void {
        switch (s.src) {
            .ma => |d| seyir_dec_close(d),
            .ffmpeg => |p| {
                killNow(&p.child);
                p.child.kill(p.io);
                p.gpa.destroy(p);
            },
            .av => |a| if (config.av) seyir_av_close(a) else unreachable,
        }
    }

    /// Whether the parts of `Parts` line up with what it decoded so far.
    pub fn clean(s: *const Stream) bool {
        return switch (s.src) {
            .av => |a| if (config.av) seyir_av_clean(a) != 0 else unreachable,
            else => true,
        };
    }

    /// Whether it drew AAC's noise (PNS), which a part after it drawing
    /// some would draw otherwise.
    pub fn noise(s: *const Stream) bool {
        return switch (s.src) {
            .av => |a| if (config.av) seyir_av_noise(a) != 0 else unreachable,
            else => false,
        };
    }

    /// Up to `out.len / channels` frames into `out`, finite; 0 at the end.
    pub fn read(s: *Stream, out: []f32) error{DecodeFailed}!usize {
        const n: usize = switch (s.src) {
            .ma => |d| blk: {
                var n: u64 = 0;
                const r = seyir_dec_read(d, out.ptr, out.len / s.channels, &n);
                if (r != 0 and r != ma_at_end) return error.DecodeFailed;
                break :blk @intCast(n);
            },
            .ffmpeg => |p| try p.read(out[0 .. out.len / s.channels * s.channels], s.channels),
            .av => |a| blk: {
                if (!config.av) unreachable;
                var n: usize = 0;
                if (seyir_av_read(a, out.ptr, out.len / s.channels, &n) != 0) return error.DecodeFailed;
                break :blk n;
            },
        };
        _ = finite(out[0 .. n * s.channels]);
        return n;
    }
};

const PartsC = opaque {};
const PartC = opaque {};
extern fn seyir_parts_open(data: [*]const u8, len: usize, frames: u64, want: u32, out: **PartsC, starts: [*]u64, n: *u32) c_int;
extern fn seyir_parts_close(f: *PartsC) void;
extern fn seyir_part_open(f: *const PartsC, at: u64, out: **PartC) c_int;
extern fn seyir_part_read(p: *PartC, out: [*]f32, frames: u64) u64;
extern fn seyir_part_close(p: *PartC) void;
const AvParts = opaque {};
const AvPart = opaque {};
extern fn seyir_av_parts_open(data: [*]const u8, len: usize, frames: u64, want: u32, out: **AvParts, starts: [*]u64, n: *u32) c_int;
extern fn seyir_av_parts_close(f: *AvParts) void;
extern fn seyir_av_part_open(f: *const AvParts, at: u64, out: **AvPart) c_int;
extern fn seyir_av_part_read(p: *AvPart, out: [*]f32, frames: u64) u64;
extern fn seyir_av_part_close(p: *AvPart) void;
extern fn seyir_av_part_clean(p: *const AvPart) c_int;
extern fn seyir_av_part_noise(p: *const AvPart) c_int;

/// A file in memory, to decode in parts side by side: WAV, FLAC or MP3
/// (ma_parts.c), AAC-LC or ALAC in MP4 (av.c). `bytes` must outlive it and
/// its parts.
pub const Parts = struct {
    pub const max = 32;
    c: union(enum) { ma: *PartsC, av: *AvParts },
    /// Where each part starts, in frames.
    starts: [max]u64 = undefined,
    n: usize = 0,

    /// Up to `want` parts of a file of `frames` frames, which `s` decodes.
    pub fn open(s: *const Stream, bytes: []const u8, frames: u64, want: usize) ?Parts {
        var p: Parts = .{ .c = undefined };
        var n: u32 = 0;
        const k: u32 = @intCast(@min(want, max));
        switch (s.src) {
            .ma => {
                var c: *PartsC = undefined;
                if (seyir_parts_open(bytes.ptr, bytes.len, frames, k, &c, &p.starts, &n) != 0) return null;
                p.c = .{ .ma = c };
            },
            .av => {
                if (!config.av) unreachable;
                var c: *AvParts = undefined;
                if (seyir_av_parts_open(bytes.ptr, bytes.len, frames, k, &c, &p.starts, &n) != 0) return null;
                p.c = .{ .av = c };
            },
            .ffmpeg => return null,
        }
        p.n = n;
        return p;
    }

    pub fn close(p: *Parts) void {
        switch (p.c) {
            .ma => |c| seyir_parts_close(c),
            .av => |c| if (config.av) seyir_av_parts_close(c) else unreachable,
        }
    }

    /// Decodes from frame `at` on.
    pub fn part(p: *const Parts, at: u64) error{DecodeFailed}!Part {
        switch (p.c) {
            .ma => |f| {
                var c: *PartC = undefined;
                if (seyir_part_open(f, at, &c) != 0) return error.DecodeFailed;
                return .{ .c = .{ .ma = c } };
            },
            .av => |f| {
                if (!config.av) unreachable;
                var c: *AvPart = undefined;
                if (seyir_av_part_open(f, at, &c) != 0) return error.DecodeFailed;
                return .{ .c = .{ .av = c } };
            },
        }
    }

    pub const Part = struct {
        c: union(enum) { ma: *PartC, av: *AvPart },

        /// Up to `out.len / channels` frames into `out`, finite; 0 at the end.
        pub fn read(p: Part, out: []f32, channels: usize) usize {
            const n: usize = @intCast(switch (p.c) {
                .ma => |c| seyir_part_read(c, out.ptr, out.len / channels),
                .av => |c| if (config.av) seyir_av_part_read(c, out.ptr, out.len / channels) else unreachable,
            });
            _ = finite(out[0 .. n * channels]);
            return n;
        }

        /// Whether the part after it lines up with it: a whole decode would
        /// hold what its decoder holds but for AAC's noise.
        pub fn clean(p: Part) bool {
            return switch (p.c) {
                .ma => true,
                .av => |c| if (config.av) seyir_av_part_clean(c) != 0 else unreachable,
            };
        }

        /// As `Stream.noise`.
        pub fn noise(p: Part) bool {
            return switch (p.c) {
                .ma => false,
                .av => |c| if (config.av) seyir_av_part_noise(c) != 0 else unreachable,
            };
        }

        pub fn close(p: Part) void {
            switch (p.c) {
                .ma => |c| seyir_part_close(c),
                .av => |c| if (config.av) seyir_av_part_close(c) else unreachable,
            }
        }
    };
};

/// Core Audio's length in frames at FFmpeg's rate, should they disagree on
/// the rate (HE-AAC agrees).
fn scaled(frames: u64, at_rate: f64, rate: u32) u64 {
    const r: f64 = @floatFromInt(rate);
    if (r == at_rate) return frames;
    return @intFromFloat(@round(@as(f64, @floatFromInt(frames)) * r / at_rate));
}

/// ffmpeg's float WAV on a pipe, as `ffmpeg` reads it whole.
const Pipe = struct {
    gpa: Allocator,
    io: Io,
    child: std.process.Child,
    out: Io.File.Reader,
    buf: [1 << 16]u8 = undefined,
    ended: bool = false,
    failed: bool = false,

    /// Frames into `out` until it is full or the output ends, a frame cut
    /// short at the end left out.
    fn read(p: *Pipe, out: []f32, channels: usize) error{DecodeFailed}!usize {
        if (p.failed) return error.DecodeFailed;
        if (p.ended) return 0;
        const bytes = std.mem.sliceAsBytes(out);
        const n = p.out.interface.readSliceShort(bytes) catch return error.DecodeFailed;
        if (n < bytes.len) {
            p.ended = true;
            const term = p.child.wait(p.io) catch return error.DecodeFailed;
            // The frames before stay.
            p.failed = !term.success();
        }
        return n / (4 * channels);
    }
};

/// M4A (AAC, ALAC) and other MP4: for ffmpeg, as miniaudio would search all
/// of it for MP3 frames first (13 ms in a 13 MB file, 34 ms in 47 MB).
fn isMp4(io: Io, path: []const u8) bool {
    const f = Io.Dir.cwd().openFile(io, path, .{}) catch return false;
    defer f.close(io);
    var h: [8]u8 = undefined;
    const n = f.readPositionalAll(io, &h, 0) catch return false;
    return n == h.len and std.mem.eql(u8, h[4..8], "ftyp");
}

/// Before `kill` or `wait` on ffmpeg with output unread: SIGTERM, as `kill`
/// sends, would leave it on a write to a full pipe that `kill` closes only
/// once it quits.
fn killNow(child: *std.process.Child) void {
    if (child.id) |pid| @import("platform.zig").kill(pid, true);
}

fn ffmpegArgs(path: []const u8) [13][]const u8 {
    return .{ "ffmpeg", "-v", "error", "-nostdin", "-i", path, "-map", "0:a:0", "-f", "wav", "-acodec", "pcm_f32le", "-" };
}

fn readAll(gpa: Allocator, d: *Dec, channels: u32, rate: u32) Error!Decoded {
    if (channels == 0 or rate == 0) return error.DecodeFailed;
    var samples: std.ArrayList(f32) = .empty;
    errdefer samples.deinit(gpa);
    while (true) {
        try samples.ensureUnusedCapacity(gpa, 1 << 18);
        const free = samples.unusedCapacitySlice();
        var n: u64 = 0;
        const r = seyir_dec_read(d, free.ptr, free.len / channels, &n);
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
    if (config.av) {
        const z = try gpa.dupeSentinel(u8, path, 0);
        defer gpa.free(z);
        return avAll(gpa, z, &.{});
    }
    var child = std.process.spawn(io, .{
        .argv = &ffmpegArgs(path),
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
    if (d) |_| {} else |_| killNow(&child);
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

/// All of `path`, else of `bytes`, through FFmpeg's libraries.
fn avAll(gpa: Allocator, path: ?[*:0]const u8, bytes: []const u8) !Decoded {
    var channels: c_int = 0;
    var rate: c_int = 0;
    const a = seyir_av_open(path, bytes.ptr, bytes.len, &channels, &rate) orelse return error.UnsupportedFormat;
    defer seyir_av_close(a);
    if (channels > 64) return error.UnsupportedFormat;
    const ch: usize = @intCast(channels);
    var samples: std.ArrayList(f32) = .empty;
    errdefer samples.deinit(gpa);
    while (true) {
        try samples.ensureUnusedCapacity(gpa, 1 << 20);
        const free = samples.unusedCapacitySlice();
        var n: usize = 0;
        if (seyir_av_read(a, free.ptr, free.len / ch, &n) != 0) return error.DecodeFailed;
        if (n == 0) break;
        samples.items.len += n * ch;
    }
    return .{ .samples = finite(try samples.toOwnedSlice(gpa)), .channels = @intCast(ch), .sample_rate = @intCast(rate) };
}

/// A float32 WAV read from a stream to its end, whatever its header says the
/// data size is (unknown to a writer that cannot seek back).
fn readWavStream(gpa: Allocator, r: *Io.Reader) !Decoded {
    const h = try wavHeader(r);
    const channels = h.channels;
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
    return .{ .samples = finite(try samples.toOwnedSlice(gpa)), .channels = channels, .sample_rate = h.rate };
}

/// A float32 WAV's header, up to its samples.
fn wavHeader(r: *Io.Reader) !struct { channels: u16, rate: u32 } {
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
    if (format != 3 or bits != 32 or channels == 0 or channels > 64 or rate == 0) return error.BadFormat;
    return .{ .channels = channels, .rate = rate };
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
