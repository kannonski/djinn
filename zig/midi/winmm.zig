//! The Windows backend of midi.zig, on WinMM. A controller is two devices
//! there, an input and an output, each found by a part of its name (WinMM
//! keeps 31 characters of it). Input reaches a callback on WinMM's thread:
//! short messages, and SysEx in buffers handed back once read. WinMM tells
//! nothing of devices plugged in or out: `Watch` reads the lists again each
//! time it is asked.

const std = @import("std");
const windows = std.os.windows;
const midi = @import("../midi.zig");
const Allocator = std.mem.Allocator;

pub const supported = true;

const MMRESULT = u32;
const HMIDIIN = *opaque {};
const HMIDIOUT = *opaque {};

const InCaps = extern struct { mid: u16, pid: u16, version: u32, name: [32]u16, support: u32 };
const OutCaps = extern struct { mid: u16, pid: u16, version: u32, name: [32]u16, technology: u16, voices: u16, notes: u16, channel_mask: u16, support: u32 };

/// MIDIHDR.
const Header = extern struct {
    data: [*]u8,
    len: u32,
    recorded: u32 = 0,
    user: usize = 0,
    flags: u32 = 0,
    next: ?*Header = null,
    reserved: usize = 0,
    offset: u32 = 0,
    reserved2: [8]usize = @splat(0),
};

// As Windows' headers lay them out: checked by any build for Windows.
comptime {
    std.debug.assert(@sizeOf(Header) == if (@sizeOf(usize) == 8) 120 else 64);
    std.debug.assert(@sizeOf(InCaps) == 76 and @sizeOf(OutCaps) == 84);
}

const InProc = *const fn (h: HMIDIIN, msg: u32, instance: usize, p1: usize, p2: usize) callconv(.winapi) void;

extern "winmm" fn midiInGetNumDevs() callconv(.winapi) u32;
extern "winmm" fn midiInGetDevCapsW(id: usize, caps: *InCaps, size: u32) callconv(.winapi) MMRESULT;
extern "winmm" fn midiOutGetNumDevs() callconv(.winapi) u32;
extern "winmm" fn midiOutGetDevCapsW(id: usize, caps: *OutCaps, size: u32) callconv(.winapi) MMRESULT;
extern "winmm" fn midiInOpen(out: *?HMIDIIN, id: u32, callback: usize, instance: usize, flags: u32) callconv(.winapi) MMRESULT;
extern "winmm" fn midiInStart(h: HMIDIIN) callconv(.winapi) MMRESULT;
extern "winmm" fn midiInStop(h: HMIDIIN) callconv(.winapi) MMRESULT;
extern "winmm" fn midiInReset(h: HMIDIIN) callconv(.winapi) MMRESULT;
extern "winmm" fn midiInClose(h: HMIDIIN) callconv(.winapi) MMRESULT;
extern "winmm" fn midiInPrepareHeader(h: HMIDIIN, hdr: *Header, size: u32) callconv(.winapi) MMRESULT;
extern "winmm" fn midiInUnprepareHeader(h: HMIDIIN, hdr: *Header, size: u32) callconv(.winapi) MMRESULT;
extern "winmm" fn midiInAddBuffer(h: HMIDIIN, hdr: *Header, size: u32) callconv(.winapi) MMRESULT;
extern "winmm" fn midiOutOpen(out: *?HMIDIOUT, id: u32, callback: usize, instance: usize, flags: u32) callconv(.winapi) MMRESULT;
extern "winmm" fn midiOutShortMsg(h: HMIDIOUT, msg: u32) callconv(.winapi) MMRESULT;
extern "winmm" fn midiOutLongMsg(h: HMIDIOUT, hdr: *Header, size: u32) callconv(.winapi) MMRESULT;
extern "winmm" fn midiOutPrepareHeader(h: HMIDIOUT, hdr: *Header, size: u32) callconv(.winapi) MMRESULT;
extern "winmm" fn midiOutUnprepareHeader(h: HMIDIOUT, hdr: *Header, size: u32) callconv(.winapi) MMRESULT;
extern "winmm" fn midiOutReset(h: HMIDIOUT) callconv(.winapi) MMRESULT;
extern "winmm" fn midiOutClose(h: HMIDIOUT) callconv(.winapi) MMRESULT;
extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;

const callback_function = 0x00030000;
const mim_data = 0x3C3;
const mim_longdata = 0x3C4;
const mim_moredata = 0x3CC;
const mhdr_done = 1;
const mmsyserr_allocated = 4;
const midierr_stillplaying = 65;

