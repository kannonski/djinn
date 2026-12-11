//! rekordbox's collection as File › Export Collection in xml format writes
//! it: each track's file, hot cues, memory cues, loops and beat grid, and
//! the playlists in their folders.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Track = struct {
    path: []const u8,
    /// Hot cues A to H, in seconds.
    hot: [8]?f64 = @splat(null),
    /// The first memory cue.
    cue: ?f64 = null,
    /// The hot loop first in the pads, else the first memory loop.
    loop: ?[2]f64 = null,
    /// The grid's first downbeat.
    bar_one: ?f64 = null,
    loop_num: i32 = std.math.maxInt(i32),
    tempo_seen: bool = false,
};

pub const Playlist = struct { name: []const u8, paths: []const []const u8 };

pub const Collection = struct { tracks: []Track, playlists: []Playlist };

/// Everything in `a`, which the caller frees at once (an arena).
pub fn parse(a: Allocator, xml: []const u8) !Collection {
    if (std.mem.indexOf(u8, xml, "<DJ_PLAYLISTS") == null) return error.NotRekordbox;
    var tracks: std.ArrayList(Track) = .empty;
    var by_id: std.StringHashMapUnmanaged(usize) = .empty;
    var lists: std.ArrayList(Playlist) = .empty;
    // Each open NODE: a folder's name, or the playlist being read.
    const Node = struct { name: []const u8, list: ?struct { by_path: bool, paths: std.ArrayList([]const u8) } };
    var nodes: std.ArrayList(Node) = .empty;
    var where: enum { none, collection, playlists } = .none;
    var current: ?usize = null;
    var pos: usize = 0;
    while (next(xml, &pos)) |t| {
        if (t.close) {
            if (eql(t.name, "COLLECTION") or eql(t.name, "PLAYLISTS")) where = .none;
            if (eql(t.name, "TRACK")) current = null;
            if (eql(t.name, "NODE")) if (nodes.pop()) |n| if (n.list) |l| try lists.append(a, .{ .name = try nameOf(a, nodes.items, n.name), .paths = l.paths.items });
            continue;
        }
        switch (where) {
            .none => {
                if (eql(t.name, "COLLECTION")) where = .collection;
                if (eql(t.name, "PLAYLISTS")) where = .playlists;
            },
            .collection => if (eql(t.name, "TRACK")) {
                const loc = attr(t.attrs, "Location") orelse continue;
                try tracks.append(a, .{ .path = try pathOf(a, loc) });
                if (attr(t.attrs, "TrackID")) |id| try by_id.put(a, try unescape(a, id), tracks.items.len - 1);
                current = if (t.self) null else tracks.items.len - 1;
            } else if (current) |i| {
                const k = &tracks.items[i];
                if (eql(t.name, "TEMPO")) tempo(k, t.attrs) else if (eql(t.name, "POSITION_MARK")) mark(k, t.attrs);
            },
            .playlists => if (eql(t.name, "NODE")) {
                const name = try unescape(a, attr(t.attrs, "Name") orelse "");
                const is_list = eql(attr(t.attrs, "Type") orelse "", "1");
                const n: Node = .{ .name = name, .list = if (is_list) .{ .by_path = eql(attr(t.attrs, "KeyType") orelse "0", "1"), .paths = .empty } else null };
                if (t.self) {
                    if (is_list) try lists.append(a, .{ .name = try nameOf(a, nodes.items, name), .paths = &.{} });
                } else try nodes.append(a, n);
            } else if (eql(t.name, "TRACK") and nodes.items.len > 0) {
                const top = &nodes.items[nodes.items.len - 1];
                const l = &(top.list orelse continue);
                const key = attr(t.attrs, "Key") orelse continue;
                if (l.by_path) {
                    try l.paths.append(a, try pathOf(a, key));
                } else if (by_id.get(try unescape(a, key))) |i| try l.paths.append(a, tracks.items[i].path);
            },
        }
    }
    return .{ .tracks = tracks.items, .playlists = lists.items };
}

/// "Folder / Playlist", the root left out.
fn nameOf(a: Allocator, folders: anytype, name: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (folders) |f| {
        if (f.list != null or eql(f.name, "ROOT")) continue;
        try out.appendSlice(a, f.name);
        try out.appendSlice(a, " / ");
    }
    try out.appendSlice(a, name);
    return out.items;
}

/// The grid's first downbeat: the first TEMPO's beat `Battito` of the bar.
fn tempo(k: *Track, attrs: []const u8) void {
    if (k.tempo_seen) return;
    k.tempo_seen = true;
    const at = num(attr(attrs, "Inizio")) orelse return;
    const bpm = num(attr(attrs, "Bpm")) orelse return;
    if (bpm <= 0) return;
    const metro = attr(attrs, "Metro") orelse "4/4";
    const meter: f64 = std.fmt.parseFloat(f64, metro[0 .. std.mem.indexOfScalar(u8, metro, '/') orelse metro.len]) catch 4;
    const beat = num(attr(attrs, "Battito")) orelse 1;
    if (meter < 1 or beat < 1 or beat > meter) return;
    k.bar_one = at + @mod(meter - beat + 1, meter) * 60 / bpm;
}

