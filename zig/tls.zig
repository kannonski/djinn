//! HTTPS for the control plane: BearSSL's server engine (tls.c) driven over a
//! socket, as the Reader and Writer std.http.Server reads and writes. A
//! WebSocket reads on one thread while its pushes write on another: the
//! engine is behind a lock, which a read lets go while it waits on the socket.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.tls);

const Engine = opaque {};
extern fn seyir_tls_new(certs: [*]const [*]const u8, lens: [*]const usize, n: usize, key: *const [32]u8, seed: *const [32]u8) ?*Engine;
extern fn seyir_tls_free(t: *Engine) void;
extern fn seyir_tls_state(t: *Engine) c_uint;
extern fn seyir_tls_error(t: *Engine) c_int;
extern fn seyir_tls_buf(t: *Engine, which: Buf, len: *usize) ?[*]u8;
extern fn seyir_tls_ack(t: *Engine, which: Buf, n: usize) void;
extern fn seyir_tls_flush(t: *Engine) void;
extern fn seyir_tls_close(t: *Engine) void;

const Buf = enum(c_int) { sendrec, recvrec, sendapp, recvapp };
const closed = 0x01;
const sendrec = 0x02;
const recvrec = 0x04;
const sendapp = 0x08;
const recvapp = 0x10;

/// A certificate chain and its key, as BearSSL takes them.
pub const Creds = struct {
    ders: []const []const u8,
    ptrs: []const [*]const u8,
    lens: []const usize,
    key: [32]u8,

    /// `cert.pem` and `key` (hex) in `dir`.
    pub fn load(gpa: Allocator, io: Io, dir: []const u8) !*Creds {
        var d = try Io.Dir.cwd().openDir(io, dir, .{});
        defer d.close(io);
        const pem = try d.readFileAlloc(io, "cert.pem", gpa, .limited(64 * 1024));
        defer gpa.free(pem);
        var hex_buf: [80]u8 = undefined;
        const hex = try d.readFile(io, "key", &hex_buf);
        return fromPem(gpa, pem, std.mem.trim(u8, hex, " \r\n\t"));
    }

    pub fn fromPem(gpa: Allocator, pem: []const u8, key_hex: []const u8) !*Creds {
        var key: [32]u8 = undefined;
        if (key_hex.len != 64) return error.BadKey;
        _ = try std.fmt.hexToBytes(&key, key_hex);
        var ders: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (ders.items) |x| gpa.free(x);
            ders.deinit(gpa);
        }
        const begin = "-----BEGIN CERTIFICATE-----";
        var at: usize = 0;
        while (std.mem.findPos(u8, pem, at, begin)) |i| {
            const from = i + begin.len;
            const to = std.mem.findPos(u8, pem, from, "-----END") orelse return error.BadPem;
            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(gpa);
            for (pem[from..to]) |ch| if (!std.ascii.isWhitespace(ch)) try text.append(gpa, ch);
            const der = try gpa.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(text.items));
            errdefer gpa.free(der);
            try std.base64.standard.Decoder.decode(der, text.items);
            try ders.append(gpa, der);
            at = to;
        }
        if (ders.items.len == 0 or ders.items.len > 8) return error.BadPem;
        const c = try gpa.create(Creds);
        errdefer gpa.destroy(c);
        const ptrs = try gpa.alloc([*]const u8, ders.items.len);
        errdefer gpa.free(ptrs);
        const lens = try gpa.alloc(usize, ders.items.len);
        for (ders.items, ptrs, lens) |der, *p, *l| {
            p.* = der.ptr;
            l.* = der.len;
        }
        c.* = .{ .ders = try ders.toOwnedSlice(gpa), .ptrs = ptrs, .lens = lens, .key = key };
        return c;
    }

    pub fn destroy(c: *Creds, gpa: Allocator) void {
        for (c.ders) |x| gpa.free(x);
        gpa.free(c.ders);
        gpa.free(c.ptrs);
        gpa.free(c.lens);
        std.crypto.secureZero(u8, &c.key);
        gpa.destroy(c);
    }
};

