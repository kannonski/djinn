//! Stems for the host: each track's drums, bass and vocals kept on disk under
//! the hash of its audio, once seyir-stems has split them (stemstream.zig).
//! The rest of a track is everything else, so a fourth stem is not kept.
//! Files hold 44.1 kHz stereo, 16-bit, scaled to the loudest sample.

const std = @import("std");
const builtin = @import("builtin");
const seyir = @import("seyir");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.stems);

pub const rate = 44100;
/// "djstems1" were htdemucs': those are split again.
pub const magic = "djstems2";
const names = [3][]const u8{ "drums", "bass", "vocals" };

comptime {
    std.debug.assert(builtin.cpu.arch.endian() == .little);
}

/// Drums, bass and vocals, interleaved stereo at `rate`, 16-bit as kept.
pub const Set = struct {
    samples: [3][]i16,
    /// What each sample is worth.
    unit: f32,

    pub fn deinit(s: *Set, gpa: Allocator) void {
        for (s.samples) |x| gpa.free(x);
    }

    /// `x`, freed, at 16 bits scaled to the loudest sample of the three
    /// (or to 1, if none is louder).
    fn quantize(gpa: Allocator, x: *const [3][]f32) !Set {
        var peak: f32 = 1;
        for (x) |y| for (y) |v| {
            peak = @max(peak, @abs(v));
        };
        var set: Set = .{ .samples = undefined, .unit = peak / 32767 };
        var got: usize = 0;
        errdefer for (set.samples[0..got]) |y| gpa.free(y);
        for (&set.samples, x) |*q, y| {
            q.* = try gpa.alloc(i16, y.len);
            got += 1;
            for (q.*, y) |*o, v| o.* = @intFromFloat(@round(std.math.clamp(v / peak, -1, 1) * 32767));
        }
        for (x) |y| gpa.free(y);
        return set;
    }
};

