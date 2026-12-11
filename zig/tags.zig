//! Title, artist, album, label and year from an audio file's tags: ID3v2
//! (then ID3v1) in MP3, and in WAV and AIFF chunks; Vorbis comments in FLAC;
//! iTunes atoms in MP4. Only the frames wanted are read: cover art stays on
//! disk. Serato DJ's cues and grids too, from the same places (`serato`).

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
    return hashAudio(&r);
}

/// As audioHash, of a file in memory.
pub fn audioHashOf(io: Io, bytes: []const u8) !u64 {
    var r: Reader = .{ .io = io, .bytes = bytes, .len = bytes.len };
    return hashAudio(&r);
}

fn hashAudio(r: *Reader) !u64 {
    const a = try audio(r);
    const n = a.end - a.start;
    var h = std.hash.XxHash3.init(n);
    var buf: [16 << 10]u8 = undefined;
    for ([_]u64{ 0, (n / 2) -| (buf.len / 2), n -| buf.len }) |off| {
        const got = try r.at(a.start + off, buf[0..@intCast(@min(buf.len, n - @min(off, n)))]);
        h.update(buf[0..got]);
    }
    return h.final();
}

pub const kbps_lossless: u16 = 0xffff;
pub const kbps_unknown: u16 = 0xfffe;

/// The file's average bitrate in kb/s: MPEG audio's from its first frame
/// and its Xing, Info or VBRI header; MP4's from its mdat over mvhd's
/// length. `kbps_lossless` for FLAC, WAV, AIFF and ALAC, `kbps_unknown`
/// when it cannot be told.
pub fn kbps(io: Io, path: []const u8) !u16 {
    const f = try Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    var r: Reader = .{ .io = io, .f = f, .len = try f.length(io) };
    const start = try pastId3(&r, 0);
    var h: [12]u8 = undefined;
    if (try r.at(start, &h) < 12) return kbps_unknown;
    if (std.mem.eql(u8, h[0..4], "fLaC") or std.mem.eql(u8, h[0..4], "RIFF") or std.mem.eql(u8, h[0..4], "FORM")) return kbps_lossless;
    if (std.mem.eql(u8, h[4..8], "ftyp")) return mp4Kbps(&r, .{ .start = start, .end = r.len });
    return mpegKbps(&r, try audio(&r));
}

fn rate(bytes: u64, seconds: f64) u16 {
    if (seconds <= 0 or bytes == 0) return kbps_unknown;
    const k = @round(@as(f64, @floatFromInt(bytes)) * 8 / seconds / 1000);
    return if (k >= 1 and k < kbps_unknown) @intFromFloat(k) else kbps_unknown;
}

const Frame = struct {
    kbps: u16,
    rate: u32,
    /// Samples a frame.
    samples: u32,
    len: u32,
    /// Where a Layer III frame's Xing or Info header would be.
    xing: u32,

    fn parse(h: *const [4]u8) ?Frame {
        if (h[0] != 0xff or h[1] & 0xe0 != 0xe0) return null;
        const version = h[1] >> 3 & 3; // 0 MPEG-2.5, 2 MPEG-2, 3 MPEG-1
        const layer = h[1] >> 1 & 3; // 1 III, 2 II, 3 I
        const bi = h[2] >> 4;
        const ri = h[2] >> 2 & 3;
        if (version == 1 or layer == 0 or bi == 0 or bi == 15 or ri == 3) return null;
        const v1 = version == 3;
        const tables = [5][15]u16{
            .{ 0, 32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448 },
            .{ 0, 32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384 },
            .{ 0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320 },
            .{ 0, 32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256 },
            .{ 0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160 },
        };
        const table: usize = if (v1) @as(usize, 3) - layer else if (layer == 3) 3 else 4;
        const k = tables[table][bi];
        const rates = [3]u32{ 44100, 48000, 32000 };
        const base = rates[ri];
        const sr = if (v1) base else if (version == 2) base / 2 else base / 4;
        const samples: u32 = if (layer == 3) 384 else if (layer == 2 or v1) 1152 else 576;
        const pad: u32 = h[2] >> 1 & 1;
        const len = if (layer == 3) (12 * @as(u32, k) * 1000 / sr + pad) * 4 else samples / 8 * @as(u32, k) * 1000 / sr + pad;
        const mono = h[3] >> 6 == 3;
        const side: u32 = if (v1) (if (mono) 17 else 32) else (if (mono) 9 else 17);
        return .{ .kbps = k, .rate = sr, .samples = samples, .len = len, .xing = 4 + side };
    }

    fn seconds(f: Frame, frames: u32) f64 {
        return @as(f64, @floatFromInt(frames)) * @as(f64, @floatFromInt(f.samples)) / @as(f64, @floatFromInt(f.rate));
    }
};

