//! djinn-sections: where a song's sections change and their names, with
//! All-In-One on the GPU (MLX), from the stems djinn-stems kept and the track:
//! Raveform's (intro, buildup, drop, breakdown…) for tracks more like club
//! tracks, else Harmonix's (intro, verse, chorus…). One line: path, how much
//! like club tracks, sections as start:label:probability:strength (seconds),
//! analysis milliseconds. With --split it splits the stems itself, track after
//! track, for the host's analysis ahead.

const std = @import("std");
const djinn = @import("djinn");
const mlx = @import("mlx.zig");
const allin1 = @import("allin1.zig");
const store = @import("store.zig");
const scnet = @import("scnet.zig");
const sound = @import("audio.zig");
const stems_main = @import("main.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// As zig/stemcache.zig has it.
const stems_magic = "djstems2";

const usage =
    \\usage: djinn-sections [options] --stems FILE.stems AUDIO
    \\       djinn-sections [options] --split --out-dir DIR AUDIO...
    \\
    \\  --stems FILE     the track's drums, bass and vocals as the host keeps them
    \\  --split          split each track's stems here (SCNet Roformer) instead
    \\  --out-dir DIR    with --split: keep each track's sections in
    \\                   DIR/<id>.sections, under the hash of its audio as the
    \\                   decks find them, and answer "AUDIO<tab>id" ("AUDIO<tab>-"
    \\                   if it fails); kept ones are not found again
    \\  --keep-stems DIR with --split: also keep its drums, bass and vocals in
    \\                   DIR/<id>.stems, as the host keeps them
    \\  --overlap F      with --split: the fraction of each 8 s segment shared
    \\                   with the next (default 0.25)
    \\  --speed F        with --split, stems not kept: split the track played F
    \\                   times faster, that much less to split (default 1)
    \\  --folds N        a song's sections from the first N Harmonix folds, 1 to
    \\                   8 (default 8)
    \\  --weights DIR    allin1's eight harmonix-fold*.pth, raveform-fold3-*.pth and
    \\                   all-fold0-*.pth (default: ~/.cache/djinn/allin1)
    \\  --out FILE       keep the sections there (for the host): a "# club" line,
    \\                   then start, label, probability, strength, a line each
    \\  --logits FILE    also write the Harmonix frame logits, 100 a second: T × 13
    \\                   f32 (beat, downbeat, section, the 10 labels)
    \\  --spec FILE      also write the stems' spectrograms: 4 × T × 81 f32
    \\
    \\AUDIO - takes the tracks from stdin, a line each.
    \\
;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    var buf: [1 << 16]u8 = undefined;
    var stdout = Io.File.stdout().writer(io, &buf);
    const w = &stdout.interface;

    const args = try init.minimal.args.toSlice(arena);
    var audio: ?[]const u8 = null;
    var stems_path: ?[]const u8 = null;
    var weights: ?[]const u8 = null;
    var out_file: ?[]const u8 = null;
    var logits_file: ?[]const u8 = null;
    var spec_file: ?[]const u8 = null;
    var split = false;
    var out_dir: ?[]const u8 = null;
    var keep_dir: ?[]const u8 = null;
    var overlap: f32 = 0.25;
    var speed: f32 = 1;
    var n_folds: usize = allin1.folds.len;
    var files: std.ArrayList([]const u8) = .empty;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (eql(a, "--stems")) {
            stems_path = try value(args, &i);
        } else if (eql(a, "--weights")) {
            weights = try value(args, &i);
        } else if (eql(a, "--out")) {
            out_file = try value(args, &i);
        } else if (eql(a, "--logits")) {
            logits_file = try value(args, &i);
        } else if (eql(a, "--spec")) {
            spec_file = try value(args, &i);
        } else if (eql(a, "--split")) {
            split = true;
        } else if (eql(a, "--out-dir")) {
            out_dir = try value(args, &i);
        } else if (eql(a, "--keep-stems")) {
            keep_dir = try value(args, &i);
        } else if (eql(a, "--overlap")) {
            overlap = try std.fmt.parseFloat(f32, try value(args, &i));
            if (!(overlap >= 0 and overlap <= 0.9)) return usageError();
        } else if (eql(a, "--folds")) {
            n_folds = try std.fmt.parseInt(usize, try value(args, &i), 10);
            if (n_folds < 1 or n_folds > allin1.folds.len) return usageError();
        } else if (eql(a, "--speed")) {
            speed = try std.fmt.parseFloat(f32, try value(args, &i));
            if (!(speed >= 1 and speed <= 4)) return usageError();
        } else if (a.len > 1 and a[0] == '-') {
            return usageError();
        } else {
            try files.append(arena, a);
            audio = a;
        }
    }
    if (split) {
        if (out_dir == null or files.items.len == 0 or stems_path != null or (speed != 1 and keep_dir != null)) return usageError();
    } else if (out_dir != null or keep_dir != null or files.items.len != 1) return usageError();
    const file = audio orelse return usageError();

    const names = allin1.folds ++ allin1.club_folds;
    var paths: [names.len][]const u8 = undefined;
    for (&paths, names) |*p, name| {
        const sub = try std.fmt.allocPrint(arena, "allin1/{s}", .{name});
        p.* = if (weights) |d|
            try std.fs.path.join(arena, &.{ d, name })
        else if (store.embedded(sub) != null)
            try std.fmt.allocPrint(arena, "{s}{s}", .{ store.builtin, sub })
        else blk: {
            const home = init.environ_map.get("HOME") orelse return usageError();
            break :blk try std.fmt.allocPrint(arena, "{s}/.cache/djinn/{s}", .{ home, sub });
        };
        Io.Dir.cwd().access(io, p.*, .{}) catch if (!std.mem.startsWith(u8, p.*, store.builtin)) {
            std.debug.print("No allin1 weights at {s}. The authors' are 10 × 1.4 MB:\n" ++
                "  for f in {s}; do curl -fL --create-dirs -o ~/.cache/djinn/allin1/$f https://huggingface.co/taejunkim/allinone/resolve/main/$f; done\n", .{ p.*, comptime blk: {
                var t: []const u8 = names[0];
                for (names[1..]) |x| t = t ++ " " ++ x;
                break :blk t;
            } });
            return error.NoWeights;
        };
    }

    mlx.init();
    // As fast (beats 9% slower), a third of the memory or less.
    mlx.limitCache(4 << 30);
    const model = allin1.Model.load(gpa, io, paths[0..n_folds], paths[allin1.folds.len..]) catch |err| {
        std.debug.print("loading allin1: {t}: {s}\n", .{ err, mlx.lastError() });
        return err;
    };
    defer model.deinit();

    if (split) {
        var sp: Split = .{ .gpa = gpa, .io = io, .model = model, .weights = try stemsWeights(init, arena), .out = undefined, .keep = null, .overlap = overlap, .speed = speed };
        sp.out = try Io.Dir.cwd().createDirPathOpen(io, out_dir.?, .{});
        defer sp.out.close(io);
        if (keep_dir) |d| sp.keep = try Io.Dir.cwd().createDirPathOpen(io, d, .{});
        defer if (sp.keep) |*d| d.close(io);
        sp.splitter = scnet.Model.load(gpa, io, sp.weights, .float16) catch |err| {
            std.debug.print("loading SCNet: {t}: {s}\n", .{ err, mlx.lastError() });
            return err;
        };
        defer sp.splitter.deinit();
        sp.compiled = try scnet.Compiled.init(gpa, sp.splitter);
        defer sp.compiled.deinit();
        defer if (sp.wide) |m| m.deinit();
        try scnet.warmUp(sp.splitter, gpa, &sp.compiled, 1);
        const piped = files.items.len == 1 and eql(files.items[0], "-");
        var in_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
        var stdin = Io.File.stdin().readerStreaming(io, &in_buf);
        var k: usize = 0;
        while (true) : (k += 1) {
            const f = if (piped)
                (stdin.interface.takeDelimiter('\n') catch break) orelse break
            else if (k < files.items.len) files.items[k] else break;
            if (f.len == 0) continue;
            sp.one(w, f) catch |err| {
                std.debug.print("{s}: {t} {s}\n", .{ f, err, mlx.lastError() });
                try w.print("{s}\t-\n", .{f});
            };
            try w.flush();
        }
        return;
    }

    const t0 = Io.Timestamp.now(io, .awake);
    const parts = try monoStems(gpa, io, file, stems_path orelse return usageError());
    defer for (parts) |p| gpa.free(p);

    const found = analyse(model, gpa, parts, spec_file != null, logits_file != null) catch |err| {
        std.debug.print("{s}: {t}: {s}\n", .{ file, err, mlx.lastError() });
        return err;
    };
    defer found.deinit(gpa);
    const ms = @as(f64, @floatFromInt(Io.Timestamp.now(io, .awake).toNanoseconds() - t0.toNanoseconds())) / 1e6;

    try w.print("{s}\t{d:.2}\t", .{ file, found.club });
    for (found.secs, 0..) |s, k| try w.print("{s}{d:.2}:{s}:{d:.2}:{d:.2}", .{ if (k > 0) "," else "", s.start, s.label, s.p, s.strength });
    try w.print("\t{d:.0}\n", .{ms});
    try w.flush();

    if (out_file) |p| try keepSections(gpa, io, Io.Dir.cwd(), p, found);
    if (logits_file) |p| try Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = std.mem.sliceAsBytes(found.logits.harmonix) });
    if (spec_file) |p| try Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = found.spec });
}

