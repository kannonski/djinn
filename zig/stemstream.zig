//! Stems onto the decks as they are split. djinn-stems --serve keeps the
//! model loaded and sends a track's stems piece by piece, those at the deck's
//! cue first (then at its playhead, wherever it goes); the decks holding the
//! track get each block of stems, at their rate, once the frames around it
//! are in, and the cache gets the whole track once split. Stems from the
//! cache go onto the decks the same way, from the cue out.

const std = @import("std");
const djinn = @import("djinn");
const stemcache = @import("stemcache.zig");
const config = @import("config.zig");
const Spec = @import("spec.zig").Spec;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Engine = djinn.engine.Engine;
const Stems = djinn.engine.Stems;
const Track = djinn.engine.Track;
const Picker = djinn.resample.Picker;
const log = std.log.scoped(.stems);

const rate = stemcache.rate;
/// Blocks a deck gets at once: about four seconds.
const batch = 48;

pub const State = enum { none, splitting, ready, failed, unavailable };

/// Whether tracks are split as they load. `offline`: this computer may not
/// split while a deck plays (spec.zig), stems kept ahead still play; `off`:
/// set so (`live_stems` in the config folder).
pub const Live = enum { deciding, on, offline, off };

pub const Stream = struct {
    gpa: Allocator,
    io: Io,
    engine: *Engine,
    cache: *const stemcache.Cache,
    tool: []const []const u8,
    config_dir: ?[]const u8 = null,

    /// Guards the fields below up to `child`. Only the filler frees jobs and
    /// targets, and never holds it while it takes the engine's.
    lock: Io.Mutex = .init,
    /// Pieces came, a deck took a track or moved: the filler looks again.
    wake: Io.Condition = .init,
    jobs: std.ArrayList(*Job) = .empty,
    decks: [2]Deck = @splat(.{}),
    /// djinn-stems is not running.
    gone: bool = false,
    /// The target the filler served last, so that the decks take turns.
    turn: usize = 0,
    /// Splits asked of djinn-stems so far: each its own id there, so that
    /// what comes for a track forgotten never lands on the same one asked
    /// again.
    asked: u64 = 0,
    live: Live = .deciding,
    spec: ?*const Spec = null,

    child: ?std.process.Child = null,
    write_lock: Io.Mutex = .init,
    stdin_buf: [1 << 16]u8 = undefined,
    stdin: ?Io.File.Writer = null,
    tasks: Io.Group = .init,

    pub fn init(gpa: Allocator, io: Io, engine: *Engine, cache: *const stemcache.Cache, tool: []const []const u8) Stream {
        return .{ .gpa = gpa, .io = io, .engine = engine, .cache = cache, .tool = tool };
    }

    /// Starts the filler, then djinn-stems once this computer is known to
    /// split fast enough: stems from the cache work without it.
    pub fn start(s: *Stream) void {
        s.tasks.concurrent(s.io, filler, .{s}) catch return log.warn("no stems: no thread", .{});
        s.tasks.concurrent(s.io, decide, .{s}) catch s.spawn();
    }

    fn decide(s: *Stream) void {
        var buf: [256]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&buf);
        const set = if (s.config_dir) |d| config.read(fba.allocator(), s.io, d, "live_stems") catch null else null;
        const live: Live = if (set != null and std.mem.eql(u8, set.?, "off")) .off else blk: {
            const spec = s.spec orelse break :blk .on;
            while (spec.liveFor(.light) == null) s.io.sleep(.fromMilliseconds(200), .awake) catch return;
            break :blk if (spec.liveFor(.light).?) .on else .offline;
        };
        {
            s.lock.lockUncancelable(s.io);
            defer s.lock.unlock(s.io);
            s.live = live;
            if (live != .on) s.gone = true;
        }
        switch (live) {
            .offline => log.info("live stems off: stems kept ahead still play", .{}),
            .off => log.info("live stems off, as set", .{}),
            else => s.spawn(),
        }
    }

    fn spawn(s: *Stream) void {
        s.child = spawn: {
            var threads: @import("spec.zig").ThreadArgs = .{};
            const capped = if (s.spec) |x| x.threadArgs(true, &threads) else &.{};
            const argv = std.mem.concat(s.gpa, []const u8, &.{ s.tool, capped, &.{"--serve"} }) catch |err| break :spawn err;
            defer s.gpa.free(argv);
            break :spawn std.process.spawn(s.io, .{ .argv = argv, .stdin = .pipe, .stdout = .pipe, .stderr = .inherit });
        } catch |err| {
            log.warn("stems from the cache only: {s}: {t}", .{ s.tool[0], err });
            s.lock.lockUncancelable(s.io);
            defer s.lock.unlock(s.io);
            s.gone = true;
            return;
        };
        s.stdin = s.child.?.stdin.?.writerStreaming(s.io, &s.stdin_buf);
        s.tasks.concurrent(s.io, reader, .{s}) catch {
            log.warn("stems from the cache only: no thread", .{});
            s.child.?.kill(s.io);
            s.child = null;
            s.stdin = null;
            s.lock.lockUncancelable(s.io);
            defer s.lock.unlock(s.io);
            s.gone = true;
        };
    }

    pub fn liveState(s: *Stream) Live {
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
        return s.live;
    }

    pub fn deinit(s: *Stream) void {
        if (s.child) |*c| c.kill(s.io);
        s.tasks.cancel(s.io);
        for (s.jobs.items) |j| j.destroy(s.gpa);
        s.jobs.deinit(s.gpa);
    }

    pub fn state(s: *Stream, d: u1) struct { id: u64, state: State } {
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
        return .{ .id = s.decks[d].id, .state = s.decks[d].state };
    }

    /// Deck `d` is getting track `id`, `decoded`, in its load `gen`, and
    /// wants its stems from `from` seconds on. Call before building the
    /// track, then `attach`; a later load's call wins.
    pub fn want(s: *Stream, d: u1, gen: u64, id: u64, decoded: djinn.track.Decoded, from: f64) void {
        const from44: usize = @intFromFloat(@max(from, 0) * rate);
        const t0 = Io.Timestamp.now(s.io, .awake);
        {
            s.lock.lockUncancelable(s.io);
            defer s.lock.unlock(s.io);
            if (gen <= s.decks[d].gen) return;
            s.leave(d);
            s.decks[d] = .{ .gen = gen, .id = id, .state = .splitting, .from = from44, .t0 = t0 };
            if (s.find(id) != null) return;
        }
        // Read without the lock: the filler and djinn-stems' pieces go on.
        const cached = s.cache.load(s.gpa, s.io, id) catch |err| blk: {
            log.warn("stems cache: {t}", .{err});
            break :blk null;
        };
        const j = if (cached) |set|
            Job.fromCache(s.gpa, id, set)
        else
            Job.toSplit(s.gpa, id, decoded);
        s.lock.lockUncancelable(s.io);
        const job = j catch |err| {
            defer s.lock.unlock(s.io);
            return s.fail(d, id, err);
        };
        job.t0 = Io.Timestamp.now(s.io, .awake);
        job.asked = from44;
        // The other deck may have started the same track meanwhile.
        if (s.find(id) != null or s.decks[d].gen != gen or (job.split and s.gone)) {
            defer s.lock.unlock(s.io);
            if (job.split and s.gone and s.decks[d].gen == gen) s.decks[d].state = .unavailable;
            return job.destroy(s.gpa);
        }
        s.jobs.append(s.gpa, job) catch |err| {
            defer s.lock.unlock(s.io);
            job.destroy(s.gpa);
            return s.fail(d, id, err);
        };
        s.asked += 1;
        job.req = s.asked;
        // Copied: the filler may free the job once the lock is let go.
        const req = job.req;
        const split = job.split;
        s.wake.signal(s.io);
        s.lock.unlock(s.io);
        if (!split) return;
        s.request(req, decoded, from44) catch |err| {
            s.lock.lockUncancelable(s.io);
            defer s.lock.unlock(s.io);
            if (s.findReq(req)) |x| x.failed = true;
            s.fail(d, id, err);
            s.wake.signal(s.io);
            return;
        };
        // Forgotten while sent: the filler's 'C' may have gone first.
        const forgotten = blk: {
            s.lock.lockUncancelable(s.io);
            defer s.lock.unlock(s.io);
            break :blk s.findReq(req) == null;
        };
        if (forgotten) s.message('C', req, null) catch {};
    }

    /// Deck `d` now holds `t`, track `id` of load `gen`, as `want` was told.
    /// `t` is only compared, never read: another load may free it any time.
    pub fn attach(s: *Stream, d: u1, gen: u64, id: u64, t: *Track) void {
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
        if (s.decks[d].gen != gen) return;
        const j = s.find(id) orelse return;
        for (j.targets.items) |x| if (x.deck == d) {
            x.gone = true;
        };
        const x = s.gpa.create(Target) catch return s.fail(d, id, error.OutOfMemory);
        x.* = .{ .deck = d, .track = t, .from = s.decks[d].from, .t0 = s.decks[d].t0 };
        j.targets.append(s.gpa, x) catch {
            s.gpa.destroy(x);
            return s.fail(d, id, error.OutOfMemory);
        };
        s.wake.signal(s.io);
    }

    /// Deck `d` did not get the track of load `gen` after all.
    pub fn unload(s: *Stream, d: u1, gen: u64) void {
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
        if (s.decks[d].gen == gen) s.leave(d);
    }

    /// Deck `d` was emptied.
    pub fn drop(s: *Stream, d: u1) void {
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
        s.leave(d);
    }

    /// Deck `d` plays track `id` from `at_secs` now: its stems are wanted
    /// from there.
    pub fn moved(s: *Stream, d: u1, id: u64, at_secs: f64) void {
        const at: usize = @intFromFloat(@max(at_secs, 0) * rate);
        const tell = blk: {
            s.lock.lockUncancelable(s.io);
            defer s.lock.unlock(s.io);
            const k = &s.decks[d];
            if (k.id != id or k.state != .splitting or k.from == at) break :blk null;
            k.from = at;
            const j = s.find(k.id) orelse break :blk null;
            for (j.targets.items) |x| if (x.deck == d) {
                x.from = at;
            };
            s.wake.signal(s.io);
            // djinn-stems hears of it when the frames there are not in and it
            // was told of another place.
            const near = 2 * rate;
            if (!j.split or j.all_in or j.has(at -| near, at + 3 * near) or (at + near >= j.asked and at <= j.asked + near)) break :blk null;
            j.asked = at;
            break :blk j.req;
        };
        if (tell) |req| s.message('S', req, at) catch {};
    }

    /// With the lock.
    fn fail(s: *Stream, d: u1, id: u64, err: anyerror) void {
        log.warn("deck {c}: no stems: {t}", .{ @as(u8, 'a') + d, err });
        if (s.decks[d].id == id) s.decks[d].state = .failed;
    }

    /// With the lock.
    fn find(s: *Stream, id: u64) ?*Job {
        for (s.jobs.items) |j| if (j.id == id) return j;
        return null;
    }

    /// With the lock: the job djinn-stems knows as `req`.
    fn findReq(s: *Stream, req: u64) ?*Job {
        for (s.jobs.items) |j| if (j.split and j.req == req) return j;
        return null;
    }

    /// With the lock: deck `d` lets go of its track.
    fn leave(s: *Stream, d: u1) void {
        const id = s.decks[d].id;
        s.decks[d] = .{ .gen = s.decks[d].gen };
        const j = s.find(id) orelse return;
        for (j.targets.items) |x| if (x.deck == d) {
            x.gone = true;
        };
        s.wake.signal(s.io);
    }

    // djinn-stems

    fn request(s: *Stream, req: u64, d: djinn.track.Decoded, from: usize) !void {
        s.write_lock.lockUncancelable(s.io);
        defer s.write_lock.unlock(s.io);
        const w = &(if (s.stdin) |*x| x else return error.NoSplitter).interface;
        try w.writeByte('T');
        try w.writeInt(u64, req, .little);
        try w.writeInt(u32, d.channels, .little);
        try w.writeInt(u32, d.sample_rate, .little);
        try w.writeInt(u64, d.samples.len / d.channels, .little);
        try w.writeInt(u64, from, .little);
        try w.writeAll(std.mem.sliceAsBytes(d.samples));
        try w.flush();
    }

    fn message(s: *Stream, tag: u8, req: u64, value: ?u64) !void {
        s.write_lock.lockUncancelable(s.io);
        defer s.write_lock.unlock(s.io);
        const w = &(if (s.stdin) |*x| x else return error.NoSplitter).interface;
        try w.writeByte(tag);
        try w.writeInt(u64, req, .little);
        if (value) |v| try w.writeInt(u64, v, .little);
        try w.flush();
    }

    fn reader(s: *Stream) void {
        var buf: [1 << 16]u8 = undefined;
        var out = s.child.?.stdout.?.readerStreaming(s.io, &buf);
        s.read(&out.interface) catch |err| switch (err) {
            error.EndOfStream => log.warn("djinn-stems quit", .{}),
            else => log.warn("djinn-stems: {t}", .{err}),
        };
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
        s.gone = true;
        for (s.jobs.items) |j| if (j.split and !j.all_in) {
            j.failed = true;
        };
        s.wake.signal(s.io);
    }

    fn read(s: *Stream, r: *Io.Reader) !void {
        if (try r.takeByte() != 'R') return error.BadReply;
        log.info("djinn-stems ready", .{});
        var piece: std.ArrayList(f32) = .empty;
        defer piece.deinit(s.gpa);
        while (true) {
            const tag = try r.takeByte();
            const req = try r.takeInt(u64, .little);
            switch (tag) {
                'P' => {
                    const first: usize = @intCast(try r.takeInt(u64, .little));
                    const len: usize = @intCast(try r.takeInt(u64, .little));
                    if (len > 1 << 24) return error.BadReply;
                    try piece.resize(s.gpa, 6 * len);
                    try r.readSliceAll(std.mem.sliceAsBytes(piece.items));
                    s.lock.lockUncancelable(s.io);
                    defer s.lock.unlock(s.io);
                    const j = s.findReq(req) orelse continue;
                    j.put(s.gpa, first, len, piece.items) catch |err| {
                        log.warn("stems: {t}", .{err});
                        j.failed = true;
                    };
                    s.wake.signal(s.io);
                },
                'D', 'F' => {
                    s.lock.lockUncancelable(s.io);
                    defer s.lock.unlock(s.io);
                    const j = s.findReq(req) orelse continue;
                    // Kept only whole: the cache would hold the rest for good.
                    if (tag == 'D' and j.has(0, j.n)) j.all_in = true else j.failed = true;
                    s.wake.signal(s.io);
                },
                else => return error.BadReply,
            }
        }
    }

    // Filling the decks

    const Work = union(enum) {
        /// Its stems made and put on its track.
        setup: struct { job: *Job, target: *Target },
        /// `blocks` of them.
        fill: struct { job: *Job, target: *Target, blocks: []const usize },
        keep: *Job,
    };

    /// Fills the decks' stems from what is in, a batch at a time, the frames
    /// each plays first; keeps the tracks split; lets go of what is done.
    fn filler(s: *Stream) Io.Cancelable!void {
        var scratch: Scratch = .{};
        defer scratch.deinit(s.gpa);
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
        while (true) {
            const next = s.tidy(&scratch);
            if (next == null and scratch.forget.items.len == 0) {
                try s.wake.wait(s.io, &s.lock);
                continue;
            }
            s.lock.unlock(s.io);
            defer s.lock.lockUncancelable(s.io);
            // Without the lock: a write may wait on djinn-stems.
            for (scratch.forget.items) |req| s.message('C', req, null) catch {};
            scratch.forget.clearRetainingCapacity();
            const work = next orelse continue;
            switch (work) {
                .setup => |w| s.setup(w.job, w.target),
                .fill => |w| s.fill(w.job, w.target, w.blocks, &scratch),
                .keep => |j| {
                    s.cache.keep(s.gpa, s.io, j.id, .{ .samples = j.in, .unit = j.unit }) catch |err| log.warn("stems not kept: {t}", .{err});
                    log.info("split in {d:.1} s", .{secs(j.t0, Io.Timestamp.now(s.io, .awake))});
                    j.kept = true;
                },
            }
        }
    }

    /// With the lock: lets go of what is done with, and finds the next work.
    fn tidy(s: *Stream, scratch: *Scratch) ?Work {
        var i: usize = 0;
        while (i < s.jobs.items.len) {
            const j = s.jobs.items[i];
            var t: usize = 0;
            while (t < j.targets.items.len) {
                const x = j.targets.items[t];
                if (x.gone or x.dead) {
                    const k = &s.decks[x.deck];
                    if (x.broke and !x.gone and k.id == j.id and k.state == .splitting) k.state = .failed;
                    x.destroy(s.gpa);
                    _ = j.targets.swapRemove(t);
                    continue;
                }
                if (x.complete and s.decks[x.deck].id == j.id) s.decks[x.deck].state = .ready;
                t += 1;
            }
            if (j.failed) for (&s.decks) |*k| if (k.id == j.id and k.state == .splitting) {
                k.state = .failed;
            };
            const wanted = wants(s.decks[0], j) or wants(s.decks[1], j);
            const pending = j.split and !j.all_in and !j.failed;
            const keep = j.split and j.all_in and !j.kept and !j.failed;
            const done = s.whole(j);
            if (j.failed or (!wanted and !keep) or (!pending and !keep and done)) {
                if (pending) scratch.forget.append(s.gpa, j.req) catch {};
                j.destroy(s.gpa);
                _ = s.jobs.swapRemove(i);
                continue;
            }
            if (keep) return .{ .keep = j };
            i += 1;
        }
        // Each deck in turn.
        var all: [4]struct { j: *Job, t: *Target } = undefined;
        var n: usize = 0;
        for (s.jobs.items) |j| for (j.targets.items) |x| if (!x.complete and n < all.len) {
            all[n] = .{ .j = j, .t = x };
            n += 1;
        };
        for (0..n) |k| {
            const c = all[(s.turn + 1 + k) % n];
            if (c.t.stems == null) {
                s.turn = (s.turn + 1 + k) % n;
                return .{ .setup = .{ .job = c.j, .target = c.t } };
            }
            const blocks = c.j.pick(c.t, &scratch.list);
            if (blocks.len > 0) {
                s.turn = (s.turn + 1 + k) % n;
                return .{ .fill = .{ .job = c.j, .target = c.t, .blocks = blocks } };
            }
        }
        return null;
    }

    /// With the lock: whether each deck wanting `j` has its stems whole.
    fn whole(s: *Stream, j: *const Job) bool {
        for (s.decks, 0..) |k, d| {
            if (!wants(k, j)) continue;
            var has = false;
            for (j.targets.items) |x| {
                if (x.deck == d and x.complete) has = true;
            }
            if (!has) return false;
        }
        return true;
    }

    fn setup(s: *Stream, j: *Job, t: *Target) void {
        const e = s.engine;
        const now = blk: {
            e.lock.lockUncancelable(e.io);
            defer e.lock.unlock(e.io);
            if (!holds(e, j, t) or t.track.stems.load(.monotonic) != null) break :blk null;
            break :blk .{ t.track.sample_rate, @as(usize, @intCast(t.track.frames)) };
        } orelse return t.drop();
        const st = t.make(s.gpa, now[0], now[1], j.unit) catch |err| return t.broken(err);
        e.lock.lockUncancelable(e.io);
        defer e.lock.unlock(e.io);
        const ok = holds(e, j, t) and t.track.stems.load(.monotonic) == null;
        if (!ok or t.track.sample_rate != now[0]) {
            st.destroy(s.gpa);
            t.reset(s.gpa);
            // Another rate meanwhile: made anew.
            if (!ok) t.drop();
            return;
        }
        t.track.stems.store(st, .release);
        t.stems = st;
    }

    /// Blocks `blocks` of `t`, made without a lock, put on its deck's stems
    /// under the engine's.
    fn fill(s: *Stream, j: *Job, t: *Target, blocks: []const usize, scratch: *Scratch) void {
        const st = t.stems.?;
        scratch.compute(s.gpa, s.io, j, t, blocks) catch |err| return t.broken(err);
        const e = s.engine;
        e.lock.lockUncancelable(e.io);
        defer e.lock.unlock(e.io);
        if (!holds(e, j, t)) return t.drop();
        // Dropped for another rate: made anew.
        if (t.track.stems.load(.monotonic) != st) return t.reset(s.gpa);
        scratch.commit(st, blocks);
        for (blocks) |k| {
            st.measure(t.track.samples, k);
            t.done.set(k);
        }
        if (t.left == Stems.blocks(t.len)) log.info("deck {c}: first stems in {d:.2} s", .{ @as(u8, 'a') + t.deck, secs(t.t0, Io.Timestamp.now(s.io, .awake)) });
        t.left -= blocks.len;
        if (t.left == 0) {
            st.finish();
            t.complete = true;
            log.info("deck {c}: all stems in {d:.2} s", .{ @as(u8, 'a') + t.deck, secs(t.t0, Io.Timestamp.now(s.io, .awake)) });
        }
    }
};

