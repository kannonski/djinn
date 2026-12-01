//! Beats and downbeats found by djinn-beats (Beat This!), in seconds, and
//! the small file it keeps them in: "djbeats1", the number of beats and of
//! downbeats (u32), then the times (f64), little-endian.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const magic = "djbeats1";

pub const NetBeats = struct {
    beats: []f64,
    downbeats: []f64,

    pub fn deinit(n: NetBeats, gpa: Allocator) void {
        gpa.free(n.beats);
        gpa.free(n.downbeats);
    }
};

pub fn write(io: Io, dir: Io.Dir, name: []const u8, beats: []const f64, downbeats: []const f64) !void {
    var f = try dir.createFileAtomic(io, name, .{ .replace = true });
    defer f.deinit(io);
    var buf: [4096]u8 = undefined;
    var w = f.file.writer(io, &buf);
    const out = &w.interface;
    try out.writeAll(magic);
    try out.writeInt(u32, @intCast(beats.len), .little);
    try out.writeInt(u32, @intCast(downbeats.len), .little);
    for ([2][]const f64{ beats, downbeats }) |xs| for (xs) |x| try out.writeInt(u64, @bitCast(x), .little);
    try out.flush();
    try f.replace(io);
}

/// Null if there is no such file.
pub fn read(gpa: Allocator, io: Io, dir: Io.Dir, name: []const u8) !?NetBeats {
    const bytes = dir.readFileAlloc(io, name, gpa, .limited(1 << 24)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer gpa.free(bytes);
    return try decode(gpa, bytes);
}

fn decode(gpa: Allocator, bytes: []const u8) !NetBeats {
    if (bytes.len < 16 or !std.mem.eql(u8, bytes[0..8], magic)) return error.BadBeatsFile;
    const nb = std.mem.readInt(u32, bytes[8..12], .little);
    const nd = std.mem.readInt(u32, bytes[12..16], .little);
    if (bytes.len != 16 + 8 * (@as(usize, nb) + nd)) return error.BadBeatsFile;
    const beats = try gpa.alloc(f64, nb);
    errdefer gpa.free(beats);
    const downbeats = try gpa.alloc(f64, nd);
    var at: usize = 16;
    for ([2][]f64{ beats, downbeats }) |xs| for (xs) |*x| {
        x.* = @bitCast(std.mem.readInt(u64, bytes[at..][0..8], .little));
        at += 8;
    };
    return .{ .beats = beats, .downbeats = downbeats };
}

test "beats survive the file" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try write(io, tmp.dir, "x.beats", &.{ 0.5, 1.0, 1.5, 2.0 }, &.{ 0.5, 2.5 });
    const n = (try read(gpa, io, tmp.dir, "x.beats")).?;
    defer n.deinit(gpa);
    try std.testing.expectEqualSlices(f64, &.{ 0.5, 1.0, 1.5, 2.0 }, n.beats);
    try std.testing.expectEqualSlices(f64, &.{ 0.5, 2.5 }, n.downbeats);
    try std.testing.expect(try read(gpa, io, tmp.dir, "y.beats") == null);
}
