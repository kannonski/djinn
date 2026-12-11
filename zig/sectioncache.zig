//! Sections for the host: where each track's sections change and what
//! allin1 calls them, found by seyir-sections from its stems once split, and
//! kept on disk under the hash of its audio.

const std = @import("std");
const seyir = @import("seyir");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// As seyir-sections writes them (zig/stems/allin1.zig): Harmonix's, then
/// Raveform's for club tracks.
pub const labels = [_][]const u8{ "start", "end", "intro", "outro", "break", "bridge", "inst", "solo", "verse", "chorus", "breakdown", "buildup", "cooldown", "drop" };

pub const Section = struct {
    /// Seconds.
    start: f32,
    label: []const u8,
    /// How sure of the label (mean of its probability over the section).
    p: f32,
    /// How clear the change is where it starts.
    strength: f32,
};

pub const Cache = struct {
    dir: Io.Dir,
    path: []const u8,
    /// Where the tracks' stems are kept (stemcache.zig).
    stems_path: []const u8,
    /// Gigs' and crates' stems, kept for good: looked in first.
    kept_stems: ?[]const u8 = null,
    /// What starts seyir-sections.
    tool: []const []const u8,

    /// Track `id`'s sections: the DJ's own (`keepMine`) if any, else those
    /// found, if found already.
    pub fn read(c: *const Cache, gpa: Allocator, io: Io, id: u64) !?[]Section {
        var buf: [32]u8 = undefined;
        if (c.dir.readFileAlloc(io, name(&buf, id, ".mine"), gpa, .limited(1 << 20))) |mine| {
            defer gpa.free(mine);
            return try parse(gpa, mine);
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
        const text = c.dir.readFileAlloc(io, name(&buf, id, ".sections"), gpa, .limited(1 << 20)) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer gpa.free(text);
        // Found before club tracks got their own names: found again.
        if (!std.mem.startsWith(u8, text, "# club ")) return null;
        return try parse(gpa, text);
    }

    /// The DJ's sections for track `id`, in place of those found and kept
    /// beside them; null goes back to those found.
    pub fn keepMine(c: *const Cache, io: Io, id: u64, list: ?[]const Section) !void {
        var buf: [32]u8 = undefined;
        const file = name(&buf, id, ".mine");
        const l = list orelse return c.dir.deleteFile(io, file) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
        var f = try c.dir.createFileAtomic(io, file, .{ .replace = true });
        defer f.deinit(io);
        var out: [1024]u8 = undefined;
        var w = f.file.writer(io, &out);
        try w.interface.writeAll("# mine\n");
        for (l) |x| try w.interface.print("{d:.3}\t{s}\t{d:.3}\t{d:.3}\n", .{ x.start, x.label, x.p, x.strength });
        try w.interface.flush();
        try f.replace(io);
    }

    /// Finds track `id`'s sections from its stems and its audio, `mono` at
    /// `rate`, and keeps them.
    pub fn find(c: *const Cache, gpa: Allocator, io: Io, id: u64, mono: []const f32, rate: u32) ![]Section {
        var in_buf: [32]u8 = undefined;
        const in_name = name(&in_buf, id, ".in.wav");
        {
            var f = try c.dir.createFile(io, in_name, .{});
            defer f.close(io);
            var buf: [1 << 16]u8 = undefined;
            var w = f.writer(io, &buf);
            try w.interface.writeAll(&try seyir.wav.headerF32(1, rate, mono.len));
            try w.interface.writeAll(std.mem.sliceAsBytes(mono));
            try w.interface.flush();
        }
        defer c.dir.deleteFile(io, in_name) catch {};
        var out_buf: [32]u8 = undefined;
        var stems_buf: [32]u8 = undefined;
        const in_path = try std.fs.path.join(gpa, &.{ c.path, in_name });
        defer gpa.free(in_path);
        const out_path = try std.fs.path.join(gpa, &.{ c.path, name(&out_buf, id, ".sections") });
        defer gpa.free(out_path);
        const cached = try std.fs.path.join(gpa, &.{ c.stems_path, name(&stems_buf, id, ".stems") });
        defer gpa.free(cached);
        const kept = if (c.kept_stems) |k| try std.fs.path.join(gpa, &.{ k, name(&stems_buf, id, ".stems") }) else null;
        defer if (kept) |k| gpa.free(k);
        const stems = if (kept) |k| if (Io.Dir.cwd().access(io, k, .{})) |_| k else |_| cached else cached;
        const argv = try std.mem.concat(gpa, []const u8, &.{ c.tool, &.{ "--stems", stems, "--out", out_path, in_path } });
        defer gpa.free(argv);
        var child = std.process.spawn(io, .{
            .argv = argv,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .inherit,
        }) catch |err| switch (err) {
            error.FileNotFound => return error.NoSeyirSections,
            else => return err,
        };
        defer child.kill(io);
        const term = try child.wait(io);
        if (!term.success()) return error.SeyirSectionsFailed;
        return try c.read(gpa, io, id) orelse error.SeyirSectionsFailed;
    }
};

/// `label` as kept, if it is one.
pub fn labelOf(label: []const u8) ?[]const u8 {
    for (labels) |l| if (std.mem.eql(u8, l, label)) return l;
    return null;
}

/// A pad: the grid beat of the bar its section starts on, and its name
/// where allin1 is sure of it.
pub const Pad = struct { beat: f64, label: ?[]const u8 = null };

/// The names the page colours (web/src/lib/track.svelte.ts LABEL_INK).
const named = [_][]const u8{ "intro", "verse", "chorus", "inst", "outro", "break", "bridge", "solo", "buildup", "drop", "breakdown", "cooldown" };
/// allin1's big changes only; a name only where it is sure.
const big = 0.1;
const sure = 0.6;

/// Sections as pads, as the page makes them (track.svelte.ts `pads`): bar 1
/// (grid beat `first`), then the big changes, each on the bar nearest it
/// (`bars.near`, seconds to a grid beat), none past the bar the track ends
/// in (`end`); as many as `out` holds, in order.
pub fn pads(list: []const Section, bars: anytype, first: f64, end: f64, out: []Pad) []Pad {
    if (out.len == 0) return out;
    out[0] = .{ .beat = first };
    var n: usize = 1;
    for (list) |x| {
        const is_sure = x.p >= sure and for (named) |l| {
            if (std.mem.eql(u8, l, x.label)) break true;
        } else false;
        const beat = bars.near(x.start);
        if (beat <= first + 1e-6) {
            if (is_sure) out[0].label = x.label;
            continue;
        }
        if (x.strength < big or beat > end + 1e-6 or (std.mem.eql(u8, x.label, "end") and x.p >= sure)) continue;
        if (for (out[0..n]) |y| {
            if (@abs(y.beat - beat) < 1e-6) break true;
        } else false) continue;
        if (n == out.len) break;
        out[n] = .{ .beat = beat, .label = if (is_sure) x.label else null };
        n += 1;
    }
    std.mem.sort(Pad, out[0..n], {}, struct {
        fn lt(_: void, a: Pad, b: Pad) bool {
            return a.beat < b.beat;
        }
    }.lt);
    return out[0..n];
}

/// A line each: start, label, probability, strength, tab apart.
fn parse(gpa: Allocator, text: []const u8) ![]Section {
    var out: std.ArrayList(Section) = .empty;
    errdefer out.deinit(gpa);
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var f = std.mem.splitScalar(u8, line, '\t');
        const start = std.fmt.parseFloat(f32, f.next() orelse continue) catch continue;
        const label = f.next() orelse continue;
        const p = std.fmt.parseFloat(f32, f.next() orelse continue) catch continue;
        const strength = std.fmt.parseFloat(f32, f.next() orelse continue) catch continue;
        const known = for (labels) |l| {
            if (std.mem.eql(u8, l, label)) break l;
        } else continue;
        try out.append(gpa, .{ .start = start, .label = known, .p = p, .strength = strength });
    }
    return out.toOwnedSlice(gpa);
}