/// Under the engine's lock: whether `t`'s deck holds it still. The pointer
/// alone could be another track's since.
fn holds(e: *const Engine, j: *const Job, t: *const Target) bool {
    return e.loaded[t.deck] == t.track and t.track.id == j.id;
}

/// Whether deck `k` still waits on `j`'s stems.
fn wants(k: Deck, j: *const Job) bool {
    return k.id == j.id and k.state != .failed;
}

const Deck = struct {
    /// The server's load that set it.
    gen: u64 = 0,
    id: u64 = 0,
    state: State = .none,
    /// The frame (at `rate`) its stems are wanted from.
    from: usize = 0,
    /// When it asked: a job the other deck started is older.
    t0: Io.Timestamp = .zero,
};

/// One track's stems at `rate`, as they come in.
const Job = struct {
    id: u64,
    /// Frames.
    n: usize,
    unit: f32,
    /// Drums, bass, vocals: interleaved stereo, 16-bit.
    in: [3][]i16,
    /// The frames in so far: sorted, apart.
    got: std.ArrayList([2]usize) = .empty,
    /// From djinn-stems, else from the cache.
    split: bool,
    /// Its id in djinn-stems, if split.
    req: u64 = 0,
    all_in: bool = false,
    failed: bool = false,
    kept: bool = false,
    /// Where djinn-stems was last told to start.
    asked: usize = 0,
    targets: std.ArrayList(*Target) = .empty,
    t0: Io.Timestamp = .zero,

    fn toSplit(gpa: Allocator, id: u64, d: djinn.track.Decoded) !*Job {
        const frames = d.samples.len / d.channels;
        // As djinn-stems resamples it.
        const n: usize = if (d.sample_rate == rate) frames else @intFromFloat(@round(@as(f64, @floatFromInt(frames)) * rate / @as(f64, @floatFromInt(d.sample_rate))));
        var peak: f32 = 0;
        for (d.samples) |v| peak = @max(peak, @abs(v));
        // Stems peak above their track (drums by 1.3 times on a loud one).
        const unit = 2 * @max(peak, 1e-3) / 32767;
        const j = try gpa.create(Job);
        errdefer gpa.destroy(j);
        j.* = .{ .id = id, .n = n, .unit = unit, .in = undefined, .split = true };
        var made: usize = 0;
        errdefer for (j.in[0..made]) |x| gpa.free(x);
        for (&j.in) |*x| {
            x.* = try gpa.alloc(i16, 2 * n);
            made += 1;
        }
        return j;
    }

    fn fromCache(gpa: Allocator, id: u64, set: stemcache.Set) !*Job {
        var s = set;
        errdefer s.deinit(gpa);
        const j = try gpa.create(Job);
        errdefer gpa.destroy(j);
        const n = set.samples[0].len / 2;
        j.* = .{ .id = id, .n = n, .unit = set.unit, .in = set.samples, .split = false, .all_in = true };
        try j.got.append(gpa, .{ 0, n });
        return j;
    }

    fn destroy(j: *Job, gpa: Allocator) void {
        for (j.targets.items) |x| x.destroy(gpa);
        j.targets.deinit(gpa);
        for (j.in) |x| gpa.free(x);
        j.got.deinit(gpa);
        gpa.destroy(j);
    }

    /// Frames [start, start + len) of drums, bass and vocals, each
    /// interleaved stereo in turn in `x`.
    fn put(j: *Job, gpa: Allocator, start: usize, len: usize, x: []const f32) !void {
        if (start >= j.n) return;
        const m = @min(len, j.n - start);
        const inv = 1 / j.unit;
        for (&j.in, 0..) |dst, k| {
            const src = x[k * 2 * len ..][0 .. 2 * m];
            for (dst[2 * start ..][0 .. 2 * m], src) |*o, v| o.* = @intFromFloat(std.math.clamp(@round(v * inv), -32767, 32767));
        }
        var lo = start;
        var hi = start + m;
        var i: usize = 0;
        while (i < j.got.items.len) {
            const r = j.got.items[i];
            if (r[1] < lo or r[0] > hi) {
                i += 1;
                continue;
            }
            lo = @min(lo, r[0]);
            hi = @max(hi, r[1]);
            _ = j.got.orderedRemove(i);
        }
        var at: usize = 0;
        while (at < j.got.items.len and j.got.items[at][0] < lo) at += 1;
        try j.got.insert(gpa, at, .{ lo, hi });
    }

    /// Whether frames [a, b) are in; those past the track are silence.
    fn has(j: *const Job, a: usize, b: usize) bool {
        const lo = @min(a, j.n);
        const hi = @min(b, j.n);
        if (lo >= hi) return true;
        for (j.got.items) |r| if (r[0] <= lo and r[1] >= hi) return true;
        return false;
    }

    fn canMake(j: *const Job, t: *const Target, k: usize) bool {
        const r = t.reach(k);
        return j.has(r[0], r[1]);
    }

    /// With the lock: up to a batch of `t`'s blocks that can be made now,
    /// from where its deck plays on, else back from there, else any.
    fn pick(j: *const Job, t: *const Target, out: *[batch]usize) []const usize {
        const nb = Stems.blocks(t.len);
        if (nb == 0) return out[0..0];
        const at = @min(@as(usize, @intFromFloat(@as(f64, @floatFromInt(t.from)) * t.ratio)) / Stems.block, nb - 1);
        var n: usize = 0;
        var k = at;
        while (k < nb and n < batch) : (k += 1) {
            if (t.done.isSet(k)) continue;
            if (!j.canMake(t, k)) break;
            out[n] = k;
            n += 1;
        }
        if (n > 0) return out[0..n];
        k = at;
        while (k > 0 and n < batch) {
            k -= 1;
            if (t.done.isSet(k)) continue;
            if (!j.canMake(t, k)) break;
            out[n] = k;
            n += 1;
        }
        if (n > 0) return out[0..n];
        for (0..nb) |b| {
            if (n == batch) break;
            if (t.done.isSet(b) or !j.canMake(t, b)) continue;
            out[n] = b;
            n += 1;
        }
        return out[0..n];
    }
};

