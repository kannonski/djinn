//! The name phones reach seyir by over HTTPS, `<ip>.<id>.<base>`, and its
//! certificate, for `*.<id>.<base>`. The names Worker (cloud/) points the
//! name at the LAN address and sets the DNS challenge; Let's Encrypt signs
//! (acme.zig). In the config folder: `names`, the Worker's address and
//! access key, written by whoever deployed it (none: no name, the page
//! plain HTTP); `secret`, this install's; `tls/<directory>/`, the
//! account, the certificate and its key.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const http = std.http;
const Allocator = std.mem.Allocator;
const acme = @import("acme.zig");
const lan = @import("lan.zig");
const log = std.log.scoped(.names);

/// Renewed this long before it runs out.
const renew_s = 30 * std.time.s_per_day;

const private: Io.File.Permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600);

pub const Names = struct {
    gpa: Allocator,
    io: Io,
    dir: []const u8,
    api: []const u8,
    key: []const u8,
    secret: [64]u8,
    staging: bool,
    /// What the Worker named the address, as given; owned.
    name: ?[]u8 = null,

    /// Null when no Worker is set up (`names` missing).
    pub fn open(gpa: Allocator, io: Io, dir: []const u8, staging: bool) !?Names {
        const line = try readTrimmed(gpa, io, dir, "names", 1024) orelse return null;
        defer gpa.free(line);
        var it = std.mem.tokenizeScalar(u8, line, ' ');
        const api = it.next() orelse return error.BadNames;
        const key = it.next() orelse return error.BadNames;
        const a = try gpa.dupe(u8, std.mem.trimEnd(u8, api, "/"));
        errdefer gpa.free(a);
        return .{ .gpa = gpa, .io = io, .dir = dir, .api = a, .key = try gpa.dupe(u8, key), .secret = try secretOf(gpa, io, dir), .staging = staging };
    }

    pub fn deinit(n: *Names) void {
        n.gpa.free(n.api);
        n.gpa.free(n.key);
        if (n.name) |x| n.gpa.free(x);
    }

    /// Names this computer's LAN address now: `<ip>.<id>.<base>`.
    pub fn address(n: *Names) ![]const u8 {
        var ip_buf: [15]u8 = undefined;
        const ip = lan.address(&ip_buf) orelse return error.NoLanAddress;
        var body_buf: [160]u8 = undefined;
        const body = try std.fmt.bufPrint(&body_buf, "{{\"secret\":\"{s}\",\"ip\":\"{s}\"}}", .{ &n.secret, ip });
        const reply = try n.call("/v1/address", body);
        defer n.gpa.free(reply);
        const r = try std.json.parseFromSlice(struct { name: []const u8 }, n.gpa, reply, .{ .ignore_unknown_fields = true });
        defer r.deinit();
        if (n.name) |x| n.gpa.free(x);
        n.name = try n.gpa.dupe(u8, r.value.name);
        return n.name.?;
    }

    /// The certificate for the name's wildcard, from Let's Encrypt when there
    /// is none or it runs out within 30 days: when it runs out, Unix seconds.
    pub fn certify(n: *Names) !u64 {
        const name = n.name orelse return error.NotNamed;
        const wild = try std.fmt.allocPrint(n.gpa, "*.{s}", .{name[(std.mem.findScalar(u8, name, '.') orelse return error.BadName) + 1 ..]});
        defer n.gpa.free(wild);
        const d = try n.tlsDir();
        defer n.gpa.free(d);
        const now: u64 = @intCast(@divFloor(Io.Timestamp.now(n.io, .real).nanoseconds, std.time.ns_per_s));
        if (try readTrimmed(n.gpa, n.io, d, "cert.pem", 64 * 1024)) |pem| {
            defer n.gpa.free(pem);
            const until = acme.expiry(n.gpa, pem) catch 0;
            const named = try readTrimmed(n.gpa, n.io, d, "name", 256);
            defer if (named) |x| n.gpa.free(x);
            if (until > now + renew_s and named != null and std.mem.eql(u8, named.?, wild)) return until;
        }

        const account = try n.accountOf(d);
        defer if (account.kid) |k| n.gpa.free(k);
        var c: acme.Client = try .init(n.gpa, n.io, if (n.staging) acme.staging else acme.production, account.key, account.kid);
        defer c.deinit();
        log.info("a certificate for {s} from {s}", .{ wild, c.directory });
        const issued = c.certify(wild, .{ .ctx = n, .set = setChallenge, .clear = clearChallenge }) catch |err| {
            if (c.kid != null and account.kid == null) n.keepAccount(d, account.key, c.kid.?);
            return err;
        };
        defer n.gpa.free(issued.chain);
        if (account.kid == null) n.keepAccount(d, account.key, c.kid.?);
        const hex = std.fmt.bytesToHex(issued.key, .lower);
        try write(n.io, d, "key", &hex);
        try write(n.io, d, "cert.pem", issued.chain);
        try write(n.io, d, "name", wild);
        return acme.expiry(n.gpa, issued.chain);
    }

    /// Owned: `tls/letsencrypt` or `tls/staging` in the config folder.
    pub fn tlsDir(n: *Names) ![]u8 {
        return std.fs.path.join(n.gpa, &.{ n.dir, "tls", if (n.staging) "staging" else "letsencrypt" });
    }

    const Account = struct { key: [32]u8, kid: ?[]u8 };

    /// Its key, made the first time, and its URL once Let's Encrypt gave one.
    fn accountOf(n: *Names, d: []const u8) !Account {
        if (try readTrimmed(n.gpa, n.io, d, "account", 1024)) |line| {
            defer n.gpa.free(line);
            var it = std.mem.tokenizeScalar(u8, line, ' ');
            var key: [32]u8 = undefined;
            const hex = it.next() orelse "";
            if (hex.len == 64) if (std.fmt.hexToBytes(&key, hex)) |_| {
                return .{ .key = key, .kid = if (it.next()) |k| try n.gpa.dupe(u8, k) else null };
            } else |_| {};
        }
        var key: [32]u8 = undefined;
        while (true) {
            n.io.random(&key);
            // A scalar past the group's order is no key: rare, drawn again.
            _ = std.crypto.sign.ecdsa.EcdsaP256Sha256.SecretKey.fromBytes(key) catch continue;
            break;
        }
        const hex = std.fmt.bytesToHex(key, .lower);
        try write(n.io, d, "account", &hex);
        return .{ .key = key, .kid = null };
    }

    fn keepAccount(n: *Names, d: []const u8, key: [32]u8, kid: []const u8) void {
        const line = std.fmt.allocPrint(n.gpa, "{s} {s}", .{ &std.fmt.bytesToHex(key, .lower), kid }) catch return;
        defer n.gpa.free(line);
        write(n.io, d, "account", line) catch |err| log.warn("account not kept: {t}", .{err});
    }

    fn setChallenge(ctx: *anyopaque, value: []const u8) anyerror!void {
        const n: *Names = @ptrCast(@alignCast(ctx));
        var buf: [160]u8 = undefined;
        n.gpa.free(try n.call("/v1/acme", try std.fmt.bufPrint(&buf, "{{\"secret\":\"{s}\",\"value\":\"{s}\"}}", .{ &n.secret, value })));
    }

    fn clearChallenge(ctx: *anyopaque) void {
        const n: *Names = @ptrCast(@alignCast(ctx));
        var buf: [96]u8 = undefined;
        const body = std.fmt.bufPrint(&buf, "{{\"secret\":\"{s}\"}}", .{&n.secret}) catch unreachable;
        n.gpa.free(n.call("/v1/acme/clear", body) catch |err| return log.warn("challenge not cleared: {t}", .{err}));
    }

    /// POSTs `body` to the Worker: its reply, owned.
    fn call(n: *Names, path: []const u8, body: []const u8) ![]u8 {
        var client: http.Client = .{ .allocator = n.gpa, .io = n.io };
        defer client.deinit();
        var url_buf: [512]u8 = undefined;
        var auth_buf: [256]u8 = undefined;
        var out: Io.Writer.Allocating = .init(n.gpa);
        errdefer out.deinit();
        const res = try client.fetch(.{
            .location = .{ .url = try std.fmt.bufPrint(&url_buf, "{s}{s}", .{ n.api, path }) },
            .method = .POST,
            .payload = body,
            .headers = .{ .content_type = .{ .override = "application/json" }, .authorization = .{ .override = try std.fmt.bufPrint(&auth_buf, "Bearer {s}", .{n.key}) } },
            .response_writer = &out.writer,
        });
        if (res.status != .ok) {
            log.err("{s}: {d} {s}", .{ path, @intFromEnum(res.status), out.written() });
            return error.NamesRefused;
        }
        return out.toOwnedSlice();
    }
};

