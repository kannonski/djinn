//! zig build mixcheck, then seyir-mixcheck A B OUT.wav [kind] [beats] [match]
//! [a_secs] [b_beat] [session]:
//! an armed mix from A to B rendered offline through the engine, to measure
//! what a transition does to the levels (ffmpeg's ebur128 and astats), or
//! to hear it. A plays from `a_secs` (60) and goes out on its next bar 8 s
//! on (2 s for a scratch); B comes in on grid beat `b_beat` (64); `match` is
//! on or off (on). For a scratch, `session` names its techniques, with
//! commas (scratch.zig; baby), repeated to take up `beats`.

const std = @import("std");
const seyir = @import("seyir");
const engine = seyir.engine;

const sr = 44_100;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 4) return error.Usage;
    const kind = if (args.len > 4) std.meta.stringToEnum(seyir.plan.Kind, args[4]) orelse return error.Usage else .blend;
    const beats = if (args.len > 5) try std.fmt.parseFloat(f64, args[5]) else 64;
    const match = args.len <= 6 or !std.mem.eql(u8, args[6], "off");
    const a_secs = if (args.len > 7) try std.fmt.parseFloat(f32, args[7]) else 60;
    const b_beat = if (args.len > 8) try std.fmt.parseFloat(f64, args[8]) else 64;
    var shape: seyir.plan.Shape = .{};
    if (kind == .scratch) {
        var ids: [seyir.scratch.max_session]u8 = undefined;
        var n: usize = 0;
        var it = std.mem.tokenizeScalar(u8, if (args.len > 9) args[9] else "baby", ',');
        while (it.next()) |name| : (n += 1) {
            if (n == ids.len) return error.Usage;
            ids[n] = seyir.scratch.find(name) orelse {
                std.debug.print("no technique {s}\n", .{name});
                return error.Usage;
            };
        }
        shape.session = seyir.scratch.fill(ids[0..n], beats);
    }
    const plan_beats = if (kind == .scratch) seyir.scratch.length(&shape.session) else beats;
    const lead: usize = if (kind == .scratch) 2 else 8;

    var e: engine.Engine = .init(gpa, io);
    const proc = try engine.Proc.create(gpa, sr);
    defer proc.destroy(gpa);
    defer e.deinit(proc);
    e.sample_rate.store(sr, .monotonic);
    e.level_match.store(match, .monotonic);
    for (args[1..3], 0..) |path, d| {
        var decoded = try seyir.decode.file(gpa, io, path);
        defer decoded.deinit(gpa);
        const t = try seyir.track.build(gpa, io, decoded, 0, std.fs.path.basename(path), sr, null);
        if (t.analysis.level) |l| std.debug.print("{c}: {d:.1} LUFS, tone {d:.1} {d:.1} {d:.1}, {d:.1} bpm\n", .{ "AB"[d], l.lufs, l.tone[0], l.tone[1], l.tone[2], t.analysis.bpm });
        try e.load(@intCast(d), t);
    }
    e.decks[1].setGain(0);
    e.seekSecs(0, a_secs);
    e.play(0, true);

    const secs = @as(f64, @floatFromInt(lead)) + plan_beats * 60 / 100 + @as(f64, if (kind == .scratch) 10 else 30);
    const frames: usize = @intFromFloat(secs * sr);
    const y = try gpa.alloc(f32, 2 * frames);
    defer gpa.free(y);
    var done: usize = 0;
    var started: ?usize = null;
    var ended: ?usize = null;
    while (done < frames) : (done += 256) {
        const n: usize = @min(256, frames - done);
        // A alone first.
        if (done == lead * sr / 256 * 256) e.startPlan(.{ .kind = kind, .to = 1, .at = null, .entry = b_beat, .beats = plan_beats, .shape = &shape });
        proc.render(&e, y[2 * done ..][0 .. 2 * n], 2);
        const st = e.plan_state.load(.monotonic);
        if (started == null and st == .running) started = done;
        if (started != null and ended == null and st == .idle) ended = done;
    }
    const at = struct {
        fn s(f: ?usize) f64 {
            return if (f) |x| @as(f64, @floatFromInt(x)) / sr else -1;
        }
    }.s;
    std.debug.print("mix from {d:.2} s to {d:.2} s; B trim {d:.2}\n", .{ at(started), at(ended), e.decks[1].trim.load(.monotonic) });
    const bytes = try seyir.wav.encodeF32(gpa, y, 2, sr);
    defer gpa.free(bytes);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[3], .data = bytes });
}
