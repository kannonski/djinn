//! seyir was called djinn: what it kept under that name is moved to seyir's
//! on first use, by a rename, so nothing is found or split again.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const old_name = "djinn";

/// `new`, `old` renamed to it first when only `old` is there; `old` itself
/// when the rename fails, so what it holds is still used.
pub fn take(io: Io, old: []const u8, new: []const u8) []const u8 {
    const cwd = Io.Dir.cwd();
    if (cwd.access(io, new, .{})) |_| return new else |_| {}
    cwd.access(io, old, .{}) catch return new;
    cwd.rename(old, cwd, new, io) catch |err| {
        std.log.warn("{s} not moved to {s} ({t}): used where it is", .{ old, new, err });
        return old;
    };
    std.log.info("{s} moved to {s}", .{ old, new });
    return new;
}

/// `base`/seyir, djinn's moved there.
pub fn dir(a: Allocator, io: Io, base: []const u8) ![]const u8 {
    return take(io, try std.fs.path.join(a, &.{ base, old_name }), try std.fs.path.join(a, &.{ base, "seyir" }));
}

/// What seyir keeps of the library in `root`: its .seyir folder, .djinn's
/// moved there.
pub fn kept(a: Allocator, io: Io, root: []const u8) ![]const u8 {
    return take(io, try std.fs.path.join(a, &.{ root, "." ++ old_name }), try std.fs.path.join(a, &.{ root, ".seyir" }));
}

const testing = std.testing;

test "djinn's folders become seyir's, and one already there is left alone" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = buf[0..try tmp.dir.realPath(testing.io, &buf)];
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(testing.io, "music/.djinn");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "music/.djinn/library.journal", .data = "x" });
    const k = try kept(a, testing.io, try std.fs.path.join(a, &.{ base, "music" }));
    try testing.expect(std.mem.endsWith(u8, k, "music/.seyir"));
    try tmp.dir.access(testing.io, "music/.seyir/library.journal", .{});
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "music/.djinn", .{}));

    // Both there: seyir's is used, djinn's kept as it is.
    try tmp.dir.createDirPath(testing.io, "cache/djinn");
    try tmp.dir.createDirPath(testing.io, "cache/seyir");
    const c = try dir(a, testing.io, try std.fs.path.join(a, &.{ base, "cache" }));
    try testing.expect(std.mem.endsWith(u8, c, "cache/seyir"));
    try tmp.dir.access(testing.io, "cache/djinn", .{});

    // Neither: seyir's, made by whoever writes there.
    const n = try dir(a, testing.io, try std.fs.path.join(a, &.{ base, "none" }));
    try testing.expect(std.mem.endsWith(u8, n, "none/seyir"));
}
