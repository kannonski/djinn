//! Title, artist, album, label and year from an audio file's tags: ID3v2
//! (then ID3v1) in MP3, and in WAV and AIFF chunks; Vorbis comments in FLAC;
//! iTunes atoms in MP4. Only the frames wanted are read: cover art stays on
//! disk.

const std = @import("std");
const Io = std.Io;

pub const Tags = struct {
    title: []const u8 = "",
    artist: []const u8 = "",
    album: []const u8 = "",
    label: []const u8 = "",
    /// The original release's when the tags tell it apart; 0 unknown.
    year: u16 = 0,
    /// Holds the strings.
    buf: [1024]u8 = undefined,
    used: usize = 0,

    fn put(t: *Tags, field: *[]const u8, utf8: []const u8) void {
        if (field.len > 0) return;
        const s = std.mem.trim(u8, utf8, " \t\r\n\x00");
        const n = @min(s.len, t.buf.len - t.used, 200);
        if (n == 0) return;
        @memcpy(t.buf[t.used..][0..n], s[0..n]);
        for (t.buf[t.used..][0..n]) |*c| if (c.* == '\t' or c.* == '\n' or c.* == '\r') {
            c.* = ' ';
        };
        field.* = t.buf[t.used..][0..n];
        t.used += n;
    }

    fn putYear(t: *Tags, s: []const u8, original: bool) void {
        if (t.year != 0 and !original) return;
        if (s.len < 4) return;
        const y = std.fmt.parseInt(u16, s[0..4], 10) catch return;
        if (y >= 1900 and y <= 2200) t.year = y;
    }

    pub fn empty(t: *const Tags) bool {
        return t.title.len == 0 and t.artist.len == 0 and t.album.len == 0 and t.label.len == 0 and t.year == 0;
    }
};

/// Into `t`, whose strings then point into it.
pub fn read(io: Io, path: []const u8, t: *Tags) !void {
    t.* = .{};
    const f = try Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    var r: Reader = .{ .io = io, .f = f, .len = try f.length(io) };
    var head: [12]u8 = undefined;
    const n = try r.at(0, &head);
    if (n < 12) return;
    if (std.mem.eql(u8, head[0..3], "ID3")) {
        try id3v2(&r, 0, t);
    } else if (std.mem.eql(u8, head[0..4], "fLaC")) {
        try flac(&r, t);
    } else if (std.mem.eql(u8, head[4..8], "ftyp")) {
        try mp4(&r, 0, r.len, t, 0);
    } else if (std.mem.eql(u8, head[0..4], "RIFF") or std.mem.eql(u8, head[0..4], "FORM")) {
        try chunks(&r, t, head[0] == 'F');
    }
    if (t.title.len == 0 or t.artist.len == 0) try id3v1(&r, t);
}

/// The file's audio, its tags left out, hashed: the same after a retag, a
/// rename or a copy. Its length, and 16 KB at its start, middle and end.
pub fn audioHash(io: Io, path: []const u8) !u64 {
    const f = try Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    var r: Reader = .{ .io = io, .f = f, .len = try f.length(io) };
    const a = try audio(&r);
    const n = a.end - a.start;
    var h = std.hash.XxHash3.init(n);
    var buf: [16 << 10]u8 = undefined;
    for ([_]u64{ 0, (n / 2) -| (buf.len / 2), n -| buf.len }) |off| {
        const got = try r.at(a.start + off, buf[0..@intCast(@min(buf.len, n - @min(off, n)))]);
        h.update(buf[0..got]);
    }
    return h.final();
}

const Span = struct { start: u64, end: u64 };

