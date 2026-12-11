//! MIDI in and out of one device, found by a part of its name, and a watch
//! for devices plugged in or out. Each OS has a backend in midi/ with the
//! same `Device` and `Watch`:
//!
//!   Device.open(gpa, name, handler) !*Device   first source and destination whose name contains `name`
//!   Device.close(d)
//!   Device.send(d, bytes)                      whole messages, any number, SysEx alone
//!   Watch.open() !Watch, Watch.close(w)
//!   Watch.wait(w, seconds)                     sleeps, letting plug events in
//!   Watch.has(w, name) bool                    a source and a destination named so are there
//!   Watch.sources(w, ctx, f)                   f(ctx, name) for each source
//!
//! A backend calls `Parser.feed` with the bytes it reads; the parser hands
//! whole messages to the handler. CoreMIDI (macOS), ALSA (Linux) and WinMM
//! (Windows, not yet run on a controller), see docs/porting.md.

const std = @import("std");
const builtin = @import("builtin");

const backend = switch (builtin.os.tag) {
    .macos => @import("midi/coremidi.zig"),
    .linux => @import("midi/alsa.zig"),
    .windows => @import("midi/winmm.zig"),
    else => @import("midi/none.zig"),
};

pub const Device = backend.Device;
pub const Watch = backend.Watch;
/// The backend can open devices.
pub const supported = backend.supported;

test {
    _ = backend;
}

/// Called on the backend's thread with each message (SysEx whole) and when
/// it arrived, in ns of Io.Clock.awake.
pub const Handler = struct {
    ctx: *anyopaque,
    on: *const fn (ctx: *anyopaque, msg: []const u8, host_ns: i64) void,
};

/// Bytes as read, running status and SysEx split over reads included, into
/// whole messages.
pub const Parser = struct {
    handler: Handler,
    sysex: [512]u8 = undefined,
    sysex_len: ?usize = null,
    /// The last channel status, for messages that leave it out.
    running: ?u8 = null,

    pub fn feed(p: *Parser, data: []const u8, t: i64) void {
        var i: usize = 0;
        while (i < data.len) {
            const b = data[i];
            if (p.sysex_len) |*n| {
                if (b < 0x80 or b == 0xF7) {
                    if (n.* < p.sysex.len) p.sysex[n.*] = b;
                    n.* += 1;
                    i += 1;
                    if (b == 0xF7) {
                        p.handler.on(p.handler.ctx, p.sysex[0..@min(n.*, p.sysex.len)], t);
                        p.sysex_len = null;
                    }
                    continue;
                }
                p.sysex_len = null;
            }
            if (b == 0xF0) {
                p.sysex[0] = b;
                p.sysex_len = 1;
                p.running = null;
                i += 1;
                continue;
            }
            const status, const at = if (b >= 0x80) .{ b, i + 1 } else if (p.running) |r| .{ r, i } else {
                i += 1; // stray data byte
                continue;
            };
            const len: usize = switch (status & 0xF0) {
                0x80, 0x90, 0xA0, 0xB0, 0xE0 => 2,
                0xC0, 0xD0 => 1,
                else => 0,
            };
            if (status < 0xF0) p.running = status;
            if (at + len > data.len) return;
            var msg: [3]u8 = undefined;
            msg[0] = status;
            @memcpy(msg[1..][0..len], data[at..][0..len]);
            p.handler.on(p.handler.ctx, msg[0 .. 1 + len], t);
            i = at + len;
        }
    }
};

test "whole messages, running status and SysEx" {
    const Got = struct {
        list: [8][4]u8 = undefined,
        lens: [8]usize = undefined,
        n: usize = 0,
        fn on(ctx: *anyopaque, msg: []const u8, _: i64) void {
            const g: *@This() = @ptrCast(@alignCast(ctx));
            @memcpy(g.list[g.n][0..@min(msg.len, 4)], msg[0..@min(msg.len, 4)]);
            g.lens[g.n] = msg.len;
            g.n += 1;
        }
    };
    var g: Got = .{};
    var p: Parser = .{ .handler = .{ .ctx = &g, .on = Got.on } };
    p.feed(&.{ 0x90, 60, 100, 61, 0, 0xB0, 7, 64, 0xF0, 1, 2 }, 0);
    p.feed(&.{ 3, 0xF7, 0xC1, 5 }, 0);
    try std.testing.expectEqual(5, g.n);
    try std.testing.expectEqualSlices(u8, &.{ 0x90, 60, 100 }, g.list[0][0..g.lens[0]]);
    try std.testing.expectEqualSlices(u8, &.{ 0x90, 61, 0 }, g.list[1][0..g.lens[1]]);
    try std.testing.expectEqualSlices(u8, &.{ 0xB0, 7, 64 }, g.list[2][0..g.lens[2]]);
    try std.testing.expectEqual(5, g.lens[3]);
    try std.testing.expectEqualSlices(u8, &.{ 0xC1, 5 }, g.list[4][0..g.lens[4]]);
}