/// A hot cue or loop (`Num` 0-7), else a memory cue or loop (-1).
fn mark(k: *Track, attrs: []const u8) void {
    const start = num(attr(attrs, "Start")) orelse return;
    const n: i32 = @intFromFloat(num(attr(attrs, "Num")) orelse -1);
    const end = num(attr(attrs, "End"));
    const is_loop = eql(attr(attrs, "Type") orelse "0", "4") and end != null and end.? > start;
    if (n >= 0 and n < 8) {
        const i: usize = @intCast(n);
        if (k.hot[i] == null) k.hot[i] = start;
    } else if (!is_loop and k.cue == null) k.cue = start;
    // Memory loops after hot ones.
    const rank: i32 = if (n >= 0) n else 1000;
    if (is_loop and rank < k.loop_num) {
        k.loop = .{ start, end.? };
        k.loop_num = rank;
    }
}

fn num(s: ?[]const u8) ?f64 {
    return std.fmt.parseFloat(f64, s orelse return null) catch null;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// A file URL's path: `file://localhost/Users/…`, or `/C:/…` on Windows,
/// its escapes undone.
fn pathOf(a: Allocator, raw: []const u8) ![]const u8 {
    const u = try unescape(a, raw);
    var p = u;
    for ([_][]const u8{ "file://localhost", "file://" }) |pre| if (std.mem.startsWith(u8, p, pre)) {
        p = p[pre.len..];
        break;
    };
    if (p.len > 3 and p[0] == '/' and p[2] == ':') p = p[1..];
    const out = try a.alloc(u8, p.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < p.len) : (i += 1) {
        if (p[i] == '%' and i + 2 < p.len) if (std.fmt.parseInt(u8, p[i + 1 ..][0..2], 16)) |c| {
            out[n] = c;
            n += 1;
            i += 2;
            continue;
        } else |_| {};
        out[n] = p[i];
        n += 1;
    }
    return out[0..n];
}

/// XML's escapes undone.
fn unescape(a: Allocator, s: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, s, '&') == null) return s;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '&') if (std.mem.indexOfScalarPos(u8, s, i, ';')) |end| {
            const e = s[i + 1 .. end];
            const named = [_][2][]const u8{ .{ "amp", "&" }, .{ "lt", "<" }, .{ "gt", ">" }, .{ "quot", "\"" }, .{ "apos", "'" } };
            const got: ?u21 = for (named) |x| {
                if (eql(e, x[0])) break x[1][0];
            } else if (e.len > 1 and e[0] == '#')
                (if (e[1] == 'x' or e[1] == 'X') std.fmt.parseInt(u21, e[2..], 16) else std.fmt.parseInt(u21, e[1..], 10)) catch null
            else
                null;
            if (got) |c| {
                var b: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(c, &b) catch 0;
                try out.appendSlice(a, b[0..n]);
                i = end + 1;
                continue;
            }
        };
        try out.append(a, s[i]);
        i += 1;
    }
    return out.items;
}

const Tag = struct { name: []const u8, attrs: []const u8, close: bool, self: bool };

/// The next element's tag from `pos.*`, comments, declarations and text
/// passed over.
fn next(xml: []const u8, pos: *usize) ?Tag {
    while (std.mem.indexOfScalarPos(u8, xml, pos.*, '<')) |lt| {
        if (std.mem.startsWith(u8, xml[lt..], "<!--")) {
            pos.* = if (std.mem.indexOfPos(u8, xml, lt, "-->")) |e| e + 3 else xml.len;
            continue;
        }
        // Attribute values may hold '>' unescaped: skip quoted runs.
        var i = lt + 1;
        var quote: u8 = 0;
        while (i < xml.len) : (i += 1) {
            const c = xml[i];
            if (quote != 0) {
                if (c == quote) quote = 0;
            } else if (c == '"' or c == '\'') quote = c else if (c == '>') break;
        }
        if (i >= xml.len) return null;
        pos.* = i + 1;
        var body = xml[lt + 1 .. i];
        if (body.len == 0 or body[0] == '?' or body[0] == '!') continue;
        const close = body[0] == '/';
        if (close) body = body[1..];
        const self = body.len > 0 and body[body.len - 1] == '/';
        if (self) body = body[0 .. body.len - 1];
        const end = std.mem.indexOfAny(u8, body, " \t\r\n") orelse body.len;
        return .{ .name = body[0..end], .attrs = body[end..], .close = close, .self = self };
    }
    return null;
}