/// A deck's stems being filled. Only the filler changes it, but `from` and
/// `gone`, set under the lock.
const Target = struct {
    deck: u1,
    track: *Track,
    /// The frame (at `rate`) to fill from.
    from: usize,
    /// Its deck's load.
    t0: Io.Timestamp,
    /// On the track once made.
    stems: ?*Stems = null,
    picker: ?Picker = null,
    ratio: f64 = 1,
    len: usize = 0,
    done: std.DynamicBitSetUnmanaged = .{},
    left: usize = 0,
    complete: bool = false,
    /// Its deck let go of it, as told under the lock.
    gone: bool = false,
    /// As the filler found.
    dead: bool = false,
    /// Dead of an error: its deck gets no stems.
    broke: bool = false,

    /// Stems for the deck at rate `r`, `n` frames long.
    fn make(t: *Target, gpa: Allocator, r: u32, n: usize, unit: f32) !*Stems {
        t.ratio = @as(f64, @floatFromInt(r)) / rate;
        if (r != rate) t.picker = try Picker.init(gpa, rate, r);
        errdefer t.reset(gpa);
        t.len = n;
        t.done = try .initEmpty(gpa, Stems.blocks(n));
        t.left = Stems.blocks(n);
        return Stems.incomplete(gpa, n, unit, r);
    }

    /// Back to no stems made; the track's, if any, are its own.
    fn reset(t: *Target, gpa: Allocator) void {
        if (t.picker) |p| p.deinit(gpa);
        t.done.deinit(gpa);
        t.stems = null;
        t.picker = null;
        t.ratio = 1;
        t.len = 0;
        t.done = .{};
        t.left = 0;
        t.complete = false;
    }

    /// Nothing more to fill: the deck let go of the track.
    fn drop(t: *Target) void {
        t.dead = true;
    }

    fn broken(t: *Target, err: anyerror) void {
        log.warn("deck {c}: stems: {t}", .{ @as(u8, 'a') + t.deck, err });
        t.broke = true;
        t.dead = true;
    }

    fn destroy(t: *Target, gpa: Allocator) void {
        t.reset(gpa);
        gpa.destroy(t);
    }

    /// The frames (at `rate`) block `k` reads.
    fn reach(t: *const Target, k: usize) [2]usize {
        const a: u64 = k * Stems.block;
        const b: u64 = @min(a + Stems.block, t.len);
        const p = t.picker orelse return .{ a, b };
        const r = p.reach(a, b);
        return .{ @intCast(@max(r.lo, 0)), @intCast(@max(r.hi, 0)) };
    }
};

