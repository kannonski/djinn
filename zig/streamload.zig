//! A file onto a deck as it decodes: the deck gets its first second and a
//! half within milliseconds, silence past what is in, and the rest a piece
//! at a time, resampled on several threads while the next piece decodes.
//! Once it is all in, its id (the hash of its audio, made as it came) brings
//! its marks and its stems, and then its analysis its beats, tempo, key and
//! waveform.

const std = @import("std");
const djinn = @import("djinn");
const Server = @import("server.zig").Server;
const Stream = @import("stemstream.zig").Stream;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Track = djinn.engine.Track;
const Picker = djinn.resample.Picker;
const Saved = djinn.marks.Saved;
const nearMark = djinn.marks.nearMark;
const fp_shift = djinn.engine.fp_shift;
const log = std.log.scoped(.server);

/// Frames decoded before the deck gets the track: 1.5 s at 44.1 kHz.
const first = 1 << 16;
/// Then a piece at a time: 6 s.
const piece = 1 << 18;
/// Resampling tasks per channel.
const parts = 3;

var serials: std.atomic.Value(u64) = .init(0);

/// Loads `path` onto deck `d` for load `gen` as it decodes; false when it
/// cannot be streamed, to be decoded whole.
pub fn load(s: *Server, d: u1, gen: u64, path: []const u8) !bool {
    const t0 = Io.Timestamp.now(s.io, .awake);
    var src = (try djinn.decode.Stream.open(s.gpa, s.io, path)) orelse return false;
    defer src.close();
    var l: Loader = .{
        .s = s,
        .d = d,
        .gen = gen,
        .src = &src,
        .ch = src.channels,
        .hash = .init(@as(u64, src.sample_rate) << 16 | src.channels),
        .t0 = t0,
    };
    defer l.deinit();
    try l.run(std.fs.path.basename(path), path);
    return true;
}

