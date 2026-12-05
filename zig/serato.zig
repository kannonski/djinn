//! Serato DJ crates: `_Serato_/Subcrates/<name>.crate` on each drive the
//! tracks are on, as Serato keeps them: tag, big-endian length, value, the
//! strings UTF-16BE, each track's path relative to its drive's root (the
//! Mac's own drive: `~/Music/_Serato_`, paths from `/`). Serato reads them
//! when it starts.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Drive = struct {
    /// Where its `_Serato_` folder is.
    serato: []const u8,
    /// Tracks written; 0: no Serato library there, none written.
    tracks: usize,
};

pub const Error = error{ BadName, CrateExists };

/// The crate `name` with `paths` (absolute, in order), on every drive with
/// a Serato library; none written if one of them has a crate by that name.
/// `volumes`: where drives are mounted ("/Volumes/").
pub fn write(gpa: Allocator, io: Io, home: []const u8, volumes: []const u8, name: []const u8, paths: []const []const u8) !std.ArrayList(Drive) {
    try checkName(name);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var roots: std.ArrayList([]const u8) = .empty;
    var members: std.ArrayList(std.ArrayList([]const u8)) = .empty;
    for (paths) |p| {
        const root = rootOf(p, volumes);
        const j = for (roots.items, 0..) |r, k| {
            if (std.mem.eql(u8, r, root)) break k;
        } else blk: {
            try roots.append(a, root);
            try members.append(a, .empty);
            break :blk roots.items.len - 1;
        };
        try members.items[j].append(a, p[root.len..]);
    }
    const cwd = Io.Dir.cwd();
    const file = try std.fmt.allocPrint(a, "{s}.crate", .{name});
    var out: std.ArrayList(Drive) = .empty;
    errdefer freeDrives(gpa, &out);
    for (roots.items) |r| {
        const dir = if (r.len == 1) try std.fs.path.join(a, &.{ home, "Music", "_Serato_" }) else try std.fs.path.join(a, &.{ r, "_Serato_" });
        const there = if (cwd.access(io, dir, .{})) true else |_| false;
        if (there) {
            const sub = try std.fs.path.join(a, &.{ dir, "Subcrates", file });
            if (cwd.access(io, sub, .{})) return error.CrateExists else |_| {}
        }
        try out.append(gpa, .{ .serato = try gpa.dupe(u8, dir), .tracks = if (there) 1 else 0 });
    }
    for (out.items, members.items) |*d, list| {
        if (d.tracks == 0) continue;
        var body: Io.Writer.Allocating = .init(a);
        try encode(&body.writer, list.items);
        const sub = try std.fs.path.join(a, &.{ d.serato, "Subcrates" });
        var dir = try cwd.createDirPathOpen(io, sub, .{});
        defer dir.close(io);
        const tmp = try std.fmt.allocPrint(a, ".{s}.tmp", .{file});
        try dir.writeFile(io, .{ .sub_path = tmp, .data = body.written() });
        try dir.rename(tmp, dir, file, io);
        d.tracks = list.items.len;
    }
    return out;
}

pub fn freeDrives(gpa: Allocator, list: *std.ArrayList(Drive)) void {
    for (list.items) |d| gpa.free(d.serato);
    list.deinit(gpa);
}

/// `name` as `write` takes it: slashes and colons as dashes, "%%" (which
/// nests crates) as one, no dot first, at most 120 bytes.
pub fn safeName(a: Allocator, name: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (name) |c| {
        const x: u8 = switch (c) {
            '/', '\\', ':' => '-',
            0...31 => ' ',
            else => c,
        };
        if (x == '%' and out.items.len > 0 and out.getLast() == '%') continue;
        try out.append(a, x);
    }
    var s = std.mem.trimStart(u8, std.mem.trim(u8, out.items, " "), ".");
    if (s.len > 120) {
        var end: usize = 120;
        while (end > 0 and s[end] & 0xC0 == 0x80) end -= 1;
        s = std.mem.trim(u8, s[0..end], " ");
    }
    return if (s.len == 0 or !std.unicode.utf8ValidateSlice(s)) "djinn" else s;
}

/// A name Serato can keep as a file: no slash, and no "%%", which nests
/// crates.
fn checkName(name: []const u8) Error!void {
    if (name.len == 0 or name.len > 120 or name[0] == '.' or std.mem.trim(u8, name, " ").len != name.len) return error.BadName;
    if (std.mem.indexOfAny(u8, name, "/\\:\x00") != null or std.mem.indexOf(u8, name, "%%") != null) return error.BadName;
    if (!std.unicode.utf8ValidateSlice(name)) return error.BadName;
}

/// "/Volumes/T7" for a track on that drive, else "/".
fn rootOf(p: []const u8, volumes: []const u8) []const u8 {
    if (!std.mem.startsWith(u8, p, volumes)) return "/";
    const end = std.mem.indexOfScalarPos(u8, p, volumes.len, '/') orelse return "/";
    return p[0..end];
}

/// As a crate Serato writes: its version, its columns, then the tracks.
fn encode(w: *Io.Writer, rel: []const []const u8) !void {
    try field(w, "vrsn", .{ .text = "1.0/Serato ScratchLive Crate" });
    const columns = [_][2][]const u8{ .{ "song", "250" }, .{ "artist", "250" }, .{ "bpm", "30" }, .{ "key", "30" }, .{ "album", "250" }, .{ "length", "250" }, .{ "comment", "250" } };
    for (columns) |c| try field(w, "ovct", .{ .pairs = &.{ .{ "tvcn", c[0] }, .{ "tvcw", c[1] } } });
    for (rel) |p| try field(w, "otrk", .{ .pairs = &.{.{ "ptrk", std.mem.trimStart(u8, p, "/") }} });
}