/// The first frame in the audio's first 64 KB that another follows: its
/// header's bitrate, or the average its Xing or VBRI header gives.
fn mpegKbps(r: *Reader, a: Span) !u16 {
    var buf: [4096]u8 = undefined;
    var p = a.start;
    const limit = @min(a.end, a.start + (64 << 10));
    while (p + 4 <= limit) {
        const n = try r.at(p, &buf);
        if (n < 4) break;
        for (0..n - 3) |i| {
            const fr = Frame.parse(buf[i..][0..4]) orelse continue;
            const at = p + i;
            var next: [4]u8 = undefined;
            const after: ?Frame = if (try r.at(at + fr.len, &next) == 4) Frame.parse(&next) orelse continue else null;
            var x: [56]u8 = undefined;
            const got = try r.at(at, &x);
            if (got >= fr.xing + 16) {
                const t = x[fr.xing..];
                if (std.mem.eql(u8, t[0..4], "Info") or std.mem.eql(u8, t[0..4], "Xing")) {
                    const flags = std.mem.readInt(u32, t[4..8], .big);
                    if (flags & 1 != 0) {
                        const bytes: u64 = if (flags & 2 != 0) std.mem.readInt(u32, t[12..16], .big) else a.end - at;
                        return rate(bytes, fr.seconds(std.mem.readInt(u32, t[8..12], .big)));
                    }
                    // LAME may code its tag frame at a lower rate than the music after it.
                    if (after) |f| return f.kbps;
                }
            }
            if (got >= 54 and std.mem.eql(u8, x[36..40], "VBRI"))
                return rate(std.mem.readInt(u32, x[46..50], .big), fr.seconds(std.mem.readInt(u32, x[50..54], .big)));
            return fr.kbps;
        }
        p += n - 3;
    }
    return kbps_unknown;
}

/// mdat's bytes over mvhd's length; ALAC is lossless.
fn mp4Kbps(r: *Reader, whole: Span) !u16 {
    const moov = try child(r, whole, "moov") orelse return kbps_unknown;
    const mvhd = try child(r, moov, "mvhd") orelse return kbps_unknown;
    var h: [32]u8 = undefined;
    if (try r.at(mvhd.start, &h) < 32) return kbps_unknown;
    const scale: u64, const length: u64 = if (h[0] == 1)
        .{ std.mem.readInt(u32, h[20..24], .big), std.mem.readInt(u64, h[24..32], .big) }
    else
        .{ std.mem.readInt(u32, h[12..16], .big), std.mem.readInt(u32, h[16..20], .big) };
    var s = moov;
    for ([_][]const u8{ "trak", "mdia", "minf", "stbl", "stsd" }) |name| s = try child(r, s, name) orelse return kbps_unknown;
    var e: [16]u8 = undefined;
    if (try r.at(s.start, &e) == 16 and std.mem.eql(u8, e[12..16], "alac")) return kbps_lossless;
    if (scale == 0) return kbps_unknown;
    const mdat = try mp4Audio(r, whole);
    if (mdat.start == whole.start) return kbps_unknown;
    return rate(mdat.end - mdat.start, @as(f64, @floatFromInt(length)) / @as(f64, @floatFromInt(scale)));
}

