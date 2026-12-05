//! A DJ's words for a crate, "1 h warm-up, deep house into minimal, mostly
//! instrumental", as parts of a `Library.Plan`: the styles named (the
//! library's own), the way the energy goes, moods, decades, tempo, how
//! long, in English or French. No model: what it does not know it gives
//! back, unread.

const std = @import("std");
const library = @import("library.zig");
const Library = library.Library;
const Allocator = std.mem.Allocator;

pub const Part = struct {
    /// Folded style names, any of them.
    styles: []const []const u8 = &.{},
    /// Search words: `mood:`, `year:`, `bpm:`.
    query: []const u8 = "",
    go: Library.Go = .hold,
};

pub const Words = struct {
    parts: []Part,
    /// Tracks wanted, all parts.
    n: usize,
    vocals: Library.Vocals = .any,
    key: Library.KeyMove = .any,
    fresh: Library.Fresh = .any,
    name: []const u8,
    /// Words it did not understand.
    unread: []const []const u8,
};

/// About how long a track plays in a mix.
const minutes_a_track = 5;
const default_tracks = 12;

const Token = struct {
    w: []const u8,
    used: bool = false,
    /// A style starting here, its tokens' count.
    style: ?[]const u8 = null,
    span: usize = 0,
};

/// `text` read against the library's `styles` (folded short names).
pub fn read(a: Allocator, text: []const u8, styles: []const []const u8) !Words {
    var folded: std.ArrayList(u8) = .empty;
    try library.fold(a, &folded, text);
    const toks = try tokenize(a, folded.items);
    const t = toks.items;

    var minutes: ?usize = null;
    var tracks: ?usize = null;
    var vocals: Library.Vocals = .any;
    var key: Library.KeyMove = .any;
    var fresh: Library.Fresh = .any;

    // How long, and what holds for all of it.
    for (t, 0..) |*x, i| {
        if (x.used) continue;
        const next: []const u8 = if (i + 1 < t.len) t[i + 1].w else "";
        const prev: []const u8 = if (i > 0) t[i - 1].w else "";
        if (hours(x.w)) |m| {
            minutes = (minutes orelse 0) + m;
            x.used = true;
        } else if (number(x.w)) |v| {
            if (in(next, &.{ "h", "hr", "hrs", "hour", "hours", "heure", "heures" })) {
                minutes = (minutes orelse 0) + v * 60;
                x.used = true;
                t[i + 1].used = true;
                if (i + 2 < t.len) if (number(t[i + 2].w)) |m| if (m < 60) {
                    minutes.? += m;
                    t[i + 2].used = true;
                };
            } else if (in(next, &.{ "min", "mins", "minute", "minutes", "mn", "m" })) {
                minutes = (minutes orelse 0) + v;
                x.used = true;
                t[i + 1].used = true;
            } else if (in(next, &.{ "tracks", "track", "titres", "titre", "morceaux", "morceau", "songs", "tunes", "sons" })) {
                tracks = v;
                x.used = true;
                t[i + 1].used = true;
            }
        } else if (in(x.w, &.{ "hour", "heure" }) and in(prev, &.{ "an", "one", "une", "1" })) {
            const half = i >= 2 and in(t[i - 2].w, &.{"half"}) or in(prev, &.{"demi"});
            minutes = (minutes orelse 0) + @as(usize, if (half) 30 else 60);
            x.used = true;
            t[i - 1].used = true;
            if (i >= 2 and in(t[i - 2].w, &.{"half"})) t[i - 2].used = true;
        } else if (in(x.w, &.{ "instrumental", "instrumentals", "instru", "instrus", "inst" })) {
            vocals = .inst;
            x.used = true;
        } else if (in(x.w, &.{ "vocal", "vocals", "chante", "chantee", "chantes", "chantees", "voix", "singing" })) {
            vocals = if (in(prev, &.{ "no", "sans", "without", "pas" })) .inst else .vocal;
            x.used = true;
            if (i > 0 and in(prev, &.{ "no", "sans", "without", "pas", "with", "avec" })) t[i - 1].used = true;
        } else if (in(x.w, &.{ "harmonic", "harmonique", "harmoniquement", "camelot" })) {
            key = .mix;
            x.used = true;
        } else if (in(x.w, &.{ "key", "keys", "tonalite", "tonalites" }) and anyOf(t, &.{ "mix", "match", "matching", "compatible", "compatibles" })) {
            key = .mix;
            x.used = true;
            for (t) |*y| if (in(y.w, &.{ "mix", "match", "matching", "compatible", "compatibles" })) {
                y.used = true;
            };
        } else if (in(x.w, &.{ "unplayed", "jamais" }) or (in(x.w, &.{"never"}) and in(next, &.{"played"}))) {
            fresh = .new;
            x.used = true;
            if (in(next, &.{ "played", "joue", "joues", "jouee", "jouees" })) t[i + 1].used = true;
        }
    }

    // The styles, the longest first.
    var style_toks: std.ArrayList([]Token) = .empty;
    for (styles) |s| try style_toks.append(a, (try tokenize(a, s)).items);
    var i: usize = 0;
    while (i < t.len) : (i += 1) {
        if (t[i].used) continue;
        var best: ?usize = null;
        for (style_toks.items, 0..) |st, k| {
            if (st.len == 0 or i + st.len > t.len) continue;
            if (best != null and style_toks.items[best.?].len >= st.len) continue;
            for (st, t[i..][0..st.len]) |y, x| {
                if (x.used or !std.mem.eql(u8, x.w, y.w)) break;
            } else best = k;
        }
        if (best) |k| {
            t[i].style = styles[k];
            t[i].span = style_toks.items[k].len;
            for (t[i..][0..t[i].span]) |*x| x.used = true;
            i += t[i].span - 1;
        }
    }

    // Parts: where the words go from one thing to another.
    var parts: std.ArrayList(Read) = .empty;
    var unread: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    i = 0;
    while (i <= t.len) : (i += 1) {
        const end = i == t.len;
        var skip: usize = 1;
        if (!end) {
            if (t[i].used) continue;
            const w = t[i].w;
            const next: []const u8 = if (i + 1 < t.len) t[i + 1].w else "";
            const split = in(w, &.{ "into", "then", "puis", "ensuite", ">", "followed", "ending", "finishing" }) or
                (in(w, &.{ "down", "up" }) and in(next, &.{"to"})) or
                (in(w, &.{ "to", "a", "jusqu", "vers" }) and hasStyle(t[start..i]) and fromBefore(t[start..i]));
            if (!split) continue;
            if (in(next, &.{ "by", "with", "on", "to", "sur", "par" })) skip = 2;
        }
        try parts.append(a, try readPart(a, t[start..i], &unread));
        if (!end) for (t[i..@min(i + skip, t.len)]) |*x| {
            x.used = true;
        };
        start = @min(i + skip, t.len);
        i = start -| 1;
        if (end) break;
        if (start == t.len) break;
    }
    // Empty parts (words between two separators, or none) go.
    var kept: std.ArrayList(Part) = .empty;
    for (parts.items) |r| {
        const p = r.part;
        if (p.styles.len == 0 and p.query.len == 0 and r.go == null and kept.items.len > 0) continue;
        // Without styles or a way of its own, a part goes on as the one before.
        const before: ?Part = if (kept.items.len > 0) kept.getLast() else null;
        try kept.append(a, .{
            .styles = if (p.styles.len == 0 and before != null) before.?.styles else p.styles,
            .query = p.query,
            .go = r.go orelse if (before) |b| b.go else .hold,
        });
    }

    const n = std.math.clamp(tracks orelse if (minutes) |m| (m + minutes_a_track / 2) / minutes_a_track else default_tracks, 2, 100);
    return .{
        .parts = kept.items,
        .n = n,
        .vocals = vocals,
        .key = key,
        .fresh = fresh,
        .name = try nameOf(a, text),
        .unread = unread.items,
    };
}

