//! Recording the set: what the master plays goes from the audio thread
//! through a ring (`Tap`) to a 24-bit WAV that a task writes (`Recorder`).
//! The header is made whole every second, so a crash leaves a file that
//! plays up to then; past 4 GiB it is RF64. Beside it, the tracks heard and
//! when: a tracklist (`.txt`) and a cue sheet (`.cue`).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// Where recordings go, in the home's Music folder; the library leaves it out.
pub const folder = "seyir Recordings";

/// The audio thread's side: the master's frames into a ring the writer
/// drains. Never waits: a full ring drops the frames, counted.
pub const Tap = struct {
    /// Frames it holds: 5.9 s at 44.1 kHz.
    pub const cap = 1 << 18;
    /// 2 × `cap` samples, left and right; set while off, with the engine's
    /// allocator, freed with the engine.
    buf: []f32 = &.{},
    on: std.atomic.Value(bool) = .init(false),
    /// The audio thread is in `put`.
    busy: std.atomic.Value(bool) = .init(false),
    /// Frames read and written.
    head: std.atomic.Value(u64) = .init(0),
    tail: std.atomic.Value(u64) = .init(0),
    /// Frames the full ring turned away.
    dropped: std.atomic.Value(u64) = .init(0),

    /// Audio thread: the first two channels of `out`, `channels` a frame.
    pub fn put(t: *Tap, out: []const f32, channels: usize) void {
        t.busy.store(true, .seq_cst);
        defer t.busy.store(false, .release);
        if (!t.on.load(.seq_cst) or channels == 0) return;
        const n = out.len / channels;
        const tail = t.tail.load(.monotonic);
        if (tail + n - t.head.load(.acquire) > cap) {
            _ = t.dropped.fetchAdd(n, .monotonic);
            return;
        }
        const r = @intFromBool(channels > 1);
        for (0..n) |i| {
            const k = 2 * ((tail + i) & (cap - 1));
            t.buf[k] = out[i * channels];
            t.buf[k + 1] = out[i * channels + r];
        }
        t.tail.store(tail + n, .release);
    }

    /// Off, once the audio thread is out of `put`: nothing more comes.
    fn stop(t: *Tap) void {
        t.on.store(false, .seq_cst);
        while (t.busy.load(.seq_cst)) std.atomic.spinLoopHint();
    }
};

/// The header of a 24-bit stereo WAV of `frames`: RIFF with room kept
/// (JUNK) for RF64's sizes, which it becomes past 4 GiB.
pub const header_len = 80;
pub fn header(rate: u32, frames: u64) [header_len]u8 {
    var h: [header_len]u8 = @splat(0);
    const data = frames * 6;
    const riff = header_len - 8 + data;
    const big = riff > std.math.maxInt(u32);
    @memcpy(h[0..4], if (big) "RF64" else "RIFF");
    std.mem.writeInt(u32, h[4..8], if (big) std.math.maxInt(u32) else @intCast(riff), .little);
    @memcpy(h[8..12], "WAVE");
    @memcpy(h[12..16], if (big) "ds64" else "JUNK");
    std.mem.writeInt(u32, h[16..20], 28, .little);
    if (big) {
        std.mem.writeInt(u64, h[20..28], riff, .little);
        std.mem.writeInt(u64, h[28..36], data, .little);
        std.mem.writeInt(u64, h[36..44], frames, .little);
    }
    @memcpy(h[48..52], "fmt ");
    std.mem.writeInt(u32, h[52..56], 16, .little);
    std.mem.writeInt(u16, h[56..58], 1, .little);
    std.mem.writeInt(u16, h[58..60], 2, .little);
    std.mem.writeInt(u32, h[60..64], rate, .little);
    std.mem.writeInt(u32, h[64..68], rate * 6, .little);
    std.mem.writeInt(u16, h[68..70], 6, .little);
    std.mem.writeInt(u16, h[70..72], 24, .little);
    @memcpy(h[72..76], "data");
    std.mem.writeInt(u32, h[76..80], if (big) std.math.maxInt(u32) else @intCast(data), .little);
    return h;
}

