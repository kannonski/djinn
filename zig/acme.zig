//! A Let's Encrypt client (RFC 8555) for one name, proved by a DNS challenge
//! the caller sets (names.zig, through the names Worker). Keys are ECDSA
//! P-256: the account's signs the requests (JWS, ES256), the certificate's
//! is made here and never leaves.

const std = @import("std");
const Io = std.Io;
const http = std.http;
const Allocator = std.mem.Allocator;
const P256 = std.crypto.sign.ecdsa.EcdsaP256Sha256;
const Sha256 = std.crypto.hash.sha2.Sha256;
const b64 = std.base64.url_safe_no_pad;
const log = std.log.scoped(.acme);

pub const production = "https://acme-v02.api.letsencrypt.org/directory";
/// Certificates browsers don't trust, under limits that leave room to try.
pub const staging = "https://acme-staging-v02.api.letsencrypt.org/directory";

/// Seconds the challenge takes to reach the name servers, and more.
const dns_settle_s = 20;
const poll_s = 3;
const max_polls = 60;

/// Sets and clears the TXT record `_acme-challenge.<name>`.
pub const Dns = struct {
    ctx: *anyopaque,
    set: *const fn (ctx: *anyopaque, value: []const u8) anyerror!void,
    clear: *const fn (ctx: *anyopaque) void,
};

pub const Issued = struct {
    /// The certificate's private key.
    key: [32]u8,
    /// The certificate and its issuers, PEM. Owned.
    chain: []u8,
};

