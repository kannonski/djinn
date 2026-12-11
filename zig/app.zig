//! seyir as a Mac app (zig build app): opened from the Finder, it serves
//! with no Terminal, logs to ~/Library/Logs/seyir, opens the browser on
//! itself, and keeps an item in the menu bar to open it again or quit.
//! AppKit keeps the main thread; the host runs beside it.

const std = @import("std");
const Io = std.Io;

/// As main.zig has it: 8080 unless --port says.
var port: u16 = 8080;
var url_buf: [32]u8 = undefined;
var url: [:0]const u8 = "";
/// Set once the browser was opened: a host started again for another
/// library (main.zig) does not open it twice.
const opened_env = "SEYIR_APP_OPENED";

/// Started from seyir.app.
pub fn launched(init: std.process.Init) bool {
    const exe = std.process.executablePathAlloc(init.io, init.arena.allocator()) catch return false;
    return std.mem.indexOf(u8, exe, ".app/Contents/MacOS/") != null;
}

pub fn run(init: std.process.Init, host: *const fn (std.process.Init) anyerror!void) !void {
    const io = init.io;
    const args = init.minimal.args.vector;
    for (args[0 .. args.len - 1], args[1..]) |a, b| if (std.mem.eql(u8, std.mem.sliceTo(a, 0), "--port")) {
        port = std.fmt.parseInt(u16, std.mem.sliceTo(b, 0), 10) catch port;
    };
    url = try std.fmt.bufPrintSentinel(&url_buf, "http://localhost:{d}/", .{port}, 0);
    logToFile(init);
    if (answers(io)) {
        // Another seyir serves already, from a Terminal maybe.
        openBrowser(io);
        return;
    }
    const thread = try std.Thread.spawn(.{}, serve, .{ init, host });
    thread.detach();
    if (init.environ_map.get(opened_env) == null) {
        const opener = try std.Thread.spawn(.{}, openOnceUp, .{io});
        opener.detach();
    }
    menuBar();
}

fn serve(init: std.process.Init, host: *const fn (std.process.Init) anyerror!void) void {
    host(init) catch |err| {
        std.log.err("seyir stopped: {t}", .{err});
        std.process.exit(1);
    };
    std.process.exit(0);
}

fn answers(io: Io) bool {
    const addr: Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = port } };
    const s = addr.connect(io, .{ .mode = .stream }) catch return false;
    s.close(io);
    return true;
}

fn openOnceUp(io: Io) void {
    for (0..600) |_| {
        if (answers(io)) {
            openBrowser(io);
            _ = setenv(opened_env, "1", 1);
            return;
        }
        io.sleep(.fromMilliseconds(200), .awake) catch return;
    }
}

