//! Serato DJ crates: `_Serato_/Subcrates/<name>.crate` on each drive the
//! tracks are on, as Serato keeps them: tag, big-endian length, value, the
//! strings UTF-16BE, each track's path relative to its drive's root (the
//! Mac's own drive: `~/Music/_Serato_`, paths from `/`). Serato reads them
//! when it starts. Read back for an import, with the cues and grids Serato
//! keeps in the files' tags (`marksOf`).

const std = @import("std");
const djinn = @import("djinn");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Drive = struct {
    /// Where its `_Serato_` folder is.
    serato: []const u8,
    /// Tracks written; 0: no Serato library there, none written.
    tracks: usize,
};

pub const Error = error{ BadName, CrateExists };

/// The crate `name` with `paths` (absolute, in order), on every drive with
/// a Serato library; none written if one of them has a crate by that name.
/// `volumes`: where drives are mounted ("/Volumes/").
pub fn write(gpa: Allocator, io: Io, home: []const u8, volumes: []const u8, name: []const u8, paths: []const []const u8) !std.ArrayList(Drive) {
    try checkName(name);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var roots: std.ArrayList([]const u8) = .empty;
    var members: std.ArrayList(std.ArrayList([]const u8)) = .empty;
    for (paths) |p| {
        const root = rootOf(p, volumes);
        const j = for (roots.items, 0..) |r, k| {
            if (std.mem.eql(u8, r, root)) break k;
        } else blk: {
            try roots.append(a, root);
            try members.append(a, .empty);
            break :blk roots.items.len - 1;
        };
        try members.items[j].append(a, p[root.len..]);
    }
    const cwd = Io.Dir.cwd();
    const file = try std.fmt.allocPrint(a, "{s}.crate", .{name});
    var out: std.ArrayList(Drive) = .empty;
    errdefer freeDrives(gpa, &out);
    for (roots.items) |r| {
        const dir = if (r.len == 1) try std.fs.path.join(a, &.{ home, "Music", "_Serato_" }) else try std.fs.path.join(a, &.{ r, "_Serato_" });
        const there = if (cwd.access(io, dir, .{})) true else |_| false;
        if (there) {
            const sub = try std.fs.path.join(a, &.{ dir, "Subcrates", file });
            if (cwd.access(io, sub, .{})) return error.CrateExists else |_| {}
        }
        try out.append(gpa, .{ .serato = try gpa.dupe(u8, dir), .tracks = if (there) 1 else 0 });
    }
    for (out.items, members.items) |*d, list| {
        if (d.tracks == 0) continue;
        var body: Io.Writer.Allocating = .init(a);
        try encode(&body.writer, list.items);
        const sub = try std.fs.path.join(a, &.{ d.serato, "Subcrates" });
        var dir = try cwd.createDirPathOpen(io, sub, .{});
        defer dir.close(io);
        const tmp = try std.fmt.allocPrint(a, ".{s}.tmp", .{file});
        try dir.writeFile(io, .{ .sub_path = tmp, .data = body.written() });
        try dir.rename(tmp, dir, file, io);
        d.tracks = list.items.len;
    }
    return out;
}

pub fn freeDrives(gpa: Allocator, list: *std.ArrayList(Drive)) void {
    for (list.items) |d| gpa.free(d.serato);
    list.deinit(gpa);
}

/// `name` as `write` takes it: slashes and colons as dashes, "%%" (which
/// nests crates) as one, no dot first, at most 120 bytes.
pub fn safeName(a: Allocator, name: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (name) |c| {
        const x: u8 = switch (c) {
            '/', '\\', ':' => '-',
            0...31 => ' ',
            else => c,
        };
        if (x == '%' and out.items.len > 0 and out.getLast() == '%') continue;
        try out.append(a, x);
    }
    var s = std.mem.trimStart(u8, std.mem.trim(u8, out.items, " "), ".");
    if (s.len > 120) {
        var end: usize = 120;
        while (end > 0 and s[end] & 0xC0 == 0x80) end -= 1;
        s = std.mem.trim(u8, s[0..end], " ");
    }
    return if (s.len == 0 or !std.unicode.utf8ValidateSlice(s)) "djinn" else s;
}

/// A name Serato can keep as a file: no slash, and no "%%", which nests
/// crates.
fn checkName(name: []const u8) Error!void {
    if (name.len == 0 or name.len > 120 or name[0] == '.' or std.mem.trim(u8, name, " ").len != name.len) return error.BadName;
    if (std.mem.indexOfAny(u8, name, "/\\:\x00") != null or std.mem.indexOf(u8, name, "%%") != null) return error.BadName;
    if (!std.unicode.utf8ValidateSlice(name)) return error.BadName;
}