/// The first box `name` in `in`: its body.
fn child(r: *Reader, in: Span, name: []const u8) !?Span {
    var p = in.start;
    while (p + 8 <= in.end) {
        var h: [16]u8 = undefined;
        if (try r.at(p, h[0..8]) < 8) return null;
        var size: u64 = std.mem.readInt(u32, h[0..4], .big);
        var hl: u64 = 8;
        if (size == 1) {
            if (try r.at(p + 8, h[8..16]) < 8) return null;
            size = std.mem.readInt(u64, h[8..16], .big);
            hl = 16;
        } else if (size == 0) size = in.end - p;
        if (size < hl) return null;
        if (std.mem.eql(u8, h[4..8], name)) return .{ .start = p + hl, .end = @min(p + size, in.end) };
        p += size;
    }
    return null;
}

const Span = struct { start: u64, end: u64 };

/// Past the ID3v2 tags at `from` (FLAC and MP3), one after another at times.
fn pastId3(r: *Reader, from: u64) !u64 {
    var p = from;
    var h: [10]u8 = undefined;
    for (0..4) |_| {
        if (try r.at(p, &h) < 10 or !std.mem.eql(u8, h[0..3], "ID3")) break;
        p += 10 + syncsafe(h[6..10]) + @as(u64, if (h[5] & 0x10 != 0) 10 else 0);
    }
    return p;
}

