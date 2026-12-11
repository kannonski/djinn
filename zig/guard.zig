//! Who may drive djinn: the page on this computer, and the phones paired with
//! a code it shows (Settings → Phones). Anyone else on the network gets the
//! page and the pairing, nothing more. A phone is known by a token in a
//! cookie; djinn keeps only its hash, in `phones` in the config folder.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const IpAddress = Io.net.IpAddress;

pub const cookie = "djinn";
/// Seconds a code shown may be typed.
const code_secs = 180;
/// Wrong codes before the one shown is dropped: 5 guesses in a million.
const max_misses = 5;
const max_phones = 64;
const file = "phones";

pub const Hash = [32]u8;

pub const Who = union(enum) {
    /// The page on this computer.
    desk,
    phone: Hash,
    /// Not paired: the page and the pairing only.
    none,
};

/// What a request tells of where it comes from.
pub const From = struct {
    peer: IpAddress,
    host: ?[]const u8 = null,
    origin: ?[]const u8 = null,
    /// Sec-Fetch-Site.
    site: ?[]const u8 = null,
    cookie: ?[]const u8 = null,
    agent: ?[]const u8 = null,

    pub fn of(req: *const std.http.Server.Request, peer: IpAddress) From {
        var f: From = .{ .peer = peer };
        var it = req.iterateHeaders();
        while (it.next()) |h| {
            const n = h.name;
            if (std.ascii.eqlIgnoreCase(n, "host")) f.host = h.value else if (std.ascii.eqlIgnoreCase(n, "origin")) f.origin = h.value else if (std.ascii.eqlIgnoreCase(n, "sec-fetch-site")) f.site = h.value else if (std.ascii.eqlIgnoreCase(n, "cookie")) f.cookie = h.value else if (std.ascii.eqlIgnoreCase(n, "user-agent")) f.agent = h.value;
        }
        return f;
    }
};

pub const Phone = struct {
    hash: Hash,
    /// Unix seconds.
    since: i64,
    name: []const u8,

    /// What Settings forgets it by.
    pub fn id(p: *const Phone) [12]u8 {
        return std.fmt.bytesToHex(p.hash[0..6], .lower);
    }
};