const Loader = struct {
    s: *Server,
    d: u1,
    gen: u64,
    src: *djinn.decode.Stream,
    ch: usize,
    /// All of it as decoded, interleaved; never moved while read.
    decoded: std.ArrayList(f32) = .empty,
    /// Of `decoded[0..hashed]`.
    hash: std.hash.XxHash3,
    hashed: usize = 0,
    /// Ours until placed, then the engine's: touched only under its lock
    /// while the deck holds it.
    t: ?*Track = null,
    serial: u64 = 0,
    placed: bool = false,
    remade: u32 = 0,
    /// What `t`'s samples are at and hold.
    rate: u32 = 0,
    frames: usize = 0,
    picker: ?Picker = null,
    /// Frames of `t` made.
    done: usize = 0,
    /// The cue point the loader set, fixed-point, and the marks then.
    cue: u64 = 0,
    sound: bool = false,
    mine: Saved = .{},
    stage: std.ArrayList(f32) = .empty,
    scratch: [2 * parts]Scratch = @splat(.{}),
    t0: Io.Timestamp,

    fn deinit(l: *Loader) void {
        const gpa = l.s.gpa;
        if (!l.placed) if (l.t) |t| t.destroy(gpa);
        if (l.picker) |p| p.deinit(gpa);
        l.decoded.deinit(gpa);
        l.stage.deinit(gpa);
        for (&l.scratch) |*x| x.deinit(gpa);
    }

    fn run(l: *Loader, name: []const u8, path: []const u8) !void {
        const s = l.s;
        const gpa = s.gpa;
        try l.decoded.ensureTotalCapacity(gpa, (l.src.frames + 1024) * l.ch);
        var end = try l.decode(first);
        while (true) {
            try l.make(name, s.engine.sample_rate.load(.monotonic));
            var b = try l.start(end);
            b.wait(s.io);
            try b.result();
            l.write(b.a, b.b);
            s.place(l.d, l.gen, l.t.?) catch |err| switch (err) {
                error.SampleRateChanged => {
                    l.t.?.destroy(gpa);
                    l.t = null;
                    continue;
                },
                else => {
                    // Destroyed by `place`.
                    l.t = null;
                    return err;
                },
            };
            break;
        }
        l.placed = true;
        s.landed(l.d, path);
        log.info("deck {c}: {s} in {d:.1} ms", .{ @as(u8, 'a') + l.d, name, ms(l.t0, s.io) });

        while (l.done < l.frames or l.hashed < l.decoded.items.len) {
            var b = try l.start(end);
            if (!end) {
                if (l.decoded.unusedCapacitySlice().len < piece * l.ch) {
                    // Past what the file said: grown with nothing reading it.
                    b.wait(s.io);
                    try l.decoded.ensureUnusedCapacity(gpa, piece * l.ch);
                }
                end = try l.decode(piece);
            }
            b.wait(s.io);
            try b.result();
            try l.commit(b.a, b.b);
        }
        if (l.decoded.items.len / l.ch != l.src.frames) log.warn("{s}: {d} frames, not {d} as its header says", .{ name, l.decoded.items.len / l.ch, l.src.frames });
        try l.finish(path);
    }

    /// Up to `n` more frames into `decoded`; true at the end. A file broken
    /// part way ends there.
    fn decode(l: *Loader, n: usize) !bool {
        const free = l.decoded.unusedCapacitySlice();
        const got = l.src.read(free[0..@min(free.len, n * l.ch)]) catch |err| {
            log.warn("{s}: decoded up to {d} frames", .{ @errorName(err), l.decoded.items.len / l.ch });
            return true;
        };
        l.decoded.items.len += got * l.ch;
        return got == 0;
    }

    /// The track, silent, at `rate`.
    fn make(l: *Loader, name: []const u8, rate: u32) !void {
        const gpa = l.s.gpa;
        const n: usize = @intFromFloat(@round(@as(f64, @floatFromInt(l.src.frames)) * @as(f64, @floatFromInt(rate)) / @as(f64, @floatFromInt(l.src.sample_rate))));
        const t = try djinn.track.silent(gpa, name, n, rate, l.src.sample_rate);
        l.t = t;
        l.serial = serials.fetchAdd(1, .monotonic) + 1;
        t.serial = l.serial;
        l.remade = 0;
        l.sound = false;
        l.cue = 0;
        try l.rated(rate, n);
    }

    /// Whether the deck holds `t` still. Call with `Engine.lock`.
    fn ours(l: *const Loader) bool {
        const t = l.s.engine.loaded[l.d] orelse return false;
        return t == l.t.? and t.serial == l.serial;
    }

    /// Whether `rerate` made `t` over at another rate since, the head moved
    /// with it: the cue point the loader set too. Call with `Engine.lock`.
    fn follow(l: *Loader, t: *const Track) bool {
        if (t.remade == l.remade) return false;
        const ratio = @as(f64, @floatFromInt(t.sample_rate)) / @as(f64, @floatFromInt(l.rate));
        l.cue = @intFromFloat(@as(f64, @floatFromInt(l.cue)) * ratio);
        l.remade = t.remade;
        l.rate = t.sample_rate;
        return true;
    }

    /// `t`'s samples are at `rate` now, `n` frames: made anew.
    fn rated(l: *Loader, rate: u32, n: usize) !void {
        const gpa = l.s.gpa;
        if (l.picker) |p| p.deinit(gpa);
        l.picker = null;
        if (rate != l.src.sample_rate) l.picker = try Picker.init(gpa, l.src.sample_rate, rate);
        l.rate = rate;
        l.frames = n;
        l.done = 0;
    }

    const Batch = struct {
        a: usize,
        b: usize,
        tasks: [2 * parts]?Io.Future(Allocator.Error!void) = @splat(null),
        hash: ?Io.Future(void) = null,
        err: Allocator.Error!void = {},

        fn wait(b: *Batch, io: Io) void {
            for (&b.tasks) |*f| if (f.*) |*x| {
                x.await(io) catch |e| {
                    b.err = e;
                };
                f.* = null;
            };
            if (b.hash) |*h| h.await(io);
            b.hash = null;
        }

        fn result(b: *const Batch) Allocator.Error!void {
            return b.err;
        }
    };

    /// Makes what the frames decoded so far make of `t` into `stage`, and
    /// hashes them, on other threads; the rest of `t` too at the `end`.
    fn start(l: *Loader, end: bool) !Batch {
        const io = l.s.io;
        const gpa = l.s.gpa;
        const in = l.decoded.items;
        const frames = in.len / l.ch;
        var b: Batch = .{ .a = l.done, .b = l.frames };
        if (!end) b.b = @min(l.frames, if (l.picker) |p| p.upTo(frames) else frames);
        b.b = @max(b.a, b.b);
        try l.stage.resize(gpa, 2 * (b.b - b.a));
        if (l.hashed < in.len) {
            b.hash = io.async(hashOn, .{ &l.hash, in[l.hashed..] });
            l.hashed = in.len;
        }
        if (b.b == b.a) return b;
        const p = l.picker orelse {
            for (0..2) |c| copy(in, l.ch, c, b.a, l.stage.items);
            return b;
        };
        const k: usize = if (b.b - b.a < 1 << 16) 1 else parts;
        for (0..k) |i| for (0..2) |c| {
            const a = b.a + (b.b - b.a) * i / k;
            const z = b.a + (b.b - b.a) * (i + 1) / k;
            b.tasks[2 * i + c] = io.async(resample, .{ p, gpa, &l.scratch[2 * i + c], in, l.ch, c, a, z, l.stage.items[2 * (a - b.a) ..][0 .. 2 * (z - a)] });
        };
        return b;
    }

    /// `stage` into frames [a, b) of `t`, not placed yet.
    fn write(l: *Loader, a: usize, b: usize) void {
        const t = l.t.?;
        @memcpy(t.samples[2 * a .. 2 * b], l.stage.items);
        l.done = b;
        if (!l.sound) if (soundAt(l.stage.items)) |f| {
            l.sound = true;
            l.cue = @as(u64, a + f) << fp_shift;
            t.marks.cue.store(l.cue, .monotonic);
        };
        l.mine = .of(t);
    }

    /// `stage` into frames [a, b) of the track on the deck, the cue point
    /// to its first sound unless moved: error.Replaced once the deck has
    /// another.
    fn commit(l: *Loader, a: usize, b: usize) !void {
        const e = l.s.engine;
        e.lock.lockUncancelable(e.io);
        defer e.lock.unlock(e.io);
        const t = l.t.?;
        if (!l.ours()) return error.Replaced;
        if (l.follow(t)) return l.rated(t.sample_rate, t.frames);
        if (b > a) @memcpy(t.samples[2 * a .. 2 * b], l.stage.items);
        l.done = b;
        if (l.sound) return;
        const f = soundAt(l.stage.items) orelse return;
        l.sound = true;
        const cue = @as(u64, a + f) << fp_shift;
        if (!nearMark(Saved.of(t).cue, l.mine.cue)) return;
        t.marks.cue.store(cue, .monotonic);
        e.recueLocked(l.d, t, l.cue, cue);
        l.cue = cue;
        l.mine.cue = Saved.of(t).cue;
    }

    /// It is all in: its marks, stems and analysis.
    fn finish(l: *Loader, path: []const u8) !void {
        const s = l.s;
        const gpa = s.gpa;
        const e = s.engine;
        const t = l.t.?;
        const id = l.hash.final();
        const in_ms = ms(l.t0, s.io);
        // As long as the track, which is as long as the header said.
        const n = @as(usize, @intCast(l.src.frames)) * l.ch;
        if (l.decoded.items.len < n) try l.decoded.appendNTimes(gpa, 0, n - l.decoded.items.len);
        const decoded: djinn.track.Decoded = .{ .samples = l.decoded.items[0..n], .channels = @intCast(l.ch), .sample_rate = l.src.sample_rate };
        // Found by the library in the same audio: no key network, the
        // longest part of the analysis.
        const key = if (s.library) |lib| if (lib.keyOf(path)) |c| djinn.analysis.keyOfCamelot(c) else null else null;
        var analysing = s.io.async(djinn.track.analyse, .{ gpa, s.io, decoded, id, if (s.beats) |*c| c.source() else null, key });
        var taken = false;
        defer if (!taken) if (analysing.cancel(s.io)) |a| {
            var x = a;
            x.deinit(gpa);
        } else |_| {};
        const saved: ?Saved = if (s.marks_dir) |dir| djinn.marks.load(gpa, s.io, dir, id) else null;
        const cue_secs = blk: {
            e.lock.lockUncancelable(e.io);
            defer e.lock.unlock(e.io);
            if (!l.ours()) return error.Replaced;
            _ = l.follow(t);
            t.id = id;
            const now: Saved = .of(t);
            const untouched = now.near(l.mine);
            if (saved) |v| {
                merge(v, now, l.mine).apply(t);
                if (nearMark(now.cue, l.mine.cue)) e.recueLocked(l.d, t, l.cue, t.marks.cue.load(.monotonic));
            }
            // Marks set while it streamed in are saved at the next flush.
            s.baseline[l.d] = .{ .id = id, .saved = if (untouched) .of(t) else saved orelse l.mine };
            break :blk @as(f64, @floatFromInt(t.marks.cue.load(.monotonic) >> fp_shift)) / @as(f64, @floatFromInt(t.sample_rate));
        };
        if (s.stream) |*x| {
            x.want(l.d, l.gen, id, decoded, cue_secs);
            x.attach(l.d, l.gen, id, t);
        }
        taken = true;
        var a = try analysing.await(s.io);
        defer a.deinit(gpa);
        e.lock.lockUncancelable(e.io);
        defer e.lock.unlock(e.io);
        if (!l.ours()) return error.Replaced;
        try djinn.track.publish(gpa, t, &a);
        s.shown(l.d);
        log.info("deck {c}: all in in {d:.0} ms, analysed in {d:.0} ms{s}", .{ @as(u8, 'a') + l.d, in_ms, ms(l.t0, s.io), if (key != null) " (key from the library)" else "" });
    }
};