fn name(buf: *[32]u8, id: u64, ext: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "{x:0>16}{s}", .{ id, ext }) catch unreachable;
}

test "sections as seyir-sections keeps them" {
    const gpa = std.testing.allocator;
    const s = try parse(gpa, "# club 0.030\n# downbeats 0.48:0.93 2.40:0.10\n0.000\tintro\t0.912\t0.000\n31.250\tverse\t0.705\t0.418\nbad line\n62.5\tdrop\t0.5\t0.2\n70\twobble\t0.5\t0.2\n");
    defer gpa.free(s);
    try std.testing.expectEqual(@as(usize, 3), s.len);
    try std.testing.expectEqualStrings("verse", s[1].label);
    try std.testing.expectEqual(@as(f32, 31.25), s[1].start);
    try std.testing.expectApproxEqAbs(@as(f32, 0.418), s[1].strength, 1e-6);
}

test "sections as pads: bar 1, then the big changes on their nearest bars" {
    // Bars of 4 beats, 2 s each, bar 1 on beat 0; the track ends in the bar at beat 40.
    const Bars = struct {
        pub fn near(_: @This(), secs: f32) f64 {
            return @round(@as(f64, secs) / 2) * 4;
        }
    };
    const list = [_]Section{
        .{ .start = 0.1, .label = "intro", .p = 0.9, .strength = 0 },
        .{ .start = 8.9, .label = "buildup", .p = 0.4, .strength = 0.5 },
        .{ .start = 12.2, .label = "drop", .p = 0.8, .strength = 0.05 },
        .{ .start = 16.1, .label = "drop", .p = 0.8, .strength = 0.3 },
        .{ .start = 16.4, .label = "breakdown", .p = 0.8, .strength = 0.3 },
        .{ .start = 30, .label = "end", .p = 0.9, .strength = 0.9 },
        .{ .start = 19, .label = "outro", .p = 0.9, .strength = 0.9 },
        .{ .start = 23, .label = "outro", .p = 0.9, .strength = 0.9 },
    };
    var out: [8]Pad = undefined;
    const ps = pads(&list, Bars{}, 0, 40, &out);
    try std.testing.expectEqual(@as(usize, 4), ps.len);
    try std.testing.expectEqualStrings("intro", ps[0].label.?);
    try std.testing.expectEqual(@as(f64, 16), ps[1].beat);
    try std.testing.expect(ps[1].label == null);
    try std.testing.expectEqualStrings("drop", ps[2].label.?);
    try std.testing.expectEqual(@as(f64, 32), ps[2].beat);
    try std.testing.expectEqualStrings("outro", ps[3].label.?);
    var two: [2]Pad = undefined;
    try std.testing.expectEqual(@as(usize, 2), pads(&list, Bars{}, 0, 40, &two).len);
}
