//! std.hash.XxHash3's values at memory speed: std's loads its input a byte
//! at a time (1.5 GB/s on an M5), the longest part of a track's load.

const std = @import("std");

const Block = @Vector(8, u64);
const block = 64;
const per_scramble = 1024 / block;

const p64_1 = 0x9E3779B185EBCA87;
const p64_2 = 0xC2B2AE3D27D4EB4F;
const p64_3 = 0x165667B19E3779F9;
const p64_4 = 0x85EBCA77C2B2AE63;
const p64_5 = 0x27D4EB2F165667C5;
const p32_1 = 0x9E3779B1;
const p32_2 = 0x85EBCA77;
const p32_3 = 0xC2B2AE3D;

const default_secret: [192]u8 = .{
    0xb8, 0xfe, 0x6c, 0x39, 0x23, 0xa4, 0x4b, 0xbe, 0x7c, 0x01, 0x81, 0x2c, 0xf7, 0x21, 0xad, 0x1c,
    0xde, 0xd4, 0x6d, 0xe9, 0x83, 0x90, 0x97, 0xdb, 0x72, 0x40, 0xa4, 0xa4, 0xb7, 0xb3, 0x67, 0x1f,
    0xcb, 0x79, 0xe6, 0x4e, 0xcc, 0xc0, 0xe5, 0x78, 0x82, 0x5a, 0xd0, 0x7d, 0xcc, 0xff, 0x72, 0x21,
    0xb8, 0x08, 0x46, 0x74, 0xf7, 0x43, 0x24, 0x8e, 0xe0, 0x35, 0x90, 0xe6, 0x81, 0x3a, 0x26, 0x4c,
    0x3c, 0x28, 0x52, 0xbb, 0x91, 0xc3, 0x00, 0xcb, 0x88, 0xd0, 0x65, 0x8b, 0x1b, 0x53, 0x2e, 0xa3,
    0x71, 0x64, 0x48, 0x97, 0xa2, 0x0d, 0xf9, 0x4e, 0x38, 0x19, 0xef, 0x46, 0xa9, 0xde, 0xac, 0xd8,
    0xa8, 0xfa, 0x76, 0x3f, 0xe3, 0x9c, 0x34, 0x3f, 0xf9, 0xdc, 0xbb, 0xc7, 0xc7, 0x0b, 0x4f, 0x1d,
    0x8a, 0x51, 0xe0, 0x4b, 0xcd, 0xb4, 0x59, 0x31, 0xc8, 0x9f, 0x7e, 0xc9, 0xd9, 0x78, 0x73, 0x64,
    0xea, 0xc5, 0xac, 0x83, 0x34, 0xd3, 0xeb, 0xc3, 0xc5, 0x81, 0xa0, 0xff, 0xfa, 0x13, 0x63, 0xeb,
    0x17, 0x0d, 0xdd, 0x51, 0xb7, 0xf0, 0xda, 0x49, 0xd3, 0x16, 0x55, 0x26, 0x29, 0xd4, 0x68, 0x9e,
    0x2b, 0x16, 0xbe, 0x58, 0x7d, 0x47, 0xa1, 0xfc, 0x8f, 0xf8, 0xb8, 0xd1, 0x7a, 0xd0, 0x31, 0xce,
    0x45, 0xcb, 0x3a, 0x8f, 0x95, 0x16, 0x04, 0x28, 0xaf, 0xd7, 0xfb, 0xca, 0xbb, 0x4b, 0x40, 0x7e,
};

inline fn load(p: [*]const u8) Block {
    return @as(*align(1) const Block, @ptrCast(p)).*;
}

inline fn round(state: *Block, data: Block, secret: Block) void {
    const mixed = data ^ secret;
    state.* +%= (mixed & @as(Block, @splat(0xffffffff))) *% (mixed >> @splat(32));
    state.* +%= @shuffle(u64, data, undefined, [_]i32{ 1, 0, 3, 2, 5, 4, 7, 6 });
}

inline fn fold(a: u64, b: u64) u64 {
    const wide: [2]u64 = @bitCast(@as(u128, a) *% b);
    return wide[0] ^ wide[1];
}

pub fn hash(seed: u64, input: []const u8) u64 {
    if (input.len <= 240) return std.hash.XxHash3.hash(seed, input);
    var s: Stream = .init(seed);
    s.consume(input[0 .. (input.len - 1) / block * block]);
    return s.digest(input.len, input[input.len - block ..].ptr);
}

