//! Importing from Serato DJ and rekordbox: their crates and playlists
//! become crates (one of the same name takes the tracks it lacks); their
//! hot cues, cue, a loop and, when asked, their grid's bar 1 go where the
//! track has none in seyir, so an import never moves what was set here.
//! A track is matched by its path, else by its file name when only one
//! track in the library has it.

const std = @import("std");
const seyir = @import("seyir");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Library = @import("library.zig").Library;
const Lists = @import("lists.zig").Lists;
const serato = @import("serato.zig");
const rekordbox = @import("rekordbox.zig");
const Saved = seyir.marks.Saved;

const log = std.log.scoped(.import);

/// A track's marks as the other app keeps them, in seconds.
pub const Found = struct {
    path: []const u8,
    hot: [8]?f64 = @splat(null),
    cue: ?f64 = null,
    loop: ?[2]f64 = null,
    /// The grid's bar 1.
    bar_one: ?f64 = null,
};

pub const Crate = serato.Crate;

pub const Batch = struct { marks: []const Found = &.{}, crates: []const Crate = &.{} };

pub const Report = struct {
    /// Crates made, or added to.
    crates: u32 = 0,
    /// Tracks added to them.
    added: u32 = 0,
    /// Tracks given marks.
    tracks: u32 = 0,
    hot: u32 = 0,
    cues: u32 = 0,
    loops: u32 = 0,
    bar_ones: u32 = 0,
    /// Tracks not in the library.
    missing: u32 = 0,
};

/// What `s` lacks from `f`, into it; whether that was anything.
pub fn merge(s: *Saved, f: Found, grid: bool, r: *Report) bool {
    var any = false;
    for (&s.hot, f.hot) |*h, x| if (h.* == null and x != null) {
        h.* = x;
        r.hot += 1;
        any = true;
    };
    if (s.cue == null and f.cue != null) {
        s.cue = f.cue;
        r.cues += 1;
        any = true;
    }
    if (s.loop_in == null and f.loop != null) {
        s.loop_in = f.loop.?[0];
        s.loop_out = f.loop.?[1];
        r.loops += 1;
        any = true;
    }
    const none = for (s.bar_one) |b| {
        if (b != null) break false;
    } else true;
    if (grid and none and f.bar_one != null) {
        s.bar_one[0] = f.bar_one;
        r.bar_ones += 1;
        any = true;
    }
    return any;
}

/// A deck holding track `id` takes `f` itself (true), so that its marks,
/// saved as they change, keep what came.
pub const Deck = struct {
    ctx: *anyopaque,
    take: *const fn (ctx: *anyopaque, id: u64, f: Found, grid: bool, r: *Report) bool,
};

pub const Target = struct {
    gpa: Allocator,
    io: Io,
    lib: *Library,
    lists: ?*Lists,
    marks: ?Io.Dir,
    deck: ?Deck = null,
};

/// Library tracks by path, else by a file name only one of them has.
const Matcher = struct {
    a: Allocator,
    lib: *Library,
    names: ?std.StringHashMapUnmanaged(?u32) = null,

    fn match(m: *Matcher, p: []const u8) !?u32 {
        if (m.lib.lookup(p)) |id| return if (Library.isStream(m.lib.path(id))) null else id;
        if (m.names == null) {
            var names: std.StringHashMapUnmanaged(?u32) = .empty;
            const n = m.lib.len();
            for (0..n) |i| {
                const id: u32 = @intCast(i);
                const q = m.lib.path(id);
                if (Library.isStream(q)) continue;
                const g = try names.getOrPut(m.a, std.fs.path.basename(q));
                g.value_ptr.* = if (g.found_existing) null else id;
            }
            m.names = names;
        }
        return (m.names.?.get(baseName(p)) orelse return null) orelse null;
    }
};

/// The file name of a path from Windows too.
fn baseName(p: []const u8) []const u8 {
    const i = std.mem.lastIndexOfAny(u8, p, "/\\") orelse return p;
    return p[i + 1 ..];
}