/// "/Volumes/T7" for a track on that drive, else "/".
fn rootOf(p: []const u8, volumes: []const u8) []const u8 {
    if (!std.mem.startsWith(u8, p, volumes)) return "/";
    const end = std.mem.indexOfScalarPos(u8, p, volumes.len, '/') orelse return "/";
    return p[0..end];
}

/// As a crate Serato writes: its version, its columns, then the tracks.
fn encode(w: *Io.Writer, rel: []const []const u8) !void {
    try field(w, "vrsn", .{ .text = "1.0/Serato ScratchLive Crate" });
    const columns = [_][2][]const u8{ .{ "song", "250" }, .{ "artist", "250" }, .{ "bpm", "30" }, .{ "key", "30" }, .{ "album", "250" }, .{ "length", "250" }, .{ "comment", "250" } };
    for (columns) |c| try field(w, "ovct", .{ .pairs = &.{ .{ "tvcn", c[0] }, .{ "tvcw", c[1] } } });
    for (rel) |p| try field(w, "otrk", .{ .pairs = &.{.{ "ptrk", std.mem.trimStart(u8, p, "/") }} });
}

const Value = union(enum) { text: []const u8, pairs: []const [2][]const u8 };

fn field(w: *Io.Writer, comptime tag: *const [4]u8, v: Value) !void {
    try w.writeAll(tag);
    switch (v) {
        .text => |s| {
            try w.writeInt(u32, @intCast(utf16Len(s)), .big);
            try utf16(w, s);
        },
        .pairs => |ps| {
            var n: usize = 0;
            for (ps) |p| n += 8 + utf16Len(p[1]);
            try w.writeInt(u32, @intCast(n), .big);
            for (ps) |p| {
                try w.writeAll(p[0]);
                try w.writeInt(u32, @intCast(utf16Len(p[1])), .big);
                try utf16(w, p[1]);
            }
        },
    }
}

fn utf16Len(s: []const u8) usize {
    return 2 * (std.unicode.calcUtf16LeLen(s) catch 0);
}

fn utf16(w: *Io.Writer, s: []const u8) !void {
    var it = (std.unicode.Utf8View.init(s) catch return error.WriteFailed).iterator();
    while (it.nextCodepoint()) |c| {
        if (c < 0x10000) {
            try w.writeInt(u16, @intCast(c), .big);
        } else {
            const x = c - 0x10000;
            try w.writeInt(u16, @intCast(0xD800 + (x >> 10)), .big);
            try w.writeInt(u16, @intCast(0xDC00 + (x & 0x3FF)), .big);
        }
    }
}

// ── reading Serato's ────────────────────────────────

/// A Serato library: its `_Serato_` folder, and the root its paths are from.
pub const Place = struct { dir: []const u8, root: []const u8 };

/// The Serato libraries on this Mac's drive and those under `volumes`.
pub fn places(a: Allocator, io: Io, home: []const u8, volumes: []const u8) ![]Place {
    var out: std.ArrayList(Place) = .empty;
    const cwd = Io.Dir.cwd();
    const mine = try std.fs.path.join(a, &.{ home, "Music", "_Serato_" });
    if (cwd.access(io, mine, .{})) |_| try out.append(a, .{ .dir = mine, .root = "/" }) else |_| {}
    var vols = cwd.openDir(io, volumes, .{ .iterate = true }) catch return out.items;
    defer vols.close(io);
    var it = vols.iterate();
    while (it.next(io) catch null) |e| {
        if (e.name.len == 0 or e.name[0] == '.') continue;
        const root = try std.fs.path.join(a, &.{ volumes, e.name });
        const dir = try std.fs.path.join(a, &.{ root, "_Serato_" });
        // The Mac's own drive is in /Volumes too, its library in the home.
        if (cwd.access(io, dir, .{})) |_| try out.append(a, .{ .dir = dir, .root = root }) else |_| {}
    }
    return out.items;
}

pub const Crate = struct { name: []const u8, paths: []const []const u8 };

