//! Weight files, read from disk, or from the binary itself for a path under
//! `builtin` (zig build bundle builds them in).

const std = @import("std");
const root = @import("root");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const builtin = "builtin:";

/// A file's bytes, aligned for the tensors in it.
pub const File = struct {
    bytes: []align(64) const u8,
    /// Read, not built in.
    owned: bool,

    pub fn deinit(f: File, gpa: Allocator) void {
        if (f.owned) gpa.free(f.bytes);
    }
};

pub fn read(io: Io, gpa: Allocator, path: []const u8, limit: Io.Limit) !File {
    if (std.mem.startsWith(u8, path, builtin)) return .{ .bytes = embedded(path[builtin.len..]) orelse return error.FileNotFound, .owned = false };
    return .{ .bytes = try Io.Dir.cwd().readFileAllocOptions(io, path, gpa, limit, .@"64", null), .owned = true };
}

/// `name` as built in, if it is.
pub fn embedded(name: []const u8) ?[]align(64) const u8 {
    if (!@hasDecl(root, "weights")) return null;
    return root.weights.get(name);
}