/// One HTTPS connection: `reader` and `writer` carry the plain text.
pub const Conn = struct {
    io: Io,
    engine: *Engine,
    lock: Io.Mutex = .init,
    socket_in: Io.net.Stream.Reader,
    socket_out: Io.net.Stream.Writer,
    reader: Io.Reader,
    writer: Io.Writer,
    in_buf: [16 * 1024 + 512]u8 = undefined,
    out_buf: [512]u8 = undefined,
    read_buf: [16 * 1024]u8 = undefined,
    write_buf: [16 * 1024]u8 = undefined,

    /// `creds` is kept by the caller while the connection lasts.
    pub fn create(gpa: Allocator, io: Io, stream: Io.net.Stream, creds: *const Creds) !*Conn {
        const c = try gpa.create(Conn);
        errdefer gpa.destroy(c);
        var seed: [32]u8 = undefined;
        try io.randomSecure(&seed);
        c.* = .{
            .io = io,
            .engine = seyir_tls_new(creds.ptrs.ptr, creds.lens.ptr, creds.ptrs.len, &creds.key, &seed) orelse return error.OutOfMemory,
            .socket_in = undefined,
            .socket_out = undefined,
            .reader = .{ .vtable = &.{ .stream = stream_, .readVec = readVec }, .buffer = &c.read_buf, .seek = 0, .end = 0 },
            .writer = .{ .vtable = &.{ .drain = drain }, .buffer = &c.write_buf },
        };
        c.socket_in = stream.reader(io, &c.in_buf);
        c.socket_out = stream.writer(io, &c.out_buf);
        return c;
    }

    /// Says goodbye (close_notify) as it can, and lets go.
    pub fn destroy(c: *Conn, gpa: Allocator) void {
        c.lock.lockUncancelable(c.io);
        seyir_tls_close(c.engine);
        while (seyir_tls_state(c.engine) & sendrec != 0) c.sendRecords() catch break;
        c.lock.unlock(c.io);
        seyir_tls_free(c.engine);
        gpa.destroy(c);
    }

    fn stream_(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        _ = w;
        _ = limit;
        try fill(@alignCast(@fieldParentPtr("reader", r)));
        return 0;
    }

    fn readVec(r: *Io.Reader, data: [][]u8) Io.Reader.Error!usize {
        _ = data;
        try fill(@alignCast(@fieldParentPtr("reader", r)));
        return 0;
    }

    /// Plain text into the reader's buffer, at least a byte of it.
    fn fill(c: *Conn) Io.Reader.Error!void {
        const r = &c.reader;
        if (r.seek > 0) {
            std.mem.copyForwards(u8, r.buffer, r.buffer[r.seek..r.end]);
            r.end -= r.seek;
            r.seek = 0;
        }
        // Asked for more than fits (a head past 16 KB): no use waiting.
        if (r.end == r.buffer.len) return error.ReadFailed;
        c.lock.lockUncancelable(c.io);
        defer c.lock.unlock(c.io);
        while (true) {
            const st = seyir_tls_state(c.engine);
            if (st & closed != 0) {
                const err = seyir_tls_error(c.engine);
                if (err != 0) log.debug("closed: BearSSL error {d}", .{err});
                return error.EndOfStream;
            }
            if (st & sendrec != 0) {
                c.sendRecords() catch return error.ReadFailed;
                continue;
            }
            if (st & recvapp != 0) {
                var len: usize = 0;
                const p = seyir_tls_buf(c.engine, .recvapp, &len).?;
                const n = @min(len, r.buffer.len - r.end);
                @memcpy(r.buffer[r.end..][0..n], p[0..n]);
                r.end += n;
                seyir_tls_ack(c.engine, .recvapp, n);
                return;
            }
            if (st & recvrec != 0) {
                // The socket is waited on unlocked: a push may write meanwhile.
                c.lock.unlock(c.io);
                const got = c.socket_in.interface.peekGreedy(1);
                c.lock.lockUncancelable(c.io);
                const bytes = got catch |err| return switch (err) {
                    error.EndOfStream => error.EndOfStream,
                    error.ReadFailed => error.ReadFailed,
                };
                var len: usize = 0;
                const p = seyir_tls_buf(c.engine, .recvrec, &len) orelse continue;
                const n = @min(len, bytes.len);
                @memcpy(p[0..n], bytes[0..n]);
                seyir_tls_ack(c.engine, .recvrec, n);
                c.socket_in.interface.toss(n);
                continue;
            }
            return error.ReadFailed;
        }
    }

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const c: *Conn = @alignCast(@fieldParentPtr("writer", w));
        c.lock.lockUncancelable(c.io);
        defer c.lock.unlock(c.io);
        try c.put(w.buffered());
        w.end = 0;
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |d| {
            try c.put(d);
            n += d.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| {
            try c.put(last);
            n += last.len;
        }
        seyir_tls_flush(c.engine);
        while (seyir_tls_state(c.engine) & sendrec != 0) try c.sendRecords();
        return n;
    }

    /// Plain text into the engine, its records sent as they fill.
    fn put(c: *Conn, bytes: []const u8) Io.Writer.Error!void {
        var rest = bytes;
        while (rest.len > 0) {
            const st = seyir_tls_state(c.engine);
            if (st & closed != 0) return error.WriteFailed;
            if (st & sendapp != 0) {
                var len: usize = 0;
                const p = seyir_tls_buf(c.engine, .sendapp, &len).?;
                const n = @min(len, rest.len);
                @memcpy(p[0..n], rest[0..n]);
                seyir_tls_ack(c.engine, .sendapp, n);
                rest = rest[n..];
            } else if (st & sendrec != 0) {
                try c.sendRecords();
            } else {
                // The handshake is under way, driven by the reader.
                c.lock.unlock(c.io);
                defer c.lock.lockUncancelable(c.io);
                c.io.sleep(.fromMilliseconds(5), .awake) catch return error.WriteFailed;
            }
        }
    }

    /// Called locked.
    fn sendRecords(c: *Conn) Io.Writer.Error!void {
        var len: usize = 0;
        const p = seyir_tls_buf(c.engine, .sendrec, &len) orelse return;
        try c.socket_out.interface.writeAll(p[0..len]);
        try c.socket_out.interface.flush();
        seyir_tls_ack(c.engine, .sendrec, len);
    }
};