const Found = struct {
    logits: allin1.Logits,
    club: f32,
    secs: []allin1.Section,
    /// The spectrograms' bytes, if asked for.
    spec: []u8,

    fn deinit(f: Found, gpa: Allocator) void {
        f.logits.deinit(gpa);
        gpa.free(f.secs);
        gpa.free(f.spec);
    }
};

/// The sections of a track's stems, mono at 44.1 kHz in allin1's order.
fn analyse(model: *const allin1.Model, gpa: Allocator, parts: [4][]f32, want_spec: bool, want_logits: bool) !Found {
    var ctx = mlx.Ctx.init(gpa);
    defer ctx.deinit();
    var specs: [4]mlx.Array = undefined;
    for (&specs, parts) |*s, p| s.* = try model.spectrogram(&ctx, gpa, p);
    const spec = try ctx.stack(&specs, 0);
    try mlx.eval(&.{spec});
    const l = try model.logits(gpa, spec, want_logits);
    errdefer l.deinit(gpa);
    const secs = if (l.club >= 0.5) try allin1.sections(gpa, l.raveform, &allin1.club_labels) else try allin1.sections(gpa, l.harmonix, &allin1.labels);
    errdefer gpa.free(secs);
    const bytes: []u8 = if (want_spec) try gpa.dupe(u8, std.mem.sliceAsBytes(mlx.dataF32(spec))) else &.{};
    return .{ .logits = l, .club = l.club, .secs = secs, .spec = bytes };
}