pub const Stream = struct {
    seed: u64,
    secret: [192]u8,
    state: Block = .{ p32_3, p64_1, p64_2, p64_3, p64_4, p32_2, p64_5, p32_1 },
    /// Blocks since the last scramble.
    consumed: usize = 0,
    buffer: [256]u8 = undefined,
    buffered: usize = 0,
    total: usize = 0,

    pub fn init(seed: u64) Stream {
        var s: Stream = .{ .seed = seed, .secret = undefined };
        const add: Block = .{ seed, 0 -% seed, seed, 0 -% seed, seed, 0 -% seed, seed, 0 -% seed };
        for (0..3) |i| s.secret[i * block ..][0..block].* = @bitCast(load(default_secret[i * block ..].ptr) +% add);
        return s;
    }

    /// As std's, which keeps the last block at the end of `buffer`.
    pub fn update(s: *Stream, input: []const u8) void {
        s.total += input.len;
        const room = s.buffer.len - s.buffered;
        if (input.len <= room) {
            @memcpy(s.buffer[s.buffered..][0..input.len], input);
            s.buffered += input.len;
            return;
        }
        var c = input;
        if (s.buffered > 0) {
            @memcpy(s.buffer[s.buffered..], c[0..room]);
            c = c[room..];
            s.consume(&s.buffer);
            s.buffered = 0;
        }
        if (c.len > s.buffer.len) {
            const n = (c.len - 1) / block * block;
            s.consume(c[0..n]);
            c = c[n..];
            @memcpy(s.buffer[s.buffer.len - block ..], (c.ptr - block)[0..block]);
        }
        @memcpy(s.buffer[0..c.len], c);
        s.buffered = c.len;
    }

    pub fn final(s: *const Stream) u64 {
        if (s.total <= 240) return std.hash.XxHash3.hash(s.seed, s.buffer[0..s.total]);
        var t = s.*;
        if (t.buffered >= block) {
            t.consume(s.buffer[0 .. (s.buffered - 1) / block * block]);
            return t.digest(s.total, s.buffer[s.buffered - block ..].ptr);
        }
        var last: [block]u8 = undefined;
        const from_end = block - s.buffered;
        @memcpy(last[0..from_end], s.buffer[s.buffer.len - from_end ..]);
        @memcpy(last[from_end..], s.buffer[0..s.buffered]);
        return t.digest(s.total, &last);
    }

    /// Whole blocks.
    fn consume(s: *Stream, bytes: []const u8) void {
        var p = bytes.ptr;
        var n = bytes.len / block;
        var state = s.state;
        while (n > 0) {
            const k = @min(n, per_scramble - s.consumed);
            for (0..k) |i| round(&state, load(p + block * i), load(s.secret[8 * (s.consumed + i) ..].ptr));
            p += block * k;
            n -= k;
            s.consumed += k;
            if (s.consumed == per_scramble) {
                state ^= state >> @splat(47);
                state ^= load(s.secret[192 - block ..].ptr);
                state *%= @as(Block, @splat(p32_1));
                s.consumed = 0;
            }
        }
        s.state = state;
    }

    fn digest(s: *Stream, total: usize, last: [*]const u8) u64 {
        round(&s.state, load(last), load(s.secret[192 - block - 7 ..].ptr));
        s.state ^= load(s.secret[11..].ptr);
        var r: u64 = p64_1 *% @as(u64, total);
        inline for (0..4) |i| r +%= fold(s.state[2 * i], s.state[2 * i + 1]);
        r = (r ^ (r >> 37)) *% 0x165667919E3779F9;
        return r ^ (r >> 32);
    }
};

test "the values of std's XxHash3" {
    var prng = std.Random.DefaultPrng.init(7);
    const r = prng.random();
    var data: [6000]u8 = undefined;
    r.bytes(&data);
    for (0..3000) |_| {
        const len = r.uintLessThan(usize, data.len);
        const seed = r.int(u64);
        const in = data[r.uintLessThan(usize, data.len - len + 1)..][0..len];
        try std.testing.expectEqual(std.hash.XxHash3.hash(seed, in), hash(seed, in));
        var a = std.hash.XxHash3.init(seed);
        var b: Stream = .init(seed);
        var rest = in;
        while (rest.len > 0) {
            const k = @min(rest.len, r.uintLessThan(usize, 700) + 1);
            a.update(rest[0..k]);
            b.update(rest[0..k]);
            rest = rest[k..];
            try std.testing.expectEqual(a.final(), b.final());
        }
        try std.testing.expectEqual(a.final(), b.final());
    }
}