/// `saved` but for the marks set since `mine`, as `now` has them.
fn merge(saved: Saved, now: Saved, mine: Saved) Saved {
    var m = saved;
    if (!nearMark(now.cue, mine.cue)) m.cue = now.cue;
    for (&m.hot, now.hot, mine.hot) |*h, x, y| if (!nearMark(x, y)) {
        h.* = x;
    };
    if (!nearMark(now.loop_in, mine.loop_in) or !nearMark(now.loop_out, mine.loop_out)) {
        m.loop_in = now.loop_in;
        m.loop_out = now.loop_out;
    }
    if (now.bar_shift != mine.bar_shift) m.bar_shift = now.bar_shift;
    return m;
}

test merge {
    const saved: Saved = .{ .cue = 30, .hot = .{ 10, 20, null, null, null, null, null, null } };
    const mine: Saved = .{ .cue = 0.1 };
    var now = mine;
    now.hot[1] = 5;
    const m = merge(saved, now, mine);
    try std.testing.expectEqual(@as(?f64, 30), m.cue);
    try std.testing.expectEqual(@as(?f64, 10), m.hot[0]);
    try std.testing.expectEqual(@as(?f64, 5), m.hot[1]);
}

const Scratch = struct {
    in: std.ArrayList(f32) = .empty,
    out: std.ArrayList(f32) = .empty,

    fn deinit(x: *Scratch, gpa: Allocator) void {
        x.in.deinit(gpa);
        x.out.deinit(gpa);
    }
};

