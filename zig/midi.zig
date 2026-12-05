//! CoreMIDI (macOS): one device's input, as whole messages with the host
//! time they arrived, and its output.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

const OSStatus = i32;
const Ref = u32;
const ItemCount = c_ulong;
const CFStringRef = *const anyopaque;
const PacketList = opaque {};
const Packet = opaque {};
const ReadProc = *const fn (list: *const PacketList, port_ctx: ?*anyopaque, src_ctx: ?*anyopaque) callconv(.c) void;

extern "c" fn MIDIClientCreate(name: CFStringRef, notify: ?*const anyopaque, ctx: ?*anyopaque, out: *Ref) OSStatus;
extern "c" fn MIDIClientDispose(client: Ref) OSStatus;
extern "c" fn MIDIInputPortCreate(client: Ref, name: CFStringRef, read: ReadProc, ctx: ?*anyopaque, out: *Ref) OSStatus;
extern "c" fn MIDIOutputPortCreate(client: Ref, name: CFStringRef, out: *Ref) OSStatus;
extern "c" fn MIDIGetNumberOfSources() ItemCount;
extern "c" fn MIDIGetSource(i: ItemCount) Ref;
extern "c" fn MIDIGetNumberOfDestinations() ItemCount;
extern "c" fn MIDIGetDestination(i: ItemCount) Ref;
extern "c" fn MIDIObjectGetStringProperty(obj: Ref, prop: CFStringRef, out: *?CFStringRef) OSStatus;
extern "c" fn MIDIPortConnectSource(port: Ref, src: Ref, ctx: ?*anyopaque) OSStatus;
extern "c" fn MIDISend(port: Ref, dest: Ref, list: *const PacketList) OSStatus;
extern "c" fn MIDIPacketListInit(list: *PacketList) *Packet;
extern "c" fn MIDIPacketListAdd(list: *PacketList, size: c_ulong, cur: *Packet, time: u64, n: c_ulong, data: [*]const u8) ?*Packet;
extern "c" const kMIDIPropertyDisplayName: CFStringRef;
extern "c" fn CFStringCreateWithCString(alloc: ?*anyopaque, s: [*:0]const u8, encoding: u32) ?CFStringRef;
extern "c" fn CFStringGetCString(s: CFStringRef, buf: [*]u8, size: c_long, encoding: u32) u8;
extern "c" fn CFRelease(x: *const anyopaque) void;
extern "c" fn mach_absolute_time() u64;
extern "c" fn CFRunLoopRunInMode(mode: CFStringRef, seconds: f64, return_after_source: u8) i32;
extern "c" const kCFRunLoopDefaultMode: CFStringRef;
extern "c" fn mach_timebase_info(info: *extern struct { numer: u32, denom: u32 }) c_int;
const utf8: u32 = 0x08000100;

/// Called on CoreMIDI's thread with each message (SysEx whole) and when it
/// arrived, in ns of Io.Clock.awake.
pub const Handler = struct {
    ctx: *anyopaque,
    on: *const fn (ctx: *anyopaque, msg: []const u8, host_ns: i64) void,
};