/// As the host reads them: a "# club" line, a "# downbeats" line (Raveform's
/// downbeat curve where it peaks at 0.1 or more, seconds:probability, which
/// pick a club track's bar 1), then start, label, probability, strength, a
/// line each.
fn keepSections(gpa: Allocator, io: Io, dir: Io.Dir, name: []const u8, f: Found) !void {
    var text: std.Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    try text.writer.print("# club {d:.3}\n# downbeats", .{f.club});
    // The frame before, the one looked at, the one after.
    var a: f32 = 0;
    var b: f32 = 0;
    for (0..f.logits.raveform.len / allin1.club_outputs) |i| {
        const c = 1 / (1 + @exp(-f.logits.raveform[i * allin1.club_outputs + 1]));
        if (i >= 2 and b >= 0.1 and b >= a and b > c)
            try text.writer.print(" {d:.2}:{d:.2}", .{ @as(f32, @floatFromInt(i - 1)) / allin1.fps, b });
        a = b;
        b = c;
    }
    try text.writer.writeByte('\n');
    for (f.secs) |s| try text.writer.print("{d:.3}\t{s}\t{d:.3}\t{d:.3}\n", .{ s.start, s.label, s.p, s.strength });
    try dir.writeFile(io, .{ .sub_path = name, .data = text.written() });
}