pub fn apply(t: Target, b: Batch, grid: bool) !Report {
    var arena: std.heap.ArenaAllocator = .init(t.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var m: Matcher = .{ .a = a, .lib = t.lib };
    var r: Report = .{};
    var missing: std.StringHashMapUnmanaged(void) = .empty;
    for (b.marks) |f| {
        const id = try m.match(f.path) orelse {
            try missing.put(a, f.path, {});
            continue;
        };
        const dir = t.marks orelse continue;
        var h = t.lib.hashOf(id);
        if (h == 0) h = seyir.tags.audioHash(t.io, t.lib.path(id)) catch continue;
        const before = r;
        if (t.deck) |d| if (d.take(d.ctx, h, f, grid, &r)) {
            if (!std.meta.eql(before, r)) r.tracks += 1;
            continue;
        };
        var s = seyir.marks.load(t.gpa, t.io, dir, h) orelse Saved{};
        if (!merge(&s, f, grid, &r)) continue;
        seyir.marks.save(t.io, dir, h, s) catch |err| {
            log.warn("{s}: marks not kept: {t}", .{ t.lib.path(id), err });
            r = before;
            continue;
        };
        r.tracks += 1;
    }
    if (t.lists) |ls| for (b.crates) |c| {
        var ids: std.ArrayList(u32) = .empty;
        for (c.paths) |p| if (try m.match(p)) |id| try ids.append(a, id) else try missing.put(a, p, {});
        if (ids.items.len == 0) continue;
        const list = try ls.crateNamed(c.name) orelse try ls.create(.crate, c.name);
        r.added += @intCast(try ls.addAll(list, ids.items));
        r.crates += 1;
    };
    r.missing = missing.count();
    return r;
}

/// The Serato libraries found: their crates, and the marks in the tags of
/// the tracks they know that the library has.
pub fn fromSerato(a: Allocator, io: Io, lib: *Library, at: []const serato.Place) !Batch {
    var m: Matcher = .{ .a = a, .lib = lib };
    var marks: std.ArrayList(Found) = .empty;
    var crates: std.ArrayList(Crate) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (at) |p| {
        const cs = try serato.crates(a, io, p);
        try crates.appendSlice(a, cs);
        for (try serato.known(a, io, p)) |path| try seen.put(a, path, {});
        for (cs) |c| for (c.paths) |path| try seen.put(a, path, {});
    }
    var it = seen.keyIterator();
    while (it.next()) |path| {
        const id = try m.match(path.*) orelse {
            try marks.append(a, .{ .path = path.* });
            continue;
        };
        var tags = seyir.tags.serato(a, io, lib.path(id)) catch continue;
        defer tags.deinit(a);
        const s = serato.marksOf(a, tags);
        var f: Found = .{ .path = path.*, .hot = s.hot, .bar_one = s.first_beat };
        for (s.loops) |l| if (l) |x| {
            f.loop = x;
            break;
        };
        try marks.append(a, f);
    }
    return .{ .marks = marks.items, .crates = crates.items };
}

/// rekordbox.xml's tracks and playlists.
pub fn fromRekordbox(a: Allocator, xml: []const u8) !Batch {
    const c = try rekordbox.parse(a, xml);
    const marks = try a.alloc(Found, c.tracks.len);
    for (marks, c.tracks) |*f, t| f.* = .{ .path = t.path, .hot = t.hot, .cue = t.cue, .loop = t.loop, .bar_one = t.bar_one };
    const crates = try a.alloc(Crate, c.playlists.len);
    for (crates, c.playlists) |*x, p| x.* = .{ .name = p.name, .paths = p.paths };
    return .{ .marks = marks, .crates = crates };
}

const testing = std.testing;

test "an import fills what seyir lacks, matches by file name when the path moved, and adds to a crate of the same name" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "music/x");
    try tmp.dir.createDirPath(io, "marks");
    for ([_][]const u8{ "music/a.mp3", "music/x/b.mp3", "music/c.mp3", "music/x/c.mp3" }, 0..) |f, i| {
        var body: [256]u8 = @splat(0x90);
        body[0] = 0xff;
        body[3] = @intCast(i);
        try tmp.dir.writeFile(io, .{ .sub_path = f, .data = &body });
    }
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = buf[0..try tmp.dir.realPath(io, &buf)];
    const root = try std.fs.path.join(gpa, &.{ base, "music" });
    defer gpa.free(root);
    const cache = try std.fs.path.join(gpa, &.{ base, "cache" });
    defer gpa.free(cache);
    const lib = try Library.open(gpa, io, root, cache);
    defer lib.deinit();
    try lib.scan();
    const ls = try Lists.open(gpa, io, lib, cache);
    defer ls.deinit();
    var marks_dir = try tmp.dir.openDir(io, "marks", .{});
    defer marks_dir.close(io);

    const a_path = try std.fs.path.join(gpa, &.{ root, "a.mp3" });
    defer gpa.free(a_path);
    const a_id = lib.lookup(a_path).?;
    const a_hash = try seyir.tags.audioHash(io, a_path);
    // Set here already: hot cue 1 and the loop stay.
    var mine: Saved = .{};
    mine.hot[1] = 9;
    mine.loop_in = 1;
    mine.loop_out = 2;
    try seyir.marks.save(io, marks_dir, a_hash, mine);
    const old = try ls.create(.crate, "Warm-up");
    _ = try ls.add(old, a_id);

    var hot: [8]?f64 = @splat(null);
    hot[0] = 3;
    hot[1] = 4;
    const batch: Batch = .{
        .marks = &.{
            .{ .path = a_path, .hot = hot, .cue = 0.5, .loop = .{ 30, 32 }, .bar_one = 0.12 },
            // Moved: found by its file name, the only b.mp3.
            .{ .path = "/Users/dj/Music/b.mp3", .cue = 1 },
            // Two c.mp3 here: which one cannot be told.
            .{ .path = "/Users/dj/Music/c.mp3", .cue = 1 },
            .{ .path = "/Users/dj/Music/gone.mp3", .cue = 1 },
        },
        .crates = &.{
            .{ .name = "Warm-up", .paths = &.{ "/Users/dj/Music/b.mp3", a_path } },
            .{ .name = "Gone", .paths = &.{"/Users/dj/Music/gone.mp3"} },
        },
    };
    const t: Target = .{ .gpa = gpa, .io = io, .lib = lib, .lists = ls, .marks = marks_dir };
    const r = try apply(t, batch, false);
    try testing.expectEqual(Report{ .crates = 1, .added = 1, .tracks = 2, .hot = 1, .cues = 2, .loops = 0, .bar_ones = 0, .missing = 2 }, r);
    const got = seyir.marks.load(gpa, io, marks_dir, a_hash).?;
    try testing.expectEqual(@as(?f64, 3), got.hot[0]);
    try testing.expectEqual(@as(?f64, 9), got.hot[1]);
    try testing.expectEqual(@as(?f64, 0.5), got.cue);
    try testing.expectEqual(@as(?f64, 1), got.loop_in);
    try testing.expectEqual(@as(?f64, null), got.bar_one[0]);
    var ids: std.ArrayList(u32) = .empty;
    defer ids.deinit(gpa);
    const name = (try ls.named(old, gpa, &ids)).?;
    defer gpa.free(name);
    try testing.expectEqual(@as(usize, 2), ids.items.len);
    try testing.expectEqual(a_id, ids.items[0]);
    try testing.expectEqual(@as(?u32, null), try ls.crateNamed("Gone"));

    // Again, the grid asked for: only bar 1 is new.
    const r2 = try apply(t, batch, true);
    try testing.expectEqual(Report{ .crates = 1, .added = 0, .tracks = 1, .bar_ones = 1, .missing = 2 }, r2);
    try testing.expectEqual(@as(?f64, 0.12), seyir.marks.load(gpa, io, marks_dir, a_hash).?.bar_one[0]);
}