pub const Device = struct {
    gpa: Allocator,
    client: Ref = 0,
    in: Ref = 0,
    out: Ref = 0,
    dst: Ref,
    handler: Handler,
    numer: u64,
    denom: u64,
    sysex: [512]u8 = undefined,
    sysex_len: ?usize = null,

    /// The first source and destination whose name contains `name`.
    pub fn open(gpa: Allocator, name: []const u8, handler: Handler) !*Device {
        const src = find(MIDIGetNumberOfSources, MIDIGetSource, name) orelse return error.NoMidiSource;
        const dst = find(MIDIGetNumberOfDestinations, MIDIGetDestination, name) orelse return error.NoMidiDestination;
        var tb: extern struct { numer: u32, denom: u32 } = undefined;
        _ = mach_timebase_info(@ptrCast(&tb));
        const d = try gpa.create(Device);
        errdefer gpa.destroy(d);
        d.* = .{ .gpa = gpa, .dst = dst, .handler = handler, .numer = tb.numer, .denom = tb.denom };
        const cname = CFStringCreateWithCString(null, "djinn", utf8) orelse return error.Midi;
        defer CFRelease(cname);
        if (MIDIClientCreate(cname, null, null, &d.client) != 0) return error.Midi;
        errdefer _ = MIDIClientDispose(d.client);
        if (MIDIInputPortCreate(d.client, cname, read, d, &d.in) != 0) return error.Midi;
        if (MIDIOutputPortCreate(d.client, cname, &d.out) != 0) return error.Midi;
        if (MIDIPortConnectSource(d.in, src, null) != 0) return error.Midi;
        return d;
    }

    pub fn close(d: *Device) void {
        _ = MIDIClientDispose(d.client);
        d.gpa.destroy(d);
    }

    /// Whole messages, any number, SysEx alone.
    pub fn send(d: *Device, bytes: []const u8) void {
        var buf: [2048]u8 align(8) = undefined;
        const list: *PacketList = @ptrCast(&buf);
        const p = MIDIPacketListInit(list);
        if (MIDIPacketListAdd(list, buf.len, p, 0, @min(bytes.len, buf.len - 64), bytes.ptr) == null) return;
        _ = MIDISend(d.out, d.dst, list);
    }

    fn read(list: *const PacketList, port_ctx: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
        const d: *Device = @ptrCast(@alignCast(port_ctx.?));
        const base: [*]const u8 = @ptrCast(list);
        const count = std.mem.readInt(u32, base[0..4], .little);
        var p = base + 4;
        for (0..count) |_| {
            const time = std.mem.readInt(u64, p[0..8], .little);
            const len = std.mem.readInt(u16, p[8..10], .little);
            const data = p[10..][0..len];
            d.parse(data, d.ns(if (time != 0) time else mach_absolute_time()));
            var next = @intFromPtr(data.ptr) + len;
            if (builtin.cpu.arch.isAARCH64() or builtin.cpu.arch.isArm()) next = std.mem.alignForward(usize, next, 4);
            p = @ptrFromInt(next);
        }
    }

    fn ns(d: *const Device, ticks: u64) i64 {
        return @intCast(@as(u128, ticks) * d.numer / d.denom);
    }

    fn parse(d: *Device, data: []const u8, t: i64) void {
        var i: usize = 0;
        while (i < data.len) {
            const b = data[i];
            if (d.sysex_len) |*n| {
                if (b < 0x80 or b == 0xF7) {
                    if (n.* < d.sysex.len) d.sysex[n.*] = b;
                    n.* += 1;
                    i += 1;
                    if (b == 0xF7) {
                        d.handler.on(d.handler.ctx, d.sysex[0..@min(n.*, d.sysex.len)], t);
                        d.sysex_len = null;
                    }
                    continue;
                }
                d.sysex_len = null;
            }
            if (b == 0xF0) {
                d.sysex[0] = b;
                d.sysex_len = 1;
                i += 1;
                continue;
            }
            const len: usize = switch (b & 0xF0) {
                0x80, 0x90, 0xA0, 0xB0, 0xE0 => 3,
                0xC0, 0xD0 => 2,
                0xF0 => 1,
                else => {
                    i += 1; // stray data byte
                    continue;
                },
            };
            if (i + len > data.len) return;
            d.handler.on(d.handler.ctx, data[i..][0..len], t);
            i += len;
        }
    }
};

/// Devices plugged in or out after the process started reach it only
/// through a client with a notify proc, on the run loop of the thread that
/// made the process's first client: open this first, then `wait` on that
/// thread.
pub const Watch = struct {
    client: Ref = 0,

    pub fn open() !Watch {
        var w: Watch = .{};
        const cname = CFStringCreateWithCString(null, "djinn watch", utf8) orelse return error.Midi;
        defer CFRelease(cname);
        if (MIDIClientCreate(cname, @ptrCast(&notified), null, &w.client) != 0) return error.Midi;
        return w;
    }

    pub fn close(w: *Watch) void {
        _ = MIDIClientDispose(w.client);
    }

    /// Runs the thread's run loop for up to `seconds`.
    pub fn wait(_: *const Watch, seconds: f64) void {
        _ = CFRunLoopRunInMode(kCFRunLoopDefaultMode, seconds, 0);
    }

    /// A source and a destination whose names contain `name` are there.
    pub fn has(_: *const Watch, name: []const u8) bool {
        return find(MIDIGetNumberOfSources, MIDIGetSource, name) != null and
            find(MIDIGetNumberOfDestinations, MIDIGetDestination, name) != null;
    }

    fn notified(_: *const anyopaque, _: ?*anyopaque) callconv(.c) void {}
};

fn find(count: *const fn () callconv(.c) ItemCount, get: *const fn (ItemCount) callconv(.c) Ref, name: []const u8) ?Ref {
    var buf: [256]u8 = undefined;
    for (0..count()) |i| {
        const obj = get(i);
        var s: ?CFStringRef = null;
        if (MIDIObjectGetStringProperty(obj, kMIDIPropertyDisplayName, &s) != 0) continue;
        const str = s orelse continue;
        defer CFRelease(str);
        if (CFStringGetCString(str, &buf, buf.len, utf8) == 0) continue;
        if (std.mem.indexOf(u8, std.mem.sliceTo(&buf, 0), name) != null) return obj;
    }
    return null;
}
