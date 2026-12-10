//! Servers' tracks kept by their audio's hash (tags.audioHash), where their
//! server allows it (docs/domain.md, Library): those played, on this
//! computer a while (the cache), the least recently played going first past
//! `max_bytes`; those downloaded, in the home for good.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.cache);

pub const max_bytes: u64 = 20 << 30;

pub const Cache = struct {
    gpa: Allocator,
    io: Io,
    path: []const u8,
    dir: Io.Dir,
    /// Bytes kept at most; null: all.
    max: ?u64,
    lock: Io.Mutex = .init,
    /// The extension of the file kept for each hash.
    exts: std.AutoHashMapUnmanaged(u64, Ext) = .empty,

    const Ext = struct { b: [7]u8 = undefined, n: u8 = 0 };

    pub fn open(gpa: Allocator, io: Io, path: []const u8, max: ?u64) !*Cache {
        const dir = try Io.Dir.cwd().createDirPathOpen(io, path, .{ .open_options = .{ .iterate = true } });
        const c = try gpa.create(Cache);
        c.* = .{ .gpa = gpa, .io = io, .path = path, .dir = dir, .max = max };
        var it = dir.iterate();
        while (it.next(io) catch null) |e| {
            if (e.kind != .file) continue;
            if (std.mem.endsWith(u8, e.name, ".part")) {
                dir.deleteFile(io, e.name) catch {};
                continue;
            }
            const id, const ext = parse(e.name) orelse continue;
            c.exts.put(gpa, id, ext) catch break;
        }
        return c;
    }

    pub fn deinit(c: *Cache) void {
        c.exts.deinit(c.gpa);
        c.dir.close(c.io);
        c.gpa.destroy(c);
    }

    /// Whether the audio of hash `id` is kept.
    pub fn has(c: *Cache, id: u64) bool {
        if (id == 0) return false;
        c.lock.lockUncancelable(c.io);
        defer c.lock.unlock(c.io);
        return c.exts.contains(id);
    }

    /// The path of the file kept for `id`, now the most recently played;
    /// null if there is none.
    pub fn file(c: *Cache, gpa: Allocator, id: u64) ?[]u8 {
        if (id == 0) return null;
        const ext = blk: {
            c.lock.lockUncancelable(c.io);
            defer c.lock.unlock(c.io);
            break :blk c.exts.get(id) orelse return null;
        };
        var buf: [32]u8 = undefined;
        const name = nameOf(&buf, id, ext);
        c.dir.setTimestampsNow(c.io, name, .{}) catch |err| {
            if (err == error.FileNotFound) c.forget(id);
            return null;
        };
        return std.fs.path.join(gpa, &.{ c.path, name }) catch null;
    }

    /// Keeps `bytes`, the audio of hash `id` from a file named `like`, then
    /// lets the least recently played go past `max`.
    pub fn keep(c: *Cache, id: u64, like: []const u8, bytes: []const u8) void {
        if (id == 0) return;
        const ext = extOf(like);
        var buf: [32]u8 = undefined;
        const name = nameOf(&buf, id, ext);
        var tmp_buf: [40]u8 = undefined;
        const tmp = std.fmt.bufPrint(&tmp_buf, "{s}.part", .{name}) catch unreachable;
        c.dir.writeFile(c.io, .{ .sub_path = tmp, .data = bytes }) catch |err| return log.warn("{s}: {t}", .{ name, err });
        c.dir.rename(tmp, c.dir, name, c.io) catch |err| return log.warn("{s}: {t}", .{ name, err });
        {
            c.lock.lockUncancelable(c.io);
            defer c.lock.unlock(c.io);
            c.exts.put(c.gpa, id, ext) catch {};
        }
        if (c.max) |m| c.trim(m);
    }

    /// The audio of hash `id` gone.
    pub fn remove(c: *Cache, id: u64) void {
        const ext = blk: {
            c.lock.lockUncancelable(c.io);
            defer c.lock.unlock(c.io);
            break :blk c.exts.fetchRemove(id) orelse return;
        };
        var buf: [32]u8 = undefined;
        c.dir.deleteFile(c.io, nameOf(&buf, id, ext.value)) catch |err| log.warn("{x:0>16}: {t}", .{ id, err });
    }

    /// The hashes kept, the caller's to free.
    pub fn ids(c: *Cache, gpa: Allocator) ![]u64 {
        c.lock.lockUncancelable(c.io);
        defer c.lock.unlock(c.io);
        const out = try gpa.alloc(u64, c.exts.count());
        var it = c.exts.keyIterator();
        var i: usize = 0;
        while (it.next()) |k| : (i += 1) out[i] = k.*;
        return out;
    }

    fn forget(c: *Cache, id: u64) void {
        c.lock.lockUncancelable(c.io);
        defer c.lock.unlock(c.io);
        _ = c.exts.remove(id);
    }

    /// The least recently played files gone until the rest fit in `max`.
    fn trim(c: *Cache, max: u64) void {
        const Kept = struct { id: u64, name: [32]u8, len: u8, size: u64, at: i96 };
        var all: std.ArrayList(Kept) = .empty;
        defer all.deinit(c.gpa);
        var total: u64 = 0;
        var it = c.dir.iterate();
        while (it.next(c.io) catch null) |e| {
            if (e.kind != .file) continue;
            const id, _ = parse(e.name) orelse continue;
            const st = c.dir.statFile(c.io, e.name, .{}) catch continue;
            var k: Kept = .{ .id = id, .name = undefined, .len = @intCast(e.name.len), .size = st.size, .at = st.mtime.toNanoseconds() };
            @memcpy(k.name[0..e.name.len], e.name);
            all.append(c.gpa, k) catch return;
            total += st.size;
        }
        if (total <= max) return;
        std.mem.sortUnstable(Kept, all.items, {}, struct {
            fn older(_: void, a: Kept, b: Kept) bool {
                return a.at < b.at;
            }
        }.older);
        for (all.items) |k| {
            if (total <= max) break;
            c.dir.deleteFile(c.io, k.name[0..k.len]) catch continue;
            c.forget(k.id);
            total -= k.size;
        }
    }
};