/// The writer's side, for one recording at a time; its methods may be
/// called from any thread.
pub const Recorder = struct {
    gpa: Allocator,
    io: Io,
    tap: *Tap,
    lock: Io.Mutex = .init,
    file: ?Io.File = null,
    /// The recording's path, its extension off.
    base: []u8 = &.{},
    rate: u32 = 0,
    /// Frames in the file, and when its header last said so.
    frames: u64 = 0,
    told: u64 = 0,
    /// `tap.tail` and `tap.dropped` at the start, and the frames dropped
    /// since that are in the file as silence.
    tail0: u64 = 0,
    drop0: u64 = 0,
    gone: u64 = 0,
    list: std.ArrayList(Entry) = .empty,
    /// 24-bit samples on their way to the file.
    bytes: []u8 = &.{},
    /// The last recording's file name, and why it stopped if it was not asked to.
    last: [256]u8 = undefined,
    last_len: usize = 0,
    failed: ?[]const u8 = null,

    pub const Entry = struct { secs: f64, text: []u8 };

    pub fn deinit(r: *Recorder) void {
        r.stop();
        r.list.deinit(r.gpa);
        r.gpa.free(r.bytes);
    }

    /// Starts recording `name` (no extension) in `dir`, at `rate`: `name 2`
    /// and on when taken. The tap's ring is made the first time.
    pub fn start(r: *Recorder, dir: []const u8, name: []const u8, rate: u32) !void {
        r.lock.lockUncancelable(r.io);
        defer r.lock.unlock(r.io);
        if (r.file != null) return error.Recording;
        if (rate == 0) return error.NoOutput;
        const cwd = Io.Dir.cwd();
        try cwd.createDirPath(r.io, dir);
        var n: usize = 1;
        const base, const file = while (n < 100) : (n += 1) {
            const b = if (n == 1) try std.fmt.allocPrint(r.gpa, "{s}/{s}", .{ dir, name }) else try std.fmt.allocPrint(r.gpa, "{s}/{s} {d}", .{ dir, name, n });
            errdefer r.gpa.free(b);
            const p = try std.fmt.allocPrint(r.gpa, "{s}.wav", .{b});
            defer r.gpa.free(p);
            const f = cwd.createFile(r.io, p, .{ .exclusive = true }) catch |err| switch (err) {
                error.PathAlreadyExists => {
                    r.gpa.free(b);
                    continue;
                },
                else => return err,
            };
            break .{ b, f };
        } else return error.PathAlreadyExists;
        errdefer {
            file.close(r.io);
            r.gpa.free(base);
        }
        const h = header(rate, 0);
        try file.writePositionalAll(r.io, &h, 0);
        if (r.tap.buf.len == 0) r.tap.buf = try r.gpa.alloc(f32, 2 * Tap.cap);
        if (r.bytes.len == 0) r.bytes = try r.gpa.alloc(u8, 6 * 4096);
        r.file = file;
        r.base = base;
        r.rate = rate;
        r.frames = 0;
        r.told = 0;
        r.failed = null;
        // Off, the audio thread leaves the ring alone.
        r.tap.head.store(r.tap.tail.load(.acquire), .release);
        r.tail0 = r.tap.tail.load(.monotonic);
        r.drop0 = r.tap.dropped.load(.monotonic);
        r.gone = r.drop0;
        r.tap.on.store(true, .seq_cst);
    }

    /// What the tap holds into the file, and silence for what it dropped;
    /// the header made whole each second. Stops the recording if writing
    /// fails, a full disk say.
    pub fn pump(r: *Recorder) void {
        r.lock.lockUncancelable(r.io);
        defer r.lock.unlock(r.io);
        r.pumpLocked() catch |err| r.fail(err);
    }

    fn pumpLocked(r: *Recorder) !void {
        const file = r.file orelse return;
        const t = r.tap;
        const per = r.bytes.len / 6;
        while (true) {
            const head = t.head.load(.monotonic);
            const n: usize = @intCast(@min(t.tail.load(.acquire) - head, per));
            if (n == 0) break;
            for (0..n) |i| {
                const k = 2 * ((head + i) & (Tap.cap - 1));
                put24(r.bytes[6 * i ..][0..3], t.buf[k]);
                put24(r.bytes[6 * i + 3 ..][0..3], t.buf[k + 1]);
            }
            try file.writePositionalAll(r.io, r.bytes[0 .. 6 * n], header_len + 6 * r.frames);
            r.frames += n;
            t.head.store(head + n, .release);
        }
        // Each gap as long as what it lost, so the tracklist keeps time.
        const gone = t.dropped.load(.monotonic);
        while (r.gone < gone) {
            const n: usize = @intCast(@min(gone - r.gone, per));
            @memset(r.bytes[0 .. 6 * n], 0);
            try file.writePositionalAll(r.io, r.bytes[0 .. 6 * n], header_len + 6 * r.frames);
            r.frames += n;
            r.gone += n;
        }
        if (r.frames - r.told >= r.rate) try r.tell();
    }

    fn tell(r: *Recorder) !void {
        const h = header(r.rate, r.frames);
        try r.file.?.writePositionalAll(r.io, &h, 0);
        r.told = r.frames;
    }

    fn fail(r: *Recorder, err: anyerror) void {
        std.log.err("recording {s}: {t}: stopped", .{ r.base, err });
        r.stopLocked();
        r.failed = switch (err) {
            error.NoSpaceLeft => "the disk is full",
            else => @errorName(err),
        };
    }

    /// Stops and finishes the file, its tracklist and cue sheet.
    pub fn stop(r: *Recorder) void {
        r.lock.lockUncancelable(r.io);
        defer r.lock.unlock(r.io);
        r.stopLocked();
    }

    fn stopLocked(r: *Recorder) void {
        const file = r.file orelse return;
        r.tap.stop();
        r.pumpLocked() catch |err| std.log.err("recording {s}: {t}: its end is lost", .{ r.base, err });
        r.tell() catch |err| std.log.err("recording {s}: {t}: its header is a second behind", .{ r.base, err });
        file.close(r.io);
        r.file = null;
        r.writeLists() catch |err| std.log.err("recording {s}: tracklist: {t}", .{ r.base, err });
        const name = std.fs.path.basename(r.base);
        r.last_len = @min(name.len, r.last.len - 4);
        @memcpy(r.last[0..r.last_len], name[0..r.last_len]);
        @memcpy(r.last[r.last_len..][0..4], ".wav");
        r.last_len += 4;
        for (r.list.items) |x| r.gpa.free(x.text);
        r.list.clearRetainingCapacity();
        r.gpa.free(r.base);
        r.base = &.{};
    }

    /// Seconds recorded, gaps included, up to the audio thread's last frame.
    fn secs(r: *const Recorder) f64 {
        const t = r.tap;
        const n = t.tail.load(.monotonic) - r.tail0 + t.dropped.load(.monotonic) - r.drop0;
        return @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(@max(r.rate, 1)));
    }

    /// `text` ("Artist - Title") heard from now, into the tracklist.
    pub fn note(r: *Recorder, text: []const u8) !void {
        r.lock.lockUncancelable(r.io);
        defer r.lock.unlock(r.io);
        if (r.file == null) return;
        const at = r.secs();
        const own = try r.gpa.dupe(u8, text);
        errdefer r.gpa.free(own);
        try r.list.append(r.gpa, .{ .secs = at, .text = own });
        r.writeLists() catch |err| std.log.warn("recording {s}: tracklist: {t}", .{ r.base, err });
    }

    pub fn recording(r: *Recorder) bool {
        r.lock.lockUncancelable(r.io);
        defer r.lock.unlock(r.io);
        return r.file != null;
    }

    /// The output's rate while recording.
    pub fn rateIf(r: *Recorder) ?u32 {
        r.lock.lockUncancelable(r.io);
        defer r.lock.unlock(r.io);
        return if (r.file != null) r.rate else null;
    }

    /// Stops, saying why.
    pub fn stopFor(r: *Recorder, why: []const u8) void {
        r.lock.lockUncancelable(r.io);
        defer r.lock.unlock(r.io);
        if (r.file == null) return;
        r.stopLocked();
        r.failed = why;
    }

    pub const View = struct {
        on: bool,
        secs: f64,
        /// The recording's file name, or the last one's.
        file: ?[]const u8,
        /// Seconds of gaps, from a ring the disk could not keep up with.
        gaps: f64,
        failed: ?[]const u8,
    };

    /// `buf` holds the file name.
    pub fn view(r: *Recorder, buf: []u8) View {
        r.lock.lockUncancelable(r.io);
        defer r.lock.unlock(r.io);
        const on = r.file != null;
        const name = if (on) std.fs.path.basename(r.base) else r.last[0..r.last_len];
        const n = @min(name.len, buf.len);
        @memcpy(buf[0..n], name[0..n]);
        const rate: f64 = @floatFromInt(@max(r.rate, 1));
        return .{
            .on = on,
            .secs = if (on) r.secs() else 0,
            .file = if (n > 0) buf[0..n] else null,
            .gaps = if (on) @as(f64, @floatFromInt(r.tap.dropped.load(.monotonic) - r.drop0)) / rate else 0,
            .failed = r.failed,
        };
    }

    /// The tracklist and the cue sheet, whole again.
    fn writeLists(r: *Recorder) !void {
        var txt: std.Io.Writer.Allocating = .init(r.gpa);
        defer txt.deinit();
        var cue: std.Io.Writer.Allocating = .init(r.gpa);
        defer cue.deinit();
        try tracklist(&txt.writer, r.list.items);
        try cueSheet(&cue.writer, std.fs.path.basename(r.base), r.list.items);
        const cwd = Io.Dir.cwd();
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        try cwd.writeFile(r.io, .{ .sub_path = try std.fmt.bufPrint(&buf, "{s}.txt", .{r.base}), .data = txt.written() });
        try cwd.writeFile(r.io, .{ .sub_path = try std.fmt.bufPrint(&buf, "{s}.cue", .{r.base}), .data = cue.written() });
    }
};