const testing = std.testing;

// Zig's TLS client offers no ECDSA suite for TLS 1.2: curl stands in for a browser.
test "curl asks over TLS and is answered" {
    const io = testing.io;
    const gpa = testing.allocator;
    const creds = try Creds.fromPem(gpa, @embedFile("testdata/tls/cert.pem"), std.mem.trim(u8, @embedFile("testdata/tls/key"), "\n"));
    defer creds.destroy(gpa);

    const here: Io.net.IpAddress = try .parse("127.0.0.1", 0);
    var listener = try here.listen(io, .{});
    defer listener.deinit(io);

    const Serve = struct {
        fn one(l: *Io.net.Server, cr: *const Creds) !void {
            const stream = try l.accept(testing.io);
            defer stream.close(testing.io);
            const c = try Conn.create(testing.allocator, testing.io, stream, cr);
            defer c.destroy(testing.allocator);
            var hs = std.http.Server.init(&c.reader, &c.writer);
            var req = try hs.receiveHead();
            try testing.expectEqualStrings("/hello", req.head.target);
            try req.respond("over TLS", .{ .keep_alive = false });
        }
    };
    var served = try io.concurrent(Serve.one, .{ &listener, creds });
    var done = false;
    defer if (!done) served.cancel(io) catch {};

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "https://127.0.0.1:{d}/hello", .{listener.socket.address.getPort()});
    const r = std.process.run(gpa, io, .{ .argv = &.{ "curl", "-sSk", "--max-time", "10", url } }) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    defer gpa.free(r.stdout);
    defer gpa.free(r.stderr);
    try testing.expectEqualStrings("", r.stderr);
    try testing.expectEqualStrings("over TLS", r.stdout);
    done = true;
    try served.await(io);
}