fn audio(r: *Reader) !Span {
    var s: Span = .{ .start = 0, .end = r.len };
    var h: [12]u8 = undefined;
    // ID3v2 tags first (FLAC and MP3), one after another at times.
    for (0..4) |_| {
        if (try r.at(s.start, h[0..10]) < 10 or !std.mem.eql(u8, h[0..3], "ID3")) break;
        s.start += 10 + syncsafe(h[6..10]) + @as(u64, if (h[5] & 0x10 != 0) 10 else 0);
    }
    if (try r.at(s.start, &h) == 12) {
        if (std.mem.eql(u8, h[0..4], "fLaC")) return flacAudio(r, s);
        if (std.mem.eql(u8, h[4..8], "ftyp")) return mp4Audio(r, s);
        if (std.mem.eql(u8, h[0..4], "RIFF") or std.mem.eql(u8, h[0..4], "FORM")) return chunkAudio(r, s, h[0] == 'F');
    }
    // MP3, AAC, Ogg: ID3v1 and APE tags last.
    var t: [32]u8 = undefined;
    if (s.end >= s.start + 128 and try r.at(s.end - 128, t[0..3]) == 3 and std.mem.eql(u8, t[0..3], "TAG")) s.end -= 128;
    if (s.end >= s.start + 32 and try r.at(s.end - 32, &t) == 32 and std.mem.eql(u8, t[0..8], "APETAGEX")) {
        const size: u64 = std.mem.readInt(u32, t[12..16], .little) + @as(u64, if (t[23] & 0x80 != 0) 32 else 0);
        s.end -|= size;
    }
    if (s.end < s.start) s.end = s.start;
    return s;
}

/// Past the metadata blocks.
fn flacAudio(r: *Reader, whole: Span) !Span {
    var p = whole.start + 4;
    while (true) {
        var h: [4]u8 = undefined;
        if (try r.at(p, &h) < 4) return whole;
        p += 4 + (@as(u32, h[1]) << 16 | @as(u32, h[2]) << 8 | h[3]);
        if (h[0] & 0x80 != 0) return .{ .start = @min(p, whole.end), .end = whole.end };
    }
}

/// The first top-level mdat box.
fn mp4Audio(r: *Reader, whole: Span) !Span {
    var p = whole.start;
    while (p + 8 <= whole.end) {
        var h: [16]u8 = undefined;
        if (try r.at(p, h[0..8]) < 8) break;
        var size: u64 = std.mem.readInt(u32, h[0..4], .big);
        var hl: u64 = 8;
        if (size == 1) {
            if (try r.at(p + 8, h[8..16]) < 8) break;
            size = std.mem.readInt(u64, h[8..16], .big);
            hl = 16;
        } else if (size == 0) size = whole.end - p;
        if (size < hl) break;
        if (std.mem.eql(u8, h[4..8], "mdat")) return .{ .start = p + hl, .end = @min(p + size, whole.end) };
        p += size;
    }
    return whole;
}

/// WAV's data chunk, AIFF's SSND.
fn chunkAudio(r: *Reader, whole: Span, big: bool) !Span {
    var p = whole.start + 12;
    while (p + 8 <= whole.end) {
        var h: [8]u8 = undefined;
        if (try r.at(p, &h) < 8) break;
        const size = std.mem.readInt(u32, h[4..8], if (big) .big else .little);
        if (std.mem.eql(u8, h[0..4], if (big) "SSND" else "data")) return .{ .start = p + 8, .end = @min(p + 8 + size, whole.end) };
        p += 8 + size + (size & 1);
    }
    return whole;
}

const Reader = struct {
    io: Io,
    f: Io.File,
    len: u64,

    fn at(r: *Reader, pos: u64, buf: []u8) !usize {
        if (pos >= r.len) return 0;
        return r.f.readPositionalAll(r.io, buf[0..@intCast(@min(buf.len, r.len - pos))], pos);
    }
};

// ── ID3 ─────────────────────────────────────────────

fn syncsafe(b: []const u8) u32 {
    return @as(u32, b[0] & 0x7f) << 21 | @as(u32, b[1] & 0x7f) << 14 | @as(u32, b[2] & 0x7f) << 7 | (b[3] & 0x7f);
}