fn hashOn(h: *std.hash.XxHash3, x: []const f32) void {
    h.update(std.mem.sliceAsBytes(x));
}

/// Channel `c` of frames [a, z) of `in` (`ch` channels, as stereo), resampled
/// by `p`, into `out`: interleaved, stereo, the other channel left alone.
fn resample(p: Picker, gpa: Allocator, x: *Scratch, in: []const f32, ch: usize, c: usize, a: usize, z: usize, out: []f32) Allocator.Error!void {
    const frames = in.len / ch;
    const from = @min(c, ch - 1);
    const r = p.reach(a, z);
    try x.in.resize(gpa, @intCast(r.hi - r.lo));
    try x.out.resize(gpa, z - a);
    for (x.in.items, 0..) |*v, i| {
        const f = r.lo + @as(i64, @intCast(i));
        v.* = if (f >= 0 and f < frames) in[@as(usize, @intCast(f)) * ch + from] else 0;
    }
    p.read(x.in.items, r.lo, a, x.out.items);
    for (x.out.items, 0..) |v, i| out[2 * i + c] = v;
}

/// Channel `c` of `in` from frame `a` on into `out`, as stereo, silence past
/// its end.
fn copy(in: []const f32, ch: usize, c: usize, a: usize, out: []f32) void {
    const frames = in.len / ch;
    const from = @min(c, ch - 1);
    for (0..out.len / 2) |i| out[2 * i + c] = if (a + i < frames) in[(a + i) * ch + from] else 0;
}

/// The first frame of stereo `x` above -60 dBFS, as `track.firstSound`.
fn soundAt(x: []const f32) ?usize {
    for (x, 0..) |v, i| if (@abs(v) > 1e-3) return i / 2;
    return null;
}

fn ms(t0: Io.Timestamp, io: Io) f64 {
    return @as(f64, @floatFromInt(t0.untilNow(io, .awake).toNanoseconds())) / 1e6;
}
