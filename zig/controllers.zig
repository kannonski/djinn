//! Controllers: seyir watches for one to be plugged in and plays the decks
//! from it. Two kinds:
//!
//!   - native, in code, for what a file can't say (rane.zig: motor platters,
//!     its displays, Serato's protocol);
//!   - mapped (mapping.zig): a JSON file in controllers/, built in, or in the
//!     config dir's controllers/, which wins over a built-in one.
//!
//! A controller that names its sound card makes it the output while it is
//! plugged in; unplugged, the decks pause and the output goes back.

const std = @import("std");
const seyir = @import("seyir");
const midi = @import("midi.zig");
const mapping = @import("mapping.zig");
const output = @import("output.zig");
const rane = @import("rane.zig");
const Server = @import("server.zig").Server;
const Library = @import("library.zig").Library;
const Engine = seyir.engine.Engine;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.controllers);

const built_in = @import("controllers").files;

/// Each controller seyir knows, the native ones first.
const Kind = union(enum) {
    rane,
    mapped: *const mapping.Mapping,

    fn name(k: Kind) [:0]const u8 {
        return switch (k) {
            .rane => rane.name,
            .mapped => |m| m.name,
        };
    }
    /// What its MIDI ports are called.
    fn match(k: Kind) []const u8 {
        return switch (k) {
            .rane => rane.name,
            .mapped => |m| m.match,
        };
    }
    fn audio(k: Kind) ?[]const u8 {
        return switch (k) {
            .rane => rane.name,
            .mapped => |m| m.audio,
        };
    }
    fn period(k: Kind, before: u32) u32 {
        return switch (k) {
            .rane => rane.period,
            .mapped => before,
        };
    }
};

const Active = union(enum) {
    rane: *rane.Rane,
    mapped: *Mapped,
};