/// The crates there, "Parent / Child" for a crate inside another, their
/// tracks' paths absolute.
pub fn crates(a: Allocator, io: Io, at: Place) ![]Crate {
    var out: std.ArrayList(Crate) = .empty;
    const sub = try std.fs.path.join(a, &.{ at.dir, "Subcrates" });
    var dir = Io.Dir.cwd().openDir(io, sub, .{ .iterate = true }) catch return out.items;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        if (e.kind != .file or e.name[0] == '.' or !std.mem.endsWith(u8, e.name, ".crate")) continue;
        const bytes = dir.readFileAlloc(io, e.name, a, .limited(64 << 20)) catch continue;
        const base = e.name[0 .. e.name.len - ".crate".len];
        const name = try std.mem.replaceOwned(u8, a, base, "%%", " / ");
        try out.append(a, .{ .name = name, .paths = try absolute(a, at.root, try trackPaths(a, bytes, "ptrk")) });
    }
    std.mem.sortUnstable(Crate, out.items, {}, struct {
        fn lt(_: void, x: Crate, y: Crate) bool {
            return std.mem.order(u8, x.name, y.name) == .lt;
        }
    }.lt);
    return out.items;
}

/// The tracks Serato's database there knows.
pub fn known(a: Allocator, io: Io, at: Place) ![]const []const u8 {
    const db = try std.fs.path.join(a, &.{ at.dir, "database V2" });
    const bytes = Io.Dir.cwd().readFileAlloc(io, db, a, .limited(1 << 30)) catch return &.{};
    return absolute(a, at.root, try trackPaths(a, bytes, "pfil"));
}

fn absolute(a: Allocator, root: []const u8, rel: []const []const u8) ![]const []const u8 {
    const out = try a.alloc([]const u8, rel.len);
    for (out, rel) |*o, r| o.* = try std.fs.path.join(a, &.{ root, std.mem.trimStart(u8, r, "/") });
    return out;
}

/// Each `otrk`'s `inner` field (`ptrk` in a crate, `pfil` in the database).
fn trackPaths(a: Allocator, b: []const u8, comptime inner: *const [4]u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i + 8 <= b.len) {
        const len = std.mem.readInt(u32, b[i + 4 ..][0..4], .big);
        if (len > b.len - i - 8) break;
        const tag = b[i..][0..4];
        const v = b[i + 8 ..][0..len];
        i += 8 + len;
        if (!std.mem.eql(u8, tag, "otrk")) continue;
        var k: usize = 0;
        while (k + 8 <= v.len) {
            const n = std.mem.readInt(u32, v[k + 4 ..][0..4], .big);
            if (n > v.len - k - 8) break;
            if (std.mem.eql(u8, v[k..][0..4], inner)) {
                const u = try a.alloc(u16, n / 2);
                for (u, 0..) |*x, j| x.* = std.mem.readInt(u16, v[k + 8 + 2 * j ..][0..2], .big);
                if (std.unicode.utf16LeToUtf8Alloc(a, u)) |p| try out.append(a, p) else |_| {}
                break;
            }
            k += 8 + n;
        }
    }
    return out.items;
}

/// What Serato's tags say of a track, in seconds.
pub const Marks = struct {
    hot: [8]?f64 = @splat(null),
    loops: [8]?[2]f64 = @splat(null),
    /// The grid's first beat, which Serato counts bars from.
    first_beat: ?f64 = null,
};

pub fn marksOf(gpa: Allocator, t: djinn.tags.Serato) Marks {
    var m: Marks = .{};
    if (t.markers) |b| markers2(gpa, b, &m) catch {};
    m.first_beat = if (t.grid) |b| beatGrid(b) else null;
    if (m.first_beat == null) if (t.tempo) |b| {
        m.first_beat = tempoMap(b);
    };
    return m;
}

/// "Serato Markers2": a version, then base64 of a version and entries, each
/// a name, a big-endian length and its fields. A cue: index, then its place
/// in ms; a loop: index, start and end in ms.
fn markers2(gpa: Allocator, b: []const u8, m: *Marks) !void {
    if (b.len < 2 or b[0] != 1 or b[1] != 1) return;
    const text = b[2 .. std.mem.indexOfScalarPos(u8, b, 2, 0) orelse b.len];
    const raw = try djinn.tags.base64Loose(gpa, text);
    defer gpa.free(raw);
    if (raw.len < 2 or raw[0] != 1 or raw[1] != 1) return;
    var i: usize = 2;
    while (i < raw.len) {
        const end = std.mem.indexOfScalarPos(u8, raw, i, 0) orelse return;
        const name = raw[i..end];
        if (name.len == 0 or end + 5 > raw.len) return;
        const n = std.mem.readInt(u32, raw[end + 1 ..][0..4], .big);
        if (n > raw.len - end - 5) return;
        const v = raw[end + 5 ..][0..n];
        i = end + 5 + n;
        if (std.mem.eql(u8, name, "CUE") and v.len >= 6 and v[1] < 8) {
            m.hot[v[1]] = ms(v[2..6]);
        } else if (std.mem.eql(u8, name, "LOOP") and v.len >= 10 and v[1] < 8) {
            const s = ms(v[2..6]);
            const e = ms(v[6..10]);
            if (e > s) m.loops[v[1]] = .{ s, e };
        }
    }
}