pub const Cache = struct {
    dir: Io.Dir,
    /// seyir-stems, as found next to the host or on PATH.
    tool: []const []const u8,
    /// The oldest files go beyond this.
    max_bytes: u64 = 20 << 30,
    /// Gigs' and crates' stems, kept for good (Library.wantStems): looked
    /// in first, never let go of.
    kept: ?Io.Dir = null,

    pub fn has(c: *const Cache, io: Io, id: u64) bool {
        var buf: [32]u8 = undefined;
        const name = fileName(&buf, id, ".stems");
        if (c.kept) |k| if (k.access(io, name, .{})) |_| return true else |_| {};
        c.dir.access(io, name, .{}) catch return false;
        return true;
    }

    /// The stems of track `id`, if they are here.
    pub fn load(c: *const Cache, gpa: Allocator, io: Io, id: u64) !?Set {
        if (c.kept) |k| if (try loadFrom(k, gpa, io, id, false)) |set| return set;
        return loadFrom(c.dir, gpa, io, id, true);
    }

    fn loadFrom(dir: Io.Dir, gpa: Allocator, io: Io, id: u64, touch: bool) !?Set {
        var name_buf: [32]u8 = undefined;
        var f = dir.openFile(io, fileName(&name_buf, id, ".stems"), .{}) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer f.close(io);
        // Kept longest: the files used last.
        if (touch) f.setTimestampsNow(io) catch {};
        var buf: [1 << 16]u8 = undefined;
        var r = f.reader(io, &buf);
        const in = &r.interface;
        var head: [24]u8 = undefined;
        try in.readSliceAll(&head);
        if (std.mem.eql(u8, head[0..8], "djstems1")) return null;
        if (!std.mem.eql(u8, head[0..8], magic)) return error.BadStemsFile;
        const frames = std.mem.readInt(u64, head[8..16], .little);
        const scale: f32 = @bitCast(std.mem.readInt(u32, head[16..20], .little));
        var set: Set = .{ .samples = undefined, .unit = scale / 32767 };
        var got: usize = 0;
        errdefer for (set.samples[0..got]) |x| gpa.free(x);
        for (&set.samples) |*x| {
            x.* = try gpa.alloc(i16, 2 * frames);
            got += 1;
            try in.readSliceAll(std.mem.sliceAsBytes(x.*));
        }
        return set;
    }

    /// Keeps the stems of track `id`, letting go of the files used longest
    /// ago beyond `max_bytes`.
    pub fn keep(c: *const Cache, gpa: Allocator, io: Io, id: u64, set: Set) !void {
        try c.save(io, id, set);
        c.evict(gpa, io);
    }

    fn save(c: *const Cache, io: Io, id: u64, set: Set) !void {
        var name_buf: [32]u8 = undefined;
        var f = try c.dir.createFileAtomic(io, fileName(&name_buf, id, ".stems"), .{ .replace = true });
        defer f.deinit(io);
        var buf: [1 << 16]u8 = undefined;
        var w = f.file.writer(io, &buf);
        const out = &w.interface;
        var head: [24]u8 = @splat(0);
        @memcpy(head[0..8], magic);
        std.mem.writeInt(u64, head[8..16], set.samples[0].len / 2, .little);
        std.mem.writeInt(u32, head[16..20], @bitCast(set.unit * 32767), .little);
        try out.writeAll(&head);
        for (set.samples) |x| try out.writeAll(std.mem.sliceAsBytes(x));
        try out.flush();
        try f.replace(io);
    }

    /// Deletes the files used longest ago while the cache is too large.
    fn evict(c: *const Cache, gpa: Allocator, io: Io) void {
        const File = struct { name: [32]u8, len: usize, size: u64, mtime: i96 };
        var files: std.ArrayList(File) = .empty;
        defer files.deinit(gpa);
        var total: u64 = 0;
        var it = c.dir.iterate();
        while (it.next(io) catch null) |e| {
            if (e.kind != .file or !std.mem.endsWith(u8, e.name, ".stems") or e.name.len > 32) continue;
            const st = c.dir.statFile(io, e.name, .{}) catch continue;
            var f: File = .{ .name = undefined, .len = e.name.len, .size = st.size, .mtime = st.mtime.toNanoseconds() };
            @memcpy(f.name[0..e.name.len], e.name);
            files.append(gpa, f) catch return;
            total += st.size;
        }
        std.mem.sort(File, files.items, {}, struct {
            fn older(_: void, a: File, b: File) bool {
                return a.mtime < b.mtime;
            }
        }.older);
        for (files.items) |f| {
            if (total <= c.max_bytes) break;
            c.dir.deleteFile(io, f.name[0..f.len]) catch continue;
            total -= f.size;
        }
    }
};

fn fileName(buf: *[32]u8, id: u64, ext: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "{x:0>16}{s}", .{ id, ext }) catch unreachable;
}

test "stems survive the cache, within 16 bits" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const c: Cache = .{ .dir = tmp.dir, .tool = &.{} };
    var floats: [3][]f32 = undefined;
    var want: [3][]f32 = undefined;
    for (&floats, &want, 0..) |*x, *y, k| {
        x.* = try gpa.alloc(f32, 2 * 10000);
        for (x.*, 0..) |*v, i| v.* = 1.3 * @sin(@as(f32, @floatFromInt(i * (k + 1))) * 0.001);
        y.* = try gpa.dupe(f32, x.*);
    }
    defer for (want) |y| gpa.free(y);
    var set = try Set.quantize(gpa, &floats);
    defer set.deinit(gpa);
    try c.save(io, 7, set);
    try std.testing.expect(c.has(io, 7));
    var back = (try c.load(gpa, io, 7)).?;
    defer back.deinit(gpa);
    try std.testing.expectEqual(set.unit, back.unit);
    for (set.samples, back.samples, want) |a, b, w| {
        try std.testing.expectEqualSlices(i16, a, b);
        for (b, w) |q, v| try std.testing.expectApproxEqAbs(v, @as(f32, @floatFromInt(q)) * back.unit, 1.3 / 32767.0);
    }
    try std.testing.expect(try c.load(gpa, io, 8) == null);
    var old: [24]u8 = @splat(0);
    @memcpy(old[0..8], "djstems1");
    try tmp.dir.writeFile(io, .{ .sub_path = "0000000000000009.stems", .data = &old });
    try std.testing.expect(try c.load(gpa, io, 9) == null);
}
