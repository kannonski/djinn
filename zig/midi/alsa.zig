//! The Linux backend of midi.zig, on ALSA's sequencer: libasound is loaded
//! with dlopen, as miniaudio loads it, so djinn builds without its headers
//! and starts without it (controllers are then not seen).

const std = @import("std");
const midi = @import("../midi.zig");
const Allocator = std.mem.Allocator;

pub const supported = true;

const Seq = opaque {};
const ClientInfo = opaque {};
const PortInfo = opaque {};
const Coder = opaque {};

const Addr = extern struct { client: u8, port: u8 };

/// snd_seq_event_t: 28 bytes; `data` is a union the coder reads and writes.
const Event = extern struct {
    type: u8 = 0,
    flags: u8 = 0,
    tag: u8 = 0,
    queue: u8 = 0,
    time: [2]u32 = .{ 0, 0 },
    source: Addr = .{ .client = 0, .port = 0 },
    dest: Addr = .{ .client = 0, .port = 0 },
    data: [3]u32 = .{ 0, 0, 0 },
};

const open_duplex = 3;
const nonblock = 1;
const cap_read = 1 << 0;
const cap_write = 1 << 1;
const cap_subs_read = 1 << 5;
const cap_subs_write = 1 << 6;
const cap_no_export = 1 << 7;
const type_application = 1 << 20;
const address_subscribers = 254;
const address_unknown = 253;
const queue_direct = 253;
const event_none = 255;

/// The functions used, each `snd_` + its field name.
const Alsa = struct {
    seq_open: *const fn (*?*Seq, [*:0]const u8, c_int, c_int) callconv(.c) c_int,
    seq_close: *const fn (*Seq) callconv(.c) c_int,
    seq_set_client_name: *const fn (*Seq, [*:0]const u8) callconv(.c) c_int,
    seq_client_id: *const fn (*Seq) callconv(.c) c_int,
    seq_create_simple_port: *const fn (*Seq, [*:0]const u8, c_uint, c_uint) callconv(.c) c_int,
    seq_connect_from: *const fn (*Seq, c_int, c_int, c_int) callconv(.c) c_int,
    seq_connect_to: *const fn (*Seq, c_int, c_int, c_int) callconv(.c) c_int,
    seq_client_info_malloc: *const fn (*?*ClientInfo) callconv(.c) c_int,
    seq_client_info_free: *const fn (*ClientInfo) callconv(.c) void,
    seq_client_info_set_client: *const fn (*ClientInfo, c_int) callconv(.c) void,
    seq_client_info_get_client: *const fn (*const ClientInfo) callconv(.c) c_int,
    seq_client_info_get_name: *const fn (*ClientInfo) callconv(.c) [*:0]const u8,
    seq_query_next_client: *const fn (*Seq, *ClientInfo) callconv(.c) c_int,
    seq_port_info_malloc: *const fn (*?*PortInfo) callconv(.c) c_int,
    seq_port_info_free: *const fn (*PortInfo) callconv(.c) void,
    seq_port_info_set_client: *const fn (*PortInfo, c_int) callconv(.c) void,
    seq_port_info_set_port: *const fn (*PortInfo, c_int) callconv(.c) void,
    seq_port_info_get_port: *const fn (*const PortInfo) callconv(.c) c_int,
    seq_port_info_get_name: *const fn (*const PortInfo) callconv(.c) [*:0]const u8,
    seq_port_info_get_capability: *const fn (*const PortInfo) callconv(.c) c_uint,
    seq_query_next_port: *const fn (*Seq, *PortInfo) callconv(.c) c_int,
    seq_event_input: *const fn (*Seq, *?*Event) callconv(.c) c_int,
    seq_event_output_direct: *const fn (*Seq, *Event) callconv(.c) c_int,
    seq_poll_descriptors: *const fn (*Seq, [*]std.posix.pollfd, c_uint, c_short) callconv(.c) c_int,
    midi_event_new: *const fn (usize, *?*Coder) callconv(.c) c_int,
    midi_event_free: *const fn (*Coder) callconv(.c) void,
    midi_event_no_status: *const fn (*Coder, c_int) callconv(.c) void,
    midi_event_encode: *const fn (*Coder, [*]const u8, c_long, *Event) callconv(.c) c_long,
    midi_event_decode: *const fn (*Coder, [*]u8, c_long, *const Event) callconv(.c) c_long,
};