const Value = union(enum) { text: []const u8, pairs: []const [2][]const u8 };

fn field(w: *Io.Writer, comptime tag: *const [4]u8, v: Value) !void {
    try w.writeAll(tag);
    switch (v) {
        .text => |s| {
            try w.writeInt(u32, @intCast(utf16Len(s)), .big);
            try utf16(w, s);
        },
        .pairs => |ps| {
            var n: usize = 0;
            for (ps) |p| n += 8 + utf16Len(p[1]);
            try w.writeInt(u32, @intCast(n), .big);
            for (ps) |p| {
                try w.writeAll(p[0]);
                try w.writeInt(u32, @intCast(utf16Len(p[1])), .big);
                try utf16(w, p[1]);
            }
        },
    }
}

fn utf16Len(s: []const u8) usize {
    return 2 * (std.unicode.calcUtf16LeLen(s) catch 0);
}

fn utf16(w: *Io.Writer, s: []const u8) !void {
    var it = (std.unicode.Utf8View.init(s) catch return error.WriteFailed).iterator();
    while (it.nextCodepoint()) |c| {
        if (c < 0x10000) {
            try w.writeInt(u16, @intCast(c), .big);
        } else {
            const x = c - 0x10000;
            try w.writeInt(u16, @intCast(0xD800 + (x >> 10)), .big);
            try w.writeInt(u16, @intCast(0xDC00 + (x & 0x3FF)), .big);
        }
    }
}

const testing = std.testing;

/// The `ptrk` paths of a crate, as Serato would read them.
fn readPaths(a: Allocator, b: []const u8) !std.ArrayList([]u8) {
    var out: std.ArrayList([]u8) = .empty;
    var i: usize = 0;
    while (i + 8 <= b.len) {
        const len = std.mem.readInt(u32, b[i + 4 ..][0..4], .big);
        const v = b[i + 8 ..][0..len];
        if (std.mem.eql(u8, b[i..][0..4], "otrk")) {
            const n = std.mem.readInt(u32, v[4..8], .big);
            try std.testing.expectEqualStrings("ptrk", v[0..4]);
            const u = try a.alloc(u16, n / 2);
            for (u, 0..) |*x, k| x.* = std.mem.readInt(u16, v[8 + 2 * k ..][0..2], .big);
            try out.append(a, try std.unicode.utf16LeToUtf8Alloc(a, u));
        }
        i += 8 + len;
    }
    return out;
}

test "a crate on each drive with a Serato library, paths from its root, none over one already there" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = buf[0..try tmp.dir.realPath(io, &buf)];
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home = try std.fs.path.join(a, &.{ base, "home" });
    const vols = try std.fmt.allocPrint(a, "{s}/Volumes/", .{base});
    try tmp.dir.createDirPath(io, "home/Music/_Serato_");
    try tmp.dir.createDirPath(io, "Volumes/T7/_Serato_/Subcrates");
    try tmp.dir.createDirPath(io, "Volumes/Other");
    const t7 = try std.fmt.allocPrint(a, "{s}T7/Music/Été/a.mp3", .{vols});
    const other = try std.fmt.allocPrint(a, "{s}Other/b.mp3", .{vols});
    const mac = try std.fmt.allocPrint(a, "{s}/c.flac", .{home});
    var drives = try write(testing.allocator, io, home, vols, "Warm-up 𝄞", &.{ t7, mac, other });
    defer freeDrives(testing.allocator, &drives);
    try testing.expectEqual(@as(usize, 3), drives.items.len);
    try testing.expectEqual(@as(usize, 1), drives.items[0].tracks);
    try testing.expectEqual(@as(usize, 1), drives.items[1].tracks);
    // No Serato library on that drive: nothing written there.
    try testing.expectEqual(@as(usize, 0), drives.items[2].tracks);

    const on_t7 = try tmp.dir.readFileAlloc(io, "Volumes/T7/_Serato_/Subcrates/Warm-up 𝄞.crate", a, .unlimited);
    try testing.expectEqualStrings("vrsn", on_t7[0..4]);
    const p7 = try readPaths(a, on_t7);
    try testing.expectEqual(@as(usize, 1), p7.items.len);
    try testing.expectEqualStrings("Music/Été/a.mp3", p7.items[0]);
    const on_mac = try tmp.dir.readFileAlloc(io, "home/Music/_Serato_/Subcrates/Warm-up 𝄞.crate", a, .unlimited);
    const pm = try readPaths(a, on_mac);
    try testing.expectEqualStrings(mac[1..], pm.items[0]);

    try testing.expectError(error.CrateExists, write(testing.allocator, io, home, vols, "Warm-up 𝄞", &.{mac}));
    try testing.expectError(error.BadName, write(testing.allocator, io, home, vols, "a/b", &.{mac}));
    try testing.expectError(error.BadName, write(testing.allocator, io, home, vols, "a%%b", &.{mac}));
    try testing.expectEqualStrings("Venue 19-12", try safeName(a, "Venue 19/12"));
    try testing.expectEqualStrings("a%b", try safeName(a, " .a%%b "));
    try checkName(try safeName(a, "x: y\\z%%%"));
}