fn audio(r: *Reader) !Span {
    var s: Span = .{ .start = try pastId3(r, 0), .end = r.len };
    var h: [12]u8 = undefined;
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
    /// Else `bytes`.
    f: ?Io.File = null,
    bytes: []const u8 = "",
    len: u64,

    fn at(r: *Reader, pos: u64, buf: []u8) !usize {
        if (pos >= r.len) return 0;
        const n: usize = @intCast(@min(buf.len, r.len - pos));
        if (r.f) |f| return f.readPositionalAll(r.io, buf[0..n], pos);
        @memcpy(buf[0..n], r.bytes[@intCast(pos)..][0..n]);
        return n;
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

// ── Serato's ────────────────────────────────────────

/// What Serato DJ keeps in a file's tags, each as its GEOB frame holds it;
/// the caller's, freed with `deinit`.
pub const Serato = struct {
    /// "Serato Markers2": cues, loops, colours.
    markers: ?[]u8 = null,
    /// "Serato BeatGrid".
    grid: ?[]u8 = null,
    /// "Serato Tempo Map", which Serato DJ 3 writes in place of the grid.
    tempo: ?[]u8 = null,

    pub fn deinit(s: *Serato, gpa: std.mem.Allocator) void {
        inline for (.{ &s.markers, &s.grid, &s.tempo }) |x| if (x.*) |b| gpa.free(b);
        s.* = .{};
    }

    fn take(s: *Serato, gpa: std.mem.Allocator, desc: []const u8, data: []const u8) !void {
        const slot = if (std.mem.eql(u8, desc, "Serato Markers2")) &s.markers else if (std.mem.eql(u8, desc, "Serato BeatGrid")) &s.grid else if (std.mem.eql(u8, desc, "Serato Tempo Map")) &s.tempo else return;
        if (slot.* == null) slot.* = try gpa.dupe(u8, data);
    }

    /// Off FLAC's and MP4's base64: "application/octet-stream", an empty
    /// file name and the description, each ending in a NUL, then the frame.
    fn takeWrapped(s: *Serato, gpa: std.mem.Allocator, b64: []const u8) !void {
        const b = try base64Loose(gpa, b64);
        defer gpa.free(b);
        const mime = std.mem.indexOfScalar(u8, b, 0) orelse return;
        if (mime + 2 > b.len or b[mime + 1] != 0) return;
        const d = b[mime + 2 ..];
        const end = std.mem.indexOfScalar(u8, d, 0) orelse return;
        try s.take(gpa, d[0..end], d[end + 1 ..]);
    }
};

/// Serato's frames in the file at `path`: from ID3v2 (MP3, WAV, AIFF),
/// Vorbis comments (FLAC) or iTunes atoms (MP4).
pub fn serato(gpa: std.mem.Allocator, io: Io, path: []const u8) !Serato {
    const f = try Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    var r: Reader = .{ .io = io, .f = f, .len = try f.length(io) };
    return seratoOf(gpa, &r);
}

fn seratoOf(gpa: std.mem.Allocator, r: *Reader) !Serato {
    var s: Serato = .{};
    errdefer s.deinit(gpa);
    var head: [12]u8 = undefined;
    if (try r.at(0, &head) < 12) return s;
    if (std.mem.eql(u8, head[0..3], "ID3")) {
        try id3Objects(gpa, r, 0, &s);
    } else if (std.mem.eql(u8, head[0..4], "fLaC")) {
        var p: u64 = 4;
        while (true) {
            var h: [4]u8 = undefined;
            if (try r.at(p, &h) < 4) break;
            const len = @as(u32, h[1]) << 16 | @as(u32, h[2]) << 8 | h[3];
            if (h[0] & 0x7f == 4) {
                try vorbisSerato(gpa, r, p + 4, len, &s);
                break;
            }
            if (h[0] & 0x80 != 0) break;
            p += 4 + len;
        }
    } else if (std.mem.eql(u8, head[4..8], "ftyp")) {
        try mp4Serato(gpa, r, 0, r.len, &s, 0);
    } else if (std.mem.eql(u8, head[0..4], "RIFF") or std.mem.eql(u8, head[0..4], "FORM")) {
        const big = head[0] == 'F';
        var p: u64 = 12;
        while (p + 8 <= r.len) {
            var h: [8]u8 = undefined;
            if (try r.at(p, &h) < 8) break;
            const size = std.mem.readInt(u32, h[4..8], if (big) .big else .little);
            if (std.ascii.eqlIgnoreCase(h[0..4], "id3 ")) {
                try id3Objects(gpa, r, p + 8, &s);
                break;
            }
            p += 8 + size + (size & 1);
        }
    }
    return s;
}

/// Frames larger than this are not Serato's.
const serato_max = 4 << 20;

/// The GEOB frames of the ID3v2 tag at `pos`: an encoding, a MIME type, a
/// file name and a description, then the object.
fn id3Objects(gpa: std.mem.Allocator, r: *Reader, pos: u64, s: *Serato) !void {
    var h: [10]u8 = undefined;
    if (try r.at(pos, &h) < 10 or !std.mem.eql(u8, h[0..3], "ID3")) return;
    const ver = h[3];
    if (ver < 2 or ver > 4) return;
    var p = pos + 10;
    if (h[5] & 0x40 != 0 and ver >= 3) {
        var e: [4]u8 = undefined;
        if (try r.at(p, &e) < 4) return;
        p += if (ver == 4) syncsafe(&e) else std.mem.readInt(u32, &e, .big) + 4;
    }
    const end = pos + 10 + syncsafe(h[6..10]);
    const idn: usize = if (ver == 2) 3 else 4;
    const hn: usize = if (ver == 2) 6 else 10;
    while (p + hn <= end) {
        var fh: [10]u8 = undefined;
        if (try r.at(p, fh[0..hn]) < hn or fh[0] == 0) return;
        const len: u64 = switch (ver) {
            2 => @as(u32, fh[3]) << 16 | @as(u32, fh[4]) << 8 | fh[5],
            3 => std.mem.readInt(u32, fh[4..8], .big),
            else => syncsafe(fh[4..8]),
        };
        const body = p + hn;
        p = body + len;
        if (len < 4 or p > end or len > serato_max) continue;
        if (!std.mem.eql(u8, fh[0..idn], if (ver == 2) "GEO" else "GEOB")) continue;
        const b = try gpa.alloc(u8, @intCast(len));
        defer gpa.free(b);
        if (try r.at(body, b) < b.len) return;
        const enc = b[0];
        const mime = std.mem.indexOfScalarPos(u8, b, 1, 0) orelse continue;
        const step: usize = if (enc == 1 or enc == 2) 2 else 1;
        var i = mime + 1;
        const name = terminator(b[i..], enc) orelse continue;
        i += name + step;
        const desc_len = terminator(b[i..], enc) orelse continue;
        var out: [128]u8 = undefined;
        const desc = text(b[i..][0..desc_len], enc, &out);
        try s.take(gpa, desc, b[i + desc_len + step ..]);
    }
}

fn vorbisSerato(gpa: std.mem.Allocator, r: *Reader, pos: u64, len: u32, s: *Serato) !void {
    const end = pos + len;
    var w: [4]u8 = undefined;
    if (try r.at(pos, &w) < 4) return;
    var p = pos + 4 + std.mem.readInt(u32, &w, .little);
    if (try r.at(p, &w) < 4) return;
    var count = std.mem.readInt(u32, &w, .little);
    p += 4;
    while (count > 0 and p + 4 <= end) : (count -= 1) {
        if (try r.at(p, &w) < 4) return;
        const n = std.mem.readInt(u32, &w, .little);
        const at = p + 4;
        p = at + n;
        var key: [7]u8 = undefined;
        if (n <= key.len or n > serato_max or try r.at(at, &key) < key.len or !std.ascii.eqlIgnoreCase(&key, "SERATO_")) continue;
        const c = try gpa.alloc(u8, n);
        defer gpa.free(c);
        if (try r.at(at, c) < n) return;
        const eq = std.mem.indexOfScalar(u8, c, '=') orelse continue;
        try s.takeWrapped(gpa, c[eq + 1 ..]);
    }
}

/// The `----` atoms under moov/udta/meta/ilst whose `mean` is Serato's.
fn mp4Serato(gpa: std.mem.Allocator, r: *Reader, pos: u64, end: u64, s: *Serato, depth: u8) !void {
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
            try mp4Serato(gpa, r, body, stop, s, depth + 1);
        } else if (std.mem.eql(u8, kind, "meta")) {
            try mp4Serato(gpa, r, body + 4, stop, s, depth + 1);
        } else if (std.mem.eql(u8, kind, "----")) {
            var q = body;
            var serato_mean = false;
            while (q + 8 <= stop) {
                var ah: [8]u8 = undefined;
                if (try r.at(q, &ah) < 8) return;
                const as: u64 = std.mem.readInt(u32, ah[0..4], .big);
                if (as < 8 or q + as > stop) break;
                if (std.mem.eql(u8, ah[4..8], "mean") and as > 12) {
                    var m: [32]u8 = undefined;
                    const got = try r.at(q + 12, m[0..@intCast(@min(as - 12, m.len))]);
                    serato_mean = std.mem.eql(u8, m[0..got], "com.serato.dj");
                } else if (std.mem.eql(u8, ah[4..8], "data") and as > 16 and as - 16 <= serato_max and serato_mean) {
                    const b = try gpa.alloc(u8, @intCast(as - 16));
                    defer gpa.free(b);
                    if (try r.at(q + 16, b) < b.len) return;
                    try s.takeWrapped(gpa, b);
                }
                q += as;
            }
        }
        p = stop;
    }
}