/// Blocks being made, outside every lock.
const Scratch = struct {
    list: [batch]usize = undefined,
    /// Splits for djinn-stems to forget, told once the lock is let go.
    forget: std.ArrayList(u64) = .empty,
    out: std.ArrayList(i16) = .empty,
    src: [3]std.ArrayList(f32) = @splat(.empty),
    ch: [3]std.ArrayList(f32) = @splat(.empty),

    fn deinit(x: *Scratch, gpa: Allocator) void {
        x.forget.deinit(gpa);
        x.out.deinit(gpa);
        for (&x.src, &x.ch) |*a, *b| {
            a.deinit(gpa);
            b.deinit(gpa);
        }
    }

    /// Blocks `blocks` of `t`'s three stems into `out`, one after another,
    /// a stem a thread. They read only frames in: no one writes those.
    fn compute(x: *Scratch, gpa: Allocator, io: Io, j: *const Job, t: *const Target, blocks: []const usize) !void {
        try x.out.resize(gpa, blocks.len * 3 * 2 * Stems.block);
        var others: [2]Io.Future(Allocator.Error!void) = undefined;
        for (&others, 1..) |*f, s| f.* = io.async(stem, .{ x, gpa, j, t, blocks, s });
        const first = stem(x, gpa, j, t, blocks, 0);
        var err: Allocator.Error!void = {};
        for (&others) |*f| f.await(io) catch |e| {
            err = e;
        };
        try first;
        try err;
    }

    fn stem(x: *Scratch, gpa: Allocator, j: *const Job, t: *const Target, blocks: []const usize, s: usize) Allocator.Error!void {
        const inv = 1 / j.unit;
        for (blocks, 0..) |k, i| {
            const a = k * Stems.block;
            const m: usize = @min(Stems.block, t.len - a);
            const dst = x.out.items[(i * 3 + s) * 2 * Stems.block ..][0 .. 2 * m];
            const p = t.picker orelse {
                for (dst, 0..) |*o, q| o.* = if (2 * a + q < j.in[s].len) j.in[s][2 * a + q] else 0;
                continue;
            };
            const r = p.reach(a, a + m);
            try x.src[s].resize(gpa, @intCast(r.hi - r.lo));
            try x.ch[s].resize(gpa, m);
            const src = x.src[s].items;
            const ch = x.ch[s].items;
            for (0..2) |c| {
                for (src, 0..) |*v, q| {
                    const f = r.lo + @as(i64, @intCast(q));
                    v.* = if (f >= 0 and f < j.n) @as(f32, @floatFromInt(j.in[s][2 * @as(usize, @intCast(f)) + c])) * j.unit else 0;
                }
                p.read(src, r.lo, a, ch);
                for (ch, 0..) |v, q| dst[2 * q + c] = @intFromFloat(std.math.clamp(@round(v * inv), -32767, 32767));
            }
        }
    }

    /// The blocks made onto `st`, under the engine's lock.
    fn commit(x: *const Scratch, st: *Stems, blocks: []const usize) void {
        for (blocks, 0..) |k, i| {
            const a = k * Stems.block;
            // usize: @min with a comptime 4096 is a u13, and 2 * m wraps.
            const m: usize = @min(Stems.block, st.len() - a);
            for (0..3) |s| @memcpy(st.parts[s].samples[2 * a ..][0 .. 2 * m], x.out.items[(i * 3 + s) * 2 * Stems.block ..][0 .. 2 * m]);
            st.put(k);
        }
    }
};