/// The ID3v2 tag at `pos`.
fn id3v2(r: *Reader, pos: u64, t: *Tags) !void {
    var h: [10]u8 = undefined;
    if (try r.at(pos, &h) < 10 or !std.mem.eql(u8, h[0..3], "ID3")) return;
    const ver = h[3];
    if (ver < 2 or ver > 4) return;
    const size = syncsafe(h[6..10]);
    var p = pos + 10;
    // An extended header goes first.
    if (h[5] & 0x40 != 0 and ver >= 3) {
        var e: [4]u8 = undefined;
        if (try r.at(p, &e) < 4) return;
        p += if (ver == 4) syncsafe(&e) else std.mem.readInt(u32, &e, .big) + 4;
    }
    const end = pos + 10 + size;
    const idn: usize = if (ver == 2) 3 else 4;
    const hn: usize = if (ver == 2) 6 else 10;
    var buf: [512]u8 = undefined;
    while (p + hn <= end) {
        var fh: [10]u8 = undefined;
        if (try r.at(p, fh[0..hn]) < hn) return;
        if (fh[0] == 0) return;
        const id = fh[0..idn];
        const len: u64 = switch (ver) {
            2 => @as(u32, fh[3]) << 16 | @as(u32, fh[4]) << 8 | fh[5],
            3 => std.mem.readInt(u32, fh[4..8], .big),
            else => syncsafe(fh[4..8]),
        };
        const body = p + hn;
        p = body + len;
        if (len == 0 or p > end) continue;
        const want: ?enum { title, artist, album, label, year, original, txxx } = blk: {
            const pairs = .{
                .{ "TIT2", "TT2", .title },  .{ "TPE1", "TP1", .artist }, .{ "TALB", "TAL", .album },
                .{ "TPUB", "TPB", .label },  .{ "TDRC", "TYE", .year },   .{ "TYER", "TYE", .year },
                .{ "TDOR", "TOR", .original }, .{ "TORY", "TOR", .original }, .{ "TXXX", "TXX", .txxx },
            };
            inline for (pairs) |x| if (std.mem.eql(u8, id, if (ver == 2) x[1] else x[0])) break :blk x[2];
            break :blk null;
        };
        const w = want orelse continue;
        const n = try r.at(body, buf[0..@intCast(@min(len, buf.len))]);
        if (n < 2) continue;
        var out: [512]u8 = undefined;
        if (w == .txxx) {
            // A description, then the value, each in the frame's encoding.
            const enc = buf[0];
            const desc_end = terminator(buf[1..n], enc) orelse continue;
            const desc = text(buf[1..][0..desc_end], enc, &out);
            const is_label = std.ascii.eqlIgnoreCase(desc, "LABEL") or std.ascii.eqlIgnoreCase(desc, "PUBLISHER") or std.ascii.eqlIgnoreCase(desc, "ORGANIZATION");
            const is_year = std.ascii.eqlIgnoreCase(desc, "ORIGINALYEAR") or std.ascii.eqlIgnoreCase(desc, "ORIGINALDATE");
            if (!is_label and !is_year) continue;
            const skip = desc_end + @as(usize, if (enc == 1 or enc == 2) 2 else 1);
            if (1 + skip >= n) continue;
            var out2: [512]u8 = undefined;
            const v = first(text(buf[1 + skip .. n], enc, &out2));
            if (is_label) t.put(&t.label, v) else t.putYear(v, true);
            continue;
        }
        const v = first(text(buf[1..n], buf[0], &out));
        switch (w) {
            .title => t.put(&t.title, v),
            .artist => t.put(&t.artist, v),
            .album => t.put(&t.album, v),
            .label => t.put(&t.label, v),
            .year => t.putYear(v, false),
            .original => t.putYear(v, true),
            .txxx => unreachable,
        }
    }
}

/// The first of several NUL-separated values.
fn first(s: []const u8) []const u8 {
    return s[0 .. std.mem.indexOfScalar(u8, s, 0) orelse s.len];
}

/// Where the first string in `b`, encoded `enc`, ends.
fn terminator(b: []const u8, enc: u8) ?usize {
    if (enc == 1 or enc == 2) {
        var i: usize = 0;
        while (i + 1 < b.len) : (i += 2) if (b[i] == 0 and b[i + 1] == 0) return i;
        return null;
    }
    return std.mem.indexOfScalar(u8, b, 0);
}