pub const Client = struct {
    gpa: Allocator,
    io: Io,
    http: http.Client,
    directory: []const u8,
    account: P256.KeyPair,
    /// The account's URL, once it is known; owned.
    kid: ?[]u8 = null,
    nonce: ?[]u8 = null,

    pub fn init(gpa: Allocator, io: Io, directory: []const u8, account: [32]u8, kid: ?[]const u8) !Client {
        return .{
            .gpa = gpa,
            .io = io,
            .http = .{ .allocator = gpa, .io = io },
            .directory = directory,
            .account = try .fromSecretKey(try .fromBytes(account)),
            .kid = if (kid) |k| try gpa.dupe(u8, k) else null,
        };
    }

    pub fn deinit(c: *Client) void {
        c.http.deinit();
        if (c.kid) |k| c.gpa.free(k);
        if (c.nonce) |n| c.gpa.free(n);
    }

    /// A certificate for `name` (`*.` for a wildcard).
    pub fn certify(c: *Client, name: []const u8, dns: Dns) !Issued {
        var arena_state: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();

        const dir = try c.json(a, Directory, (try c.get(a, c.directory)).body);
        try c.newNonce(dir.newNonce);
        if (c.kid == null) {
            const r = try c.post(a, dir.newAccount, "{\"termsOfServiceAgreed\":true}", .jwk, null);
            c.kid = try c.gpa.dupe(u8, r.location orelse return error.NoAccountUrl);
            log.info("account {s}", .{c.kid.?});
        }

        const ids = try std.fmt.allocPrint(a, "{{\"identifiers\":[{{\"type\":\"dns\",\"value\":\"{s}\"}}]}}", .{name});
        const placed = try c.post(a, dir.newOrder, ids, .kid, null);
        const order_url = placed.location orelse return error.NoOrderUrl;
        var order = try c.json(a, Order, placed.body);

        for (order.authorizations) |url| try c.prove(a, url, dns);

        const key: P256.KeyPair = .generate(c.io);
        const csr = try request(a, name, key);
        const fin = try std.fmt.allocPrint(a, "{{\"csr\":\"{s}\"}}", .{try encode(a, csr)});
        order = try c.json(a, Order, (try c.post(a, order.finalize, fin, .kid, null)).body);
        var polls: usize = 0;
        while (!std.mem.eql(u8, order.status, "valid")) : (polls += 1) {
            if (std.mem.eql(u8, order.status, "invalid") or polls == max_polls) return error.OrderFailed;
            try c.io.sleep(.fromSeconds(poll_s), .awake);
            order = try c.json(a, Order, (try c.post(a, order_url, "", .kid, null)).body);
        }
        const cert = try c.post(a, order.certificate orelse return error.NoCertificate, "", .kid, "application/pem-certificate-chain");
        return .{ .key = key.secret_key.toBytes(), .chain = try c.gpa.dupe(u8, cert.body) };
    }

    /// Answers the authorization at `url` by its DNS challenge.
    fn prove(c: *Client, a: Allocator, url: []const u8, dns: Dns) !void {
        var authz = try c.json(a, Authorization, (try c.post(a, url, "", .kid, null)).body);
        if (std.mem.eql(u8, authz.status, "valid")) return;
        const ch = for (authz.challenges) |x| {
            if (std.mem.eql(u8, x.type, "dns-01")) break x;
        } else return error.NoDnsChallenge;

        var digest: [32]u8 = undefined;
        Sha256.hash(try std.fmt.allocPrint(a, "{s}.{s}", .{ ch.token, &c.thumbprint() }), &digest, .{});
        var value: [43]u8 = undefined;
        _ = b64.Encoder.encode(&value, &digest);
        try dns.set(dns.ctx, &value);
        defer dns.clear(dns.ctx);
        try c.io.sleep(.fromSeconds(dns_settle_s), .awake);

        _ = try c.post(a, ch.url, "{}", .kid, null);
        var polls: usize = 0;
        while (true) : (polls += 1) {
            try c.io.sleep(.fromSeconds(poll_s), .awake);
            authz = try c.json(a, Authorization, (try c.post(a, url, "", .kid, null)).body);
            if (std.mem.eql(u8, authz.status, "valid")) return;
            if (!std.mem.eql(u8, authz.status, "pending") or polls == max_polls) {
                for (authz.challenges) |x| if (x.@"error") |e| log.err("{s}: {s}", .{ e.type, e.detail });
                return error.ChallengeFailed;
            }
        }
    }

    /// The account key's JWK thumbprint (RFC 7638), base64url.
    fn thumbprint(c: *Client) [43]u8 {
        var buf: [160]u8 = undefined;
        var digest: [32]u8 = undefined;
        Sha256.hash(c.jwk(&buf), &digest, .{});
        var out: [43]u8 = undefined;
        _ = b64.Encoder.encode(&out, &digest);
        return out;
    }

    /// Its members in the order the thumbprint asks.
    fn jwk(c: *Client, buf: *[160]u8) []const u8 {
        const p = c.account.public_key.toUncompressedSec1();
        var x: [43]u8 = undefined;
        var y: [43]u8 = undefined;
        _ = b64.Encoder.encode(&x, p[1..33]);
        _ = b64.Encoder.encode(&y, p[33..65]);
        return std.fmt.bufPrint(buf, "{{\"crv\":\"P-256\",\"kty\":\"EC\",\"x\":\"{s}\",\"y\":\"{s}\"}}", .{ &x, &y }) catch unreachable;
    }

    const Reply = struct { status: http.Status, body: []u8, location: ?[]u8 };

    fn get(c: *Client, a: Allocator, url: []const u8) !Reply {
        var req = try c.http.request(.GET, try std.Uri.parse(url), .{ .headers = headers, .redirect_behavior = .unhandled });
        defer req.deinit();
        try req.sendBodiless();
        return c.reply(a, &req);
    }

    fn newNonce(c: *Client, url: []const u8) !void {
        var req = try c.http.request(.HEAD, try std.Uri.parse(url), .{ .headers = headers, .redirect_behavior = .unhandled });
        defer req.deinit();
        try req.sendBodiless();
        var res = try req.receiveHead(&.{});
        var it = res.head.iterateHeaders();
        while (it.next()) |h| if (std.ascii.eqlIgnoreCase(h.name, "replay-nonce")) try c.setNonce(h.value);
        if (c.nonce == null) return error.NoNonce;
    }

    fn setNonce(c: *Client, n: []const u8) !void {
        if (c.nonce) |old| c.gpa.free(old);
        c.nonce = try c.gpa.dupe(u8, n);
    }

    /// POSTs `payload` signed, "" for a POST-as-GET; once more on a stale nonce.
    fn post(c: *Client, a: Allocator, url: []const u8, payload: []const u8, by: enum { jwk, kid }, accept: ?[]const u8) !Reply {
        var tries: usize = 0;
        while (true) : (tries += 1) {
            var jwk_buf: [160]u8 = undefined;
            const who = switch (by) {
                .jwk => try std.fmt.allocPrint(a, "\"jwk\":{s}", .{c.jwk(&jwk_buf)}),
                .kid => try std.fmt.allocPrint(a, "\"kid\":\"{s}\"", .{c.kid.?}),
            };
            const protected = try encode(a, try std.fmt.allocPrint(a, "{{\"alg\":\"ES256\",{s},\"nonce\":\"{s}\",\"url\":\"{s}\"}}", .{ who, c.nonce orelse return error.NoNonce, url }));
            const body64 = try encode(a, payload);
            const signed = try std.fmt.allocPrint(a, "{s}.{s}", .{ protected, body64 });
            const sig = try c.account.sign(signed, null);
            const body = try std.fmt.allocPrint(a, "{{\"protected\":\"{s}\",\"payload\":\"{s}\",\"signature\":\"{s}\"}}", .{ protected, body64, try encode(a, &sig.toBytes()) });

            var req = try c.http.request(.POST, try std.Uri.parse(url), .{
                .headers = .{ .content_type = .{ .override = "application/jose+json" }, .accept_encoding = headers.accept_encoding, .user_agent = headers.user_agent },
                .extra_headers = if (accept) |x| &.{.{ .name = "accept", .value = x }} else &.{},
                .redirect_behavior = .unhandled,
            });
            defer req.deinit();
            try req.sendBodyComplete(body);
            const r = try c.reply(a, &req);
            if (@intFromEnum(r.status) < 400) return r;
            const p = std.json.parseFromSliceLeaky(Problem, a, r.body, .{ .ignore_unknown_fields = true }) catch Problem{};
            if (std.mem.endsWith(u8, p.type, ":badNonce") and tries == 0) continue;
            log.err("{s}: {d} {s}: {s}", .{ url, @intFromEnum(r.status), p.type, p.detail });
            return error.AcmeRefused;
        }
    }

    /// The reply's body, its Location, and its nonce kept for the next request.
    fn reply(c: *Client, a: Allocator, req: *http.Client.Request) !Reply {
        var res = try req.receiveHead(&.{});
        var location: ?[]u8 = null;
        var it = res.head.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "replay-nonce")) try c.setNonce(h.value);
            if (std.ascii.eqlIgnoreCase(h.name, "location")) location = try a.dupe(u8, h.value);
        }
        const status = res.head.status;
        var body: Io.Writer.Allocating = .init(a);
        var transfer: [64]u8 = undefined;
        _ = res.reader(&transfer).streamRemaining(&body.writer) catch |err| switch (err) {
            error.ReadFailed => return res.bodyErr().?,
            else => |e| return e,
        };
        return .{ .status = status, .body = body.written(), .location = location };
    }

    fn json(_: *Client, a: Allocator, comptime T: type, body: []const u8) !T {
        return std.json.parseFromSliceLeaky(T, a, body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    }
};