var alsa: ?Alsa = null;
var loading: std.c.pthread_mutex_t = .{};

fn lib() !*const Alsa {
    _ = std.c.pthread_mutex_lock(&loading);
    defer _ = std.c.pthread_mutex_unlock(&loading);
    if (alsa) |*a| return a;
    var dl = std.DynLib.open("libasound.so.2") catch return error.NoAlsa;
    var a: Alsa = undefined;
    const info = @typeInfo(Alsa).@"struct";
    inline for (info.field_names, info.field_types) |name, T| {
        @field(a, name) = dl.lookup(T, "snd_" ++ name) orelse {
            dl.close();
            return error.NoAlsa;
        };
    }
    alsa = a; // the library stays loaded
    return &alsa.?;
}

/// A sequencer client with one port of its own, not offered to others.
const Client = struct {
    a: *const Alsa,
    seq: *Seq,
    id: c_int,
    port: c_int,

    fn open(name: [*:0]const u8, caps: c_uint) !Client {
        const a = try lib();
        var seq: ?*Seq = null;
        if (a.seq_open(&seq, "default", open_duplex, nonblock) < 0) return error.NoSequencer;
        errdefer _ = a.seq_close(seq.?);
        _ = a.seq_set_client_name(seq.?, name);
        const port = a.seq_create_simple_port(seq.?, name, caps | cap_no_export, type_application);
        if (port < 0) return error.Midi;
        return .{ .a = a, .seq = seq.?, .id = a.seq_client_id(seq.?), .port = port };
    }

    fn close(c: *Client) void {
        _ = c.a.seq_close(c.seq);
    }

    /// Waits up to `ms` for events, then hands each to `f`.
    fn take(c: *const Client, ms: i32, ctx: anytype, f: fn (@TypeOf(ctx), *const Event) void) void {
        var fds: [4]std.posix.pollfd = undefined;
        const n = c.a.seq_poll_descriptors(c.seq, &fds, fds.len, std.posix.POLL.IN);
        if (n <= 0) return;
        _ = std.posix.poll(fds[0..@intCast(n)], ms) catch return;
        while (true) {
            var ev: ?*Event = null;
            const r = c.a.seq_event_input(c.seq, &ev);
            if (r == -@as(c_int, @intFromEnum(std.posix.E.NOSPC))) continue; // overrun: what was lost is lost
            if (r < 0) return;
            if (ev) |e| f(ctx, e);
        }
    }

    /// The first port of another client whose name contains `name` and that
    /// has `caps`.
    fn find(c: *const Client, name: []const u8, caps: c_uint) ?Addr {
        var it = Ports.init(c) orelse return null;
        defer it.deinit();
        while (it.next(caps)) |p| {
            var port = p;
            if (port.matches(name)) return port.addr;
        }
        return null;
    }
};

const Port = struct {
    addr: Addr,
    client_name: []const u8,
    port_name: []const u8,
    label_buf: [256]u8 = undefined,

    /// Its port name, after its client's when that doesn't start it (USB
    /// devices name their ports after themselves).
    fn label(p: *Port) []const u8 {
        if (std.mem.startsWith(u8, p.port_name, p.client_name)) return p.port_name;
        return std.fmt.bufPrint(&p.label_buf, "{s} {s}", .{ p.client_name, p.port_name }) catch p.port_name;
    }

    fn matches(p: *Port, name: []const u8) bool {
        return std.mem.indexOf(u8, p.label(), name) != null;
    }
};

