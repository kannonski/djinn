//! The address a phone on the same network reaches this computer at: its
//! IPv4 on the LAN. Android browsers don't all resolve `<host>.local`.

const std = @import("std");

const Ifaddrs = extern struct {
    next: ?*Ifaddrs,
    name: [*:0]const u8,
    flags: c_uint,
    addr: ?*std.c.sockaddr,
    netmask: ?*std.c.sockaddr,
    dstaddr: ?*std.c.sockaddr,
    data: ?*anyopaque,
};
extern "c" fn getifaddrs(out: *?*Ifaddrs) c_int;
extern "c" fn freeifaddrs(ifa: ?*Ifaddrs) void;

const iff_up = 0x1;
const iff_loopback = 0x8;

/// Its IPv4 on the LAN, dotted, in `buf`: an Ethernet or Wi-Fi one (en*)
/// first, else any other but a VPN's; null with none.
pub fn address(buf: *[15]u8) ?[]const u8 {
    if (@import("builtin").os.tag == .windows) return null; // GetAdaptersAddresses, once ported
    var list: ?*Ifaddrs = null;
    if (getifaddrs(&list) != 0) return null;
    defer freeifaddrs(list);
    var best: ?[4]u8 = null;
    var it = list;
    while (it) |i| : (it = i.next) {
        const a = i.addr orelse continue;
        if (a.family != std.c.AF.INET or i.flags & iff_up == 0 or i.flags & iff_loopback != 0) continue;
        const name = std.mem.span(i.name);
        if (std.mem.startsWith(u8, name, "utun") or std.mem.startsWith(u8, name, "ipsec") or std.mem.startsWith(u8, name, "ppp")) continue;
        const in: *const std.c.sockaddr.in = @ptrCast(@alignCast(a));
        const ip: [4]u8 = @bitCast(in.addr);
        // Link-local: no DHCP answered.
        if (ip[0] == 169 and ip[1] == 254) continue;
        if (std.mem.startsWith(u8, name, "en")) {
            best = ip;
            break;
        }
        if (best == null) best = ip;
    }
    const ip = best orelse return null;
    return std.fmt.bufPrint(buf, "{d}.{d}.{d}.{d}", .{ ip[0], ip[1], ip[2], ip[3] }) catch null;
}

test "an address, dotted, when the computer has one" {
    var buf: [15]u8 = undefined;
    if (address(&buf)) |a| {
        var parts = std.mem.splitScalar(u8, a, '.');
        var n: usize = 0;
        while (parts.next()) |p| : (n += 1) _ = try std.fmt.parseInt(u8, p, 10);
        try std.testing.expectEqual(4, n);
    }
}
