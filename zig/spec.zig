//! What this computer may do while a deck plays. Where djinn-stems splits at
//! least `need` times faster than playback, stems and beats run live with
//! `memory_light` of memory, sections, styles and moods too with
//! `memory_needed`; the rest only while no deck plays, never live. On the
//! CPU, stems and beats at most, on `liveThreads` of its cores.

const std = @import("std");
const djinn = @import("djinn");
const Io = std.Io;
const log = std.log.scoped(.spec);

/// Two decks splitting at once, with room to spare.
pub const need: f32 = 3;
/// Sections peak at 5.6-7.9 GB, styles and moods at 4.5 GB, beside the decks.
pub const memory_needed: u64 = 16 << 30;
/// Stems take 1.3 GB on the GPU, beats less (their footprints, 3.4-3.8 GB,
/// are mostly MLX's cache, which gives way).
pub const memory_light: u64 = 8 << 30;
/// A PC sold with 8 GB may report 7.6: what the firmware and GPU keep.
const slack: u64 = 1 << 29;

pub fn tierOf(speed: ?f32, memory: u64, cpu: bool) Tier {
    if ((speed orelse 0) < need or memory + slack < memory_light) return .offline;
    return if (cpu or memory + slack < memory_needed) .stems else .live;
}

/// The threads a model on the CPU may take while a deck plays: half the
/// cores, the rest left to the sound, decoding and the page.
pub fn liveThreads() u32 {
    const n = std.Thread.getCpuCount() catch 2;
    return @intCast(@max(1, n / 2));
}

/// `stems`: stems and beats live, the rest while no deck plays.
pub const Tier = enum(u8) { measuring, live, stems, offline };

/// What may run: `light`, stems and beats; `heavy`, sections, styles, moods.
pub const Work = enum { light, heavy };

pub const ThreadArgs = struct { args: [2][]const u8 = undefined, buf: [10]u8 = undefined };

pub const Spec = struct {
    engine: *const djinn.engine.Engine,
    /// Until measured, as offline.
    tier: std.atomic.Value(Tier) = .init(.measuring),
    /// Set before `tier` leaves `.measuring`: how many times faster than
    /// playback djinn-stems splits, on which engine ("mlx", "cpu", ...),
    /// and the memory.
    speed: ?f32 = null,
    splitter_buf: [16]u8 = undefined,
    splitter: []const u8 = "",
    /// The splitter runs on the CPU.
    cpu: bool = false,
    memory: u64 = 0,

    /// Whether `w` may run now: where this computer is fit for it always,
    /// elsewhere only while no deck plays.
    pub fn mayRun(s: *const Spec, w: Work) bool {
        if (s.liveFor(w) == true) return true;
        for (&s.engine.decks) |*d| if (d.playing.load(.monotonic)) return false;
        return true;
    }

    /// `--threads N` for a model started now, in `out`: capped on the CPU
    /// while a deck plays, or always (`live`) for work that runs only then.
    pub fn threadArgs(s: *const Spec, live: bool, out: *ThreadArgs) []const []const u8 {
        if (!s.cpu) return &.{};
        if (!live) {
            for (&s.engine.decks) |*d| {
                if (d.playing.load(.monotonic)) break;
            } else return &.{};
        }
        out.args = .{ "--threads", std.fmt.bufPrint(&out.buf, "{d}", .{liveThreads()}) catch unreachable };
        return &out.args;
    }

    /// Whether `w` runs while a deck plays; null until measured.
    pub fn liveFor(s: *const Spec, w: Work) ?bool {
        return switch (s.tier.load(.acquire)) {
            .measuring => null,
            .live => true,
            .stems => w == .light,
            .offline => false,
        };
    }

    /// djinn-stems (`tool`) picks the engine it splits fastest on, timing
    /// them the first time; it keeps the pick, so this is quick after.
    pub fn measure(s: *Spec, gpa: std.mem.Allocator, io: Io, tool: ?[]const []const u8) void {
        s.memory = std.process.totalSystemMemory() catch 0;
        if (tool) |t| s.speed = s.splitSpeed(gpa, io, t);
        const tier = tierOf(s.speed, s.memory, s.cpu);
        log.info("{s}: {d:.1}x on {s}, {d:.0} GB", .{ switch (tier) {
            .live => "models live",
            .stems => "stems and beats live, the other models while no deck plays",
            else => "models only while no deck plays",
        }, s.speed orelse 0, if (s.splitter.len > 0) s.splitter else "nothing", @as(f64, @floatFromInt(s.memory)) / (1 << 30) });
        s.tier.store(tier, .release);
    }

    fn splitSpeed(s: *Spec, gpa: std.mem.Allocator, io: Io, tool: []const []const u8) ?f32 {
        const argv = std.mem.concat(gpa, []const u8, &.{ tool, &.{"--engine"} }) catch return null;
        defer gpa.free(argv);
        const res = std.process.run(gpa, io, .{ .argv = argv, .stdout_limit = .limited(4096), .stderr_limit = .limited(1 << 16) }) catch |err| {
            log.warn("no speed: {s}: {t}", .{ tool[0], err });
            return null;
        };
        defer gpa.free(res.stdout);
        defer gpa.free(res.stderr);
        // "engine mlx, 60 ms a segment, 100.6x real time", ", on the CPU" after
        const line = std.mem.trim(u8, res.stdout, " \r\n");
        const end = std.mem.find(u8, line, "x real time") orelse {
            log.warn("no speed: {s}", .{std.mem.trim(u8, res.stderr, " \r\n")});
            return null;
        };
        const begin = (std.mem.findScalarLast(u8, line[0..end], ' ') orelse return null) + 1;
        const x = std.fmt.parseFloat(f32, line[begin..end]) catch return null;
        s.cpu = std.mem.endsWith(u8, line, "on the CPU");
        if (std.mem.cutPrefix(u8, line, "engine ")) |rest| {
            const name = rest[0 .. std.mem.findScalar(u8, rest, ',') orelse 0];
            const n = @min(name.len, s.splitter_buf.len);
            @memcpy(s.splitter_buf[0..n], name[0..n]);
            s.splitter = s.splitter_buf[0..n];
        }
        return x;
    }
};

test "what runs while a deck plays" {
    const gib: u64 = 1 << 30;
    try std.testing.expectEqual(Tier.live, tierOf(100, 48 * gib, false)); // M5 Pro
    try std.testing.expectEqual(Tier.stems, tierOf(20, 8 * gib, false)); // M1, 8 GB
    try std.testing.expectEqual(Tier.stems, tierOf(20, 7 * gib + gib * 6 / 10, false)); // a PC sold with 8 GB
    try std.testing.expectEqual(Tier.live, tierOf(8, 15 * gib + gib * 6 / 10, false)); // and with 16
    try std.testing.expectEqual(Tier.stems, tierOf(8, 32 * gib, true)); // the same on its CPU
    try std.testing.expectEqual(Tier.offline, tierOf(2.1, 16 * gib, false)); // N100: too slow
    try std.testing.expectEqual(Tier.offline, tierOf(50, 4 * gib, false));
    try std.testing.expectEqual(Tier.offline, tierOf(null, 64 * gib, false)); // no djinn-stems
    try std.testing.expect(liveThreads() >= 1);
}
