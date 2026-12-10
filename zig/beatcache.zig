//! Beats for the host: djinn-beats' beats and downbeats (Beat This!) of each
//! track, kept on disk under the hash of its audio, found with djinn-beats
//! when they are not there. A track takes it about a second on the GPU the
//! first time; without djinn-beats or its weights, the analysis' own beats
//! are used.

const std = @import("std");
const spec = @import("spec.zig");
const Spec = spec.Spec;
const djinn = @import("djinn");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.beats);

pub const Cache = struct {
    dir: Io.Dir,
    /// The directory's path, for djinn-beats.
    path: []const u8,
    /// What starts djinn-beats: as found next to the host or on PATH, or the
    /// host itself and `beats`.
    tool: []const []const u8,
    /// The sections kept (sectioncache.zig): their allin1 downbeats pick a club track's bar 1.
    sections: ?Io.Dir = null,
    /// Unset or allowing: djinn-beats may run as a track loads.
    spec: ?*const Spec = null,

    pub fn source(c: *Cache) djinn.track.BeatSource {
        return .{ .ctx = c, .get = get };
    }

    fn get(ctx: *anyopaque, gpa: Allocator, io: Io, d: djinn.track.Decoded, id: u64) ?djinn.netbeats.NetBeats {
        const c: *Cache = @ptrCast(@alignCast(ctx));
        var n = c.fetch(gpa, io, d, id) catch |err| {
            if (err != error.Canceled and err != error.NotWhilePlaying) log.warn("analysis beats instead: {t}", .{err});
            return null;
        };
        if (c.sections) |dir| n.peaks = peaksOf(gpa, io, dir, id);
        return n;
    }

    fn fetch(c: *Cache, gpa: Allocator, io: Io, d: djinn.track.Decoded, id: u64) !djinn.netbeats.NetBeats {
        var name_buf: [32]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buf, "{x:0>16}.beats", .{id}) catch unreachable;
        if (try djinn.netbeats.read(gpa, io, c.dir, name)) |n| return n;
        if (c.spec) |x| if (!x.mayRun(.light)) return error.NotWhilePlaying;

        // Mono is all djinn-beats uses (Beat This! averages the channels).
        var in_buf: [32]u8 = undefined;
        const in_name = std.fmt.bufPrint(&in_buf, "{x:0>16}.in.wav", .{id}) catch unreachable;
        {
            const ch: usize = @max(d.channels, 1);
            const frames = d.samples.len / ch;
            var f = try c.dir.createFile(io, in_name, .{});
            defer f.close(io);
            var buf: [1 << 16]u8 = undefined;
            var w = f.writer(io, &buf);
            try w.interface.writeAll(&try djinn.wav.headerF32(1, d.sample_rate, frames));
            var block: [4096]f32 = undefined;
            var at: usize = 0;
            while (at < frames) {
                const n = @min(block.len, frames - at);
                for (block[0..n], at..) |*m, k| {
                    var s: f32 = 0;
                    for (d.samples[k * ch ..][0..ch]) |x| s += x;
                    m.* = s / @as(f32, @floatFromInt(ch));
                }
                try w.interface.writeAll(std.mem.sliceAsBytes(block[0..n]));
                at += n;
            }
            try w.interface.flush();
        }
        defer c.dir.deleteFile(io, in_name) catch {};
        const in_path = try std.fs.path.join(gpa, &.{ c.path, in_name });
        defer gpa.free(in_path);
        const out_path = try std.fs.path.join(gpa, &.{ c.path, name });
        defer gpa.free(out_path);
        var threads: spec.ThreadArgs = .{};
        const capped = if (c.spec) |x| x.threadArgs(false, &threads) else &.{};
        const argv = try std.mem.concat(gpa, []const u8, &.{ c.tool, capped, &.{ "--out", out_path, in_path } });
        defer gpa.free(argv);
        var child = std.process.spawn(io, .{
            .argv = argv,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .inherit,
        }) catch |err| switch (err) {
            error.FileNotFound => return error.NoDjinnBeats,
            else => return err,
        };
        defer child.kill(io);
        const term = try child.wait(io);
        if (!term.success()) return error.DjinnBeatsFailed;
        return try djinn.netbeats.read(gpa, io, c.dir, name) orelse error.DjinnBeatsFailed;
    }
};

/// Track `id`'s allin1 downbeats, none till its sections are found.
pub fn peaksOf(gpa: Allocator, io: Io, sections: Io.Dir, id: u64) []djinn.netbeats.Peak {
    var buf: [32]u8 = undefined;
    return djinn.netbeats.readPeaks(gpa, io, sections, std.fmt.bufPrint(&buf, "{x:0>16}.sections", .{id}) catch unreachable) catch |err| {
        log.warn("bar 1 from Beat This alone: {t}", .{err});
        return &.{};
    };
}
