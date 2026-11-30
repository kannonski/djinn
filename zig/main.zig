//! djinn: the engine host. Plays the two decks on an audio device and serves
//! the phone's web app and control plane.

const std = @import("std");
const djinn = @import("djinn");
const output = @import("output.zig");
const Server = @import("server.zig").Server;
const Io = std.Io;

const usage =
    \\usage: djinn [options]
    \\       djinn --list-devices
    \\
    \\  --port N         control plane port (default 8080)
    \\  --device NAME    output device, case-insensitive substring
    \\  --rate HZ        sample rate (default: the device's)
    \\  --period FRAMES  frames per device period (default: 10 ms)
    \\  --periods N      periods in the device buffer (default: 3)
    \\  --exclusive      open the hardware directly (ALSA hw:, WASAPI exclusive)
    \\  --verbose        backend messages
    \\  --marks DIR      where tracks' cue points and loops are kept
    \\                   (default ~/.local/share/djinn/marks)
    \\  --stems DIR      where tracks' stems are kept, split by djinn-stems
    \\                   (zig build stems) when missing (default ~/.cache/djinn/stems)
    \\
;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var cfg: output.Config = .{};
    var port: u16 = 8080;
    var marks_path: ?[]const u8 = null;
    if (init.environ_map.get("XDG_DATA_HOME")) |x| {
        marks_path = try std.fs.path.join(init.arena.allocator(), &.{ x, "djinn/marks" });
    } else if (init.environ_map.get("HOME")) |h| {
        marks_path = try std.fs.path.join(init.arena.allocator(), &.{ h, ".local/share/djinn/marks" });
    }
    var stems_path: ?[]const u8 = null;
    if (init.environ_map.get("XDG_CACHE_HOME")) |x| {
        stems_path = try std.fs.path.join(init.arena.allocator(), &.{ x, "djinn/stems" });
    } else if (init.environ_map.get("HOME")) |h| {
        stems_path = try std.fs.path.join(init.arena.allocator(), &.{ h, ".cache/djinn/stems" });
    }
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (eql(a, "--list-devices")) {
            const r = output.list({}, printDevice);
            if (r != 0) {
                std.log.err("audio output: {s}", .{output.errorText(r)});
                return error.AudioOutput;
            }
            return;
        } else if (eql(a, "--exclusive")) {
            cfg.exclusive = 1;
        } else if (eql(a, "--verbose")) {
            cfg.verbose = 1;
        } else if (eql(a, "--device")) {
            cfg.device = (try value(args, &i)).ptr;
        } else if (eql(a, "--marks")) {
            marks_path = try value(args, &i);
        } else if (eql(a, "--stems")) {
            stems_path = try value(args, &i);
        } else if (eql(a, "--port")) {
            port = try std.fmt.parseInt(u16, try value(args, &i), 10);
        } else if (eql(a, "--rate")) {
            cfg.sample_rate = try std.fmt.parseInt(u32, try value(args, &i), 10);
        } else if (eql(a, "--period")) {
            cfg.period_frames = try std.fmt.parseInt(u32, try value(args, &i), 10);
        } else if (eql(a, "--periods")) {
            cfg.periods = try std.fmt.parseInt(u32, try value(args, &i), 10);
        } else {
            return usageError();
        }
    }

    var engine: djinn.engine.Engine = .init(gpa, io);
    const out = try output.Output.open(gpa, io, &engine, cfg);
    defer out.close();
    try out.start();
    const info = out.info;
    std.log.info("output: {s} ({s}), {d} Hz, {d}ch, period {d} × {d}", .{ info.name, info.backend, info.sample_rate, info.channels, info.period_frames, info.periods });

    // djinn-stems next to this binary, else on PATH.
    var tool: []const u8 = "djinn-stems";
    if (std.process.executableDirPathAlloc(io, init.arena.allocator())) |dir| {
        const p = try std.fs.path.join(init.arena.allocator(), &.{ dir, "djinn-stems" });
        if (std.Io.Dir.cwd().access(io, p, .{})) |_| tool = p else |_| {}
    } else |_| {}
    const stems: ?Server.StemsConfig = if (stems_path) |p| .{ .path = p, .tool = tool } else null;

    var server = try Server.init(gpa, io, &engine, out, marks_path, stems);
    defer server.deinit();
    var host_buf: [std.posix.HOST_NAME_MAX]u8 = undefined;
    const host = std.posix.gethostname(&host_buf) catch "localhost";
    // macOS and Avahi answer for <hostname>.local on the LAN.
    std.log.info("control plane: http://{s}{s}:{d}", .{ host, if (std.mem.findScalar(u8, host, '.') == null) ".local" else "", port });
    try server.serve(try .parse("0.0.0.0", port));
}

fn printDevice(_: void, d: output.Device) void {
    std.debug.print("{s} {s}\n", .{ if (d.default) "*" else " ", d.name });
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn value(args: []const [:0]const u8, i: *usize) ![:0]const u8 {
    i.* += 1;
    if (i.* >= args.len) return usageError();
    return args[i.*];
}

fn usageError() error{Usage} {
    std.debug.print("{s}", .{usage});
    return error.Usage;
}

test {
    _ = @import("server.zig");
}