fn openBrowser(io: Io) void {
    var child = std.process.spawn(io, .{ .argv = &.{ "/usr/bin/open", url }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch return;
    _ = child.wait(io) catch {};
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

/// stdout and stderr to ~/Library/Logs/seyir/seyir.log; one before kept as
/// seyir.old.log once it passes 20 MB.
fn logToFile(init: std.process.Init) void {
    const io = init.io;
    const home = init.environ_map.get("HOME") orelse return;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = std.fmt.bufPrint(&buf, "{s}/Library/Logs/seyir", .{home}) catch return;
    var d = Io.Dir.cwd().createDirPathOpen(io, dir, .{}) catch return;
    defer d.close(io);
    if (d.statFile(io, "seyir.log", .{})) |st| {
        if (st.size > 20 << 20) d.rename("seyir.log", d, "seyir.old.log", io) catch {};
    } else |_| {}
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const p = std.fmt.bufPrintSentinel(&path_buf, "{s}/seyir.log", .{dir}, 0) catch return;
    const fd = std.c.open(p, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true }, @as(std.c.mode_t, 0o644));
    if (fd < 0) return;
    _ = std.c.dup2(fd, 1);
    _ = std.c.dup2(fd, 2);
    _ = std.c.close(fd);
}

// ── AppKit, through the Objective-C runtime ─────────

const Id = ?*anyopaque;
const Sel = *anyopaque;

extern "c" fn objc_getClass(name: [*:0]const u8) Id;
extern "c" fn sel_registerName(name: [*:0]const u8) Sel;
extern "c" fn objc_msgSend() void;
extern "c" fn objc_allocateClassPair(super: Id, name: [*:0]const u8, extra: usize) Id;
extern "c" fn objc_registerClassPair(cls: Id) void;
extern "c" fn class_addMethod(cls: Id, sel: Sel, imp: *const anyopaque, types: [*:0]const u8) bool;

fn cls(name: [*:0]const u8) Id {
    return objc_getClass(name);
}

fn sel(name: [*:0]const u8) Sel {
    return sel_registerName(name);
}

/// `[obj s]` with `args`, returning `R`.
fn msg(comptime R: type, obj: Id, s: [*:0]const u8, args: anytype) R {
    const A = @TypeOf(args);
    const t = @typeInfo(A).@"struct".field_types;
    const F = switch (t.len) {
        0 => *const fn (Id, Sel) callconv(.c) R,
        1 => *const fn (Id, Sel, t[0]) callconv(.c) R,
        2 => *const fn (Id, Sel, t[0], t[1]) callconv(.c) R,
        3 => *const fn (Id, Sel, t[0], t[1], t[2]) callconv(.c) R,
        else => @compileError("more arguments"),
    };
    const call: F = @ptrCast(&objc_msgSend);
    return @call(.auto, call, .{ obj, sel(s) } ++ args);
}

fn str(s: [*:0]const u8) Id {
    return msg(Id, cls("NSString"), "stringWithUTF8String:", .{s});
}

fn item(title: [*:0]const u8, action: ?Sel, key: [*:0]const u8) Id {
    return msg(Id, msg(Id, cls("NSMenuItem"), "alloc", .{}), "initWithTitle:action:keyEquivalent:", .{ str(title), action, str(key) });
}

fn openAction(_: Id, _: Sel, _: Id) callconv(.c) void {
    const ws = msg(Id, cls("NSWorkspace"), "sharedWorkspace", .{});
    _ = msg(bool, ws, "openURL:", .{msg(Id, cls("NSURL"), "URLWithString:", .{str(url)})});
}

/// Opened again from the Finder or the Dock while it runs.
fn reopen(self: Id, s: Sel, _: Id, _: bool) callconv(.c) bool {
    openAction(self, s, null);
    return false;
}

/// The menu-bar item, then AppKit's loop, for good.
fn menuBar() void {
    const app = msg(Id, cls("NSApplication"), "sharedApplication", .{});
    // Accessory: no Dock icon, no menus of its own.
    msg(void, app, "setActivationPolicy:", .{@as(isize, 1)});

    const Delegate = objc_allocateClassPair(cls("NSObject"), "SeyirDelegate", 0);
    _ = class_addMethod(Delegate, sel("openSeyir:"), @ptrCast(&openAction), "v@:@");
    _ = class_addMethod(Delegate, sel("applicationShouldHandleReopen:hasVisibleWindows:"), @ptrCast(&reopen), "B@:@B");
    objc_registerClassPair(Delegate);
    const delegate = msg(Id, msg(Id, Delegate, "alloc", .{}), "init", .{});
    msg(void, app, "setDelegate:", .{delegate});

    const bar = msg(Id, cls("NSStatusBar"), "systemStatusBar", .{});
    // NSVariableStatusItemLength
    const status = msg(Id, msg(Id, bar, "statusItemWithLength:", .{@as(f64, -1)}), "retain", .{});
    const button = msg(Id, status, "button", .{});
    const image = msg(Id, cls("NSImage"), "imageWithSystemSymbolName:accessibilityDescription:", .{ str("music.note"), str("seyir") });
    msg(void, image, "setTemplate:", .{true});
    msg(void, button, "setImage:", .{image});

    const menu = msg(Id, msg(Id, cls("NSMenu"), "alloc", .{}), "init", .{});
    var title: [40]u8 = undefined;
    msg(void, menu, "addItem:", .{item(std.fmt.bufPrintSentinel(&title, "seyir · localhost:{d}", .{port}, 0) catch "seyir", null, "")});
    msg(void, menu, "addItem:", .{msg(Id, cls("NSMenuItem"), "separatorItem", .{})});
    const open = item("Open seyir", sel("openSeyir:"), "o");
    msg(void, open, "setTarget:", .{delegate});
    msg(void, menu, "addItem:", .{open});
    msg(void, menu, "addItem:", .{msg(Id, cls("NSMenuItem"), "separatorItem", .{})});
    msg(void, menu, "addItem:", .{item("Quit seyir", sel("terminate:"), "q")});
    msg(void, status, "setMenu:", .{menu});

    msg(void, app, "run", .{});
}
