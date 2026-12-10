//! An MP4's (M4A's) audio length from its boxes, without decoding, priming
//! and padding left out as its edit list says: what ffmpeg will hand over.
//! Core Audio tells it on macOS (at_length.c); this is for the rest.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Length = struct { frames: u64, rate: f64 };

/// A moov bigger than this (cover art aside, it is a few hundred KB) is not read.
const max_moov = 64 << 20;

pub fn length(gpa: Allocator, io: Io, path: []const u8) ?Length {
    const f = Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer f.close(io);
    const size = (f.stat(io) catch return null).size;
    var at: u64 = 0;
    while (at < size) {
        var h: [16]u8 = undefined;
        const n = f.readPositionalAll(io, &h, at) catch return null;
        const b = header(h[0..n], size - at) orelse return null;
        if (std.mem.eql(u8, &b.type, "moov")) {
            if (b.len > max_moov) return null;
            const body = gpa.alloc(u8, @intCast(b.len - b.hdr)) catch return null;
            defer gpa.free(body);
            if ((f.readPositionalAll(io, body, at + b.hdr) catch return null) != body.len) return null;
            return ofMoov(body);
        }
        at += b.len;
    }
    return null;
}

const Header = struct { len: u64, hdr: u8, type: [4]u8 };

fn header(h: []const u8, room: u64) ?Header {
    if (h.len < 8) return null;
    var len: u64 = std.mem.readInt(u32, h[0..4], .big);
    var hdr: u8 = 8;
    if (len == 1) {
        if (h.len < 16) return null;
        len = std.mem.readInt(u64, h[8..16], .big);
        hdr = 16;
    } else if (len == 0) len = room; // to the end
    if (len < hdr or len > room) return null;
    return .{ .len = len, .hdr = hdr, .type = h[4..8].* };
}

const Boxes = struct {
    rest: []const u8,

    fn next(it: *Boxes) ?struct { type: [4]u8, body: []const u8 } {
        const b = header(it.rest, it.rest.len) orelse return null;
        const body = it.rest[b.hdr..@intCast(b.len)];
        it.rest = it.rest[@intCast(b.len)..];
        return .{ .type = b.type, .body = body };
    }
};

fn child(body: []const u8, name: *const [4]u8) ?[]const u8 {
    var it: Boxes = .{ .rest = body };
    while (it.next()) |b| if (std.mem.eql(u8, &b.type, name)) return b.body;
    return null;
}

/// mvhd's and mdhd's timescale and duration, which they lay out alike.
fn timing(full: []const u8) ?struct { u32, u64 } {
    if (full.len < 20) return null;
    if (full[0] == 1) {
        if (full.len < 32) return null;
        return .{ std.mem.readInt(u32, full[20..24], .big), std.mem.readInt(u64, full[24..32], .big) };
    }
    return .{ std.mem.readInt(u32, full[12..16], .big), std.mem.readInt(u32, full[16..20], .big) };
}

/// The media the edit list plays, in the track's units; null without one.
fn edited(elst: []const u8, movie_scale: u32, scale: u32, duration: u64) ?u64 {
    if (elst.len < 8 or movie_scale == 0) return null;
    const v1 = elst[0] == 1;
    const count = std.mem.readInt(u32, elst[4..8], .big);
    const size: usize = if (v1) 20 else 12;
    var total: u64 = 0;
    var any = false;
    for (0..count) |i| {
        const at = 8 + i * size;
        if (at + size > elst.len) return null;
        const e = elst[at..][0..size];
        const seg: u64, const start: i64 = if (v1)
            .{ std.mem.readInt(u64, e[0..8], .big), std.mem.readInt(i64, e[8..16], .big) }
        else
            .{ std.mem.readInt(u32, e[0..4], .big), std.mem.readInt(i32, e[4..8], .big) };
        if (start < 0) continue; // an empty edit: a delay, not audio
        any = true;
        total += if (seg == 0) duration -| @as(u64, @intCast(start)) else seg * scale / movie_scale;
    }
    return if (any) total else null;
}