/// Track after track: its stems split, its sections found and kept.
const Split = struct {
    gpa: Allocator,
    io: Io,
    model: *allin1.Model,
    weights: []const u8,
    out: Io.Dir,
    keep: ?Io.Dir,
    overlap: f32,
    speed: f32,
    splitter: *scnet.Model = undefined,
    compiled: scnet.Compiled = undefined,
    /// In float32, for a track float16 overflows on.
    wide: ?*scnet.Model = null,

    fn one(sp: *Split, w: *Io.Writer, file: []const u8) !void {
        const gpa = sp.gpa;
        const io = sp.io;
        const t0 = Io.Timestamp.now(io, .awake);
        const d = try djinn.decode.file(gpa, io, file);
        const id = djinn.marks.trackId(d.samples, d.channels, d.sample_rate);
        var nb: [32]u8 = undefined;
        var sb: [32]u8 = undefined;
        const name = std.fmt.bufPrint(&nb, "{x:0>16}.sections", .{id}) catch unreachable;
        const stems_name = std.fmt.bufPrint(&sb, "{x:0>16}.stems", .{id}) catch unreachable;
        if (isKept(io, sp.out, name) and if (sp.keep) |k| if (k.access(io, stems_name, .{})) |_| true else |_| false else true) {
            gpa.free(d.samples);
            return w.print("{s}\t{x:0>16}\n", .{ file, id });
        }
        const st = stereo(gpa, d.samples, d.channels) catch |err| {
            gpa.free(d.samples);
            return err;
        };
        gpa.free(d.samples);
        // Played `speed` times faster there is that much less to split; the
        // stems are slowed back for the sections.
        const heard: u32 = @intFromFloat(@round(@as(f32, scnet.sample_rate) / sp.speed));
        var whole: ?[]f32 = null;
        defer if (whole) |x| gpa.free(x);
        if (heard != scnet.sample_rate) whole = sound.mono(gpa, st, 2, d.sample_rate, allin1.sample_rate) catch |err| {
            gpa.free(st);
            return err;
        };
        const mix = if (d.sample_rate == heard) st else blk: {
            defer gpa.free(st);
            break :blk try djinn.resample.resampleStereo(gpa, io, st, d.sample_rate, heard);
        };
        defer gpa.free(mix);
        const n = mix.len / 2;

        var c: Collect = .{ .mono = undefined, .keep = null };
        var got: usize = 0;
        defer for (c.mono[0..got]) |x| gpa.free(x);
        for (&c.mono) |*x| {
            x.* = try gpa.alloc(f32, n);
            got += 1;
        }
        var kept: usize = 0;
        var keep: [3][]f32 = undefined;
        defer for (keep[0..kept]) |x| gpa.free(x);
        if (sp.keep != null) {
            for (&keep) |*x| {
                x.* = try gpa.alloc(f32, 2 * n);
                kept += 1;
            }
            c.keep = keep;
        }
        const sink: scnet.Sink = .{ .ptr = &c, .write = Collect.write };
        scnet.separate(sp.splitter, gpa, &sp.compiled, mix, .{ .overlap = sp.overlap }, sink) catch |err| switch (err) {
            error.NonFinite => {
                if (sp.wide == null) sp.wide = try scnet.Model.load(gpa, io, sp.weights, .float32);
                try scnet.separate(sp.wide.?, gpa, null, mix, .{ .overlap = sp.overlap }, sink);
            },
            else => return err,
        };
        var len = n;
        if (whole) |m| {
            len = m.len;
            const to: u32 = allin1.sample_rate;
            var bass = io.async(djinn.resample.resampleMonoQuick, .{ gpa, @as([]const f32, c.mono[0]), heard, to });
            var drums = io.async(djinn.resample.resampleMonoQuick, .{ gpa, @as([]const f32, c.mono[1]), heard, to });
            const slow = [3]anyerror![]f32{ bass.await(io), drums.await(io), djinn.resample.resampleMonoQuick(gpa, c.mono[3], heard, to) };
            for (slow) |r| _ = r catch |err| {
                for (slow) |x| gpa.free(x catch continue);
                return err;
            };
            for (slow, [3]usize{ 0, 1, 3 }) |r, j| {
                gpa.free(c.mono[j]);
                c.mono[j] = r catch unreachable;
                len = @min(len, c.mono[j].len);
            }
            // The other: the track less them, as from kept stems.
            const other = try gpa.alloc(f32, len);
            gpa.free(c.mono[2]);
            c.mono[2] = other;
            for (other, 0..) |*o, f| o.* = m[f] - c.mono[0][f] - c.mono[1][f] - c.mono[3][f];
        }
        var parts: [4][]f32 = undefined;
        for (&parts, c.mono) |*p, x| p.* = x[0..len];
        const t1 = Io.Timestamp.now(io, .awake);
        const found = try analyse(sp.model, gpa, parts, false, false);
        defer found.deinit(gpa);
        if (sp.keep) |dir| try keepStems(io, dir, stems_name, keep);
        try keepSections(gpa, io, sp.out, name, found);
        std.debug.print("{s}: stems {d:.1} s, sections {d:.1} s\n", .{ std.fs.path.basename(file), seconds(t0, t1), seconds(t1, Io.Timestamp.now(io, .awake)) });
        try w.print("{s}\t{x:0>16}\n", .{ file, id });
    }
};

