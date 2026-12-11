//! Gigs and crates, lists of library tracks the DJ makes; and the history, a
//! list per night of the tracks a deck played for a minute or more. Kept by
//! path (under the library's folder) in lists.tsv, rewritten whole on each
//! change:
//!
//!   L <tab> id <tab> gig|crate|history <tab> first <tab> last <tab> name
//!   S <tab> id           its tracks' stems are kept (Library.wantStems)
//!   D <tab> id           its servers' tracks are downloaded (Library.wantDownloads)
//!   <tab> path            one line per track, in order
//!
//! first and last: when a history's first and last tracks played (Unix seconds).

const std = @import("std");
const library = @import("library.zig");
const Library = library.Library;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.lists);

pub const Kind = enum { gig, crate, history };

pub const Lists = struct {
    gpa: Allocator,
    io: Io,
    lib: *Library,
    /// null: another djinn keeps them; these are only read.
    path: ?[]u8,
    lock: Io.Mutex = .init,
    items: std.ArrayList(List) = .empty,
    next_id: u32 = 1,
    /// Bumped by any change.
    gen: std.atomic.Value(u64) = .init(1),

    pub const List = struct {
        id: u32,
        kind: Kind,
        name: []u8,
        tracks: std.ArrayList(u32) = .empty,
        first: i64 = 0,
        last: i64 = 0,
        /// Its tracks' stems kept, as they come.
        stems: bool = false,
        /// Its servers' tracks downloaded into the home, as they can be.
        download: bool = false,
    };

    /// A night's history ends after this long without a track played.
    const night_gap = 6 * 3600;
    const max_name = 80;

    pub fn open(gpa: Allocator, io: Io, lib: *Library, cache: []const u8) !*Lists {
        const ls = try gpa.create(Lists);
        errdefer gpa.destroy(ls);
        const p = try std.fs.path.join(gpa, &.{ cache, "lists.tsv" });
        ls.* = .{ .gpa = gpa, .io = io, .lib = lib, .path = p };
        errdefer ls.free();
        const data = Io.Dir.cwd().readFileAlloc(io, p, gpa, .unlimited) catch |err| switch (err) {
            error.FileNotFound => try gpa.alloc(u8, 0),
            else => return err,
        };
        defer gpa.free(data);
        try ls.parse(data);
        ls.wantStems();
        ls.wantDownloads();
        if (!lib.keeps()) {
            gpa.free(p);
            ls.path = null;
        }
        return ls;
    }

    pub fn deinit(ls: *Lists) void {
        ls.free();
        ls.gpa.destroy(ls);
    }

    fn free(ls: *Lists) void {
        for (ls.items.items) |*x| freeList(ls.gpa, x);
        ls.items.deinit(ls.gpa);
        if (ls.path) |p| ls.gpa.free(p);
    }

    fn freeList(gpa: Allocator, x: *List) void {
        gpa.free(x.name);
        x.tracks.deinit(gpa);
    }

    fn parse(ls: *Lists, data: []const u8) !void {
        const gpa = ls.gpa;
        var lost: usize = 0;
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |line| {
            if (line.len < 2) continue;
            if (line[0] == '\t') {
                if (ls.items.items.len == 0) continue;
                const id = ls.lib.lookup(line[1..]) orelse {
                    lost += 1;
                    continue;
                };
                try ls.items.items[ls.items.items.len - 1].tracks.append(gpa, id);
                continue;
            }
            if ((line[0] == 'S' or line[0] == 'D') and line[1] == '\t') {
                const id = std.fmt.parseInt(u32, line[2..], 10) catch continue;
                if (ls.find(id)) |x| if (line[0] == 'S') {
                    x.stems = true;
                } else {
                    x.download = true;
                };
                continue;
            }
            if (line[0] != 'L' or line[1] != '\t') continue;
            var f = std.mem.splitScalar(u8, line[2..], '\t');
            const id = std.fmt.parseInt(u32, f.next() orelse continue, 10) catch continue;
            const kind = std.meta.stringToEnum(Kind, f.next() orelse continue) orelse continue;
            const first = std.fmt.parseInt(i64, f.next() orelse continue, 10) catch continue;
            const last = std.fmt.parseInt(i64, f.next() orelse continue, 10) catch continue;
            try ls.items.append(gpa, .{ .id = id, .kind = kind, .name = try gpa.dupe(u8, f.rest()), .first = first, .last = last });
            ls.next_id = @max(ls.next_id, id + 1);
        }
        if (lost > 0) log.warn("{d} tracks of lists are not in the library", .{lost});
    }

    fn save(ls: *Lists) !void {
        const p = ls.path orelse return error.ReadOnly;
        var out: Io.Writer.Allocating = .init(ls.gpa);
        defer out.deinit();
        const w = &out.writer;
        for (ls.items.items) |x| {
            try w.print("L\t{d}\t{t}\t{d}\t{d}\t{s}\n", .{ x.id, x.kind, x.first, x.last, x.name });
            if (x.stems) try w.print("S\t{d}\n", .{x.id});
            if (x.download) try w.print("D\t{d}\n", .{x.id});
            for (x.tracks.items) |id| try w.print("\t{s}\n", .{ls.lib.keptPath(id)});
        }
        var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
        const tmp = try std.fmt.bufPrint(&tmp_buf, "{s}.tmp", .{p});
        const cwd = Io.Dir.cwd();
        try cwd.writeFile(ls.io, .{ .sub_path = tmp, .data = out.written() });
        try cwd.rename(tmp, cwd, p, ls.io);
    }

    /// Saves, then tells the pages.
    fn changed(ls: *Lists) !void {
        _ = ls.gen.fetchAdd(1, .release);
        ls.wantStems();
        ls.wantDownloads();
        try ls.save();
    }

    /// The tracks of the lists to download, to the library.
    fn wantDownloads(ls: *Lists) void {
        var ids: std.ArrayList(u32) = .empty;
        defer ids.deinit(ls.gpa);
        for (ls.items.items) |x| if (x.download) ids.appendSlice(ls.gpa, x.tracks.items) catch return;
        ls.lib.wantDownloads(ids.items);
    }

    /// The tracks of the lists whose stems are kept, to the library.
    fn wantStems(ls: *Lists) void {
        var ids: std.ArrayList(u32) = .empty;
        defer ids.deinit(ls.gpa);
        for (ls.items.items) |x| if (x.stems) ids.appendSlice(ls.gpa, x.tracks.items) catch return;
        ls.lib.wantStems(ids.items);
    }

    fn find(ls: *Lists, id: u32) ?*List {
        for (ls.items.items) |*x| if (x.id == id) return x;
        return null;
    }

    fn mine(ls: *Lists, id: u32) !*List {
        const x = ls.find(id) orelse return error.NoSuchList;
        if (x.kind == .history) return error.HistoryIsKept;
        return x;
    }

    /// Tabs and line breaks become spaces; at most `max_name` bytes.
    fn cleanName(gpa: Allocator, name: []const u8) ![]u8 {
        const t = std.mem.trim(u8, name, " \t\r\n");
        if (t.len == 0) return error.EmptyName;
        var n = @min(t.len, max_name);
        while (n < t.len and n > 0 and t[n] & 0xc0 == 0x80) n -= 1;
        const out = try gpa.dupe(u8, t[0..n]);
        for (out) |*c| {
            if (c.* == '\t' or c.* == '\n' or c.* == '\r') c.* = ' ';
        }
        return out;
    }

    // ── what pages do ───────────────────────────────────

    /// {"gen", "lists": [{"id", "kind", "name", "n", "first", "stems",
    /// "streams", "down"}, …]}, oldest first; "stems": how many of its
    /// tracks' stems are kept, if they are to be; "streams": how many are
    /// servers'; "down": how many play without a server (a folder's, or
    /// downloaded), if they are to be downloaded.
    pub fn json(ls: *Lists, w: *Io.Writer) !void {
        ls.lock.lockUncancelable(ls.io);
        defer ls.lock.unlock(ls.io);
        var js: std.json.Stringify = .{ .writer = w };
        try js.beginObject();
        try js.objectField("gen");
        try js.write(ls.gen.load(.monotonic));
        try js.objectField("keeps");
        try js.write(ls.path != null);
        try js.objectField("lists");
        try js.beginArray();
        for (ls.items.items) |x| {
            var kept: ?usize = null;
            if (x.stems) {
                kept = 0;
                for (x.tracks.items) |t| kept.? += @intFromBool(ls.lib.stemsKept(t));
            }
            var streams: usize = 0;
            var here: usize = 0;
            for (x.tracks.items) |t| switch (ls.lib.reach(t)) {
                .local => here += 1,
                .downloaded => {
                    streams += 1;
                    here += 1;
                },
                .stream, .off => streams += 1,
            };
            try js.write(.{ .id = x.id, .kind = @tagName(x.kind), .name = x.name, .n = x.tracks.items.len, .first = x.first, .stems = kept, .streams = streams, .down = if (x.download) @as(?usize, here) else null });
        }
        try js.endArray();
        try js.endObject();
    }

    pub fn create(ls: *Lists, kind: Kind, name: []const u8) !u32 {
        if (kind == .history) return error.HistoryIsKept;
        const n = try cleanName(ls.gpa, name);
        errdefer ls.gpa.free(n);
        ls.lock.lockUncancelable(ls.io);
        defer ls.lock.unlock(ls.io);
        if (ls.path == null) return error.ReadOnly;
        const id = ls.next_id;
        try ls.items.append(ls.gpa, .{ .id = id, .kind = kind, .name = n });
        ls.next_id += 1;
        try ls.changed();
        return id;
    }

    pub fn rename(ls: *Lists, id: u32, name: []const u8) !void {
        const n = try cleanName(ls.gpa, name);
        ls.lock.lockUncancelable(ls.io);
        defer ls.lock.unlock(ls.io);
        const x = ls.mine(id) catch |err| {
            ls.gpa.free(n);
            return err;
        };
        ls.gpa.free(x.name);
        x.name = n;
        try ls.changed();
    }

    /// Any list, histories too.
    pub fn remove(ls: *Lists, id: u32) !void {
        ls.lock.lockUncancelable(ls.io);
        defer ls.lock.unlock(ls.io);
        for (ls.items.items, 0..) |*x, i| {
            if (x.id != id) continue;
            freeList(ls.gpa, x);
            _ = ls.items.orderedRemove(i);
            return ls.changed();
        }
        return error.NoSuchList;
    }

    /// Whether the list's tracks' stems are kept, as they come.
    pub fn setStems(ls: *Lists, id: u32, on: bool) !void {
        ls.lock.lockUncancelable(ls.io);
        defer ls.lock.unlock(ls.io);
        const x = try ls.mine(id);
        if (x.stems == on) return;
        x.stems = on;
        try ls.changed();
    }

    /// Whether the list's servers' tracks are downloaded into the home.
    pub fn setDownload(ls: *Lists, id: u32, on: bool) !void {
        ls.lock.lockUncancelable(ls.io);
        defer ls.lock.unlock(ls.io);
        const x = try ls.mine(id);
        if (x.download == on) return;
        x.download = on;
        try ls.changed();
    }

    /// The crate named `name` (as `create` keeps it), if there is one.
    pub fn crateNamed(ls: *Lists, name: []const u8) !?u32 {
        const n = try cleanName(ls.gpa, name);
        defer ls.gpa.free(n);
        ls.lock.lockUncancelable(ls.io);
        defer ls.lock.unlock(ls.io);
        for (ls.items.items) |x| if (x.kind == .crate and std.mem.eql(u8, x.name, n)) return x.id;
        return null;
    }

    /// Adds `track` at the end, unless the list has it already (false).
    pub fn add(ls: *Lists, id: u32, track: u32) !bool {
        if (track >= ls.lib.len()) return error.NoSuchTrack;
        ls.lock.lockUncancelable(ls.io);
        defer ls.lock.unlock(ls.io);
        const x = try ls.mine(id);
        if (std.mem.indexOfScalar(u32, x.tracks.items, track) != null) return false;
        try x.tracks.append(ls.gpa, track);
        try ls.changed();
        return true;
    }

    /// Adds `tracks` at the end, in order, those the list has aside; how
    /// many it took.
    pub fn addAll(ls: *Lists, id: u32, tracks: []const u32) !usize {
        for (tracks) |t| if (t >= ls.lib.len()) return error.NoSuchTrack;
        ls.lock.lockUncancelable(ls.io);
        defer ls.lock.unlock(ls.io);
        const x = try ls.mine(id);
        var n: usize = 0;
        for (tracks) |t| {
            if (std.mem.indexOfScalar(u32, x.tracks.items, t) != null) continue;
            try x.tracks.append(ls.gpa, t);
            n += 1;
        }
        try ls.changed();
        return n;
    }

    /// Takes `track` out of the list, from histories too.
    pub fn drop(ls: *Lists, id: u32, track: u32) !void {
        ls.lock.lockUncancelable(ls.io);
        defer ls.lock.unlock(ls.io);
        const x = ls.find(id) orelse return error.NoSuchList;
        const i = std.mem.lastIndexOfScalar(u32, x.tracks.items, track) orelse return;
        _ = x.tracks.orderedRemove(i);
        try ls.changed();
    }

    /// The list's tracks into `out`, and a key that changes with them; null
    /// if there is no such list.
    pub fn members(ls: *Lists, id: u32, gpa: Allocator, out: *std.ArrayList(u32)) !?u64 {
        ls.lock.lockUncancelable(ls.io);
        defer ls.lock.unlock(ls.io);
        const x = ls.find(id) orelse return null;
        try out.appendSlice(gpa, x.tracks.items);
        return ls.gen.load(.monotonic) << 24 | id;
    }

    /// The list's name and its tracks into `out`, `a`'s; null if there is
    /// no such list.
    pub fn named(ls: *Lists, id: u32, a: Allocator, out: *std.ArrayList(u32)) !?[]u8 {
        ls.lock.lockUncancelable(ls.io);
        defer ls.lock.unlock(ls.io);
        const x = ls.find(id) orelse return null;
        try out.appendSlice(a, x.tracks.items);
        return try a.dupe(u8, x.name);
    }

    /// Appends every track any history holds to `out`.
    pub fn everPlayed(ls: *Lists, gpa: Allocator, out: *std.ArrayList(u32)) !void {
        ls.lock.lockUncancelable(ls.io);
        defer ls.lock.unlock(ls.io);
        for (ls.items.items) |x| if (x.kind == .history) try out.appendSlice(gpa, x.tracks.items);
    }

    /// Appends the tracks of tonight's history to `out` and returns when it
    /// started and last grew: null if nothing played in the last
    /// `night_gap` before `now`.
    pub fn tonight(ls: *Lists, now: i64, gpa: Allocator, out: *std.ArrayList(u32)) !?[2]i64 {
        ls.lock.lockUncancelable(ls.io);
        defer ls.lock.unlock(ls.io);
        var night: ?*const List = null;
        for (ls.items.items) |*x| {
            if (x.kind == .history and (night == null or x.last > night.?.last)) night = x;
        }
        const n = night orelse return null;
        if (now - n.last > night_gap) return null;
        try out.appendSlice(gpa, n.tracks.items);
        return .{ n.first, n.last };
    }

    /// `track` played for a minute at `now`: into tonight's history, which
    /// starts if the last track played long ago.
    pub fn played(ls: *Lists, track: u32, now: i64) void {
        ls.lock.lockUncancelable(ls.io);
        defer ls.lock.unlock(ls.io);
        if (ls.path == null) return;
        var night: ?*List = null;
        for (ls.items.items) |*x| {
            if (x.kind == .history and (night == null or x.last > night.?.last)) night = x;
        }
        if (night == null or now - night.?.last > night_gap) {
            const name = ls.gpa.dupe(u8, "") catch return;
            ls.items.append(ls.gpa, .{ .id = ls.next_id, .kind = .history, .name = name, .first = now }) catch return ls.gpa.free(name);
            ls.next_id += 1;
            night = &ls.items.items[ls.items.items.len - 1];
        }
        night.?.tracks.append(ls.gpa, track) catch return;
        night.?.last = now;
        ls.changed() catch |err| log.warn("history: {t}", .{err});
    }
};