/// Base64 as Serato writes it: lines, and the padding left off, sometimes
/// with a stray last character.
pub fn base64Loose(gpa: std.mem.Allocator, b64: []const u8) ![]u8 {
    const clean = try gpa.alloc(u8, b64.len);
    defer gpa.free(clean);
    var n: usize = 0;
    for (b64) |c| switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '+', '/' => {
            clean[n] = c;
            n += 1;
        },
        else => {},
    };
    if (n % 4 == 1) n -= 1;
    const d = std.base64.standard_no_pad.Decoder;
    const out = try gpa.alloc(u8, try d.calcSizeForSlice(clean[0..n]));
    errdefer gpa.free(out);
    try d.decode(out, clean[0..n]);
    return out;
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
        try testing.expectEqual(x.*, try audioHashOf(testing.io, data));
    }
    try testing.expectEqual(h[0], h[1]);
    try testing.expect(h[0] != h[2]);
    try testing.expectEqual(h[0], h[3]);
    try testing.expectEqual(h[3], h[4]);
}

test "bitrates: CBR, Info and Xing MP3, MP4 from its boxes, lossless" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(testing.io, &buf)];
    const B = struct {
        fn frame(list: *std.ArrayList(u8), hdr: [4]u8, len: usize, mark: []const u8, words: []const u32) !void {
            const at = list.items.len;
            try list.appendSlice(gpa, &hdr);
            try list.appendNTimes(gpa, 0, len - 4);
            if (mark.len > 0) {
                @memcpy(list.items[at + 36 ..][0..4], mark);
                for (words, 0..) |x, i| std.mem.writeInt(u32, list.items[at + 40 + 4 * i ..][0..4], x, .big);
            }
        }
        fn box(list: *std.ArrayList(u8), name: []const u8, body: []const u8) !void {
            var sz: [4]u8 = undefined;
            std.mem.writeInt(u32, &sz, @intCast(8 + body.len), .big);
            try list.appendSlice(gpa, &sz);
            try list.appendSlice(gpa, name);
            try list.appendSlice(gpa, body);
        }
        // ftyp, moov (mvhd: 1000 a second, 10 s; trak … stsd: `codec`), mdat.
        fn mp4(list: *std.ArrayList(u8), codec: []const u8, audio_bytes: usize) !void {
            try box(list, "ftyp", "M4A \x00\x00\x00\x00");
            var mvhd: [32]u8 = @splat(0);
            std.mem.writeInt(u32, mvhd[12..16], 1000, .big);
            std.mem.writeInt(u32, mvhd[16..20], 10_000, .big);
            var inner: std.ArrayList(u8) = .empty;
            defer inner.deinit(gpa);
            var stsd: [16]u8 = @splat(0);
            stsd[7] = 1;
            @memcpy(stsd[12..16], codec);
            try box(&inner, "stsd", &stsd);
            for ([_][]const u8{ "stbl", "minf", "mdia", "trak" }) |name| {
                var outer: std.ArrayList(u8) = .empty;
                try box(&outer, name, inner.items);
                inner.deinit(gpa);
                inner = outer;
            }
            var moov: std.ArrayList(u8) = .empty;
            defer moov.deinit(gpa);
            try box(&moov, "mvhd", &mvhd);
            try moov.appendSlice(gpa, inner.items);
            try box(list, "moov", moov.items);
            const audio_body = try gpa.alloc(u8, audio_bytes);
            defer gpa.free(audio_body);
            @memset(audio_body, 0x55);
            try box(list, "mdat", audio_body);
        }
    };
    // MPEG-1 Layer III, 44.1 kHz, stereo: 128 kb/s frames are 417 bytes, 192 kb/s 626.
    const h128 = [4]u8{ 0xff, 0xfb, 0x90, 0x00 };
    const h192 = [4]u8{ 0xff, 0xfb, 0xb0, 0x00 };
    const Case = struct { name: []const u8, want: u16 };
    const cases = [_]Case{
        .{ .name = "cbr.mp3", .want = 128 },
        // A 128 kb/s tag frame in front of 192 kb/s music, with and without counts.
        .{ .name = "info.mp3", .want = 192 },
        .{ .name = "info0.mp3", .want = 192 },
        // 1000 frames are 26.12 s: 626,939 bytes are 192 kb/s.
        .{ .name = "xing.mp3", .want = 192 },
        .{ .name = "a.m4a", .want = 128 },
        .{ .name = "b.m4a", .want = kbps_lossless },
        .{ .name = "c.flac", .want = kbps_lossless },
        .{ .name = "d.mp3", .want = kbps_unknown },
    };
    for (cases) |c| {
        var b: std.ArrayList(u8) = .empty;
        defer b.deinit(gpa);
        if (std.mem.eql(u8, c.name, "cbr.mp3")) {
            try b.appendSlice(gpa, "ID3\x03\x00\x00\x00\x00\x00\x00");
            for (0..3) |_| try B.frame(&b, h128, 417, "", &.{});
        } else if (std.mem.eql(u8, c.name, "info.mp3")) {
            try B.frame(&b, h128, 417, "Info", &.{ 3, 100, 62_694 });
            try B.frame(&b, h192, 626, "", &.{});
        } else if (std.mem.eql(u8, c.name, "info0.mp3")) {
            try B.frame(&b, h128, 417, "Info", &.{0});
            try B.frame(&b, h192, 626, "", &.{});
        } else if (std.mem.eql(u8, c.name, "xing.mp3")) {
            try B.frame(&b, h128, 417, "Xing", &.{ 3, 1000, 626_939 });
            try B.frame(&b, h128, 417, "", &.{});
        } else if (std.mem.eql(u8, c.name, "a.m4a")) {
            try B.mp4(&b, "mp4a", 160_000);
        } else if (std.mem.eql(u8, c.name, "b.m4a")) {
            try B.mp4(&b, "alac", 1000);
        } else if (std.mem.eql(u8, c.name, "c.flac")) {
            try b.appendSlice(gpa, "fLaC\x80\x00\x00\x00");
            try b.appendNTimes(gpa, 0, 64);
        } else {
            try b.appendNTimes(gpa, 0x12, 5000);
        }
        try tmp.dir.writeFile(testing.io, .{ .sub_path = c.name, .data = b.items });
        const p = try std.fs.path.join(gpa, &.{ dir, c.name });
        defer gpa.free(p);
        testing.expectEqual(c.want, try kbps(testing.io, p)) catch |err| {
            std.debug.print("{s}\n", .{c.name});
            return err;
        };
    }
}