/// A part as read: its way unsaid, null.
const Read = struct { part: Part, go: ?Library.Go };

fn readPart(a: Allocator, t: []Token, unread: *std.ArrayList([]const u8)) !Read {
    var styles: std.ArrayList([]const u8) = .empty;
    var query: std.ArrayList(u8) = .empty;
    var go: ?Library.Go = null;
    var mood: ?[]const u8 = null;
    for (t, 0..) |*x, i| {
        if (x.style) |s| {
            try styles.append(a, s);
            continue;
        }
        if (x.used) continue;
        const w = x.w;
        const next: []const u8 = if (i + 1 < t.len) t[i + 1].w else "";
        if (energyOf(w, next)) |g| {
            go = g;
        } else if (moodOf(w)) |m| {
            mood = m;
        } else if (decade(w)) |y| {
            try query.print(a, " year:{d}-{d}", .{ y, y + 9 });
        } else if (in(w, &.{"annees"}) and number(next) != null) {
            const v = number(next).?;
            const y = if (v < 100) 1900 + v else v;
            try query.print(a, " year:{d}-{d}", .{ y, y + 9 });
            t[i + 1].used = true;
        } else if (number(w)) |v| {
            if (v >= 1950 and v <= 2035 and !in(next, &.{"bpm"})) {
                try query.print(a, " year:{d}", .{v});
            } else if (v >= 60 and v <= 200 and in(next, &.{"bpm"})) {
                try query.print(a, " bpm:{d}", .{v});
                t[i + 1].used = true;
            } else if (v >= 60 and v <= 200 and i + 2 < t.len and number(next) != null and in(t[i + 2].w, &.{"bpm"})) {
                try query.print(a, " bpm:{d}-{d}", .{ v, number(next).? });
                t[i + 1].used = true;
                t[i + 2].used = true;
            } else try unread.append(a, w);
        } else if (in(w, &.{"bpm"})) {} else if (!stop(w)) try unread.append(a, w);
        x.used = true;
    }
    if (mood) |m| try query.print(a, " mood:{s}", .{m});
    return .{ .part = .{ .styles = styles.items, .query = std.mem.trim(u8, query.items, " ") }, .go = go };
}

