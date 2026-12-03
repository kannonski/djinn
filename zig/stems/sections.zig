//! djinn-sections: where a song's sections change and their names, with
//! All-In-One on the GPU (MLX), from the stems djinn-stems kept and the track:
//! Raveform's (intro, buildup, drop, breakdown…) for tracks more like club
//! tracks, else Harmonix's (intro, verse, chorus…). One line: path, how much
//! like club tracks, sections as start:label:probability:strength (seconds),
//! analysis milliseconds.

const std = @import("std");
const djinn = @import("djinn");
const mlx = @import("mlx.zig");
const allin1 = @import("allin1.zig");
const store = @import("store.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const usage =
    \\usage: djinn-sections [options] --stems FILE.stems AUDIO
    \\
    \\  --stems FILE     the track's drums, bass and vocals as the host keeps them
    \\  --weights DIR    allin1's eight harmonix-fold*.pth, raveform-fold3-*.pth and
    \\                   all-fold0-*.pth (default: ~/.cache/djinn/allin1)
    \\  --out FILE       keep the sections there (for the host): a "# club" line,
    \\                   then start, label, probability, strength, a line each
    \\  --logits FILE    also write the Harmonix frame logits, 100 a second: T × 13
    \\                   f32 (beat, downbeat, section, the 10 labels)
    \\  --spec FILE      also write the stems' spectrograms: 4 × T × 81 f32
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
        } else if (a.len > 0 and a[0] == '-' or audio != null) {
            return usageError();
        } else {
            audio = a;
        }
    }
    const file = audio orelse return usageError();
    const stems_file = stems_path orelse return usageError();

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
    const model = allin1.Model.load(gpa, io, paths[0..allin1.folds.len], paths[allin1.folds.len..]) catch |err| {
        std.debug.print("loading allin1: {t}: {s}\n", .{ err, mlx.lastError() });
        return err;
    };
    defer model.deinit();

    const t0 = Io.Timestamp.now(io, .awake);
    const parts = try monoStems(gpa, io, file, stems_file);
    defer for (parts) |p| gpa.free(p);

    var ctx = mlx.Ctx.init(gpa);
    defer ctx.deinit();
    var specs: [4]mlx.Array = undefined;
    for (&specs, parts) |*s, p| s.* = model.spectrogram(&ctx, gpa, p) catch |err| {
        std.debug.print("{s}: {t}: {s}\n", .{ file, err, mlx.lastError() });
        return err;
    };
    const spec = try ctx.stack(&specs, 0);
    try mlx.eval(&.{spec});
    const l = model.logits(gpa, spec) catch |err| {
        std.debug.print("{s}: {t}: {s}\n", .{ file, err, mlx.lastError() });
        return err;
    };
    defer l.deinit(gpa);
    const club = l.club >= 0.5;
    const secs = if (club) try allin1.sections(gpa, l.raveform, &allin1.club_labels) else try allin1.sections(gpa, l.harmonix, &allin1.labels);
    defer gpa.free(secs);
    const ms = @as(f64, @floatFromInt(Io.Timestamp.now(io, .awake).toNanoseconds() - t0.toNanoseconds())) / 1e6;

    try w.print("{s}\t{d:.2}\t", .{ file, l.club });
    for (secs, 0..) |s, k| try w.print("{s}{d:.2}:{s}:{d:.2}:{d:.2}", .{ if (k > 0) "," else "", s.start, s.label, s.p, s.strength });
    try w.print("\t{d:.0}\n", .{ms});
    try w.flush();

    if (out_file) |p| {
        var text: std.Io.Writer.Allocating = .init(gpa);
        defer text.deinit();
        try text.writer.print("# club {d:.3}\n", .{l.club});
        for (secs) |s| try text.writer.print("{d:.3}\t{s}\t{d:.3}\t{d:.3}\n", .{ s.start, s.label, s.p, s.strength });
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = text.written() });
    }
    if (logits_file) |p| try Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = std.mem.sliceAsBytes(l.harmonix) });
    if (spec_file) |p| try Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = std.mem.sliceAsBytes(mlx.dataF32(spec)) });
}

/// Bass, drums, other, vocals (allin1's order), each mono at 44.1 kHz: the
/// kept stems, and the track less them for the other.
fn monoStems(gpa: Allocator, io: Io, audio: []const u8, stems_path: []const u8) ![4][]f32 {
    const raw = try Io.Dir.cwd().readFileAlloc(io, stems_path, gpa, .limited(1 << 32));
    defer gpa.free(raw);
    if (raw.len < 24 or !std.mem.eql(u8, raw[0..8], "djstems1")) return error.BadStemsFile;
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