fn ms(b: *const [4]u8) f64 {
    return @as(f64, @floatFromInt(std.mem.readInt(u32, b, .big))) / 1000;
}

/// "Serato BeatGrid": a version, the count, then each marker's place as a
/// big-endian f32 in seconds.
fn beatGrid(b: []const u8) ?f64 {
    if (b.len < 14 or b[0] != 1 or b[1] != 0 or std.mem.readInt(u32, b[2..6], .big) == 0) return null;
    const x: f32 = @bitCast(std.mem.readInt(u32, b[6..10], .big));
    return if (std.math.isFinite(x) and x >= 0) x else null;
}

/// "Serato Tempo Map", Serato DJ 3's: read off its files, only the first
/// marker's place (an f64 after a version and the count).
fn tempoMap(b: []const u8) ?f64 {
    if (b.len < 12 or b[0] != 2 or std.mem.readInt(u24, b[1..4], .big) == 0) return null;
    const x: f64 = @bitCast(std.mem.readInt(u64, b[4..12], .big));
    return if (std.math.isFinite(x) and x >= 0) x else null;
}

const testing = std.testing;

test "a crate on each drive with a Serato library, paths from its root, none over one already there" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = buf[0..try tmp.dir.realPath(io, &buf)];
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home = try std.fs.path.join(a, &.{ base, "home" });
    const vols = try std.fmt.allocPrint(a, "{s}/Volumes/", .{base});
    try tmp.dir.createDirPath(io, "home/Music/_Serato_");
    try tmp.dir.createDirPath(io, "Volumes/T7/_Serato_/Subcrates");
    try tmp.dir.createDirPath(io, "Volumes/Other");
    const t7 = try std.fmt.allocPrint(a, "{s}T7/Music/Été/a.mp3", .{vols});
    const other = try std.fmt.allocPrint(a, "{s}Other/b.mp3", .{vols});
    const mac = try std.fmt.allocPrint(a, "{s}/c.flac", .{home});
    var drives = try write(testing.allocator, io, home, vols, "Warm-up 𝄞", &.{ t7, mac, other });
    defer freeDrives(testing.allocator, &drives);
    try testing.expectEqual(@as(usize, 3), drives.items.len);
    try testing.expectEqual(@as(usize, 1), drives.items[0].tracks);
    try testing.expectEqual(@as(usize, 1), drives.items[1].tracks);
    // No Serato library on that drive: nothing written there.
    try testing.expectEqual(@as(usize, 0), drives.items[2].tracks);

    const on_t7 = try tmp.dir.readFileAlloc(io, "Volumes/T7/_Serato_/Subcrates/Warm-up 𝄞.crate", a, .unlimited);
    try testing.expectEqualStrings("vrsn", on_t7[0..4]);
    const p7 = try trackPaths(a, on_t7, "ptrk");
    try testing.expectEqual(@as(usize, 1), p7.len);
    try testing.expectEqualStrings("Music/Été/a.mp3", p7[0]);
    const on_mac = try tmp.dir.readFileAlloc(io, "home/Music/_Serato_/Subcrates/Warm-up 𝄞.crate", a, .unlimited);
    const pm = try trackPaths(a, on_mac, "ptrk");
    try testing.expectEqualStrings(mac[1..], pm[0]);

    try testing.expectError(error.CrateExists, write(testing.allocator, io, home, vols, "Warm-up 𝄞", &.{mac}));
    try testing.expectError(error.BadName, write(testing.allocator, io, home, vols, "a/b", &.{mac}));
    try testing.expectError(error.BadName, write(testing.allocator, io, home, vols, "a%%b", &.{mac}));
    try testing.expectEqualStrings("Venue 19-12", try safeName(a, "Venue 19/12"));
    try testing.expectEqualStrings("a%b", try safeName(a, " .a%%b "));
    try checkName(try safeName(a, "x: y\\z%%%"));
}