/// The splitter's pieces as they come: mono in allin1's order (bass, drums,
/// other, vocals), and drums, bass and vocals as they are if kept.
const Collect = struct {
    mono: [4][]f32,
    keep: ?[3][]f32,

    fn write(ptr: *anyopaque, start: usize, stems: [4][]const f32) anyerror!void {
        const c: *Collect = @ptrCast(@alignCast(ptr));
        // In: drums, bass, other, vocals.
        for (stems, [4]usize{ 1, 0, 2, 3 }) |x, j| {
            for (c.mono[j][start..][0 .. x.len / 2], 0..) |*m, f| m.* = (x[2 * f] + x[2 * f + 1]) / 2;
        }
        if (c.keep) |k| for (k, [3]usize{ 0, 1, 3 }) |dst, src| @memcpy(dst[2 * start ..][0..stems[src].len], stems[src]);
    }
};

/// Found before club tracks got their own names, or a club track's before
/// the downbeats were kept: found again. A song's downbeats go unused
/// (netbeats.readPeaks).
fn isKept(io: Io, dir: Io.Dir, name: []const u8) bool {
    var buf: [64]u8 = undefined;
    const f = dir.openFile(io, name, .{}) catch return false;
    defer f.close(io);
    const n = f.readPositionalAll(io, &buf, 0) catch return false;
    const head = "# club ";
    const line = std.mem.indexOfScalar(u8, buf[0..n], '\n') orelse return false;
    if (!std.mem.startsWith(u8, buf[0..line], head)) return false;
    const club = std.fmt.parseFloat(f32, buf[head.len..line]) catch return false;
    return club < 0.5 or std.mem.startsWith(u8, buf[line + 1 .. n], "# downbeats");
}

/// As stemcache.zig keeps them: its magic, frames, the loudest sample, then
/// drums, bass and vocals interleaved at 16 bits scaled to it.
fn keepStems(io: Io, dir: Io.Dir, name: []const u8, k: [3][]f32) !void {
    var peak: f32 = 1;
    for (k) |x| for (x) |v| {
        peak = @max(peak, @abs(v));
    };
    var f = try dir.createFileAtomic(io, name, .{ .replace = true });
    defer f.deinit(io);
    var buf: [1 << 16]u8 = undefined;
    var fw = f.file.writer(io, &buf);
    const out = &fw.interface;
    var head: [24]u8 = @splat(0);
    @memcpy(head[0..8], stems_magic);
    std.mem.writeInt(u64, head[8..16], k[0].len / 2, .little);
    std.mem.writeInt(u32, head[16..20], @bitCast(peak), .little);
    try out.writeAll(&head);
    for (k) |x| for (x) |v| try out.writeInt(i16, @intFromFloat(@round(std.math.clamp(v / peak, -1, 1) * 32767)), .little);
    try out.flush();
    try f.replace(io);
}