pub const Device = struct {
    gpa: Allocator,
    in: HMIDIIN,
    out: HMIDIOUT,
    parser: midi.Parser,
    /// SysEx comes into these, each handed back to WinMM once read.
    bufs: [4][1024]u8 = undefined,
    heads: [4]Header = undefined,
    prepared: usize = 0,
    closing: std.atomic.Value(bool) = .init(false),
    /// A SysEx on its way out: one at a time.
    long: std.atomic.Value(bool) = .init(false),

    /// The first input and output whose names contain `name`.
    pub fn open(gpa: Allocator, name: []const u8, handler: midi.Handler) !*Device {
        const in_id = findIn(name) orelse return error.NoMidiSource;
        const out_id = findOut(name) orelse return error.NoMidiDestination;
        const d = try gpa.create(Device);
        errdefer gpa.destroy(d);
        d.* = .{ .gpa = gpa, .in = undefined, .out = undefined, .parser = .{ .handler = handler } };
        var out: ?HMIDIOUT = null;
        try check(midiOutOpen(&out, out_id, 0, 0, 0));
        d.out = out.?;
        errdefer _ = midiOutClose(d.out);
        var in: ?HMIDIIN = null;
        try check(midiInOpen(&in, in_id, @intFromPtr(@as(InProc, &incoming)), @intFromPtr(d), callback_function));
        d.in = in.?;
        errdefer d.shutIn();
        for (&d.heads, &d.bufs) |*h, *b| {
            h.* = .{ .data = b, .len = b.len };
            try check(midiInPrepareHeader(d.in, h, @sizeOf(Header)));
            d.prepared += 1;
            try check(midiInAddBuffer(d.in, h, @sizeOf(Header)));
        }
        try check(midiInStart(d.in));
        return d;
    }

    pub fn close(d: *Device) void {
        d.shutIn();
        _ = midiOutReset(d.out);
        _ = midiOutClose(d.out);
        d.gpa.destroy(d);
    }

    /// The buffers come back marked done on reset, unread.
    fn shutIn(d: *Device) void {
        d.closing.store(true, .release);
        _ = midiInStop(d.in);
        _ = midiInReset(d.in);
        for (d.heads[0..d.prepared]) |*h| _ = midiInUnprepareHeader(d.in, h, @sizeOf(Header));
        _ = midiInClose(d.in);
    }

    /// Whole messages, any number, SysEx alone.
    pub fn send(d: *Device, bytes: []const u8) void {
        if (bytes.len == 0) return;
        if (bytes[0] == 0xF0) return d.sendLong(bytes);
        var i: usize = 0;
        var running: u8 = 0;
        while (i < bytes.len) {
            var status = bytes[i];
            if (status >= 0x80) {
                i += 1;
            } else if (running != 0) status = running else {
                i += 1;
                continue;
            }
            if (status < 0xF0) running = status;
            const n = shortLen(status) - 1;
            if (i + n > bytes.len) return;
            _ = midiOutShortMsg(d.out, pack(status, bytes[i..][0..n]));
            i += n;
        }
    }

    fn sendLong(d: *Device, bytes: []const u8) void {
        while (d.long.cmpxchgWeak(false, true, .acquire, .monotonic) != null) Sleep(0);
        defer d.long.store(false, .release);
        var buf: [2048]u8 = undefined;
        const n: u32 = @intCast(@min(bytes.len, buf.len));
        @memcpy(buf[0..n], bytes[0..n]);
        var h: Header = .{ .data = &buf, .len = n, .recorded = n };
        if (midiOutPrepareHeader(d.out, &h, @sizeOf(Header)) != 0) return;
        if (midiOutLongMsg(d.out, &h, @sizeOf(Header)) == 0) {
            var ms: u32 = 0;
            while (@as(*volatile u32, &h.flags).* & mhdr_done == 0 and ms < 1000) : (ms += 1) Sleep(1);
        }
        // Still going after a second: taken back, as the buffer is this frame's.
        if (midiOutUnprepareHeader(d.out, &h, @sizeOf(Header)) == midierr_stillplaying) {
            _ = midiOutReset(d.out);
            _ = midiOutUnprepareHeader(d.out, &h, @sizeOf(Header));
        }
    }

    fn incoming(h: HMIDIIN, msg: u32, instance: usize, p1: usize, _: usize) callconv(.winapi) void {
        const d: *Device = @ptrFromInt(instance);
        switch (msg) {
            mim_data, mim_moredata => {
                const b: [3]u8 = .{ @truncate(p1), @truncate(p1 >> 8), @truncate(p1 >> 16) };
                d.parser.feed(b[0..shortLen(b[0])], nowNs());
            },
            mim_longdata => {
                const hdr: *Header = @ptrFromInt(p1);
                if (hdr.recorded > 0) d.parser.feed(hdr.data[0..hdr.recorded], nowNs());
                if (!d.closing.load(.acquire)) {
                    hdr.recorded = 0;
                    _ = midiInAddBuffer(h, hdr, @sizeOf(Header));
                }
            },
            else => {},
        }
    }
};