test "crates read back by name, a crate in a crate as Parent / Child, paths absolute" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = buf[0..try tmp.dir.realPath(io, &buf)];
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home = try std.fs.path.join(a, &.{ base, "home" });
    const vols = try std.fmt.allocPrint(a, "{s}/Volumes/", .{base});
    try tmp.dir.createDirPath(io, "home/Music/_Serato_");
    try tmp.dir.createDirPath(io, "Volumes/T7/_Serato_");
    try tmp.dir.createDirPath(io, "Volumes/Other");
    const t7 = try std.fmt.allocPrint(a, "{s}T7/Music/Été/a.mp3", .{vols});
    const mac = try std.fmt.allocPrint(a, "{s}/c.flac", .{home});
    var d1 = try write(testing.allocator, io, home, vols, "Warm-up", &.{ t7, mac });
    freeDrives(testing.allocator, &d1);
    // Serato's own name for a crate in a crate.
    try tmp.dir.copyFile("home/Music/_Serato_/Subcrates/Warm-up.crate", tmp.dir, "home/Music/_Serato_/Subcrates/2024%%Peak.crate", io, .{});

    const ps = try places(a, io, home, vols);
    try testing.expectEqual(@as(usize, 2), ps.len);
    try testing.expectEqualStrings("/", ps[0].root);
    const mine = try crates(a, io, ps[0]);
    try testing.expectEqual(@as(usize, 2), mine.len);
    try testing.expectEqualStrings("2024 / Peak", mine[0].name);
    try testing.expectEqualStrings("Warm-up", mine[1].name);
    try testing.expectEqualStrings(mac, mine[1].paths[0]);
    const on_t7 = try crates(a, io, ps[1]);
    try testing.expectEqualStrings(t7, on_t7[0].paths[0]);
    try testing.expectEqual(@as(usize, 0), (try known(a, io, ps[0])).len);
}

test "Serato's cues, loops and grid: Markers2, BeatGrid, and Serato DJ 3's Tempo Map" {
    const gpa = testing.allocator;
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(gpa);
    try raw.appendSlice(gpa, "\x01\x01COLOR\x00\x00\x00\x00\x04\x00\xff\xff\xff");
    try raw.appendSlice(gpa, "CUE\x00\x00\x00\x00\x0d\x00\x00\x00\x00\x00\x34\x00\xcc\x00\x00\x00\x00\x00");
    try raw.appendSlice(gpa, "CUE\x00\x00\x00\x00\x0d\x00\x02\x00\x00\x0f\x52\x00\x00\x00\xcc\x00\x00\x00");
    try raw.appendSlice(gpa, "LOOP\x00\x00\x00\x00\x15\x00\x01\x00\x00\x07\xd0\x00\x00\x0b\xb8\xff\xff\xff\xff\x00\x00\x00\x00\x00\x00\x00");
    try raw.appendSlice(gpa, "BPMLOCK\x00\x00\x00\x00\x01\x00\x00");
    var enc: [256]u8 = undefined;
    const b64 = std.base64.standard_no_pad.Encoder.encode(&enc, raw.items);
    const frame = try std.fmt.allocPrint(gpa, "\x01\x01{s}\x00\x00", .{b64});
    defer gpa.free(frame);
    // As Serato DJ 3 wrote it, 125.02 BPM from 0.060 s.
    const tempo = "\x02\x00\x00\x01\x3f\xae\xbf\xc6\x74\x5d\x17\x18\x00\x00\x00\x00\x01\x00\x00\x00\x00\x00\x00\x00\x40\x5f\x41\x67\xcd\x3e\xee\x1e\x3f\xd0\x00\x00\x00\x00\x00\x00\x01\x00\x00\x00\x00\x00\x00\x00\x00";
    const m = marksOf(gpa, .{ .markers = frame, .tempo = @constCast(tempo) });
    try testing.expectEqual(@as(?f64, 0.052), m.hot[0]);
    try testing.expectEqual(@as(?f64, null), m.hot[1]);
    try testing.expectEqual(@as(?f64, 3.922), m.hot[2]);
    try testing.expectEqual(@as(?[2]f64, .{ 2, 3 }), m.loops[1]);
    try testing.expectApproxEqAbs(@as(f64, 0.060057), m.first_beat.?, 1e-6);
    // A BeatGrid over the Tempo Map: 2 markers, the first at 0.5 s.
    const grid = "\x01\x00\x00\x00\x00\x02\x3f\x00\x00\x00\x00\x00\x00\x10\x41\x20\x00\x00\x42\xf0\x00\x00\x00";
    try testing.expectEqual(@as(?f64, 0.5), marksOf(gpa, .{ .grid = @constCast(grid), .tempo = @constCast(tempo) }).first_beat);
}