// ── tests ─────────────────────────────────────────────────

const testing = std.testing;

test "gigs and crates keep their tracks (and whether their stems are kept and their servers' tracks downloaded) across restarts; the history makes nights" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "music/a.mp3", "music/b.mp3", "music/c.mp3" }) |f| {
        try tmp.dir.createDirPath(testing.io, "music");
        (try tmp.dir.createFile(testing.io, f, .{})).close(testing.io);
    }
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = buf[0..try tmp.dir.realPath(testing.io, &buf)];
    const root = try std.fs.path.join(testing.allocator, &.{ base, "music" });
    defer testing.allocator.free(root);
    const cache = try std.fs.path.join(testing.allocator, &.{ base, "cache" });
    defer testing.allocator.free(cache);

    const day = 24 * 3600;
    var gig: u32 = undefined;
    {
        const lib = try Library.open(testing.allocator, testing.io, root, cache);
        defer lib.deinit();
        try lib.scan();
        const ls = try Lists.open(testing.allocator, testing.io, lib, cache);
        defer ls.deinit();
        gig = try ls.create(.gig, "  Rex\t19/12 ");
        const crate = try ls.create(.crate, "Warm-up");
        try testing.expect(try ls.add(gig, 2));
        try testing.expect(try ls.add(gig, 0));
        try testing.expect(!try ls.add(gig, 0));
        try ls.setStems(gig, true);
        try ls.setDownload(gig, true);
        try testing.expect(try ls.add(crate, 1));
        try ls.rename(crate, "Bombs");
        try testing.expectError(error.EmptyName, ls.rename(crate, " "));
        try ls.remove(crate);
        try testing.expectError(error.NoSuchList, ls.add(crate, 1));

        ls.played(1, 10 * day);
        ls.played(2, 10 * day + 3600);
        // The next night.
        ls.played(0, 11 * day);
        try testing.expectError(error.HistoryIsKept, ls.add(ls.items.items[1].id, 0));
        try testing.expectError(error.HistoryIsKept, ls.setStems(ls.items.items[1].id, true));
    }
    const lib = try Library.open(testing.allocator, testing.io, root, cache);
    defer lib.deinit();
    const ls = try Lists.open(testing.allocator, testing.io, lib, cache);
    defer ls.deinit();
    try testing.expectEqual(@as(usize, 3), ls.items.items.len);
    try testing.expectEqualStrings("Rex 19/12", ls.items.items[0].name);
    try testing.expect(ls.items.items[0].stems);
    try testing.expectEqualSlices(u32, &.{ 2, 0 }, lib.stems_want.items);
    try testing.expectEqualSlices(u32, &.{ 2, 0 }, lib.down_want.items);
    var got: std.ArrayList(u32) = .empty;
    defer got.deinit(testing.allocator);
    _ = (try ls.members(gig, testing.allocator, &got)).?;
    try testing.expectEqualSlices(u32, &.{ 2, 0 }, got.items);
    try testing.expectEqualSlices(u32, &.{ 1, 2 }, ls.items.items[1].tracks.items);
    try testing.expectEqual(@as(i64, 10 * day), ls.items.items[1].first);
    try testing.expectEqualSlices(u32, &.{0}, ls.items.items[2].tracks.items);
    try ls.drop(gig, 2);
    try testing.expectEqualSlices(u32, &.{0}, ls.items.items[0].tracks.items);
    try testing.expectEqualSlices(u32, &.{0}, lib.stems_want.items);

    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try ls.json(&out.writer);
    try testing.expect(std.mem.indexOf(u8, out.written(), "{\"id\":1,\"kind\":\"gig\",\"name\":\"Rex 19/12\",\"n\":1,\"first\":0,\"stems\":0,\"streams\":0,\"down\":1}") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\"kind\":\"history\",\"name\":\"\",\"n\":2,\"first\":864000,\"stems\":null,\"streams\":0,\"down\":null}") != null);
    try ls.setStems(gig, false);
    try testing.expectEqual(@as(usize, 0), lib.stems_want.items.len);
    const gen = lib.want_gen.load(.monotonic);
    try ls.setDownload(gig, false);
    try testing.expectEqual(@as(usize, 0), lib.down_want.items.len);
    try testing.expect(lib.want_gen.load(.monotonic) != gen);
}