fn put24(out: *[3]u8, x: f32) void {
    const v: i32 = @intFromFloat(@round(std.math.clamp(x, -1, 1) * 8388607));
    std.mem.writeInt(i24, out, @intCast(v), .little);
}

/// "1:02:03 Artist - Title", a line each.
pub fn tracklist(w: *Io.Writer, list: []const Recorder.Entry) !void {
    for (list) |x| {
        const s: u64 = @intFromFloat(@max(x.secs, 0));
        try w.print("{d}:{d:0>2}:{d:0>2} {s}\n", .{ s / 3600, s / 60 % 60, s % 60, x.text });
    }
}

/// A cue sheet for `name`.wav: a track each, its performer and title split
/// at " - ", at mm:ss:ff (75 frames a second).
pub fn cueSheet(w: *Io.Writer, name: []const u8, list: []const Recorder.Entry) !void {
    try w.print("TITLE \"{f}\"\nFILE \"{f}.wav\" WAVE\n", .{ quoted(name), quoted(name) });
    for (list, 1..) |x, i| {
        const f: u64 = @intFromFloat(@round(@max(x.secs, 0) * 75));
        const k = std.mem.indexOf(u8, x.text, " - ");
        try w.print("  TRACK {d:0>2} AUDIO\n", .{i});
        if (k) |at| {
            try w.print("    TITLE \"{f}\"\n    PERFORMER \"{f}\"\n", .{ quoted(x.text[at + 3 ..]), quoted(x.text[0..at]) });
        } else try w.print("    TITLE \"{f}\"\n", .{quoted(x.text)});
        try w.print("    INDEX 01 {d:0>2}:{d:0>2}:{d:0>2}\n", .{ f / 75 / 60, f / 75 % 60, f % 75 });
    }
}

