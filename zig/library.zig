//! The audio files under a folder, sorted by path, for a controller to browse,
//! each with its tempo and key once analysed and its styles once classified
//! (in the background, kept in cache files).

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
    styled: std.atomic.Value(usize) = .init(0),
    embedded: std.atomic.Value(usize) = .init(0),
    /// Each track's sound as djinn-styles embeds it, `embedding_size`
    /// float16 a track, from `classify` on.
    embeddings: []f16 = &.{},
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
        has_styles: std.atomic.Value(bool) = .init(false),
        has_embedding: std.atomic.Value(bool) = .init(false),
        styles_len: u8 = 0,
        /// djinn-styles' top styles: "Category---Style:score", semicolon-separated.
        styles_buf: [200]u8 = undefined,

        pub fn styles(m: *const Meta) ?[]const u8 {
            return if (m.has_styles.load(.acquire)) m.styles_buf[0..m.styles_len] else null;
        }
    };

    pub const embedding_size = 2304;
    const embedding_b64 = std.base64.standard.Encoder.calcSize(2 * embedding_size);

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

    /// Reads the styles and embeddings `cache` (a file) knows, then has `tool`
    /// (djinn-styles) classify the rest in the background, writing them to it
    /// as it goes.
    pub fn classify(l: *Library, gpa: Allocator, io: Io, tool: []const u8, cache: []const u8) void {
        l.embeddings = l.arena.allocator().alloc(f16, l.paths.len * embedding_size) catch |err| {
            log.warn("styles: {t}", .{err});
            return;
        };
        l.loadStyles(gpa, io, cache) catch |err| if (err != error.FileNotFound) log.warn("{s}: {t}", .{ cache, err });
        log.info("{d} of {d} tracks classified", .{ @min(l.styled.load(.monotonic), l.embedded.load(.monotonic)), l.paths.len });
        l.tasks.concurrent(io, styleWorker, .{ l, gpa, io, tool, cache }) catch |err| log.warn("styles: {t}", .{err});
    }

    fn loadStyles(l: *Library, gpa: Allocator, io: Io, cache: []const u8) !void {
        const data = try Io.Dir.cwd().readFileAlloc(io, cache, gpa, .limited(64 << 20));
        defer gpa.free(data);
        var lines = std.mem.tokenizeScalar(u8, data, '\n');
        while (lines.next()) |line| {
            // styles, embedding (from 01/12/2026), path
            const tab = std.mem.indexOfScalar(u8, line, '\t') orelse continue;
            var rest = line[tab + 1 ..];
            var embedding: []const u8 = "";
            if (std.mem.indexOfScalar(u8, rest, '\t')) |t| if (t == 0 or t == embedding_b64) {
                embedding = rest[0..t];
                rest = rest[t + 1 ..];
            };
            const i = l.find(rest) orelse continue;
            l.setStyles(i, line[0..tab], embedding);
        }
    }

    /// `embedding`: base64 float16, as djinn-styles prints it, or empty.
    fn setStyles(l: *Library, i: usize, styles: []const u8, embedding: []const u8) void {
        const m = &l.meta[i];
        if (!m.has_styles.load(.acquire)) {
            // Whole entries only.
            var n: usize = @min(styles.len, m.styles_buf.len);
            if (n < styles.len) n = std.mem.lastIndexOfScalar(u8, styles[0 .. n + 1], ';') orelse 0;
            @memcpy(m.styles_buf[0..n], styles[0..n]);
            m.styles_len = @intCast(n);
            m.has_styles.store(true, .release);
            _ = l.styled.fetchAdd(1, .monotonic);
        }
        if (embedding.len == embedding_b64 and l.embeddings.len > 0 and !m.has_embedding.load(.acquire)) {
            const out = std.mem.sliceAsBytes(l.embeddings[i * embedding_size ..][0..embedding_size]);
            std.base64.standard.Decoder.decode(out, embedding) catch return;
            m.has_embedding.store(true, .release);
            _ = l.embedded.fetchAdd(1, .monotonic);
        }
    }

    /// How alike each track sounds to track `i`: the cosine of their
    /// embeddings, each dimension standardized over the library; NaN for a
    /// track not embedded yet, null when `i` is not.
    pub fn like(l: *const Library, gpa: Allocator, i: usize) !?[]f32 {
        if (l.embeddings.len == 0 or !l.meta[i].has_embedding.load(.acquire)) return null;
        const d = embedding_size;
        const mean = try gpa.alloc(f64, 2 * d);
        defer gpa.free(mean);
        const sq = mean[d..];
        @memset(mean, 0);
        var count: f64 = 0;
        for (l.meta, 0..) |*m, j| if (m.has_embedding.load(.acquire)) {
            count += 1;
            for (l.embeddings[j * d ..][0..d], mean[0..d], sq) |x, *a, *b| {
                a.* += x;
                b.* += @as(f64, x) * x;
            }
        };
        const centre = try gpa.alloc(f32, 3 * d);
        defer gpa.free(centre);
        const scale = centre[d .. 2 * d];
        const ref = centre[2 * d ..];
        for (centre[0..d], scale, mean[0..d], sq) |*c, *k, a, b| {
            const mu = a / count;
            c.* = @floatCast(mu);
            k.* = @floatCast(1 / @sqrt(@max(b / count - mu * mu, 1e-12)));
        }
        for (ref, l.embeddings[i * d ..][0..d], centre[0..d], scale) |*r, x, c, k| r.* = (x - c) * k;
        var ref_norm: f32 = 0;
        for (ref) |r| ref_norm += r * r;
        const out = try gpa.alloc(f32, l.paths.len);
        for (out, l.meta, 0..) |*o, *m, j| {
            if (!m.has_embedding.load(.acquire)) {
                o.* = std.math.nan(f32);
                continue;
            }
            var dot: f32 = 0;
            var norm: f32 = 0;
            for (l.embeddings[j * d ..][0..d], centre[0..d], scale, ref) |x, c, k, r| {
                const z = (x - c) * k;
                dot += z * r;
                norm += z * z;
            }
            o.* = dot / @sqrt(@max(norm * ref_norm, 1e-12));
        }
        return out;
    }

    /// One djinn-styles at a time on up to `per_run` tracks, so the model is
    /// loaded once for many.
    fn styleWorker(l: *Library, gpa: Allocator, io: Io, tool: []const u8, cache: []const u8) Io.Cancelable!void {
        const per_run = 64;
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(gpa);
        var from: usize = 0;
        while (from < l.paths.len) {
            argv.clearRetainingCapacity();
            argv.appendSlice(gpa, &.{ tool, "--top", "5", "--embed" }) catch return;
            while (from < l.paths.len and argv.items.len < 4 + per_run) : (from += 1) {
                const m = &l.meta[from];
                if (m.has_styles.load(.acquire) and m.has_embedding.load(.acquire)) continue;
                argv.append(gpa, l.paths[from]) catch return;
            }
            if (argv.items.len == 4) break;
            l.styleRun(gpa, io, argv.items, cache) catch |err| {
                if (err == error.Canceled) return error.Canceled;
                if (err == error.FileNotFound) {
                    log.warn("no styles: {s} not found (zig build styles)", .{tool});
                } else log.warn("styles: {s}: {t}", .{ tool, err });
                return;
            };
        }
        l.saveStyles(gpa, io, cache);
    }

    fn styleRun(l: *Library, gpa: Allocator, io: Io, argv: []const []const u8, cache: []const u8) !void {
        var child = try std.process.spawn(io, .{ .argv = argv, .stdin = .ignore, .stdout = .pipe, .stderr = .inherit });
        defer child.kill(io);
        var buf: [16 << 10]u8 = undefined;
        var r = child.stdout.?.reader(io, &buf);
        var n: usize = 0;
        while (r.interface.takeDelimiter('\n') catch |err| switch (err) {
            error.ReadFailed => return r.err orelse error.ReadFailed,
            else => return err,
        }) |line| {
            // path, styles, embedding, milliseconds
            const ms = std.mem.lastIndexOfScalar(u8, line, '\t') orelse continue;
            const e = std.mem.lastIndexOfScalar(u8, line[0..ms], '\t') orelse continue;
            const tab = std.mem.lastIndexOfScalar(u8, line[0..e], '\t') orelse continue;
            const i = l.find(line[0..tab]) orelse continue;
            l.setStyles(i, line[tab + 1 .. e], line[e + 1 .. ms]);
            n += 1;
            if (n % 10 == 0) l.saveStyles(gpa, io, cache);
        }
        const term = try child.wait(io);
        if (!term.success()) return error.DjinnStylesFailed;
    }

    fn saveStyles(l: *Library, gpa: Allocator, io: Io, cache: []const u8) void {
        l.save_lock.lockUncancelable(io);
        defer l.save_lock.unlock(io);
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        for (l.meta, l.paths, 0..) |*m, p, i| if (m.styles()) |st| {
            var b64: [embedding_b64]u8 = undefined;
            const e = if (m.has_embedding.load(.acquire))
                std.base64.standard.Encoder.encode(&b64, std.mem.sliceAsBytes(l.embeddings[i * embedding_size ..][0..embedding_size]))
            else
                "";
            out.writer.print("{s}\t{s}\t{s}\n", .{ st, e, p }) catch return;
        };
        if (std.fs.path.dirname(cache)) |dir| Io.Dir.cwd().createDirPath(io, dir) catch {};
        Io.Dir.cwd().writeFile(io, .{ .sub_path = cache, .data = out.written() }) catch |err| log.warn("{s}: {t}", .{ cache, err });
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

test "styles too long for a track keep their whole first entries" {
    var meta: [1]Library.Meta = .{.{}};
    var view: [1]u32 = undefined;
    var l: Library = .{ .arena = .init(std.testing.allocator), .paths = &.{"a"}, .meta = &meta, .view = &view };
    const one = "Folk, World, & Country---Fado:0.521";
    const long = comptime blk: {
        var x: []const u8 = one;
        for (0..8) |_| x = x ++ ";" ++ one;
        break :blk x;
    };
    l.setStyles(0, long, "");
    const got = meta[0].styles().?;
    try std.testing.expect(got.len <= meta[0].styles_buf.len);
    try std.testing.expectEqualStrings(long[0..got.len], got);
    try std.testing.expectEqual(@as(usize, 0), (got.len + 1) % (one.len + 1));
    try std.testing.expectEqual(@as(usize, 1), l.styled.load(.monotonic));
}

test "tracks that sound alike score highest, each dimension standardized" {
    const gpa = std.testing.allocator;
    const d = Library.embedding_size;
    var meta: [3]Library.Meta = .{ .{}, .{}, .{} };
    var view: [3]u32 = undefined;
    var emb: [3 * d]f16 = undefined;
    var l: Library = .{ .arena = .init(gpa), .paths = &.{ "a", "b", "c" }, .meta = &meta, .view = &view, .embeddings = &emb };
    // A large shared offset on every dimension: standardizing removes it.
    for (0..d) |k| {
        const x: f16 = if (k % 2 == 0) 1 else -1;
        emb[k] = 100 + x;
        emb[d + k] = 100 + x * 0.8;
        emb[2 * d + k] = 100 - x;
    }
    try std.testing.expectEqual(@as(?[]f32, null), try l.like(gpa, 0));
    for (&meta) |*m| m.has_embedding.store(true, .release);
    const s = (try l.like(gpa, 0)).?;
    defer gpa.free(s);
    try std.testing.expectApproxEqAbs(@as(f32, 1), s[0], 1e-3);
    try std.testing.expect(s[1] > 0.9);
    try std.testing.expect(s[2] < -0.9);
}