/// Attribute `key`'s value, its escapes kept.
fn attr(attrs: []const u8, key: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < attrs.len) {
        while (i < attrs.len and std.ascii.isWhitespace(attrs[i])) i += 1;
        const name_start = i;
        while (i < attrs.len and attrs[i] != '=' and !std.ascii.isWhitespace(attrs[i])) i += 1;
        const name = attrs[name_start..i];
        while (i < attrs.len and (attrs[i] == '=' or std.ascii.isWhitespace(attrs[i]))) i += 1;
        if (i >= attrs.len) return null;
        const q = attrs[i];
        if (q != '"' and q != '\'') return null;
        const end = std.mem.indexOfScalarPos(u8, attrs, i + 1, q) orelse return null;
        if (eql(name, key)) return attrs[i + 1 .. end];
        i = end + 1;
    }
    return null;
}

const testing = std.testing;

test "a rekordbox collection: hot cues, the memory cue, a loop, the grid's downbeat, and playlists in folders" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const xml =
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<DJ_PLAYLISTS Version="1.0.0">
        \\  <PRODUCT Name="rekordbox" Version="6.8.5" Company="AlphaTheta"/>
        \\  <COLLECTION Entries="3">
        \\    <TRACK TrackID="11" Name="Don&apos;t Stop" Artist="Rylan &amp; Co" Location="file://localhost/Users/dj/Music/%C3%89t%C3%A9/Don't%20Stop.mp3">
        \\      <TEMPO Inizio="0.120" Bpm="128.00" Metro="4/4" Battito="3"/>
        \\      <TEMPO Inizio="60.120" Bpm="128.00" Metro="4/4" Battito="1"/>
        \\      <POSITION_MARK Name="" Type="0" Start="0.120" Num="-1"/>
        \\      <POSITION_MARK Name="drop" Type="0" Start="45.120" Num="0" Red="40" Green="226" Blue="20"/>
        \\      <POSITION_MARK Name="" Type="4" Start="30.120" End="37.620" Num="-1"/>
        \\      <POSITION_MARK Name="" Type="4" Start="60.120" End="61.995" Num="2"/>
        \\      <POSITION_MARK Name="" Type="0" Start="90.000" Num="-1"/>
        \\    </TRACK>
        \\    <TRACK TrackID="12" Location="file://localhost/C:/Music/b.flac"/>
        \\    <TRACK TrackID="13" Location="file://localhost/Volumes/T7/c%20d.wav"></TRACK>
        \\  </COLLECTION>
        \\  <PLAYLISTS>
        \\    <NODE Type="0" Name="ROOT" Count="2">
        \\      <NODE Name="Gigs &gt; 2024" Type="0" Count="1">
        \\        <NODE Name="Rex" Type="1" KeyType="0" Entries="2"><TRACK Key="13"/><TRACK Key="11"/></NODE>
        \\      </NODE>
        \\      <!-- <NODE Name="gone" Type="1"/> -->
        \\      <NODE Name="By path" Type="1" KeyType="1" Entries="1">
        \\        <TRACK Key="file://localhost/C:/Music/b.flac"/>
        \\      </NODE>
        \\      <NODE Name="Empty" Type="1" KeyType="0" Entries="0"/>
        \\    </NODE>
        \\  </PLAYLISTS>
        \\</DJ_PLAYLISTS>
    ;
    const c = try parse(arena.allocator(), xml);
    try testing.expectEqual(@as(usize, 3), c.tracks.len);
    const t = c.tracks[0];
    try testing.expectEqualStrings("/Users/dj/Music/Été/Don't Stop.mp3", t.path);
    try testing.expectEqual(@as(?f64, 45.12), t.hot[0]);
    try testing.expectEqual(@as(?f64, 60.12), t.hot[2]);
    try testing.expectEqual(@as(?f64, null), t.hot[1]);
    try testing.expectEqual(@as(?f64, 0.12), t.cue);
    // The hot loop before the memory one.
    try testing.expectEqual(@as(?[2]f64, .{ 60.12, 61.995 }), t.loop);
    // Beat 3 at 0.12 s: bar 1 two beats on.
    try testing.expectApproxEqAbs(@as(f64, 0.12 + 2 * 60.0 / 128.0), t.bar_one.?, 1e-9);
    try testing.expectEqualStrings("C:/Music/b.flac", c.tracks[1].path);
    try testing.expectEqualStrings("/Volumes/T7/c d.wav", c.tracks[2].path);
    try testing.expect(c.tracks[2].bar_one == null);

    try testing.expectEqual(@as(usize, 3), c.playlists.len);
    try testing.expectEqualStrings("Gigs > 2024 / Rex", c.playlists[0].name);
    try testing.expectEqual(@as(usize, 2), c.playlists[0].paths.len);
    try testing.expectEqualStrings("/Volumes/T7/c d.wav", c.playlists[0].paths[0]);
    try testing.expectEqualStrings(t.path, c.playlists[0].paths[1]);
    try testing.expectEqualStrings("By path", c.playlists[1].name);
    try testing.expectEqualStrings("C:/Music/b.flac", c.playlists[1].paths[0]);
    try testing.expectEqualStrings("Empty", c.playlists[2].name);
    try testing.expectError(error.NotRekordbox, parse(arena.allocator(), "<html></html>"));
}