/// The words that say which way the energy goes.
fn energyOf(w: []const u8, next: []const u8) ?Library.Go {
    if (in(w, &.{ "warm", "warmup", "warming", "opening", "opener", "debut", "ouverture", "build", "builds", "building", "buildup", "rising", "rise", "monte", "monter", "montee", "lift", "lifting", "chauffe", "chauffer", "up" })) return .lift;
    if (in(w, &.{ "peak", "peaktime", "peaking", "banging", "banger", "bangers", "intense", "climax", "fort", "forte", "hard", "harder", "pic", "apogee", "prime" })) return .peak;
    if (in(w, &.{ "closing", "close", "closer", "cooldown", "comedown", "winding", "redescendre", "redescente", "descente", "descend", "fin", "ending", "outro", "ease", "easing", "down" })) return .ease;
    if (in(w, &.{ "cool", "come", "wind" }) and in(next, &.{"down"})) return .ease;
    if (in(w, &.{ "steady", "constant", "stable", "hold" })) return .hold;
    return null;
}

fn moodOf(w: []const u8) ?[]const u8 {
    if (in(w, &.{ "dark", "darker", "sombre", "noir", "noire", "gloomy" })) return "dark";
    if (in(w, &.{ "happy", "joyful", "joyeux", "joyeuse", "gai", "gaie", "uplifting", "sunny", "soleil", "ensoleille", "euphoric" })) return "happy";
    if (in(w, &.{ "sad", "triste", "melancholic", "melancolique", "melancholy", "melancolie" })) return "sad";
    if (in(w, &.{ "aggressive", "agressif", "agressive", "angry", "violent", "brutal" })) return "aggressive";
    if (in(w, &.{ "relaxed", "relax", "chill", "chilled", "calm", "calme", "tranquille", "mellow", "smooth", "doux", "douce", "lounge" })) return "relaxed";
    if (in(w, &.{ "party", "fete", "festive", "festif" })) return "party";
    if (in(w, &.{ "bright", "lumineux", "lumineuse", "solaire" })) return "bright";
    return null;
}