pub const Watcher = struct {
    gpa: Allocator,
    io: Io,
    engine: *Engine,
    server: *Server,
    library: ?*Library = null,
    /// Where a DJ's own mappings are, in controllers/.
    config_dir: ?[]const u8 = null,
    /// Set by SIGINT or SIGTERM: hand the controller back, then exit.
    interrupted: *const std.atomic.Value(bool),
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = .init(false),
    /// Guards `active` against the exit handler.
    lock: Io.Mutex = .init,
    active: ?Active = null,
    maps: std.ArrayList(mapping.Mapping) = .empty,
    /// The output before the controller's, null for the default.
    before: ?[]const u8 = null,
    before_buf: [256]u8 = undefined,
    before_period: u32 = 0,

    var exiting: ?*Watcher = null;

    pub fn start(w: *Watcher) !void {
        w.loadMaps();
        if (!midi.supported) return log.info("no MIDI on this OS yet: controllers are not seen (docs/porting.md)", .{});
        log.info("watching for a {s} and {d} mapped controllers", .{ rane.name, w.maps.items.len });
        output.follow();
        w.thread = try std.Thread.spawn(.{}, watch, .{w});
        if (exiting == null) _ = atexit(onExit);
        exiting = w;
    }

    pub fn stop(w: *Watcher) void {
        if (w.thread) |t| {
            w.done.store(true, .release);
            t.join();
            w.thread = null;
            exiting = null;
        }
        for (w.maps.items) |*m| m.deinit();
        w.maps.deinit(w.gpa);
    }

    /// The DJ's own, then the built-in ones; a file that doesn't read is
    /// left out, and said.
    fn loadMaps(w: *Watcher) void {
        if (w.config_dir) |d| w.loadDir(d) catch |err| log.warn("{s}/controllers: {t}", .{ d, err });
        inline for (built_in) |f| {
            if (comptime f[0] != '_') w.add(f, @embedFile("controllers/" ++ f));
        }
    }

    fn loadDir(w: *Watcher, config_dir: []const u8) !void {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const p = try std.fmt.bufPrint(&buf, "{s}/controllers", .{config_dir});
        var dir = Io.Dir.cwd().openDir(w.io, p, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer dir.close(w.io);
        var it = dir.iterate();
        while (try it.next(w.io)) |e| {
            if (e.kind != .file or !std.mem.endsWith(u8, e.name, ".json")) continue;
            const data = dir.readFileAlloc(w.io, e.name, w.gpa, .limited(1 << 20)) catch |err| {
                log.warn("{s}: {t}", .{ e.name, err });
                continue;
            };
            defer w.gpa.free(data);
            w.add(e.name, data);
        }
    }

    fn add(w: *Watcher, file: []const u8, json: []const u8) void {
        const m = mapping.Mapping.parse(w.gpa, json) catch |err| return log.warn("{s}: {t}", .{ file, err });
        w.maps.append(w.gpa, m) catch return;
    }

    /// The app's Quit ends in exit(): the controller is handed back all the same.
    fn onExit() callconv(.c) void {
        if (exiting) |w| w.handBack();
    }

    /// The first known controller plugged in.
    fn present(w: *const Watcher, mw: *const midi.Watch) ?Kind {
        if (mw.has(rane.name)) return .rane;
        for (w.maps.items) |*m| if (mw.has(m.match)) return .{ .mapped = m };
        return null;
    }

    fn watch(w: *Watcher) void {
        var mw = midi.Watch.open() catch |err| return log.warn("controllers not watched for: {t}", .{err});
        defer mw.close();
        var state: enum { away, waiting, failed, on } = .away;
        var current: ?Kind = null;
        while (!w.done.load(.acquire)) {
            if (w.interrupted.load(.acquire)) {
                w.handBack();
                std.process.exit(130);
            }
            const here = w.present(&mw);
            const same = here != null and current != null and std.mem.eql(u8, here.?.name(), current.?.name());
            switch (state) {
                .away, .waiting => if (here) |k| {
                    current = k;
                    // Its sound card may come up after its MIDI.
                    if (k.audio()) |a| if (!output.has(a)) {
                        if (state == .away) log.info("{s}: waiting for its sound card", .{k.name()});
                        state = .waiting;
                        mw.wait(0.25);
                        continue;
                    };
                    state = if (w.join(k)) .on else .failed;
                } else {
                    state = .away;
                },
                .failed => if (!same) {
                    state = .away;
                },
                .on => if (!same) {
                    w.leave(current.?);
                    state = .away;
                },
            }
            mw.wait(0.25);
        }
        w.handBack();
    }

    fn join(w: *Watcher, k: Kind) bool {
        const o = w.server.out;
        w.before = if (o.cfg.device) |d| blk: {
            const n = @min(std.mem.len(d), w.before_buf.len);
            @memcpy(w.before_buf[0..n], d[0..n]);
            break :blk w.before_buf[0..n];
        } else null;
        w.before_period = o.cfg.period_frames;
        if (k.audio()) |a| {
            o.switchDevice(a, k.period(w.before_period)) catch |err| {
                log.warn("{s}: no sound: {t}", .{ k.name(), err });
                w.back(k);
                return false;
            };
            var buf: [256]u8 = undefined;
            if (std.ascii.findIgnoreCase(o.deviceName(&buf), a) == null) {
                log.warn("{s}: its sound card did not open", .{k.name()});
                w.back(k);
                return false;
            }
        }
        const active: Active = switch (k) {
            .rane => blk: {
                const r = w.gpa.create(rane.Rane) catch return w.failed(k);
                r.* = .{ .gpa = w.gpa, .io = w.io, .engine = w.engine, .server = w.server, .library = w.library };
                r.start() catch |err| {
                    log.warn("{s}: {t}", .{ k.name(), err });
                    w.gpa.destroy(r);
                    return w.failed(k);
                };
                break :blk .{ .rane = r };
            },
            .mapped => |m| blk: {
                const p = Mapped.start(w.gpa, w.io, m, w.engine, w.server) catch |err| {
                    log.warn("{s}: {t}", .{ k.name(), err });
                    return w.failed(k);
                };
                break :blk .{ .mapped = p };
            },
        };
        w.lock.lockUncancelable(w.io);
        w.active = active;
        w.lock.unlock(w.io);
        w.server.controller.store(k.name().ptr, .monotonic);
        log.info("{s}: plays the decks", .{k.name()});
        return true;
    }

    fn failed(w: *Watcher, k: Kind) bool {
        w.back(k);
        return false;
    }

    /// Unplugged: decks paused rather than heard on the output before.
    fn leave(w: *Watcher, k: Kind) void {
        for (&w.engine.decks, 0..) |*d, i| if (d.playing.load(.monotonic)) w.engine.play(@intCast(i), false);
        w.handBack();
        w.back(k);
        log.info("{s} unplugged: decks paused", .{k.name()});
    }

    fn back(w: *Watcher, k: Kind) void {
        if (k.audio() == null) return;
        w.server.out.switchDevice(w.before, w.before_period) catch |err| log.warn("output: {t}", .{err});
    }

    fn handBack(w: *Watcher) void {
        w.lock.lockUncancelable(w.io);
        defer w.lock.unlock(w.io);
        const a = w.active orelse return;
        w.server.controller.store(null, .monotonic);
        switch (a) {
            .rane => |r| {
                r.stop();
                w.gpa.destroy(r);
            },
            .mapped => |p| p.stop(),
        }
        w.active = null;
    }
};

extern "c" fn atexit(f: *const fn () callconv(.c) void) c_int;

/// A mapping playing on its device: messages queued from the MIDI thread,
/// played and lit on its own task.
const Mapped = struct {
    gpa: Allocator,
    io: Io,
    engine: *Engine,
    server: *Server,
    dev: *midi.Device = undefined,
    play: mapping.Mapped = undefined,
    inbox: seyir.ring.Ring([3]u8, 1024) = .{},
    quit: std.atomic.Value(bool) = .init(false),
    task: ?Io.Future(void) = null,

    fn start(gpa: Allocator, io: Io, m: *const mapping.Mapping, engine: *Engine, server: *Server) !*Mapped {
        const p = try gpa.create(Mapped);
        errdefer gpa.destroy(p);
        p.* = .{ .gpa = gpa, .io = io, .engine = engine, .server = server };
        p.play = try .init(gpa, m, .{ .ctx = p, .command = command, .state = state });
        errdefer p.play.deinit(gpa);
        p.dev = try midi.Device.open(gpa, m.match, .{ .ctx = p, .on = onMidi });
        errdefer p.dev.close();
        p.task = try io.concurrent(run, .{p});
        return p;
    }

    fn stop(p: *Mapped) void {
        p.quit.store(true, .release);
        if (p.task) |*t| t.await(p.io);
        p.dev.close();
        p.play.deinit(p.gpa);
        p.gpa.destroy(p);
    }

    fn onMidi(ctx: *anyopaque, msg: []const u8, _: i64) void {
        const p: *Mapped = @ptrCast(@alignCast(ctx));
        if (msg.len == 3) _ = p.inbox.push(msg[0..3].*);
    }

    fn run(p: *Mapped) void {
        p.play.lights(p, true, false);
        var tick: u32 = 0;
        while (!p.quit.load(.acquire)) : (tick +%= 1) {
            while (p.inbox.pop()) |m| p.play.input(&m);
            if (tick % 20 == 0) p.play.lights(p, false, false);
            p.io.sleep(.fromMilliseconds(1), .awake) catch break;
        }
        p.play.lights(p, true, true);
    }

    pub fn send(p: *Mapped, msg: []const u8) void {
        p.dev.send(msg);
    }

    fn command(ctx: *anyopaque, json: []const u8) void {
        const p: *Mapped = @ptrCast(@alignCast(ctx));
        p.server.command(json);
    }

    fn state(ctx: *anyopaque, c: mapping.Cond, d: u1, arg: u8) bool {
        const p: *Mapped = @ptrCast(@alignCast(ctx));
        const e = p.engine;
        const k = &e.decks[d];
        switch (c) {
            .playing => return k.playing.load(.monotonic),
            .sync => return k.sync.load(.monotonic),
            .keylock => return k.keylock.load(.monotonic),
            .stem => {
                const s = std.meta.stringToEnum(seyir.engine.Stem, @tagName(@as(mapping.Stem, @enumFromInt(arg)))).?;
                return k.stems[@intFromEnum(s)].load(.monotonic) > 0.5;
            },
            .loaded, .loop, .hotcue => {
                e.lock.lockUncancelable(p.io);
                defer e.lock.unlock(p.io);
                const t = e.loaded[d] orelse return false;
                return switch (c) {
                    .loop => t.marks.looping.load(.monotonic),
                    .hotcue => t.marks.hot[arg].load(.monotonic) != seyir.engine.unset,
                    else => true,
                };
            },
        }
    }
};

test "every built-in mapping reads" {
    inline for (built_in) |f| {
        var m = mapping.Mapping.parse(std.testing.allocator, @embedFile("controllers/" ++ f)) catch |err| {
            std.debug.print("controllers/{s}: {t}\n", .{ f, err });
            return err;
        };
        m.deinit();
    }
}