const headers: http.Client.Request.Headers = .{ .accept_encoding = .{ .override = "identity" }, .user_agent = .{ .override = "seyir" } };

const Directory = struct { newNonce: []const u8, newAccount: []const u8, newOrder: []const u8 };
const Order = struct { status: []const u8, authorizations: []const []const u8 = &.{}, finalize: []const u8 = "", certificate: ?[]const u8 = null };
const Problem = struct { type: []const u8 = "", detail: []const u8 = "" };
const Authorization = struct {
    status: []const u8,
    challenges: []const struct { type: []const u8, url: []const u8, token: []const u8 = "", @"error": ?Problem = null } = &.{},
};

fn encode(a: Allocator, bytes: []const u8) ![]u8 {
    const out = try a.alloc(u8, b64.Encoder.calcSize(bytes.len));
    _ = b64.Encoder.encode(out, bytes);
    return out;
}

// A CSR (PKCS #10) in DER: what is asked of the certificate, signed by its key.

/// Tag, length, then the parts.
fn tlv(a: Allocator, tag: u8, parts: []const []const u8) ![]u8 {
    var n: usize = 0;
    for (parts) |p| n += p.len;
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, tag);
    if (n < 0x80) {
        try out.append(a, @intCast(n));
    } else if (n <= 0xff) {
        try out.appendSlice(a, &.{ 0x81, @intCast(n) });
    } else {
        try out.appendSlice(a, &.{ 0x82, @intCast(n >> 8), @intCast(n & 0xff) });
    }
    for (parts) |p| try out.appendSlice(a, p);
    return out.items;
}