/// Other clients' ports, skipping System (its timer and announcements).
const Ports = struct {
    c: *const Client,
    ci: *ClientInfo,
    pi: *PortInfo,
    in_client: bool = false,

    fn init(c: *const Client) ?Ports {
        var ci: ?*ClientInfo = null;
        var pi: ?*PortInfo = null;
        if (c.a.seq_client_info_malloc(&ci) < 0) return null;
        if (c.a.seq_port_info_malloc(&pi) < 0) {
            c.a.seq_client_info_free(ci.?);
            return null;
        }
        c.a.seq_client_info_set_client(ci.?, -1);
        return .{ .c = c, .ci = ci.?, .pi = pi.? };
    }

    fn deinit(it: *Ports) void {
        it.c.a.seq_client_info_free(it.ci);
        it.c.a.seq_port_info_free(it.pi);
    }

    fn next(it: *Ports, caps: c_uint) ?Port {
        const a = it.c.a;
        while (true) {
            if (!it.in_client) {
                if (a.seq_query_next_client(it.c.seq, it.ci) < 0) return null;
                const id = a.seq_client_info_get_client(it.ci);
                if (id == 0 or id == it.c.id) continue;
                a.seq_port_info_set_client(it.pi, id);
                a.seq_port_info_set_port(it.pi, -1);
                it.in_client = true;
            }
            if (a.seq_query_next_port(it.c.seq, it.pi) < 0) {
                it.in_client = false;
                continue;
            }
            if (a.seq_port_info_get_capability(it.pi) & caps != caps) continue;
            return .{
                .addr = .{ .client = @intCast(a.seq_client_info_get_client(it.ci)), .port = @intCast(a.seq_port_info_get_port(it.pi)) },
                .client_name = std.mem.span(a.seq_client_info_get_name(it.ci)),
                .port_name = std.mem.span(a.seq_port_info_get_name(it.pi)),
            };
        }
    }
};

const source_caps = cap_read | cap_subs_read;
const dest_caps = cap_write | cap_subs_write;

fn awakeNs() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * std.time.ns_per_s + ts.nsec;
}

pub const Device = struct {
    gpa: Allocator,
    client: Client,
    decoder: *Coder,
    encoder: *Coder,
    sending: std.c.pthread_mutex_t = .{},
    parser: midi.Parser,
    reader: std.Thread = undefined,
    done: std.atomic.Value(bool) = .init(false),

    /// The first source and destination whose name contains `name`.
    pub fn open(gpa: Allocator, name: []const u8, handler: midi.Handler) !*Device {
        var client = try Client.open("djinn", cap_read | cap_write);
        errdefer client.close();
        const a = client.a;
        const src = client.find(name, source_caps) orelse return error.NoMidiSource;
        const dst = client.find(name, dest_caps) orelse return error.NoMidiDestination;
        if (a.seq_connect_from(client.seq, client.port, src.client, src.port) < 0) return error.Midi;
        if (a.seq_connect_to(client.seq, client.port, dst.client, dst.port) < 0) return error.Midi;
        var decoder: ?*Coder = null;
        if (a.midi_event_new(1024, &decoder) < 0) return error.Midi;
        errdefer a.midi_event_free(decoder.?);
        a.midi_event_no_status(decoder.?, 1);
        var encoder: ?*Coder = null;
        if (a.midi_event_new(1024, &encoder) < 0) return error.Midi;
        errdefer a.midi_event_free(encoder.?);
        const d = try gpa.create(Device);
        errdefer gpa.destroy(d);
        d.* = .{ .gpa = gpa, .client = client, .decoder = decoder.?, .encoder = encoder.?, .parser = .{ .handler = handler } };
        d.reader = try std.Thread.spawn(.{}, read, .{d});
        return d;
    }

    pub fn close(d: *Device) void {
        d.done.store(true, .release);
        d.reader.join();
        const a = d.client.a;
        a.midi_event_free(d.decoder);
        a.midi_event_free(d.encoder);
        d.client.close();
        d.gpa.destroy(d);
    }

    /// Whole messages, any number, SysEx alone.
    pub fn send(d: *Device, bytes: []const u8) void {
        _ = std.c.pthread_mutex_lock(&d.sending);
        defer _ = std.c.pthread_mutex_unlock(&d.sending);
        const a = d.client.a;
        var rest = bytes;
        while (rest.len > 0) {
            var ev: Event = .{};
            const n = a.midi_event_encode(d.encoder, rest.ptr, @intCast(rest.len), &ev);
            if (n <= 0) return;
            rest = rest[@intCast(n)..];
            if (ev.type == event_none) continue; // not whole yet
            ev.source.port = @intCast(d.client.port);
            ev.dest = .{ .client = address_subscribers, .port = address_unknown };
            ev.queue = queue_direct;
            _ = a.seq_event_output_direct(d.client.seq, &ev);
        }
    }

    fn read(d: *Device) void {
        while (!d.done.load(.acquire)) d.client.take(100, d, got);
    }

    fn got(d: *Device, ev: *const Event) void {
        var buf: [1024]u8 = undefined;
        const n = d.client.a.midi_event_decode(d.decoder, &buf, buf.len, ev);
        if (n > 0) d.parser.feed(buf[0..@intCast(n)], awakeNs());
    }
};

