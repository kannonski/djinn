//! What seyir keeps of the choices made in Settings between launches, in
//! `$XDG_CONFIG_HOME/seyir`, else `~/.config/seyir` (`%APPDATA%\seyir` on
//! Windows): the library folders
//! (places.zig) and the output device (`device`, its name).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const moved = @import("moved.zig");

pub fn dir(a: Allocator, io: Io, env: *const std.process.Environ.Map) !?[]const u8 {
    const base: []const u8 = blk: {
        if (env.get("XDG_CONFIG_HOME")) |x| if (x.len > 0) break :blk x;
        if (@import("builtin").os.tag == .windows) if (env.get("APPDATA")) |x| break :blk x;
        break :blk try std.fs.path.join(a, &.{ env.get("HOME") orelse return null, ".config" });
    };
    return try moved.dir(a, io, base);
}

/// File `name`'s first line; null when it is missing or empty.
pub fn read(a: Allocator, io: Io, d: []const u8, name: []const u8) !?[]const u8 {
    const p = try std.fs.path.join(a, &.{ d, name });
    const data = Io.Dir.cwd().readFileAlloc(io, p, a, .limited(4096)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    const line = std.mem.trim(u8, data[0 .. std.mem.findScalar(u8, data, '\n') orelse data.len], " \r\t");
    return if (line.len > 0) line else null;
}

/// File `name` holds `value`; null removes it.
pub fn write(io: Io, d: []const u8, name: []const u8, value: ?[]const u8) !void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const p = try std.fmt.bufPrint(&buf, "{s}/{s}", .{ d, name });
    const cwd = Io.Dir.cwd();
    const v = value orelse return cwd.deleteFile(io, p) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    try cwd.createDirPath(io, d);
    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp = try std.fmt.bufPrint(&tmp_buf, "{s}.tmp", .{p});
    var line_buf: [1024]u8 = undefined;
    try cwd.writeFile(io, .{ .sub_path = tmp, .data = try std.fmt.bufPrint(&line_buf, "{s}\n", .{v}) });
    try cwd.rename(tmp, cwd, p, io);
}

const testing = std.testing;

test "a value kept, read back, then removed" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = buf[0..try tmp.dir.realPath(testing.io, &buf)];
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try std.fs.path.join(a, &.{ base, "seyir" });
    try testing.expectEqual(null, try read(a, testing.io, d, "device"));
    try write(testing.io, d, "device", "MacBook Pro Speakers");
    try testing.expectEqualStrings("MacBook Pro Speakers", (try read(a, testing.io, d, "device")).?);
    try write(testing.io, d, "device", null);
    try testing.expectEqual(null, try read(a, testing.io, d, "device"));
    try write(testing.io, d, "device", null);
}