test "Serato's frames: GEOB in ID3v2, and base64-wrapped in a FLAC's Vorbis comments" {
    const gpa = testing.allocator;
    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(gpa);
    const geob = "\x00application/octet-stream\x00\x00Serato Markers2\x00\x01\x01AQFDVUUA";
    try b.appendSlice(gpa, &.{ 'I', 'D', '3', 3, 0, 0, 0, 0, 0, 0 });
    try b.appendSlice(gpa, "TIT2\x00\x00\x00\x03\x00\x00\x00Hi");
    try b.appendSlice(gpa, "GEOB");
    var sz: [4]u8 = undefined;
    std.mem.writeInt(u32, &sz, geob.len, .big);
    try b.appendSlice(gpa, &sz);
    try b.appendSlice(gpa, &.{ 0, 0 });
    try b.appendSlice(gpa, geob);
    const tag = b.items.len - 10;
    b.items[6..10].* = .{ @intCast(tag >> 21 & 0x7f), @intCast(tag >> 14 & 0x7f), @intCast(tag >> 7 & 0x7f), @intCast(tag & 0x7f) };
    try b.appendSlice(gpa, "\xff\xfb\x90\x00");
    var r: Reader = .{ .io = testing.io, .bytes = b.items, .len = b.items.len };
    var s = try seratoOf(gpa, &r);
    defer s.deinit(gpa);
    try testing.expectEqualStrings("\x01\x01AQFDVUUA", s.markers.?);
    try testing.expect(s.grid == null);

    // FLAC: the frame with its MIME type and description, in base64.
    const wrapped = "application/octet-stream\x00\x00Serato BeatGrid\x00\x01\x00\x00\x00\x00\x01";
    var enc: [128]u8 = undefined;
    const b64 = std.base64.standard.Encoder.encode(&enc, wrapped);
    var f: std.ArrayList(u8) = .empty;
    defer f.deinit(gpa);
    try f.appendSlice(gpa, "fLaC");
    const comment = try std.fmt.allocPrint(gpa, "SERATO_BEATGRID={s}\n", .{std.mem.trimEnd(u8, b64, "=")});
    defer gpa.free(comment);
    const block = 4 + 0 + 4 + 4 + comment.len;
    try f.appendSlice(gpa, &.{ 0x84, 0, @intCast(block >> 8), @intCast(block & 0xff) });
    try f.appendSlice(gpa, &.{ 0, 0, 0, 0, 1, 0, 0, 0 });
    var cl: [4]u8 = undefined;
    std.mem.writeInt(u32, &cl, @intCast(comment.len), .little);
    try f.appendSlice(gpa, &cl);
    try f.appendSlice(gpa, comment);
    var r2: Reader = .{ .io = testing.io, .bytes = f.items, .len = f.items.len };
    var s2 = try seratoOf(gpa, &r2);
    defer s2.deinit(gpa);
    try testing.expectEqualSlices(u8, "\x01\x00\x00\x00\x00\x01", s2.grid.?);
}
