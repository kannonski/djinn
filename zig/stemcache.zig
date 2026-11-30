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

/// Drums, bass and vocals, interleaved stereo at `rate`.
pub const Set = struct {
    samples: [3][]f32,

    pub fn deinit(s: *Set, gpa: Allocator) void {
        for (s.samples) |x| gpa.free(x);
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
        var set: Set = undefined;
        var got: usize = 0;
        errdefer for (set.samples[0..got]) |x| gpa.free(x);
        var q: [4096]i16 = undefined;
        for (&set.samples) |*x| {
            x.* = try gpa.alloc(f32, 2 * frames);
            got += 1;
            var at: usize = 0;
            while (at < x.len) {
                const n = @min(q.len, x.len - at);
                try in.readSliceAll(std.mem.sliceAsBytes(q[0..n]));
                for (x.*[at..][0..n], q[0..n]) |*v, s| v.* = @as(f32, @floatFromInt(s)) * (scale / 32767);
                at += n;
            }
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
        var set: Set = undefined;
        var got: usize = 0;
        errdefer for (set.samples[0..got]) |x| gpa.free(x);
        inline for (names, 0..) |n, k| {
            const bytes = try out.readFileAlloc(io, n ++ ".wav", gpa, .unlimited);
            defer gpa.free(bytes);
            var w = try djinn.wav.decode(gpa, bytes);
            if (w.sample_rate != rate or w.channels != 2) {
                w.deinit(gpa);
                return error.BadStems;
            }
            set.samples[k] = w.samples;
            got += 1;
        }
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
        var peak: f32 = 1;
        for (set.samples) |x| for (x) |v| {
            peak = @max(peak, @abs(v));
        };
        var head: [24]u8 = @splat(0);
        @memcpy(head[0..8], magic);
        std.mem.writeInt(u64, head[8..16], set.samples[0].len / 2, .little);
        std.mem.writeInt(u32, head[16..20], @bitCast(peak), .little);
        try out.writeAll(&head);
        var q: [4096]i16 = undefined;
        for (set.samples) |x| {
            var at: usize = 0;
            while (at < x.len) {
                const n = @min(q.len, x.len - at);
                for (q[0..n], x[at..][0..n]) |*s, v| s.* = @intFromFloat(@round(std.math.clamp(v / peak, -1, 1) * 32767));
                try out.writeAll(std.mem.sliceAsBytes(q[0..n]));
                at += n;
            }
        }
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

/// `stereo` at `rate` made into a stem for a track of `frames` frames at
/// `to_rate`.
pub fn fit(gpa: Allocator, io: Io, stereo: []const f32, to_rate: u32, frames: usize) ![]f32 {
    const x = if (to_rate == rate) try gpa.dupe(f32, stereo) else try djinn.resample.resampleStereo(gpa, io, stereo, rate, to_rate);
    return djinn.engine.fitted(gpa, x, 2 * frames) catch |err| {
        gpa.free(x);
        return err;
    };
}

test "stems survive the cache, within 16 bits" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const c: Cache = .{ .dir = tmp.dir, .path = "", .tool = "" };
    var set: Set = undefined;
    for (&set.samples, 0..) |*x, k| {
        x.* = try gpa.alloc(f32, 2 * 10000);
        for (x.*, 0..) |*v, i| v.* = 1.3 * @sin(@as(f32, @floatFromInt(i * (k + 1))) * 0.001);
    }
    defer set.deinit(gpa);
    try c.save(io, 7, set);
    try std.testing.expect(c.has(io, 7));
    var back = (try c.load(gpa, io, 7)).?;
    defer back.deinit(gpa);
    for (set.samples, back.samples) |a, b| for (a, b) |u, v| try std.testing.expectApproxEqAbs(u, v, 1.3 / 32767.0);
    try std.testing.expect(try c.load(gpa, io, 8) == null);
}