/// "90s", "1990s", "nineties": the decade's first year.
fn decade(w: []const u8) ?usize {
    const names = [_]struct { []const u8, usize }{ .{ "sixties", 1960 }, .{ "seventies", 1970 }, .{ "eighties", 1980 }, .{ "nineties", 1990 } };
    for (names) |x| if (std.mem.eql(u8, w, x[0])) return x[1];
    if (w.len < 3 or w[w.len - 1] != 's') return null;
    const v = std.fmt.parseInt(usize, w[0 .. w.len - 1], 10) catch return null;
    if (v % 10 != 0) return null;
    if (v < 100) return if (v >= 30) 1900 + v else 2000 + v;
    return if (v >= 1900 and v < 2100) v else null;
}

/// "2h", "1h30".
fn hours(w: []const u8) ?usize {
    const h = std.mem.indexOfScalar(u8, w, 'h') orelse return null;
    if (h == 0) return null;
    const v = std.fmt.parseInt(usize, w[0..h], 10) catch return null;
    const m = if (h + 1 == w.len) 0 else std.fmt.parseInt(usize, w[h + 1 ..], 10) catch return null;
    return if (m < 60 and v < 24) v * 60 + m else null;
}

fn number(w: []const u8) ?usize {
    const words = [_]struct { []const u8, usize }{ .{ "one", 1 }, .{ "un", 1 }, .{ "une", 1 }, .{ "two", 2 }, .{ "deux", 2 }, .{ "three", 3 }, .{ "trois", 3 }, .{ "four", 4 }, .{ "quatre", 4 } };
    for (words) |x| if (std.mem.eql(u8, w, x[0])) return x[1];
    return std.fmt.parseInt(usize, w, 10) catch null;
}

fn stop(w: []const u8) bool {
    return w.len <= 2 or in(w, &.{ "the", "and", "for", "with", "some", "something", "set", "mix", "music", "musique", "tracks", "track", "from", "des", "les", "une", "pour", "avec", "sur", "aux", "mostly", "mainly", "plutot", "surtout", "very", "tres", "bit", "little", "peu", "style", "styles", "vibe", "vibes", "crate", "playlist", "soiree", "night", "nuit", "time", "start", "starting", "end", "then", "more", "plus", "less", "moins", "but", "mais", "only", "que", "qui", "like", "comme", "genre", "stuff", "trucs", "son", "sons", "this", "that", "these", "those", "into", "onto", "classics", "classiques" });
}

fn hasStyle(t: []const Token) bool {
    for (t) |x| if (x.style != null) return true;
    return false;
}

fn fromBefore(t: []const Token) bool {
    for (t) |x| if (in(x.w, &.{ "from", "de", "du", "des" })) return true;
    return false;
}

fn anyOf(t: []const Token, ws: []const []const u8) bool {
    for (t) |x| if (in(x.w, ws)) return true;
    return false;
}

fn in(w: []const u8, ws: []const []const u8) bool {
    for (ws) |x| if (std.mem.eql(u8, w, x)) return true;
    return false;
}

/// Folded words: letters, digits and `&`; `>` (and "->", "→") on its own.
fn tokenize(a: Allocator, s: []const u8) !std.ArrayList(Token) {
    var out: std.ArrayList(Token) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (std.mem.startsWith(u8, s[i..], "->") or std.mem.startsWith(u8, s[i..], "\u{2192}")) {
            try out.append(a, .{ .w = ">" });
            i += if (s[i] == '-') 2 else 3;
            continue;
        }
        if (s[i] == '>') {
            try out.append(a, .{ .w = ">" });
            i += 1;
            continue;
        }
        if (!word(s[i])) {
            i += 1;
            continue;
        }
        const from = i;
        while (i < s.len and word(s[i])) i += 1;
        try out.append(a, .{ .w = s[from..i] });
    }
    return out;
}

fn word(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '&' or c >= 0x80;
}