/// ID3 text in `enc` (0 Latin-1, 1 UTF-16 with BOM, 2 UTF-16BE, 3 UTF-8) as UTF-8.
fn text(b: []const u8, enc: u8, out: []u8) []const u8 {
    switch (enc) {
        3 => return b,
        0 => {
            var n: usize = 0;
            for (b) |c| {
                if (n + 2 > out.len) break;
                n += std.unicode.utf8Encode(c, out[n..]) catch break;
            }
            return out[0..n];
        },
        1, 2 => {
            var s = b;
            var big = enc == 2;
            if (s.len >= 2 and s[0] == 0xff and s[1] == 0xfe) {
                big = false;
                s = s[2..];
            } else if (s.len >= 2 and s[0] == 0xfe and s[1] == 0xff) {
                big = true;
                s = s[2..];
            }
            var n: usize = 0;
            var i: usize = 0;
            while (i + 1 < s.len) : (i += 2) {
                var u: u21 = if (big) @as(u21, s[i]) << 8 | s[i + 1] else @as(u21, s[i + 1]) << 8 | s[i];
                if (u >= 0xd800 and u < 0xdc00 and i + 3 < s.len) {
                    const lo: u21 = if (big) @as(u21, s[i + 2]) << 8 | s[i + 3] else @as(u21, s[i + 3]) << 8 | s[i + 2];
                    u = 0x10000 + ((u - 0xd800) << 10) + (lo -% 0xdc00);
                    i += 2;
                }
                if (u >= 0xd800 and u < 0xe000) u = 0xfffd;
                if (n + 4 > out.len) break;
                n += std.unicode.utf8Encode(u, out[n..]) catch break;
            }
            return out[0..n];
        },
        else => return "",
    }
}

fn id3v1(r: *Reader, t: *Tags) !void {
    if (r.len < 128) return;
    var b: [128]u8 = undefined;
    if (try r.at(r.len - 128, &b) < 128 or !std.mem.eql(u8, b[0..3], "TAG")) return;
    var out: [128]u8 = undefined;
    t.put(&t.title, first(text(b[3..33], 0, &out)));
    t.put(&t.artist, first(text(b[33..63], 0, &out)));
    t.put(&t.album, first(text(b[63..93], 0, &out)));
    t.putYear(b[93..97], false);
}

// ── FLAC ────────────────────────────────────────────

fn flac(r: *Reader, t: *Tags) !void {
    var p: u64 = 4;
    while (true) {
        var h: [4]u8 = undefined;
        if (try r.at(p, &h) < 4) return;
        const len = @as(u32, h[1]) << 16 | @as(u32, h[2]) << 8 | h[3];
        if (h[0] & 0x7f == 4) return vorbis(r, p + 4, len, t);
        if (h[0] & 0x80 != 0) return;
        p += 4 + len;
    }
}

/// A Vorbis comment block at `pos`.
fn vorbis(r: *Reader, pos: u64, len: u32, t: *Tags) !void {
    const end = pos + len;
    var w: [4]u8 = undefined;
    if (try r.at(pos, &w) < 4) return;
    var p = pos + 4 + std.mem.readInt(u32, &w, .little);
    if (try r.at(p, &w) < 4) return;
    var count = std.mem.readInt(u32, &w, .little);
    p += 4;
    var buf: [512]u8 = undefined;
    while (count > 0 and p + 4 <= end) : (count -= 1) {
        if (try r.at(p, &w) < 4) return;
        const n = std.mem.readInt(u32, &w, .little);
        const got = try r.at(p + 4, buf[0..@min(n, buf.len)]);
        p += 4 + n;
        const c = buf[0..got];
        const eq = std.mem.indexOfScalar(u8, c, '=') orelse continue;
        const k = c[0..eq];
        const v = c[eq + 1 ..];
        if (std.ascii.eqlIgnoreCase(k, "TITLE")) t.put(&t.title, v) else if (std.ascii.eqlIgnoreCase(k, "ARTIST")) t.put(&t.artist, v) else if (std.ascii.eqlIgnoreCase(k, "ALBUM")) t.put(&t.album, v) else if (std.ascii.eqlIgnoreCase(k, "LABEL") or std.ascii.eqlIgnoreCase(k, "ORGANIZATION") or std.ascii.eqlIgnoreCase(k, "PUBLISHER")) t.put(&t.label, v) else if (std.ascii.eqlIgnoreCase(k, "DATE") or std.ascii.eqlIgnoreCase(k, "YEAR")) t.putYear(v, false) else if (std.ascii.eqlIgnoreCase(k, "ORIGINALDATE") or std.ascii.eqlIgnoreCase(k, "ORIGINALYEAR")) t.putYear(v, true);
    }
}

