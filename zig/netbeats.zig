//! Beats and downbeats found by seyir-beats (Beat This!), in seconds, and
//! the small file it keeps them in: "djbeats2", the number of beats and of
//! downbeats (u32), then the times (f64), little-endian. "djbeats1" were
//! found from audio seyir resampled itself, with MLX's TF32 products: those
//! are found again.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const magic = "djbeats2";
const old_magic = "djbeats1";

pub const NetBeats = struct {
    beats: []f64,
    downbeats: []f64,
    /// allin1's downbeats, once seyir-sections found the track's sections:
    /// they pick bar 1 (`Analysis.useBeats`).
    peaks: []Peak = &.{},

    pub fn deinit(n: NetBeats, gpa: Allocator) void {
        gpa.free(n.beats);
        gpa.free(n.downbeats);
        gpa.free(n.peaks);
    }
};

/// Where allin1's (Raveform's) downbeat curve peaks, and how high.
pub const Peak = struct { t: f32, p: f32 };

/// The peaks on a sections file's "# downbeats" line (zig/stems/sections.zig)
/// of a club track; none for a song (Raveform's are club tracks: on the DJ
/// transitions between songs they line up fewer bars than Beat This's), in
/// one kept before there was a line, or no such file.
pub fn readPeaks(gpa: Allocator, io: Io, dir: Io.Dir, name: []const u8) ![]Peak {
    const text = dir.readFileAlloc(io, name, gpa, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer gpa.free(text);
    return parsePeaks(gpa, text);
}

fn parsePeaks(gpa: Allocator, text: []const u8) ![]Peak {
    const head = "# club ";
    if (!std.mem.startsWith(u8, text, head)) return &.{};
    const end = std.mem.indexOfScalar(u8, text, '\n') orelse return &.{};
    const club = std.fmt.parseFloat(f32, text[head.len..end]) catch return error.BadSectionsFile;
    if (!(club >= 0.5)) return &.{};
    const tag = "\n# downbeats";
    const at = std.mem.indexOf(u8, text, tag) orelse return &.{};
    const line = text[at + tag.len ..];
    var out: std.ArrayList(Peak) = .empty;
    errdefer out.deinit(gpa);
    var it = std.mem.tokenizeScalar(u8, line[0 .. std.mem.indexOfScalar(u8, line, '\n') orelse line.len], ' ');
    while (it.next()) |x| {
        const c = std.mem.indexOfScalar(u8, x, ':') orelse return error.BadSectionsFile;
        try out.append(gpa, .{
            .t = std.fmt.parseFloat(f32, x[0..c]) catch return error.BadSectionsFile,
            .p = std.fmt.parseFloat(f32, x[c + 1 ..]) catch return error.BadSectionsFile,
        });
    }
    return out.toOwnedSlice(gpa);
}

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

/// Null if there is no such file, or only an old one.
pub fn read(gpa: Allocator, io: Io, dir: Io.Dir, name: []const u8) !?NetBeats {
    const bytes = dir.readFileAlloc(io, name, gpa, .limited(1 << 24)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer gpa.free(bytes);
    if (bytes.len >= 8 and std.mem.eql(u8, bytes[0..8], old_magic)) return null;
    return try decode(gpa, bytes);
}

/// Whether `dir`/`name` holds beats found the current way.
pub fn current(io: Io, dir: Io.Dir, name: []const u8) bool {
    var f = dir.openFile(io, name, .{}) catch return false;
    defer f.close(io);
    var buf: [64]u8 = undefined;
    var r = f.reader(io, &buf);
    var head: [8]u8 = undefined;
    r.interface.readSliceAll(&head) catch return false;
    return std.mem.eql(u8, &head, magic);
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

test "allin1's downbeats off a sections file" {
    const gpa = std.testing.allocator;
    const p = try parsePeaks(gpa, "# club 0.912\n# downbeats 0.48:0.93 2.40:0.10\n0.000\tintro\t0.9\t0.0\n");
    defer gpa.free(p);
    try std.testing.expectEqual(2, p.len);
    try std.testing.expectEqual(@as(f32, 2.4), p[1].t);
    try std.testing.expectEqual(@as(f32, 0.93), p[0].p);
    try std.testing.expectEqual(0, (try parsePeaks(gpa, "# club 0.912\n# downbeats\n")).len);
    try std.testing.expectEqual(0, (try parsePeaks(gpa, "# club 0.312\n# downbeats 0.48:0.93 2.40:0.10\n")).len);
    try std.testing.expectEqual(0, (try parsePeaks(gpa, "# club 0.912\n0.000\tintro\t0.9\t0.0\n")).len);
}