fn nameOf(buf: *[32]u8, id: u64, ext: Cache.Ext) []const u8 {
    return std.fmt.bufPrint(buf, "{x:0>16}{s}", .{ id, ext.b[0..ext.n] }) catch unreachable;
}

/// "0123456789abcdef.flac": its hash and extension.
fn parse(name: []const u8) ?struct { u64, Cache.Ext } {
    if (name.len < 16) return null;
    const id = std.fmt.parseInt(u64, name[0..16], 16) catch return null;
    const ext = extOf(name);
    if (!std.mem.eql(u8, name[16..], ext.b[0..ext.n])) return null;
    return .{ id, ext };
}

/// A file's extension as kept: ".flac", lower case, else none.
fn extOf(name: []const u8) Cache.Ext {
    const e = std.fs.path.extension(name);
    var x: Cache.Ext = .{};
    if (e.len < 2 or e.len > x.b.len) return x;
    for (e[1..]) |ch| if (!std.ascii.isAlphanumeric(ch)) return x;
    for (e, 0..) |ch, i| x.b[i] = std.ascii.toLower(ch);
    x.n = @intCast(e.len);
    return x;
}

test "kept by hash, the least recently played gone first" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = buf[0..try tmp.dir.realPath(io, &buf)];
    const path = try std.fs.path.join(gpa, &.{ base, "audio" });
    defer gpa.free(path);
    {
        const c = try Cache.open(gpa, io, path, max_bytes);
        defer c.deinit();
        try std.testing.expect(!c.has(1));
        // Linux dates files to the scheduler's tick, not the ns: apart by more.
        const tick: Io.Duration = .fromMilliseconds(20);
        c.keep(1, "a/One.FLAC", "xxxxxxxxxx");
        try io.sleep(tick, .awake);
        c.keep(2, "b/two.mp3", "yyyyyyyyyy");
        try io.sleep(tick, .awake);
        c.keep(3, "c/three", "zzzzzzzzzz");
        try io.sleep(tick, .awake);
        try std.testing.expect(c.has(1) and c.has(2) and c.has(3));
        const f = c.file(gpa, 1).?;
        defer gpa.free(f);
        try std.testing.expect(std.mem.endsWith(u8, f, "0000000000000001.flac"));
        // 2 is now the least recently played.
        c.trim(25);
        try std.testing.expect(c.has(1) and !c.has(2) and c.has(3));
    }
    const c = try Cache.open(gpa, io, path, null);
    defer c.deinit();
    try std.testing.expect(c.has(1) and !c.has(2) and c.has(3));
    try std.testing.expectEqual(null, c.file(gpa, 2));
    c.remove(3);
    try std.testing.expect(!c.has(3));
    const left = try c.ids(gpa);
    defer gpa.free(left);
    try std.testing.expectEqualSlices(u64, &.{1}, left);
}
