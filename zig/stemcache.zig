//! Stems for the host: each track's drums, bass and vocals kept on disk under
//! the hash of its audio, split with djinn-stems when they are not there.
//! The rest of a track is everything else, so a fourth stem is not kept.
//! Files hold 44.1 kHz stereo, 16-bit, scaled to the loudest sample.

const std = @import("std");
const builtin = @import("builtin");
const djinn = @import("djinn");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.stems);

pub const rate = 44100;
const magic = "djstems1";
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
    /// The directory's path, for djinn-stems.
    path: []const u8,
    /// djinn-stems, as found next to the host or on PATH.
    tool: []const u8,
    /// The oldest files go beyond this.
    max_bytes: u64 = 20 << 30,

    pub fn has(c: *const Cache, io: Io, id: u64) bool {
        var buf: [32]u8 = undefined;
        c.dir.access(io, fileName(&buf, id, ".stems"), .{}) catch return false;
        return true;
    }

    /// The stems of track `id`, if they are here.
    pub fn load(c: *const Cache, gpa: Allocator, io: Io, id: u64) !?Set {
        var name_buf: [32]u8 = undefined;
        var f = c.dir.openFile(io, fileName(&name_buf, id, ".stems"), .{}) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer f.close(io);
        // Kept longest: the files used last.
        f.setTimestampsNow(io) catch {};
        var buf: [1 << 16]u8 = undefined;
        var r = f.reader(io, &buf);
        const in = &r.interface;
        var head: [24]u8 = undefined;
        try in.readSliceAll(&head);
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

    /// Splits decoded audio `d`, which is track `id`, with djinn-stems, and
    /// keeps the stems.
    pub fn split(c: *const Cache, gpa: Allocator, io: Io, id: u64, d: djinn.track.Decoded) !Set {
        var in_buf: [32]u8 = undefined;
        var out_buf: [32]u8 = undefined;
        const in_name = fileName(&in_buf, id, ".in.wav");
        const out_name = fileName(&out_buf, id, ".out");
        {
            var f = try c.dir.createFile(io, in_name, .{});
            defer f.close(io);
            var buf: [1 << 16]u8 = undefined;
            var w = f.writer(io, &buf);
            try w.interface.writeAll(&try djinn.wav.headerF32(d.channels, d.sample_rate, d.samples.len / d.channels));
            try w.interface.writeAll(std.mem.sliceAsBytes(d.samples));
            try w.interface.flush();
        }
        defer c.dir.deleteFile(io, in_name) catch {};
        defer c.dir.deleteTree(io, out_name) catch {};
        const in_path = try std.fs.path.join(gpa, &.{ c.path, in_name });
        defer gpa.free(in_path);
        const out_path = try std.fs.path.join(gpa, &.{ c.path, out_name });
        defer gpa.free(out_path);
        var child = std.process.spawn(io, .{
            .argv = &.{ c.tool, "--out", out_path, in_path },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .inherit,
        }) catch |err| switch (err) {
            error.FileNotFound => return error.NoSplitter,
            else => return err,
        };
        defer child.kill(io);
        const term = try child.wait(io);
        if (!term.success()) return error.SplitFailed;

        var out = try c.dir.openDir(io, out_name, .{});
        defer out.close(io);
        var floats: [3][]f32 = undefined;
        var got: usize = 0;
        errdefer for (floats[0..got]) |x| gpa.free(x);
        inline for (names, 0..) |n, k| {
            const bytes = try out.readFileAlloc(io, n ++ ".wav", gpa, .unlimited);
            defer gpa.free(bytes);
            var w = try djinn.wav.decode(gpa, bytes);
            if (w.sample_rate != rate or w.channels != 2) {
                w.deinit(gpa);
                return error.BadStems;
            }
            floats[k] = w.samples;
            got += 1;
        }
        const set = try Set.quantize(gpa, &floats);
        got = 0;
        c.save(io, id, set) catch |err| log.warn("stems not kept: {t}", .{err});
        c.evict(gpa, io);
        return set;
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

/// Stem `k` of `set` made into one for a track of `frames` frames at
/// `to_rate`.
pub fn fit(gpa: Allocator, io: Io, set: Set, k: usize, to_rate: u32, frames: usize) !djinn.engine.Pcm16 {
    const x: djinn.engine.Pcm16 = .{ .samples = set.samples[k], .unit = set.unit };
    if (to_rate != rate) return djinn.engine.resampleStem(gpa, io, x, rate, to_rate, 2 * frames);
    const y = try gpa.dupe(i16, x.samples);
    return .{ .samples = djinn.engine.fitted(gpa, y, 2 * frames) catch |err| {
        gpa.free(y);
        return err;
    }, .unit = x.unit };
}

test "stems survive the cache, within 16 bits" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const c: Cache = .{ .dir = tmp.dir, .path = "", .tool = "" };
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
}