fn secs(a: Io.Timestamp, b: Io.Timestamp) f64 {
    return @as(f64, @floatFromInt(b.toNanoseconds() - a.toNanoseconds())) / 1e9;
}

test "a deck's stems keep their audio, at the stems' rate or another" {
    const gpa = std.testing.allocator;
    const n = 4 * Stems.block;
    for ([_]u32{ rate, 48000 }) |r| {
        var in: [3][]i16 = undefined;
        for (&in) |*x| {
            x.* = try gpa.alloc(i16, 2 * n);
            for (x.*, 0..) |*v, i| v.* = @intFromFloat(10000 * @sin(@as(f32, @floatFromInt(i / 2)) * 0.05));
        }
        const j = try Job.fromCache(gpa, 1, .{ .samples = in, .unit = 1.0 / 32767.0 });
        defer j.destroy(gpa);
        var t: Target = .{ .deck = 0, .track = undefined, .from = 0, .t0 = .zero };
        const st = try t.make(gpa, r, n * r / rate, j.unit);
        defer {
            st.destroy(gpa);
            t.reset(gpa);
        }
        var scratch: Scratch = .{};
        defer scratch.deinit(gpa);
        const blocks = [_]usize{ 0, 1, 2 };
        try scratch.compute(gpa, std.testing.io, j, &t, &blocks);
        scratch.commit(st, &blocks);
        for (st.parts) |p| {
            var mx: u32 = 0;
            for (p.samples[2 * Stems.block ..][0 .. 2 * Stems.block]) |v| mx = @max(mx, @abs(@as(i32, v)));
            try std.testing.expect(mx > 9000);
        }
    }
}
