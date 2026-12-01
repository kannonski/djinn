//! The audio files under a folder, sorted by path, for a controller to browse,
//! each with its tempo and key once analysed (in the background, kept in a
//! cache file).

const std = @import("std");
const djinn = @import("djinn");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.library);

pub const Library = struct {
    arena: std.heap.ArenaAllocator,
    /// Absolute paths.
    paths: []const []const u8,
    meta: []Meta,
    /// The track the browse knob is on.
    cursor: std.atomic.Value(usize) = .init(0),
    analysed: std.atomic.Value(usize) = .init(0),
    next: std.atomic.Value(usize) = .init(0),
    tasks: Io.Group = .init,
    save_lock: Io.Mutex = .init,
    /// The rows a page shows, in its order, which the browse knobs walk;
    /// all tracks until a page says.
    view: []u32,
    view_len: ?usize = null,
    view_lock: Io.Mutex = .init,

    pub const Meta = struct {
        ready: std.atomic.Value(bool) = .init(false),
        bpm: f32 = 0,
        camelot: [3]u8 = @splat(' '),
        key: [12]u8 = @splat(' '),
    };

    const exts = [_][]const u8{ ".mp3", ".flac", ".wav", ".aif", ".aiff", ".m4a", ".aac", ".ogg", ".opus", ".alac" };

    pub fn scan(gpa: Allocator, io: Io, root: []const u8) !Library {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        var list: std.ArrayList([]const u8) = .empty;
        var dir = try Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walk(gpa);
        defer walker.deinit();
        while (walker.next(io) catch null) |e| {
            if (e.kind != .file or e.basename[0] == '.') continue;
            const ext = std.fs.path.extension(e.basename);
            for (exts) |x| if (std.ascii.eqlIgnoreCase(ext, x)) {
                try list.append(a, try std.fs.path.join(a, &.{ root, e.path }));
                break;
            };
        }
        std.mem.sort([]const u8, list.items, {}, lessIgnoreCase);
        const meta = try a.alloc(Meta, list.items.len);
        @memset(meta, .{});
        return .{ .arena = arena, .paths = list.items, .meta = meta, .view = try a.alloc(u32, list.items.len) };
    }

    pub fn deinit(l: *Library, io: Io) void {
        l.tasks.cancel(io);
        l.arena.deinit();
    }

    /// File name without its extension.
    pub fn name(l: *const Library, i: usize) []const u8 {
        const b = std.fs.path.basename(l.paths[i]);
        return b[0 .. b.len - std.fs.path.extension(b).len];
    }

    /// The rows shown: track indices, comma-separated.
    pub fn setView(l: *Library, io: Io, rows: []const u8) !void {
        l.view_lock.lockUncancelable(io);
        defer l.view_lock.unlock(io);
        errdefer l.view_len = null;
        var n: usize = 0;
        var it = std.mem.tokenizeAny(u8, rows, ", \n");
        while (it.next()) |row| : (n += 1) {
            if (n == l.view.len) return error.TooManyRows;
            const i = try std.fmt.parseInt(u32, row, 10);
            if (i >= l.paths.len) return error.NoSuchTrack;
            l.view[n] = i;
        }
        l.view_len = n;
    }

    /// Moves the cursor `by` rows of the view; off the view, to its first row.
    pub fn browse(l: *Library, io: Io, by: i32) ?usize {
        l.view_lock.lockUncancelable(io);
        defer l.view_lock.unlock(io);
        const cur = l.cursor.load(.monotonic);
        const at: usize = if (l.view_len) |n| blk: {
            if (n == 0) return null;
            const v = l.view[0..n];
            const j = std.mem.indexOfScalar(u32, v, @intCast(cur)) orelse break :blk v[0];
            break :blk v[step(j, by, n)];
        } else if (l.paths.len == 0) return null else step(cur, by, l.paths.len);
        l.cursor.store(at, .monotonic);
        return at;
    }

    fn step(at: usize, by: i32, n: usize) usize {
        return @intCast(std.math.clamp(@as(i64, @intCast(at)) + by, 0, @as(i64, @intCast(n)) - 1));
    }

    /// Reads what `cache` (a file) knows, then analyses the rest in the
    /// background, writing them to it as it goes.
    pub fn analyse(l: *Library, gpa: Allocator, io: Io, cache: []const u8) void {
        l.load(gpa, io, cache) catch |err| if (err != error.FileNotFound) log.warn("{s}: {t}", .{ cache, err });
        log.info("{d} of {d} tracks analysed", .{ l.analysed.load(.monotonic), l.paths.len });
        // Two at a time: the decks play meanwhile.
        for (0..2) |_| l.tasks.concurrent(io, worker, .{ l, gpa, io, cache }) catch break;
    }

    fn load(l: *Library, gpa: Allocator, io: Io, cache: []const u8) !void {
        const data = try Io.Dir.cwd().readFileAlloc(io, cache, gpa, .limited(64 << 20));
        defer gpa.free(data);
        var lines = std.mem.tokenizeScalar(u8, data, '\n');
        while (lines.next()) |line| {
            // bpm, camelot, key, path
            var f = std.mem.splitScalar(u8, line, '\t');
            const bpm = std.fmt.parseFloat(f32, f.next() orelse continue) catch continue;
            const camelot = f.next() orelse continue;
            const key = f.next() orelse continue;
            const path = f.rest();
            const i = l.find(path) orelse continue;
            l.set(i, bpm, camelot, key);
        }
    }

    fn find(l: *const Library, path: []const u8) ?usize {
        const i = std.sort.lowerBound([]const u8, l.paths, path, orderIgnoreCase);
        return if (i < l.paths.len and std.mem.eql(u8, l.paths[i], path)) i else null;
    }

    fn set(l: *Library, i: usize, bpm: f32, camelot: []const u8, key: []const u8) void {
        const m = &l.meta[i];
        if (m.ready.load(.acquire)) return;
        m.bpm = bpm;
        @memcpy(m.camelot[0..@min(camelot.len, 3)], camelot[0..@min(camelot.len, 3)]);
        @memcpy(m.key[0..@min(key.len, 12)], key[0..@min(key.len, 12)]);
        m.ready.store(true, .release);
        _ = l.analysed.fetchAdd(1, .monotonic);
    }

    fn worker(l: *Library, gpa: Allocator, io: Io, cache: []const u8) Io.Cancelable!void {
        while (true) {
            const i = l.next.fetchAdd(1, .monotonic);
            if (i >= l.paths.len) return;
            if (l.meta[i].ready.load(.acquire)) continue;
            l.analyseOne(gpa, io, i) catch |err| {
                if (err == error.Canceled) return error.Canceled;
                log.warn("{s}: {t}", .{ l.paths[i], err });
                continue;
            };
            const n = l.analysed.load(.monotonic);
            if (n % 10 == 0 or n == l.paths.len) l.save(gpa, io, cache);
        }
    }

    fn analyseOne(l: *Library, gpa: Allocator, io: Io, i: usize) !void {
        var d = try djinn.decode.file(gpa, io, l.paths[i]);
        defer d.deinit(gpa);
        // Mixed down in place, the rest handed back before the analysis
        // takes its own memory: a third less at its peak.
        const mono = downmix(d.samples, d.channels);
        if (gpa.resize(d.samples, mono.len)) d.samples.len = mono.len;
        var a = try djinn.analysis.analyzeMono(gpa, io, mono, d.sample_rate, .{ .waveform_buckets = 1 });
        defer a.deinit(gpa);
        var key_buf: [24]u8 = undefined;
        const key = std.fmt.bufPrint(&key_buf, "{s} {s}", .{ a.key.tonic, a.key.mode }) catch "";
        l.set(i, a.bpm, a.key.camelot, key);
    }

    /// The channels' mean, over the first frames of `x`; as
    /// analysis.analyzeInterleaved has it.
    fn downmix(x: []f32, channels: u16) []f32 {
        const ch: usize = @max(channels, 1);
        const n = x.len / ch;
        if (ch == 1) return x;
        for (0..n) |f| {
            var acc: f32 = 0;
            for (0..ch) |c| acc += x[f * ch + c];
            x[f] = acc / @as(f32, @floatFromInt(ch));
        }
        return x[0..n];
    }

    fn save(l: *Library, gpa: Allocator, io: Io, cache: []const u8) void {
        l.save_lock.lockUncancelable(io);
        defer l.save_lock.unlock(io);
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        for (l.meta, l.paths) |*m, p| if (m.ready.load(.acquire)) {
            out.writer.print("{d:.2}\t{s}\t{s}\t{s}\n", .{ m.bpm, trim(&m.camelot), trim(&m.key), p }) catch return;
        };
        if (std.fs.path.dirname(cache)) |dir| Io.Dir.cwd().createDirPath(io, dir) catch {};
        Io.Dir.cwd().writeFile(io, .{ .sub_path = cache, .data = out.written() }) catch |err| log.warn("{s}: {t}", .{ cache, err });
    }

    pub fn trim(s: []const u8) []const u8 {
        return std.mem.trimEnd(u8, s, " ");
    }

    fn lessIgnoreCase(_: void, a: []const u8, b: []const u8) bool {
        return std.ascii.lessThanIgnoreCase(a, b);
    }

    fn orderIgnoreCase(key: []const u8, item: []const u8) std.math.Order {
        return std.ascii.orderIgnoreCase(key, item);
    }
};

test "the browse knob walks the rows a page shows" {
    const io = std.testing.io;
    var view: [4]u32 = undefined;
    var l: Library = .{ .arena = .init(std.testing.allocator), .paths = &.{ "a", "b", "c", "d" }, .meta = &.{}, .view = &view };
    try std.testing.expectEqual(@as(?usize, 1), l.browse(io, 1));
    try std.testing.expectEqual(@as(?usize, 3), l.browse(io, 9));
    try l.setView(io, "3,0,2");
    try std.testing.expectEqual(@as(?usize, 0), l.browse(io, 1));
    try std.testing.expectEqual(@as(?usize, 3), l.browse(io, -5));
    try l.setView(io, "2,1");
    // Off the view: to its first row.
    try std.testing.expectEqual(@as(?usize, 2), l.browse(io, -1));
    try l.setView(io, "");
    try std.testing.expectEqual(@as(?usize, null), l.browse(io, 1));
    try std.testing.expectError(error.NoSuchTrack, l.setView(io, "4"));
    try std.testing.expectEqual(@as(?usize, 3), l.browse(io, 1));
}