const seq = 0x30;
const set = 0x31;
const oid_ec_public_key = [_]u8{ 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01 };
const oid_p256 = [_]u8{ 0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07 };
const oid_ecdsa_sha256 = [_]u8{ 0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02 };
const oid_extension_request = [_]u8{ 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x09, 0x0e };
const oid_subject_alt_name = [_]u8{ 0x06, 0x03, 0x55, 0x1d, 0x11 };
const oid_common_name = [_]u8{ 0x06, 0x03, 0x55, 0x04, 0x03 };

/// For `name`, its subject's common name and its one DNS name.
fn request(a: Allocator, name: []const u8, key: P256.KeyPair) ![]u8 {
    const subject = try tlv(a, seq, &.{try tlv(a, set, &.{try tlv(a, seq, &.{ &oid_common_name, try tlv(a, 0x0c, &.{name}) })})});
    const point = key.public_key.toUncompressedSec1();
    const spki = try tlv(a, seq, &.{ try tlv(a, seq, &.{ &oid_ec_public_key, &oid_p256 }), try tlv(a, 0x03, &.{ &.{0}, &point }) });
    const san = try tlv(a, seq, &.{ &oid_subject_alt_name, try tlv(a, 0x04, &.{try tlv(a, seq, &.{try tlv(a, 0x82, &.{name})})}) });
    const attrs = try tlv(a, 0xa0, &.{try tlv(a, seq, &.{ &oid_extension_request, try tlv(a, set, &.{try tlv(a, seq, &.{san})}) })});
    const info = try tlv(a, seq, &.{ &.{ 0x02, 0x01, 0x00 }, subject, spki, attrs });
    var der: [P256.Signature.der_encoded_length_max]u8 = undefined;
    const sig = (try key.sign(info, null)).toDer(&der);
    return tlv(a, seq, &.{ info, try tlv(a, seq, &.{&oid_ecdsa_sha256}), try tlv(a, 0x03, &.{ &.{0}, sig }) });
}

/// The end of a certificate's validity, Unix seconds: the first in `pem`.
pub fn expiry(gpa: Allocator, pem: []const u8) !u64 {
    const begin = "-----BEGIN CERTIFICATE-----";
    const from = (std.mem.find(u8, pem, begin) orelse return error.NoCertificate) + begin.len;
    const to = std.mem.findPos(u8, pem, from, "-----END") orelse return error.NoCertificate;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    for (pem[from..to]) |ch| if (!std.ascii.isWhitespace(ch)) try text.append(gpa, ch);
    const der = try gpa.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(text.items));
    defer gpa.free(der);
    try std.base64.standard.Decoder.decode(der, text.items);
    const parsed = try std.crypto.Certificate.parse(.{ .buffer = der, .index = 0 });
    return parsed.validity.not_after;
}

const testing = std.testing;

test "a CSR names what is asked and is signed by the certificate's key" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const key: P256.KeyPair = .generate(testing.io);
    const name = "*.yb3fh34xkqhlvytt.seyir.example.com";
    const csr = try request(a, name, key);

    // SEQUENCE { info, algorithm, BIT STRING }: the signature checks against info.
    const der = std.crypto.Certificate.der;
    const top = try der.Element.parse(csr, 0);
    try testing.expectEqual(csr.len, top.slice.end);
    const info = try der.Element.parse(csr, top.slice.start);
    const alg = try der.Element.parse(csr, info.slice.end);
    const bits = try der.Element.parse(csr, alg.slice.end);
    try testing.expectEqual(@as(u8, 0), csr[bits.slice.start]);
    const sig: P256.Signature = try .fromDer(csr[bits.slice.start + 1 .. bits.slice.end]);
    try sig.verify(csr[top.slice.start..info.slice.end], key.public_key);
    // The name, as subject and as the DNS name asked for.
    try testing.expectEqual(2, std.mem.count(u8, csr, name));
    try testing.expect(std.mem.find(u8, csr, &key.public_key.toUncompressedSec1()) != null);
}

test "a JWK thumbprint is base64url of 43" {
    var c = try Client.init(testing.allocator, testing.io, staging, @splat(7), null);
    defer c.deinit();
    var buf: [160]u8 = undefined;
    const j = c.jwk(&buf);
    try testing.expect(std.mem.startsWith(u8, j, "{\"crv\":\"P-256\",\"kty\":\"EC\",\"x\":\""));
    const t = c.thumbprint();
    for (t) |ch| try testing.expect(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_');
}

test {
    _ = &Client.certify;
}