// ── MP4 ─────────────────────────────────────────────

/// The atoms between `pos` and `end`, into moov/udta/meta/ilst.
fn mp4(r: *Reader, pos: u64, end: u64, t: *Tags, depth: u8) !void {
    if (depth > 6) return;
    var p = pos;
    while (p + 8 <= end) {
        var h: [16]u8 = undefined;
        if (try r.at(p, h[0..8]) < 8) return;
        var size: u64 = std.mem.readInt(u32, h[0..4], .big);
        var hl: u64 = 8;
        if (size == 1) {
            if (try r.at(p + 8, h[8..16]) < 8) return;
            size = std.mem.readInt(u64, h[8..16], .big);
            hl = 16;
        } else if (size == 0) size = end - p;
        if (size < hl or p + size > end) return;
        const kind = h[4..8];
        const body = p + hl;
        const stop = p + size;
        if (std.mem.eql(u8, kind, "moov") or std.mem.eql(u8, kind, "udta") or std.mem.eql(u8, kind, "ilst")) {
            try mp4(r, body, stop, t, depth + 1);
        } else if (std.mem.eql(u8, kind, "meta")) {
            // A full box: version and flags first.
            try mp4(r, body + 4, stop, t, depth + 1);
        } else if (depth >= 3) {
            try ilstItem(r, kind, body, stop, t);
        }
        p = stop;
    }
}

fn ilstItem(r: *Reader, kind: []const u8, pos: u64, end: u64, t: *Tags) !void {
    var name: [64]u8 = undefined;
    var name_len: usize = 0;
    var p = pos;
    while (p + 8 <= end) {
        var h: [8]u8 = undefined;
        if (try r.at(p, &h) < 8) return;
        const size: u64 = std.mem.readInt(u32, h[0..4], .big);
        if (size < 8 or p + size > end) return;
        if (std.mem.eql(u8, h[4..8], "name") and size > 12) {
            name_len = try r.at(p + 12, name[0..@intCast(@min(size - 12, name.len))]);
        } else if (std.mem.eql(u8, h[4..8], "data") and size > 16) {
            var buf: [512]u8 = undefined;
            const v = buf[0..try r.at(p + 16, buf[0..@intCast(@min(size - 16, buf.len))])];
            if (std.mem.eql(u8, kind, "\xa9nam")) t.put(&t.title, v) else if (std.mem.eql(u8, kind, "\xa9ART")) t.put(&t.artist, v) else if (std.mem.eql(u8, kind, "\xa9alb")) t.put(&t.album, v) else if (std.mem.eql(u8, kind, "\xa9day")) t.putYear(v, false) else if (std.mem.eql(u8, kind, "----")) {
                const nm = name[0..name_len];
                if (std.ascii.eqlIgnoreCase(nm, "LABEL") or std.ascii.eqlIgnoreCase(nm, "PUBLISHER")) t.put(&t.label, v);
            }
            return;
        }
        p += size;
    }
}

// ── WAV and AIFF ────────────────────────────────────