/// This install's secret, made the first time: who it is to the Worker.
fn secretOf(gpa: Allocator, io: Io, dir: []const u8) ![64]u8 {
    if (try readTrimmed(gpa, io, dir, "secret", 256)) |s| {
        defer gpa.free(s);
        var b: [32]u8 = undefined;
        if (s.len == 64) if (std.fmt.hexToBytes(&b, s)) |_| return s[0..64].* else |_| {};
    }
    var b: [32]u8 = undefined;
    try io.randomSecure(&b);
    const hex = std.fmt.bytesToHex(b, .lower);
    try write(io, dir, "secret", &hex);
    return hex;
}

/// File `name` in `dir`, trimmed; null when missing. Owned.
fn readTrimmed(gpa: Allocator, io: Io, dir: []const u8, name: []const u8, max: usize) !?[]u8 {
    const p = try std.fs.path.join(gpa, &.{ dir, name });
    defer gpa.free(p);
    const data = Io.Dir.cwd().readFileAlloc(io, p, gpa, .limited(max)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    const t = std.mem.trim(u8, data, " \r\n\t");
    std.mem.copyForwards(u8, data, t);
    return try gpa.realloc(data, t.len);
}

/// Readable by this user only, replaced whole.
fn write(io: Io, dir: []const u8, name: []const u8, data: []const u8) !void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const p = try std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, name });
    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp = try std.fmt.bufPrint(&tmp_buf, "{s}.tmp", .{p});
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, dir);
    try cwd.writeFile(io, .{ .sub_path = tmp, .data = data, .flags = .{ .permissions = private } });
    try cwd.rename(tmp, cwd, p, io);
}

const testing = std.testing;

test "an install's secret is made once and kept, readable by its user only" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const d = buf[0..try tmp.dir.realPath(testing.io, &buf)];
    const s = try secretOf(testing.allocator, testing.io, d);
    try testing.expectEqual(s, try secretOf(testing.allocator, testing.io, d));
    for (s) |ch| try testing.expect(std.ascii.isHex(ch));
    if (builtin.os.tag != .windows) {
        const st = try tmp.dir.statFile(testing.io, "secret", .{});
        try testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(st.permissions.toMode() & 0o777)));
    }
}

test "no Worker set up: no names" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const d = buf[0..try tmp.dir.realPath(testing.io, &buf)];
    try testing.expectEqual(null, try Names.open(testing.allocator, testing.io, d, true));
}

test {
    _ = &Names.address;
    _ = &Names.certify;
}