pub const Watch = struct {
    pub fn open() !Watch {
        return .{};
    }

    pub fn close(_: *Watch) void {}

    pub fn wait(_: *const Watch, seconds: f64) void {
        Sleep(@intFromFloat(std.math.clamp(seconds, 0, 3600) * 1000));
    }

    /// An input and an output whose names contain `name` are there.
    pub fn has(_: *const Watch, name: []const u8) bool {
        return findIn(name) != null and findOut(name) != null;
    }

    /// Each input's name, with `ctx`.
    pub fn sources(_: *const Watch, ctx: anytype, f: fn (@TypeOf(ctx), []const u8) void) void {
        var buf: [128]u8 = undefined;
        for (0..midiInGetNumDevs()) |i| {
            var c: InCaps = undefined;
            if (midiInGetDevCapsW(i, &c, @sizeOf(InCaps)) == 0) f(ctx, utf8(&c.name, &buf));
        }
    }
};

fn check(r: MMRESULT) !void {
    return switch (r) {
        0 => {},
        // Another app has it: WinMM lets one open an input at a time.
        mmsyserr_allocated => error.MidiBusy,
        else => error.Midi,
    };
}

fn findIn(name: []const u8) ?u32 {
    var buf: [128]u8 = undefined;
    for (0..midiInGetNumDevs()) |i| {
        var c: InCaps = undefined;
        if (midiInGetDevCapsW(i, &c, @sizeOf(InCaps)) != 0) continue;
        if (std.mem.indexOf(u8, utf8(&c.name, &buf), name) != null) return @intCast(i);
    }
    return null;
}

fn findOut(name: []const u8) ?u32 {
    var buf: [128]u8 = undefined;
    for (0..midiOutGetNumDevs()) |i| {
        var c: OutCaps = undefined;
        if (midiOutGetDevCapsW(i, &c, @sizeOf(OutCaps)) != 0) continue;
        if (std.mem.indexOf(u8, utf8(&c.name, &buf), name) != null) return @intCast(i);
    }
    return null;
}

fn utf8(name: *const [32]u16, buf: *[128]u8) []const u8 {
    const n = std.unicode.utf16LeToUtf8(buf, std.mem.sliceTo(name, 0)) catch return "";
    return buf[0..n];
}

/// Bytes in a short message with status `s`, the status too.
fn shortLen(s: u8) usize {
    return switch (s) {
        0x80...0xBF, 0xE0...0xEF, 0xF2 => 3,
        0xC0...0xDF, 0xF1, 0xF3 => 2,
        else => 1,
    };
}

/// midiOutShortMsg's: the status in the low byte, then the data.
fn pack(status: u8, data: []const u8) u32 {
    var m: u32 = status;
    for (data, 1..) |x, k| m |= @as(u32, x) << @intCast(8 * k);
    return m;
}

/// Io.Clock.awake's ns, as std reads it on Windows.
fn nowNs() i64 {
    var qpf: windows.LARGE_INTEGER = undefined;
    var qpc: windows.LARGE_INTEGER = undefined;
    _ = windows.ntdll.RtlQueryPerformanceFrequency(&qpf);
    _ = windows.ntdll.RtlQueryPerformanceCounter(&qpc);
    const f: u64 = @bitCast(qpf);
    const c: u64 = @bitCast(qpc);
    if (f == 10_000_000) return @intCast(c * 100);
    const scale = @as(u64, std.time.ns_per_s << 32) / @as(u32, @intCast(f));
    return @intCast((@as(u96, c) * scale) >> 32);
}

test "short messages packed as WinMM takes them, each its length" {
    try std.testing.expectEqual(@as(u32, 0x00403C90), pack(0x90, &.{ 0x3C, 0x40 }));
    try std.testing.expectEqual(@as(u32, 0x000005C1), pack(0xC1, &.{0x05}));
    try std.testing.expectEqual(@as(usize, 3), shortLen(0xB0));
    try std.testing.expectEqual(@as(usize, 2), shortLen(0xD3));
    try std.testing.expectEqual(@as(usize, 1), shortLen(0xF8));
}