/// The words as the crate's name: one line, no slash, at most 48 bytes.
fn nameOf(a: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var space = false;
    for (std.mem.trim(u8, text, " \t\r\n.")) |c| {
        const x: u8 = switch (c) {
            '/', '\\', ':', '\n', '\r', '\t', 0 => ' ',
            else => c,
        };
        if (x == ' ') {
            space = out.items.len > 0;
            continue;
        }
        if (x == '%' and out.items.len > 0 and out.getLast() == '%') continue;
        if (space) try out.append(a, ' ');
        space = false;
        try out.append(a, x);
    }
    var end: usize = @min(out.items.len, 48);
    if (end < out.items.len) {
        // On a word's end.
        end = std.mem.lastIndexOfScalar(u8, out.items[0..end], ' ') orelse end;
        while (end > 0 and out.items[end] & 0xC0 == 0x80) end -= 1;
    }
    const name = std.mem.trim(u8, out.items[0..end], " .");
    if (name.len > 0) out.items[0] = std.ascii.toUpper(out.items[0]);
    return if (name.len == 0) "Crate" else name;
}

const testing = std.testing;

fn expectPart(p: Part, styles: []const []const u8, query: []const u8, go: Library.Go) !void {
    try testing.expectEqual(styles.len, p.styles.len);
    for (styles, p.styles) |x, y| try testing.expectEqualStrings(x, y);
    try testing.expectEqualStrings(query, p.query);
    try testing.expectEqual(go, p.go);
}

test "a DJ's words as parts, styles, the energy's way, how long" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const styles: []const []const u8 = &.{ "house", "deep house", "tech house", "minimal", "techno", "hard techno", "acid", "disco", "funk", "soul", "garage house", "downtempo", "progressive house", "progressive trance", "boom bap", "drum n bass" };

    var w = try read(a, "1 h warm-up, deep house into minimal, mostly instrumental", styles);
    try testing.expectEqual(@as(usize, 12), w.n);
    try testing.expectEqual(Library.Vocals.inst, w.vocals);
    try testing.expectEqual(@as(usize, 2), w.parts.len);
    try expectPart(w.parts[0], &.{"deep house"}, "", .lift);
    try expectPart(w.parts[1], &.{"minimal"}, "", .lift);
    try testing.expectEqual(@as(usize, 0), w.unread.len);

    w = try read(a, "peak time techno, dark, 30 minutes", styles);
    try testing.expectEqual(@as(usize, 6), w.n);
    try testing.expectEqual(@as(usize, 1), w.parts.len);
    try expectPart(w.parts[0], &.{"techno"}, "mood:dark", .peak);

    w = try read(a, "closing set, from tech house down to downtempo", styles);
    try testing.expectEqual(@as(usize, 2), w.parts.len);
    try expectPart(w.parts[0], &.{"tech house"}, "", .ease);
    try expectPart(w.parts[1], &.{"downtempo"}, "", .ease);

    w = try read(a, "90s garage house classics", styles);
    try expectPart(w.parts[0], &.{"garage house"}, "year:1990-1999", .hold);

    w = try read(a, "acid techno, hard, 2h", styles);
    try testing.expectEqual(@as(usize, 24), w.n);
    try expectPart(w.parts[0], &.{ "acid", "techno" }, "", .peak);

    w = try read(a, "Début de soirée house tranquille puis on monte", styles);
    try testing.expectEqual(@as(usize, 2), w.parts.len);
    try expectPart(w.parts[0], &.{"house"}, "mood:relaxed", .lift);
    try expectPart(w.parts[1], &.{"house"}, "", .lift);

    w = try read(a, "disco -> funk -> soul, 20 morceaux, harmonique", styles);
    try testing.expectEqual(@as(usize, 20), w.n);
    try testing.expectEqual(Library.KeyMove.mix, w.key);
    try testing.expectEqual(@as(usize, 3), w.parts.len);
    try expectPart(w.parts[2], &.{"soul"}, "", .hold);

    w = try read(a, "something groovy and vocal for a bar, 126 bpm", styles);
    try testing.expectEqual(Library.Vocals.vocal, w.vocals);
    try expectPart(w.parts[0], &.{}, "bpm:126", .hold);
    try testing.expectEqual(@as(usize, 2), w.unread.len);
    try testing.expectEqualStrings("groovy", w.unread[0]);
    try testing.expectEqualStrings("bar", w.unread[1]);
    try testing.expectEqualStrings("Something groovy and vocal for a bar, 126 bpm", w.name);
    w = try read(a, "1 h warm-up, deep house into minimal, mostly instrumental", styles);
    try testing.expectEqualStrings("1 h warm-up, deep house into minimal, mostly", w.name);
}