/// The first sound track's length.
pub fn ofMoov(moov: []const u8) ?Length {
    const movie_scale, _ = timing(child(moov, "mvhd") orelse return null) orelse return null;
    var it: Boxes = .{ .rest = moov };
    while (it.next()) |b| {
        if (!std.mem.eql(u8, &b.type, "trak")) continue;
        const mdia = child(b.body, "mdia") orelse continue;
        const hdlr = child(mdia, "hdlr") orelse continue;
        if (hdlr.len < 12 or !std.mem.eql(u8, hdlr[8..12], "soun")) continue;
        const scale, const duration = timing(child(mdia, "mdhd") orelse continue) orelse continue;
        if (scale == 0) continue;
        var frames = duration;
        if (child(b.body, "edts")) |edts| if (child(edts, "elst")) |elst| {
            if (edited(elst, movie_scale, scale, duration)) |n| frames = n;
        };
        return .{ .frames = frames, .rate = @floatFromInt(scale) };
    }
    return null;
}

fn box(a: Allocator, out: *std.ArrayList(u8), name: *const [4]u8, parts: []const []const u8) !void {
    var len: u32 = 8;
    for (parts) |p| len += @intCast(p.len);
    try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToBig(u32, len)));
    try out.appendSlice(a, name);
    for (parts) |p| try out.appendSlice(a, p);
}

fn be(comptime T: type, x: T) [@sizeOf(T)]u8 {
    return std.mem.toBytes(std.mem.nativeToBig(T, x));
}

test "an M4A's length, its priming and padding left out" {
    const a = std.testing.allocator;
    const zero4 = be(u32, 0);
    var mdhd: std.ArrayList(u8) = .empty;
    defer mdhd.deinit(a);
    try box(a, &mdhd, "mdhd", &.{ &zero4, &zero4, &zero4, &be(u32, 44100), &be(u32, 443212), &zero4 });
    var hdlr: std.ArrayList(u8) = .empty;
    defer hdlr.deinit(a);
    try box(a, &hdlr, "hdlr", &.{ &zero4, &zero4, "soun", &zero4, &zero4, &zero4, "\x00" });
    var mdia: std.ArrayList(u8) = .empty;
    defer mdia.deinit(a);
    try box(a, &mdia, "mdia", &.{ mdhd.items, hdlr.items });
    var elst: std.ArrayList(u8) = .empty;
    defer elst.deinit(a);
    // 10 s at the movie's 1000 a second, from 2112 frames in.
    try box(a, &elst, "elst", &.{ &zero4, &be(u32, 1), &be(u32, 10000), &be(u32, 2112), &be(u32, 0x10000) });
    var edts: std.ArrayList(u8) = .empty;
    defer edts.deinit(a);
    try box(a, &edts, "edts", &.{elst.items});
    var mvhd: std.ArrayList(u8) = .empty;
    defer mvhd.deinit(a);
    try box(a, &mvhd, "mvhd", &.{ &zero4, &zero4, &zero4, &be(u32, 1000), &be(u32, 10050) });

    var trak: std.ArrayList(u8) = .empty;
    defer trak.deinit(a);
    try box(a, &trak, "trak", &.{ edts.items, mdia.items });
    var moov: std.ArrayList(u8) = .empty;
    defer moov.deinit(a);
    try box(a, &moov, "moov", &.{ mvhd.items, trak.items });
    try std.testing.expectEqual(Length{ .frames = 441000, .rate = 44100 }, ofMoov(moov.items[8..]).?);

    // No edit list: the track's own duration.
    var bare: std.ArrayList(u8) = .empty;
    defer bare.deinit(a);
    try box(a, &bare, "trak", &.{mdia.items});
    var moov2: std.ArrayList(u8) = .empty;
    defer moov2.deinit(a);
    try box(a, &moov2, "moov", &.{ mvhd.items, bare.items });

    // From a file, its moov after the audio.
    var file: std.ArrayList(u8) = .empty;
    defer file.deinit(a);
    try box(a, &file, "ftyp", &.{ "M4A ", &zero4 });
    try box(a, &file, "mdat", &.{"not audio"});
    try file.appendSlice(a, moov2.items);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.m4a", .data = file.items });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = buf[0..try tmp.dir.realPath(std.testing.io, &buf)];
    const path = try std.fs.path.join(a, &.{ base, "a.m4a" });
    defer a.free(path);
    try std.testing.expectEqual(Length{ .frames = 443212, .rate = 44100 }, length(a, std.testing.io, path).?);
}