/// Hears System's announcements, so `wait` ends when a device comes or goes.
pub const Watch = struct {
    client: Client,

    pub fn open() !Watch {
        var client = try Client.open("djinn watch", cap_write);
        errdefer client.close();
        if (client.a.seq_connect_from(client.seq, client.port, 0, 1) < 0) return error.Midi;
        return .{ .client = client };
    }

    pub fn close(w: *Watch) void {
        w.client.close();
    }

    pub fn wait(w: *const Watch, seconds: f64) void {
        w.client.take(@intFromFloat(seconds * 1000), {}, struct {
            fn skip(_: void, _: *const Event) void {}
        }.skip);
    }

    /// A source and a destination whose names contain `name` are there.
    pub fn has(w: *const Watch, name: []const u8) bool {
        return w.client.find(name, source_caps) != null and w.client.find(name, dest_caps) != null;
    }

    /// Each source's name, with `ctx`.
    pub fn sources(w: *const Watch, ctx: anytype, f: fn (@TypeOf(ctx), []const u8) void) void {
        var it = Ports.init(&w.client) orelse return;
        defer it.deinit();
        while (it.next(source_caps)) |p| {
            var port = p;
            f(ctx, port.label());
        }
    }
};

test "messages and SysEx through ALSA's Midi Through and back" {
    var w = Watch.open() catch return error.SkipZigTest; // no sequencer here
    defer w.close();
    if (!w.has("Midi Through")) return error.SkipZigTest;
    const Got = struct {
        buf: [64]u8 = undefined,
        len: std.atomic.Value(usize) = .init(0),
        fn on(ctx: *anyopaque, msg: []const u8, _: i64) void {
            const g: *@This() = @ptrCast(@alignCast(ctx));
            const at = g.len.load(.acquire);
            @memcpy(g.buf[at..][0..msg.len], msg);
            g.len.store(at + msg.len, .release);
        }
    };
    var g: Got = .{};
    const d = try Device.open(std.testing.allocator, "Midi Through", .{ .ctx = &g, .on = Got.on });
    defer d.close();
    const sent = [_]u8{ 0x90, 60, 100, 0xB0, 7, 64, 0xF0, 0x00, 0x20, 0x7F, 0x05, 0xF7, 0xE0, 0, 64 };
    d.send(&sent);
    for (0..200) |_| {
        if (g.len.load(.acquire) >= sent.len) break;
        w.wait(0.01);
    }
    try std.testing.expectEqualSlices(u8, &sent, g.buf[0..g.len.load(.acquire)]);
}
