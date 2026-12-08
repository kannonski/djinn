//! A file onto a deck as it decodes: the deck gets its first second and a
//! half within milliseconds, silence past what is in, and the rest decoded
//! and resampled on every core (WAV, FLAC, MP3, and AAC-LC or ALAC in M4A
//! with FFmpeg built in), else a piece at a time, resampled on several
//! threads while the next piece decodes. Once it is all in, its id (the
//! hash of its audio) brings its marks and its stems, and then its analysis
//! its beats, tempo, key and waveform.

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
/// Resampling tasks per piece.
const piece_tasks = 6;
/// Shorter files go a piece at a time.
const parallel_min = 1 << 20;
/// Frames each part decodes past its end, to check the next part starts as
/// a whole decode has it: an MP3's frame scan can be a frame off.
const overlap = 4096;
/// Frames each core resamples between commits.
const chunk = 1 << 16;

var serials: std.atomic.Value(u64) = .init(0);

/// What a load reads: a file, or a file in memory (a server's track not to
/// be kept); `lib` is its path in the library.
pub const Src = struct { lib: []const u8, file: ?[]const u8 = null, bytes: ?[]const u8 = null };

/// Loads `from` onto deck `d` for load `gen` as it decodes; false when it
/// cannot be streamed, to be decoded whole.
pub fn load(s: *Server, d: u1, gen: u64, from: Src) !bool {
    const t0 = Io.Timestamp.now(s.io, .awake);
    var src = (if (from.bytes) |b| djinn.decode.Stream.openMemory(b) else try djinn.decode.Stream.open(s.gpa, s.io, from.file.?)) orelse return false;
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
    try l.run(std.fs.path.basename(from.lib), from);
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
    /// Of `decoded[0..hashed]`: once all in, the id files were kept under
    /// before (marks.decodedId).
    hash: djinn.xxh3.Stream,
    /// marks.trackId of its file; 0 when it could not be read.
    file_id: u64 = 0,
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
    scratch: [piece_tasks]Scratch = @splat(.{}),
    t0: Io.Timestamp,

    fn deinit(l: *Loader) void {
        const gpa = l.s.gpa;
        if (!l.placed) if (l.t) |t| t.destroy(gpa);
        if (l.picker) |p| p.deinit(gpa);
        l.decoded.deinit(gpa);
        l.stage.deinit(gpa);
        for (&l.scratch) |*x| x.deinit(gpa);
    }

    fn run(l: *Loader, name: []const u8, from: Src) !void {
        const s = l.s;
        const gpa = s.gpa;
        l.file_id = (if (from.bytes) |b| djinn.marks.trackIdOf(s.io, b) else djinn.marks.trackId(s.io, from.file.?)) catch 0;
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
        s.landed(l.d, from.lib);
        // The library's tempo and key of the same audio: shown until the
        // analysis is in, which then skips the key network.
        const known = if (s.library) |lib| lib.analysisOf(from.lib) else null;
        const key = if (known) |k| if (k.camelot) |c| djinn.analysis.keyOfCamelot(c) else null else null;
        if (known) |k| s.hint(l.d, l.t.?, k.bpm, key);
        log.info("deck {c}: {s} in {d:.1} ms", .{ @as(u8, 'a') + l.d, name, ms(l.t0, s.io) });
        if (!end and l.src.src != .ffmpeg and l.src.frames >= parallel_min) {
            if (try l.parallel(name, from)) end = true;
        }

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
        s.wholeIn(l.d, l.gen);
        try l.finish(key);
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
        tasks: [piece_tasks]?Io.Future(Allocator.Error!void) = @splat(null),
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
        const k: usize = if (b.b - b.a < 1 << 16) 1 else piece_tasks;
        for (0..k) |i| {
            const a = b.a + (b.b - b.a) * i / k;
            const z = b.a + (b.b - b.a) * (i + 1) / k;
            b.tasks[i] = io.async(resample, .{ p, gpa, &l.scratch[i], in, l.ch, a, z, l.stage.items[2 * (a - b.a) ..][0 .. 2 * (z - a)] });
        }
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

    /// The rest of a WAV, FLAC, MP3 or M4A file on every core: decoded in
    /// parts, each checked against the part before where they meet, hashed,
    /// and resampled into the track. False when the file cannot be read
    /// whole.
    fn parallel(l: *Loader, name: []const u8, from: Src) !bool {
        const io = l.s.io;
        const gpa = l.s.gpa;
        const read = if (from.bytes == null) Io.Dir.cwd().readFileAlloc(io, from.file.?, gpa, .unlimited) catch return false else null;
        defer if (read) |b| gpa.free(b);
        const bytes = from.bytes orelse read.?;
        const cpus = std.Thread.getCpuCount() catch 4;
        var p = djinn.decode.Parts.open(l.src, bytes, l.src.frames, cpus) orelse return false;
        defer p.close();
        try l.decodeParts(name, &p);
        var hashing = io.async(hashOn, .{ &l.hash, l.decoded.items[l.hashed..] });
        defer hashing.await(io);
        l.hashed = l.decoded.items.len;
        try l.makeParts(@min(cpus, djinn.decode.Parts.max));
        return true;
    }

    const Job = struct {
        from: union(enum) { stream: *djinn.decode.Stream, part: djinn.decode.Parts.Part, none },
        ch: usize,
        /// Its frames, in `decoded`.
        out: []f32,
        /// The frames after them, as the next part should start.
        past: []f32,
        got: usize = 0,
        got_past: usize = 0,

        fn fill(j: *Job, out: []f32) usize {
            var n: usize = 0;
            while (n * j.ch < out.len) {
                const k = switch (j.from) {
                    .stream => |x| x.read(out[n * j.ch ..]) catch |err| blk: {
                        log.warn("{s}: a part decoded up to its frame {d}", .{ @errorName(err), n });
                        j.from = .none;
                        break :blk 0;
                    },
                    .part => |x| x.read(out[n * j.ch ..], j.ch),
                    .none => 0,
                };
                if (k == 0) break;
                n += k;
            }
            return n;
        }

        fn run(j: *Job) void {
            j.got = j.fill(j.out);
            if (j.got * j.ch == j.out.len) j.got_past = j.fill(j.past);
        }

        /// Whether the next part lines up with this one where they meet.
        fn clean(j: *const Job) bool {
            return switch (j.from) {
                .stream => |x| x.clean(),
                .part => |x| x.clean(),
                .none => false,
            };
        }

        fn noise(j: *const Job) bool {
            return switch (j.from) {
                .stream => |x| x.noise(),
                .part => |x| x.noise(),
                .none => true,
            };
        }

        fn close(j: *Job) void {
            if (j.from == .part) j.from.part.close();
        }
    };

    /// All the rest into `decoded`, the parts after the first one that does
    /// not line up decoded on from the part before.
    fn decodeParts(l: *Loader, name: []const u8, p: *const djinn.decode.Parts) !void {
        const io = l.s.io;
        const gpa = l.s.gpa;
        const ch = l.ch;
        const in = l.decoded.items.len / ch;
        var from: [djinn.decode.Parts.max + 1]usize = undefined;
        from[0] = in;
        var n: usize = 1;
        for (p.starts[0..p.n]) |a| if (a > from[n - 1] and a < l.decoded.capacity / ch) {
            from[n] = a;
            n += 1;
        };
        const past = try gpa.alloc(f32, n * overlap * ch);
        defer gpa.free(past);
        const room = l.decoded.allocatedSlice();
        var jobs: [djinn.decode.Parts.max + 1]Job = undefined;
        var tasks: [djinn.decode.Parts.max + 1]Io.Future(void) = undefined;
        for (0..n) |k| {
            const z = if (k + 1 < n) from[k + 1] else room.len / ch;
            jobs[k] = .{
                .from = if (k == 0) .{ .stream = l.src } else if (p.part(from[k])) |x| .{ .part = x } else |_| .none,
                .ch = ch,
                .out = room[from[k] * ch .. z * ch],
                .past = if (k + 1 < n) past[k * overlap * ch ..][0 .. overlap * ch] else &.{},
            };
            tasks[k] = io.async(Job.run, .{&jobs[k]});
        }
        for (tasks[0..n]) |*t| t.await(io);
        defer for (jobs[0..n]) |*j| j.close();

        var last = n - 1;
        // AAC's noise drawn before part k: it draws its own anew.
        var noise = false;
        for (1..n) |k| {
            const a = &jobs[k - 1];
            const b = &jobs[k];
            const m = a.got_past;
            noise = noise or a.noise();
            if (a.clean() and !(noise and b.noise()) and a.got * ch == a.out.len and m == @min(overlap, b.got) and std.mem.eql(f32, a.past[0 .. m * ch], b.out[0 .. m * ch])) continue;
            log.warn("{s}: parts apart at frame {d}, decoded on from there", .{ name, from[k] });
            last = k - 1;
            break;
        }
        const j = &jobs[last];
        l.decoded.items.len = (from[last] + j.got) * ch;
        if (last + 1 < n) try l.decoded.appendSlice(gpa, j.past[0 .. j.got_past * ch]) else if (j.got * ch < j.out.len) return;
        // Past what the file said, or on from a part that lines up.
        while (true) {
            try l.decoded.ensureUnusedCapacity(gpa, piece * ch);
            const got = j.fill(l.decoded.unusedCapacitySlice()[0 .. piece * ch]);
            l.decoded.items.len += got * ch;
            if (got < piece) return;
        }
    }

    /// The track from `done` on, from all that is in, on `k` cores; its cue
    /// point to its first sound unless moved, as `commit` does.
    fn makeParts(l: *Loader, k: usize) !void {
        const io = l.s.io;
        const e = l.s.engine;
        const a = l.done;
        const z = l.frames;
        if (z <= a) return;
        var sound: [djinn.decode.Parts.max]?usize = @splat(null);
        var tasks: [djinn.decode.Parts.max]Io.Future(MakeError!void) = undefined;
        for (0..k) |i| tasks[i] = io.async(makePart, .{ l, a + (z - a) * i / k, a + (z - a) * (i + 1) / k, &sound[i] });
        var err: MakeError!void = {};
        for (tasks[0..k]) |*t| t.await(io) catch |x| {
            if (x == error.Replaced or err == error.Replaced) err = error.Replaced else err = x;
        };
        err catch |x| if (x != error.Rerated) return x;
        e.lock.lockUncancelable(e.io);
        defer e.lock.unlock(e.io);
        const t = l.t.?;
        if (!l.ours()) return error.Replaced;
        // Made over at another rate since: a piece at a time.
        if (l.follow(t)) return l.rated(t.sample_rate, t.frames);
        l.done = z;
        if (l.sound) return;
        var earliest: ?usize = null;
        for (sound[0..k]) |x| if (x) |f| {
            earliest = @min(earliest orelse f, f);
        };
        const f = earliest orelse return;
        l.sound = true;
        const cue = @as(u64, f) << fp_shift;
        if (!nearMark(Saved.of(t).cue, l.mine.cue)) return;
        t.marks.cue.store(cue, .monotonic);
        e.recueLocked(l.d, t, l.cue, cue);
        l.cue = cue;
        l.mine.cue = Saved.of(t).cue;
    }

    const MakeError = Allocator.Error || error{ Replaced, Rerated };

    /// Frames [a, z) of the track, a chunk at a time; the first sound in them.
    fn makePart(l: *const Loader, a: usize, z: usize, sound: *?usize) MakeError!void {
        const gpa = l.s.gpa;
        const e = l.s.engine;
        var x: Scratch = .{};
        defer x.deinit(gpa);
        const stage = try gpa.alloc(f32, 2 * chunk);
        defer gpa.free(stage);
        var f = a;
        while (f < z) {
            const g = @min(z, f + chunk);
            const out = stage[0 .. 2 * (g - f)];
            if (l.picker) |p| try resample(p, gpa, &x, l.decoded.items, l.ch, f, g, out) else for (0..2) |c| copy(l.decoded.items, l.ch, c, f, out);
            if (sound.* == null) if (soundAt(out)) |i| {
                sound.* = f + i;
            };
            e.lock.lockUncancelable(e.io);
            defer e.lock.unlock(e.io);
            if (!l.ours()) return error.Replaced;
            if (l.t.?.remade != l.remade) return error.Rerated;
            @memcpy(l.t.?.samples[2 * f .. 2 * g], out);
            f = g;
        }
    }

    /// It is all in: its marks, stems and analysis.
    fn finish(l: *Loader, key: ?djinn.analysis.KeyResult) !void {
        const s = l.s;
        const gpa = s.gpa;
        const e = s.engine;
        const t = l.t.?;
        const old = l.hash.final();
        const id = if (l.file_id != 0) l.file_id else old;
        s.adoptKept(old, id);
        const in_ms = ms(l.t0, s.io);
        // As long as the track, which is as long as the header said.
        const n = @as(usize, @intCast(l.src.frames)) * l.ch;
        if (l.decoded.items.len < n) try l.decoded.appendNTimes(gpa, 0, n - l.decoded.items.len);
        const decoded: djinn.track.Decoded = .{ .samples = l.decoded.items[0..n], .channels = @intCast(l.ch), .sample_rate = l.src.sample_rate };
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
    if (!std.meta.eql(now.bar_one, mine.bar_one)) m.bar_one = now.bar_one;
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
    left: std.ArrayList(f32) = .empty,
    right: std.ArrayList(f32) = .empty,

    fn deinit(x: *Scratch, gpa: Allocator) void {
        x.left.deinit(gpa);
        x.right.deinit(gpa);
    }
};

fn hashOn(h: *djinn.xxh3.Stream, x: []const f32) void {
    h.update(std.mem.sliceAsBytes(x));
}

/// Frames [a, z) of `in` (`ch` channels, as stereo), resampled by `p`, into
/// `out`, interleaved stereo.
fn resample(p: Picker, gpa: Allocator, x: *Scratch, in: []const f32, ch: usize, a: usize, z: usize, out: []f32) Allocator.Error!void {
    const frames = in.len / ch;
    const right = @min(1, ch - 1);
    const r = p.reach(a, z);
    try x.left.resize(gpa, @intCast(r.hi - r.lo));
    try x.right.resize(gpa, @intCast(r.hi - r.lo));
    for (x.left.items, x.right.items, 0..) |*u, *v, i| {
        const f = r.lo + @as(i64, @intCast(i));
        const in_range = f >= 0 and f < frames;
        const at = if (in_range) @as(usize, @intCast(f)) * ch else 0;
        u.* = if (in_range) in[at] else 0;
        v.* = if (in_range) in[at + right] else 0;
    }
    p.readStereo(x.left.items, x.right.items, r.lo, a, out);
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