/// A cue sheet's string: its double quotes as single ones.
fn quoted(s: []const u8) Quoted {
    return .{ .s = s };
}
const Quoted = struct {
    s: []const u8,
    pub fn format(q: Quoted, w: *Io.Writer) Io.Writer.Error!void {
        for (q.s) |c| try w.writeByte(if (c == '"') '\'' else c);
    }
};

const testing = std.testing;

test "a header says RIFF up to 4 GiB, then RF64 with the sizes in ds64" {
    const h = header(48000, 1000);
    try testing.expectEqualStrings("RIFF", h[0..4]);
    try testing.expectEqual(@as(u32, 72 + 6000), std.mem.readInt(u32, h[4..8], .little));
    try testing.expectEqualStrings("JUNK", h[12..16]);
    try testing.expectEqual(@as(u32, 6000), std.mem.readInt(u32, h[76..80], .little));
    try testing.expectEqual(@as(u32, 288000), std.mem.readInt(u32, h[64..68], .little));
    const frames: u64 = 1 << 30;
    const b = header(48000, frames);
    try testing.expectEqualStrings("RF64", b[0..4]);
    try testing.expectEqual(@as(u32, std.math.maxInt(u32)), std.mem.readInt(u32, b[4..8], .little));
    try testing.expectEqualStrings("ds64", b[12..16]);
    try testing.expectEqual(frames * 6, std.mem.readInt(u64, b[28..36], .little));
    try testing.expectEqual(frames, std.mem.readInt(u64, b[36..44], .little));
    try testing.expectEqual(@as(u32, std.math.maxInt(u32)), std.mem.readInt(u32, b[76..80], .little));
}