/// The splitter's checkpoint: built in, else as djinn-stems finds it.
fn stemsWeights(init: std.process.Init, arena: Allocator) ![]const u8 {
    if (store.embedded(stems_main.checkpoint) != null) return store.builtin ++ stems_main.checkpoint;
    return stems_main.found(init.io, arena, init.environ_map.get("HOME") orelse return error.NoWeights);
}

fn seconds(a: Io.Timestamp, b: Io.Timestamp) f64 {
    return @as(f64, @floatFromInt(b.toNanoseconds() - a.toNanoseconds())) / 1e9;
}

/// Bass, drums, other, vocals (allin1's order), each mono at 44.1 kHz: the
/// kept stems, and the track less them for the other.
fn monoStems(gpa: Allocator, io: Io, audio: []const u8, stems_path: []const u8) ![4][]f32 {
    const raw = try Io.Dir.cwd().readFileAlloc(io, stems_path, gpa, .limited(1 << 32));
    defer gpa.free(raw);
    if (raw.len < 24 or !std.mem.eql(u8, raw[0..8], stems_magic)) return error.BadStemsFile;
    const frames: usize = @intCast(std.mem.readInt(u64, raw[8..16], .little));
    const unit = @as(f32, @bitCast(std.mem.readInt(u32, raw[16..20], .little))) / 32767;
    if (raw.len < 24 + 3 * 4 * frames) return error.BadStemsFile;

    const d = try djinn.decode.file(gpa, io, audio);
    defer gpa.free(d.samples);
    const st = try stereo(gpa, d.samples, d.channels);
    defer gpa.free(st);
    const mix = if (d.sample_rate == allin1.sample_rate) st else try djinn.resample.resampleStereo(gpa, io, st, d.sample_rate, allin1.sample_rate);
    defer if (mix.ptr != st.ptr) gpa.free(mix);
    const n = @min(frames, mix.len / 2);

    var out: [4][]f32 = undefined;
    var got: usize = 0;
    errdefer for (out[0..got]) |x| gpa.free(x);
    for (&out) |*o| {
        o.* = try gpa.alloc(f32, n);
        got += 1;
    }
    // In the file: drums, bass, vocals, each interleaved stereo.
    const at = struct {
        fn s(r: []const u8, stem: usize, total: usize, k: usize) f32 {
            const off = 24 + (stem * total * 2 + k) * 2;
            return @floatFromInt(std.mem.readInt(i16, r[off..][0..2], .little));
        }
    };
    for (0..n) |f| {
        var sum: f32 = 0;
        const order = [3]usize{ 1, 0, 3 };
        for (0..3) |stem| {
            const l = at.s(raw, stem, frames, 2 * f) * unit;
            const r = at.s(raw, stem, frames, 2 * f + 1) * unit;
            out[order[stem]][f] = (l + r) / 2;
            sum += l + r;
        }
        out[2][f] = (mix[2 * f] + mix[2 * f + 1] - sum) / 2;
    }
    return out;
}

fn stereo(gpa: Allocator, samples: []const f32, channels: usize) ![]f32 {
    const frames = samples.len / channels;
    const out = try gpa.alloc(f32, 2 * frames);
    for (0..frames) |k| {
        const l = samples[k * channels];
        out[2 * k] = l;
        out[2 * k + 1] = if (channels > 1) samples[k * channels + 1] else l;
    }
    return out;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn value(args: []const []const u8, i: *usize) ![]const u8 {
    i.* += 1;
    if (i.* >= args.len) return usageError();
    return args[i.*];
}

fn usageError() error{Usage} {
    std.debug.print("{s}", .{usage});
    return error.Usage;
}