pub const Guard = struct {
    gpa: Allocator,
    io: Io,
    /// The config folder; null: phones stay paired only while djinn runs.
    dir: ?[]const u8,
    lock: Io.Mutex = .init,
    phones: std.ArrayList(Phone) = .empty,
    code: ?Code = null,

    const Code = struct { digits: [6]u8, until: i96, misses: u8 = 0 };

    pub fn init(gpa: Allocator, io: Io, dir: ?[]const u8) Guard {
        var g: Guard = .{ .gpa = gpa, .io = io, .dir = null };
        g.open(dir);
        return g;
    }

    /// The phones kept in `dir` paired, and those paired from now on kept there.
    pub fn open(g: *Guard, dir: ?[]const u8) void {
        g.dir = dir;
        g.load() catch |err| std.log.warn("paired phones not read: {t}", .{err});
    }

    pub fn deinit(g: *Guard) void {
        for (g.phones.items) |p| g.gpa.free(p.name);
        g.phones.deinit(g.gpa);
    }

    /// Null: another site's page, refused whoever's browser it runs in.
    pub fn who(g: *Guard, f: From) ?Who {
        if (f.site) |s| if (std.ascii.eqlIgnoreCase(s, "cross-site")) return null;
        // By name too: a name another site rebinds to 127.0.0.1 is not this computer's page.
        const local = loopback(f.peer) and (if (f.host) |h| loopbackHost(h) else true);
        if (f.origin) |o| if (!sameOrigin(o, f.host) and !(local and loopbackHost(hostOf(o)))) return null;
        if (local) return .desk;
        const t = token(f.cookie) orelse return .none;
        const h = hash(t);
        return if (g.paired(h)) .{ .phone = h } else .none;
    }

    pub fn paired(g: *Guard, h: Hash) bool {
        g.lock.lockUncancelable(g.io);
        defer g.lock.unlock(g.io);
        for (g.phones.items) |p| if (std.crypto.timing_safe.eql(Hash, p.hash, h)) return true;
        return false;
    }

    /// The code to show: the one still good, else a new one.
    pub fn showCode(g: *Guard) [6]u8 {
        g.lock.lockUncancelable(g.io);
        defer g.lock.unlock(g.io);
        const now = Io.Timestamp.now(g.io, .awake).nanoseconds;
        if (g.code) |c| if (now < c.until) return c.digits;
        var r: [4]u8 = undefined;
        g.io.random(&r);
        var d: [6]u8 = undefined;
        _ = std.fmt.bufPrint(&d, "{d:0>6}", .{std.mem.readInt(u32, &r, .little) % 1_000_000}) catch unreachable;
        g.code = .{ .digits = d, .until = now + code_secs * std.time.ns_per_s };
        return d;
    }

    pub const PairError = error{ NoCode, WrongCode, TooMany } || Io.RandomSecureError || Allocator.Error;

    /// Pairs the phone that typed `code`: the token for its cookie. A code
    /// pairs one phone.
    pub fn pair(g: *Guard, code: []const u8, agent: ?[]const u8) PairError![64]u8 {
        var t: [32]u8 = undefined;
        try g.io.randomSecure(&t);
        const tok = std.fmt.bytesToHex(t, .lower);
        g.lock.lockUncancelable(g.io);
        defer g.lock.unlock(g.io);
        const c = &(g.code orelse return error.NoCode);
        if (Io.Timestamp.now(g.io, .awake).nanoseconds >= c.until) {
            g.code = null;
            return error.NoCode;
        }
        if (code.len != 6 or !std.crypto.timing_safe.eql([6]u8, code[0..6].*, c.digits)) {
            c.misses += 1;
            if (c.misses >= max_misses) g.code = null;
            return error.WrongCode;
        }
        if (g.phones.items.len >= max_phones) return error.TooMany;
        g.code = null;
        const name = try g.gpa.dupe(u8, nameOf(agent));
        errdefer g.gpa.free(name);
        const now = Io.Timestamp.now(g.io, .real).nanoseconds;
        try g.phones.append(g.gpa, .{ .hash = hash(&tok), .since = @intCast(@divFloor(now, std.time.ns_per_s)), .name = name });
        g.save();
        return tok;
    }

    /// Unpairs the phone `id` names; its page is closed as it next asks.
    pub fn forget(g: *Guard, id: []const u8) bool {
        g.lock.lockUncancelable(g.io);
        defer g.lock.unlock(g.io);
        for (g.phones.items, 0..) |*p, i| if (std.mem.eql(u8, &p.id(), id)) {
            g.gpa.free(p.name);
            _ = g.phones.orderedRemove(i);
            g.save();
            return true;
        };
        return false;
    }

    /// [{"id", "name", "since"}, …]
    pub fn writePhones(g: *Guard, w: *Io.Writer) !void {
        g.lock.lockUncancelable(g.io);
        defer g.lock.unlock(g.io);
        try w.writeByte('[');
        for (g.phones.items, 0..) |*p, i| {
            if (i > 0) try w.writeByte(',');
            try w.print("{{\"id\":\"{s}\",\"name\":", .{&p.id()});
            try std.json.Stringify.encodeJsonString(p.name, .{}, w);
            try w.print(",\"since\":{d}}}", .{p.since});
        }
        try w.writeByte(']');
    }

    /// Lines of hash (hex), since, name.
    fn load(g: *Guard) !void {
        const d = g.dir orelse return;
        const p = try std.fs.path.join(g.gpa, &.{ d, file });
        defer g.gpa.free(p);
        const data = Io.Dir.cwd().readFileAlloc(g.io, p, g.gpa, .limited(64 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer g.gpa.free(data);
        var lines = std.mem.tokenizeScalar(u8, data, '\n');
        while (lines.next()) |line| {
            var f = std.mem.splitScalar(u8, line, '\t');
            const hx = f.next() orelse continue;
            const since = std.fmt.parseInt(i64, f.next() orelse continue, 10) catch continue;
            const name = std.mem.trim(u8, f.rest(), " \r");
            var h: Hash = undefined;
            if (hx.len != 64 or (std.fmt.hexToBytes(&h, hx) catch continue).len != 32) continue;
            if (g.phones.items.len >= max_phones) break;
            try g.phones.append(g.gpa, .{ .hash = h, .since = since, .name = try g.gpa.dupe(u8, if (name.len > 0) name else "Phone") });
        }
    }

    /// Under `lock`.
    fn save(g: *Guard) void {
        g.write() catch |err| std.log.warn("paired phones not kept: {t}", .{err});
    }

    fn write(g: *Guard) !void {
        const d = g.dir orelse return;
        var out: Io.Writer.Allocating = .init(g.gpa);
        defer out.deinit();
        for (g.phones.items) |p| try out.writer.print("{s}\t{d}\t{s}\n", .{ &std.fmt.bytesToHex(p.hash, .lower), p.since, p.name });
        const cwd = Io.Dir.cwd();
        try cwd.createDirPath(g.io, d);
        const p = try std.fs.path.join(g.gpa, &.{ d, file });
        defer g.gpa.free(p);
        const tmp = try std.fmt.allocPrint(g.gpa, "{s}.tmp", .{p});
        defer g.gpa.free(tmp);
        try cwd.writeFile(g.io, .{ .sub_path = tmp, .data = out.written() });
        try cwd.rename(tmp, cwd, p, g.io);
    }
};

pub fn hash(token_: []const u8) Hash {
    var out: Hash = undefined;
    std.crypto.hash.sha2.Sha256.hash(token_, &out, .{});
    return out;
}

/// The token in a Cookie header.
fn token(header: ?[]const u8) ?[]const u8 {
    var it = std.mem.tokenizeScalar(u8, header orelse return null, ';');
    while (it.next()) |kv| {
        const x = std.mem.trim(u8, kv, " ");
        if (x.len > cookie.len and std.mem.startsWith(u8, x, cookie) and x[cookie.len] == '=') return x[cookie.len + 1 ..];
    }
    return null;
}

const v6_loopback = [16]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
const v6_mapped = [12]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff };

fn loopback(a: IpAddress) bool {
    return switch (a) {
        .ip4 => |x| x.bytes[0] == 127,
        .ip6 => |x| std.mem.eql(u8, &x.bytes, &v6_loopback) or
            (std.mem.eql(u8, x.bytes[0..12], &v6_mapped) and x.bytes[12] == 127),
    };
}

/// `host[:port]`, or `[v6][:port]`, without the port.
fn hostName(h: []const u8) []const u8 {
    if (std.mem.startsWith(u8, h, "[")) return h[0 .. (std.mem.findScalar(u8, h, ']') orelse return h) + 1];
    return h[0 .. std.mem.findScalar(u8, h, ':') orelse h.len];
}

fn loopbackHost(h: []const u8) bool {
    const n = hostName(h);
    return std.ascii.eqlIgnoreCase(n, "localhost") or std.mem.eql(u8, n, "[::1]") or
        (std.mem.startsWith(u8, n, "127.") and (Io.net.Ip4Address.parse(n, 0) catch null) != null);
}

/// An Origin's host and port.
fn hostOf(origin: []const u8) []const u8 {
    const i = std.mem.find(u8, origin, "://") orelse return "";
    return origin[i + 3 ..];
}

fn sameOrigin(origin: []const u8, host: ?[]const u8) bool {
    const h = host orelse return false;
    const scheme = origin[0 .. std.mem.find(u8, origin, "://") orelse return false];
    return (std.mem.eql(u8, scheme, "http") or std.mem.eql(u8, scheme, "https")) and std.ascii.eqlIgnoreCase(hostOf(origin), h);
}

fn nameOf(agent: ?[]const u8) []const u8 {
    const a = agent orelse return "Browser";
    const kinds = [_][2][]const u8{ .{ "iPhone", "iPhone" }, .{ "iPad", "iPad" }, .{ "Android", "Android" }, .{ "Macintosh", "Mac" }, .{ "Windows", "Windows" }, .{ "Linux", "Linux" } };
    for (kinds) |k| if (std.mem.find(u8, a, k[0]) != null) return k[1];
    return "Browser";
}

const testing = std.testing;

fn ip(s: []const u8) IpAddress {
    return IpAddress.parse(s, 51000) catch unreachable;
}

test "the page here drives; another site's, or one by another name, does not" {
    var g: Guard = .init(testing.allocator, testing.io, null);
    defer g.deinit();
    const here = ip("127.0.0.1");
    try testing.expectEqual(Who.desk, g.who(.{ .peer = here, .host = "localhost:8080" }).?);
    try testing.expectEqual(Who.desk, g.who(.{ .peer = here, .host = "127.0.0.1:8080", .origin = "http://127.0.0.1:8080" }).?);
    // The dev server proxies the page from another port.
    try testing.expectEqual(Who.desk, g.who(.{ .peer = here, .host = "127.0.0.1:8090", .origin = "http://localhost:5190" }).?);
    try testing.expectEqual(Who.desk, g.who(.{ .peer = ip("::1"), .host = "[::1]:8080" }).?);
    // DNS rebinding: evil.example resolved to 127.0.0.1.
    try testing.expectEqual(Who.none, g.who(.{ .peer = here, .host = "evil.example:8080" }).?);
    try testing.expectEqual(null, g.who(.{ .peer = here, .host = "localhost:8080", .origin = "https://evil.example" }));
    try testing.expectEqual(null, g.who(.{ .peer = here, .host = "localhost:8080", .site = "cross-site" }));
    try testing.expectEqual(null, g.who(.{ .peer = here, .host = "localhost:8080", .origin = "null" }));
    // The LAN, by this computer's own name: not the desk.
    try testing.expectEqual(Who.none, g.who(.{ .peer = ip("192.168.1.20"), .host = "localhost:8080" }).?);
    try testing.expectEqual(Who.none, g.who(.{ .peer = ip("192.168.1.20"), .host = "192.168.1.5:8080", .origin = "http://192.168.1.5:8080" }).?);
}

test "a phone pairs with the code shown, once, and is forgotten" {
    var g: Guard = .init(testing.allocator, testing.io, null);
    defer g.deinit();
    const phone = ip("192.168.1.20");
    try testing.expectError(error.NoCode, g.pair("123456", null));
    const code = g.showCode();
    try testing.expectEqual(code, g.showCode());
    var wrong = code;
    wrong[0] = if (code[0] == '9') '0' else code[0] + 1;
    try testing.expectError(error.WrongCode, g.pair(&wrong, null));
    const tok = try g.pair(&code, "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X)");
    try testing.expectError(error.NoCode, g.pair(&code, null));

    var buf: [128]u8 = undefined;
    const c = try std.fmt.bufPrint(&buf, "theme=dark; djinn={s}", .{&tok});
    const from: From = .{ .peer = phone, .host = "192.168.1.5:8080", .origin = "http://192.168.1.5:8080", .cookie = c };
    try testing.expect(g.who(from).? == .phone);
    try testing.expectEqualStrings("iPhone", g.phones.items[0].name);
    try testing.expectEqual(Who.none, g.who(.{ .peer = phone, .host = "192.168.1.5:8080", .cookie = "djinn=00" }).?);
    // Its cookie on another site's page is no use.
    try testing.expectEqual(null, g.who(.{ .peer = phone, .host = "192.168.1.5:8080", .origin = "http://evil.example", .cookie = c }));

    try testing.expect(g.forget(&g.phones.items[0].id()));
    try testing.expectEqual(Who.none, g.who(from).?);
}

test "five wrong codes drop the one shown" {
    var g: Guard = .init(testing.allocator, testing.io, null);
    defer g.deinit();
    const code = g.showCode();
    var wrong = code;
    wrong[5] = if (code[5] == '9') '0' else code[5] + 1;
    for (0..max_misses) |_| try testing.expectError(error.WrongCode, g.pair(&wrong, null));
    try testing.expectError(error.NoCode, g.pair(&code, null));
}

test "paired phones are kept, as hashes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const d = buf[0..try tmp.dir.realPath(testing.io, &buf)];
    var g: Guard = .init(testing.allocator, testing.io, d);
    const code = g.showCode();
    const tok = try g.pair(&code, "Mozilla/5.0 (Linux; Android 15)");
    g.deinit();

    var again: Guard = .init(testing.allocator, testing.io, d);
    defer again.deinit();
    try testing.expectEqual(1, again.phones.items.len);
    try testing.expectEqualStrings("Android", again.phones.items[0].name);
    try testing.expect(again.paired(hash(&tok)));
    const kept = try tmp.dir.readFileAlloc(testing.io, file, testing.allocator, .limited(4096));
    defer testing.allocator.free(kept);
    try testing.expect(std.mem.find(u8, kept, &tok) == null);
}