/// RIFF (little-endian) or FORM (big-endian) chunks, for an ID3 one.
fn chunks(r: *Reader, t: *Tags, big: bool) !void {
    var p: u64 = 12;
    while (p + 8 <= r.len) {
        var h: [8]u8 = undefined;
        if (try r.at(p, &h) < 8) return;
        const size = std.mem.readInt(u32, h[4..8], if (big) .big else .little);
        if (std.ascii.eqlIgnoreCase(h[0..4], "id3 ")) return id3v2(r, p + 8, t);
        p += 8 + size + (size & 1);
    }
}

const testing = std.testing;

test "ID3v2.3 and v2.4 frames, Latin-1 and UTF-16, and a TXXX label" {
    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(testing.allocator);
    const frame = struct {
        fn add(list: *std.ArrayList(u8), id: []const u8, body: []const u8) !void {
            try list.appendSlice(testing.allocator, id);
            var sz: [4]u8 = undefined;
            std.mem.writeInt(u32, &sz, @intCast(body.len), .big);
            try list.appendSlice(testing.allocator, &sz);
            try list.appendSlice(testing.allocator, &.{ 0, 0 });
            try list.appendSlice(testing.allocator, body);
        }
    };
    try b.appendSlice(testing.allocator, &.{ 'I', 'D', '3', 3, 0, 0, 0, 0, 0, 0 });
    try frame.add(&b, "TIT2", "\x00Caf\xe9");
    try frame.add(&b, "TPE1", "\x01\xff\xfeK\x00a\x00y\x00");
    try frame.add(&b, "TYER", "\x001999");
    try frame.add(&b, "TXXX", "\x00LABEL\x00Rush Hour");
    const size: u32 = @intCast(b.items.len - 10);
    b.items[6] = @intCast(size >> 21 & 0x7f);
    b.items[7] = @intCast(size >> 14 & 0x7f);
    b.items[8] = @intCast(size >> 7 & 0x7f);
    b.items[9] = @intCast(size & 0x7f);
    try b.appendNTimes(testing.allocator, 0, 64);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.mp3", .data = b.items });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(testing.io, &buf)];
    const path = try std.fs.path.join(testing.allocator, &.{ dir, "a.mp3" });
    defer testing.allocator.free(path);
    var t: Tags = undefined;
    try read(testing.io, path, &t);
    try testing.expectEqualStrings("Café", t.title);
    try testing.expectEqualStrings("Kay", t.artist);
    try testing.expectEqualStrings("Rush Hour", t.label);
    try testing.expectEqual(@as(u16, 1999), t.year);
}

test "the audio hash stays through a retag, and tells other audio apart" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(testing.io, &buf)];
    var frames: [100_000]u8 = undefined;
    for (&frames, 0..) |*b, i| b.* = @truncate(i *% 7919 >> 3);
    const Case = struct { name: []const u8, head: []const u8, tail: []const u8 = "", audio: []const u8 };
    var v1: [128]u8 = @splat(' ');
    @memcpy(v1[0..3], "TAG");
    const cases = [_]Case{
        .{ .name = "a.mp3", .head = "", .audio = &frames },
        .{ .name = "b.mp3", .head = "ID3\x03\x00\x00\x00\x00\x00\x05TIT2x", .tail = &v1, .audio = &frames },
        .{ .name = "c.mp3", .head = "", .audio = frames[1..] },
        .{ .name = "d.flac", .head = "fLaC\x04\x00\x00\x02ab\x81\x00\x00\x01z", .audio = &frames },
        .{ .name = "e.flac", .head = "fLaC\x81\x00\x00\x03xyz", .audio = &frames },
    };
    var h: [cases.len]u64 = undefined;
    for (cases, &h) |c, *x| {
        const data = try std.mem.concat(gpa, u8, &.{ c.head, c.audio, c.tail });
        defer gpa.free(data);
        try tmp.dir.writeFile(testing.io, .{ .sub_path = c.name, .data = data });
        const p = try std.fs.path.join(gpa, &.{ dir, c.name });
        defer gpa.free(p);
        x.* = try audioHash(testing.io, p);
    }
    try testing.expectEqual(h[0], h[1]);
    try testing.expect(h[0] != h[2]);
    try testing.expectEqual(h[0], h[3]);
    try testing.expectEqual(h[3], h[4]);
}
