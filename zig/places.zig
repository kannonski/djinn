//! The library folders seyir knows, kept in the user's config: the one it
//! opens, then the ones it opened before, each with how many tracks it had.
//! A line is "path<TAB>tracks".

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const moved = @import("moved.zig");

pub const Place = struct {
    path: []const u8,
    /// When it was last open; null: never opened.
    tracks: ?u32 = null,
};

/// The places kept, the one opened first.
pub const max = 8;

/// `libraries` in the config folder (config.zig).
pub fn file(a: Allocator, config_dir: ?[]const u8) !?[]const u8 {
    return if (config_dir) |d| try std.fs.path.join(a, &.{ d, "libraries" }) else null;
}

/// The places in `path`, the one to open first; none without the file.
pub fn load(a: Allocator, io: Io, path: []const u8) ![]Place {
    const data = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 << 10)) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    var out: std.ArrayList(Place) = .empty;
    var lines = std.mem.tokenizeScalar(u8, data, '\n');
    while (lines.next()) |line| {
        var f = std.mem.splitScalar(u8, line, '\t');
        const p = std.mem.trim(u8, f.first(), " \r");
        if (p.len == 0 or !std.fs.path.isAbsolute(p)) continue;
        const n = if (f.next()) |x| std.fmt.parseInt(u32, std.mem.trim(u8, x, " \r"), 10) catch null else null;
        if (has(out.items, p)) continue;
        try out.append(a, .{ .path = p, .tracks = n });
        if (out.items.len == max) break;
    }
    return out.items;
}

/// Writes `first`, then the others of `rest`: at most `max`.
pub fn save(io: Io, path: []const u8, first: Place, rest: []const Place) !void {
    var buf: [max * (std.fs.max_path_bytes + 16)]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    var n: usize = 0;
    for ([_][]const Place{ &.{first}, rest }) |part| for (part) |x| {
        if (n == max or (n > 0 and std.mem.eql(u8, x.path, first.path))) continue;
        try w.writeAll(x.path);
        if (x.tracks) |t| try w.print("\t{d}", .{t});
        try w.writeByte('\n');
        n += 1;
    };
    const cwd = Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |d| try cwd.createDirPath(io, d);
    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp = try std.fmt.bufPrint(&tmp_buf, "{s}.tmp", .{path});
    try cwd.writeFile(io, .{ .sub_path = tmp, .data = w.buffered() });
    try cwd.rename(tmp, cwd, path, io);
}

/// Appends the folders on the disks connected that seyir has a library in
/// (a .seyir folder): a disk's own, or one of its folders'.
pub fn onDisks(a: Allocator, io: Io, out: *std.ArrayList(Place)) !void {
    var vols = Io.Dir.cwd().openDir(io, "/Volumes", .{ .iterate = true }) catch return;
    defer vols.close(io);
    var it = vols.iterate();
    while (it.next(io) catch null) |v| {
        // The boot disk is a link to /.
        if (v.name[0] == '.' or v.kind != .directory) continue;
        const root = try std.fs.path.join(a, &.{ "/Volumes", v.name });
        if (try kept(a, io, root)) {
            try out.append(a, .{ .path = root });
            continue;
        }
        var disk = Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch continue;
        defer disk.close(io);
        var d = disk.iterate();
        while (d.next(io) catch null) |e| {
            if (e.name[0] == '.' or e.kind != .directory) continue;
            const p = try std.fs.path.join(a, &.{ root, e.name });
            if (try kept(a, io, p)) try out.append(a, .{ .path = p });
        }
    }
}

/// Under djinn's name too: a disk not opened since keeps it so.
fn kept(a: Allocator, io: Io, dir: []const u8) !bool {
    for ([_][]const u8{ ".seyir", "." ++ moved.old_name }) |k| {
        const j = try std.fs.path.join(a, &.{ dir, k, "library.journal" });
        if (Io.Dir.cwd().access(io, j, .{})) |_| return true else |_| {}
    }
    return false;
}

fn has(xs: []const Place, p: []const u8) bool {
    for (xs) |x| if (std.mem.eql(u8, x.path, p)) return true;
    return false;
}

const testing = std.testing;

test "the library opened goes first, the others after, once each" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = buf[0..try tmp.dir.realPath(testing.io, &buf)];
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try std.fs.path.join(a, &.{ base, "seyir/libraries" });
    try testing.expectEqual(0, (try load(a, testing.io, f)).len);
    try save(testing.io, f, .{ .path = "/Volumes/T7/Music", .tracks = 14256 }, &.{});
    const one = try load(a, testing.io, f);
    try save(testing.io, f, .{ .path = "/Users/x/Music" }, &.{ .{ .path = "/Users/x/Music", .tracks = 314 }, one[0] });
    const two = try load(a, testing.io, f);
    try testing.expectEqual(2, two.len);
    try testing.expectEqualStrings("/Users/x/Music", two[0].path);
    try testing.expectEqual(null, two[0].tracks);
    try testing.expectEqualStrings("/Volumes/T7/Music", two[1].path);
    try testing.expectEqual(14256, two[1].tracks.?);
}