test "a tap takes the first two channels, wraps, and drops rather than wait" {
    var t: Tap = .{};
    t.buf = try testing.allocator.alloc(f32, 2 * Tap.cap);
    defer testing.allocator.free(t.buf);
    var out: [4 * 3]f32 = undefined;
    for (&out, 0..) |*x, i| x.* = @floatFromInt(i);
    t.put(&out, 4);
    try testing.expectEqual(@as(u64, 0), t.tail.load(.monotonic));
    t.on.store(true, .seq_cst);
    t.head.store(Tap.cap - 1, .monotonic);
    t.tail.store(Tap.cap - 1, .monotonic);
    t.put(&out, 4);
    try testing.expectEqual(@as(u64, Tap.cap + 2), t.tail.load(.monotonic));
    try testing.expectEqualSlices(f32, &.{ 0, 1 }, t.buf[2 * (Tap.cap - 1) ..][0..2]);
    try testing.expectEqualSlices(f32, &.{ 4, 5, 8, 9 }, t.buf[0..4]);
    // Full: dropped, counted.
    t.head.store(3, .monotonic);
    t.put(&out, 4);
    try testing.expectEqual(@as(u64, Tap.cap + 2), t.tail.load(.monotonic));
    try testing.expectEqual(@as(u64, 3), t.dropped.load(.monotonic));
}

test "a recording: the master to a 24-bit WAV that plays, with the tracks heard and when" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const base = pb[0..try tmp.dir.realPath(testing.io, &pb)];
    const dir = try std.fs.path.join(gpa, &.{ base, folder });
    defer gpa.free(dir);
    var t: Tap = .{};
    defer gpa.free(t.buf);
    var r: Recorder = .{ .gpa = gpa, .io = testing.io, .tap = &t };
    defer r.deinit();

    try r.start(dir, "2026-12-11 22.04 Rex", 1000);
    try testing.expectError(error.Recording, r.start(dir, "again", 1000));
    var out: [2 * 500]f32 = undefined;
    for (0..500) |i| {
        out[2 * i] = @sin(@as(f32, @floatFromInt(i)) * 0.05);
        out[2 * i + 1] = -0.5;
    }
    try r.note("Rylan - Don't \"Stop\" The Music");
    t.put(&out, 2);
    t.put(&out, 2);
    r.pump();
    t.put(&out, 2);
    try r.note("Tempomatic");
    t.put(&out, 2);
    // A gap the disk could not keep up with: silence as long, after what came.
    _ = t.dropped.fetchAdd(250, .monotonic);
    r.stop();
    try testing.expect(!r.recording());

    const wav = try tmp.dir.readFileAlloc(testing.io, folder ++ "/2026-12-11 22.04 Rex.wav", gpa, .unlimited);
    defer gpa.free(wav);
    try testing.expectEqual(@as(usize, header_len + 6 * 2250), wav.len);
    const d = try @import("wav.zig").decode(gpa, wav);
    defer gpa.free(d.samples);
    try testing.expectEqual(@as(u32, 1000), d.sample_rate);
    for (0..4) |rep| for (0..500) |i| {
        try testing.expectApproxEqAbs(out[2 * i], d.samples[2 * (500 * rep + i)], 1e-6);
        try testing.expectApproxEqAbs(@as(f32, -0.5), d.samples[2 * (500 * rep + i) + 1], 1e-6);
    };
    try testing.expectEqual(@as(f32, 0), d.samples[2 * 2100]);

    const txt = try tmp.dir.readFileAlloc(testing.io, folder ++ "/2026-12-11 22.04 Rex.txt", gpa, .unlimited);
    defer gpa.free(txt);
    try testing.expectEqualStrings("0:00:00 Rylan - Don't \"Stop\" The Music\n0:00:01 Tempomatic\n", txt);
    const cue = try tmp.dir.readFileAlloc(testing.io, folder ++ "/2026-12-11 22.04 Rex.cue", gpa, .unlimited);
    defer gpa.free(cue);
    try testing.expectEqualStrings(
        \\TITLE "2026-12-11 22.04 Rex"
        \\FILE "2026-12-11 22.04 Rex.wav" WAVE
        \\  TRACK 01 AUDIO
        \\    TITLE "Don't 'Stop' The Music"
        \\    PERFORMER "Rylan"
        \\    INDEX 01 00:00:00
        \\  TRACK 02 AUDIO
        \\    TITLE "Tempomatic"
        \\    INDEX 01 00:01:38
        \\
    , cue);

    // The same name again: " 2".
    try r.start(dir, "2026-12-11 22.04 Rex", 1000);
    r.stop();
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("2026-12-11 22.04 Rex 2.wav", r.view(&buf).file.?);
}
