//! djinn-stems: split a track into drums, bass, other and vocals with SCNet
//! Roformer on the GPU (MLX). Writes DIR/<source>.wav, float32 stereo 44.1 kHz.

const std = @import("std");
const djinn = @import("djinn");
const mlx = @import("mlx.zig");
const scnet = @import("scnet.zig");
const serve = @import("serve.zig");
const store = @import("store.zig");
const Io = std.Io;

pub const checkpoint = "scnet_roformer_fp16_musdb_moises_sdr_9.3759.ckpt";
const checkpoint_url = "https://github.com/ZFTurbo/Music-Source-Separation-Training/releases/download/v1.0.24/";

const usage =
    \\usage: djinn-stems [options] FILE
    \\       djinn-stems [options] --serve
    \\
    \\  --out DIR        output directory (default: stems)
    \\  --weights FILE   MSST's SCNet Roformer checkpoint,
    \\                   scnet_roformer_fp16_musdb_moises_sdr_9.3759.ckpt (default:
    \\                   in ~/.cache/djinn)
    \\  --batch N        segments per forward pass (default: 1)
    \\  --overlap F      fraction of each segment (8 s) shared with the next
    \\                   (default: 0.25)
    \\  --no-compile     run the graph eagerly instead of compiling it
    \\  --float32        float32 throughout (default: float16 weights and
    \\                   activations, redone in float32 if they overflow)
    \\  --from SECS      separate segment by segment from SECS on, then back
    \\                   (as --serve does)
    \\  --serve          no FILE: tracks come on stdin and stems go to stdout
    \\                   piece by piece, the frames wanted first (see serve.zig)
    \\
;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    var buf: [1024]u8 = undefined;
    var stdout = Io.File.stdout().writer(io, &buf);
    const w = &stdout.interface;

    const args = try init.minimal.args.toSlice(arena);
    var path: ?[]const u8 = null;
    var run: Run = .{ .io = io, .gpa = gpa, .weights = undefined };
    var weights: ?[]const u8 = null;
    var serving = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (eql(a, "--out")) {
            run.out_dir = try value(args, &i);
        } else if (eql(a, "--weights")) {
            weights = try value(args, &i);
        } else if (eql(a, "--batch")) {
            run.opts.batch = try std.fmt.parseInt(usize, try value(args, &i), 10);
            if (run.opts.batch == 0) return usageError();
        } else if (eql(a, "--overlap")) {
            run.opts.overlap = try std.fmt.parseFloat(f32, try value(args, &i));
            if (!(run.opts.overlap >= 0 and run.opts.overlap <= 0.9)) return usageError();
        } else if (eql(a, "--no-compile")) {
            run.compile = false;
        } else if (eql(a, "--float32")) {
            run.dtype = .float32;
        } else if (eql(a, "--serve")) {
            serving = true;
        } else if (eql(a, "--from")) {
            const v = try std.fmt.parseFloat(f64, try value(args, &i));
            if (!(v >= 0)) return usageError();
            run.from = @intFromFloat(v * scnet.sample_rate);
        } else if ((a.len > 0 and a[0] == '-') or path != null) {
            return usageError();
        } else {
            path = a;
        }
    }
    if (serving == (path != null)) return usageError();
    run.weights = weights orelse blk: {
        if (store.embedded(checkpoint) != null) break :blk store.builtin ++ checkpoint;
        break :blk try found(io, arena, init.environ_map.get("HOME") orelse return usageError());
    };

    mlx.init();
    if (serving) return serve.run(gpa, io, run.weights, run.opts.overlap);
    const file = path.?;
    const t0 = Io.Timestamp.now(io, .awake);
    const stereo = try decodeStereo44k(gpa, io, file);
    defer gpa.free(stereo);
    const t1 = Io.Timestamp.now(io, .awake);

    const t = run.separate(stereo) catch |err| switch (err) {
        error.NonFinite => blk: {
            std.debug.print("float16 overflowed; separating again in float32\n", .{});
            run.dtype = .float32;
            break :blk try run.separate(stereo);
        },
        else => return err,
    };

    const dur = @as(f64, @floatFromInt(stereo.len / 2)) / scnet.sample_rate;
    try w.print("{s}: {d:.1} s of audio, {t}\n", .{ file, dur, run.dtype });
    try w.print("decode {d:.2} s, load {d:.2} s, warm-up {d:.2} s, separate and write {d:.2} s ({d:.0}x real time)\n", .{ secs(t0, t1), t.load, t.warm_up, t.separate, dur / t.separate });
    try w.print("peak GPU memory {d} MB, stems in {s}/\n", .{ mlx.peakMemory() >> 20, run.out_dir });
    try w.flush();
}

/// The checkpoint in ~/.cache/djinn, or how to get it.
pub fn found(io: Io, arena: std.mem.Allocator, home: []const u8) ![]const u8 {
    const p = try std.fmt.allocPrint(arena, "{s}/.cache/djinn/{s}", .{ home, checkpoint });
    if (Io.Dir.cwd().access(io, p, .{})) |_| return p else |_| {}
    std.debug.print("No SCNet Roformer checkpoint found. MSST's is 40 MB:\n  curl -fL --create-dirs -o ~/.cache/djinn/{s} {s}{s}\n", .{ checkpoint, checkpoint_url, checkpoint });
    return error.NoWeights;
}

const Run = struct {
    io: Io,
    gpa: std.mem.Allocator,
    weights: []const u8,
    out_dir: []const u8 = "stems",
    dtype: mlx.Dtype = .float16,
    compile: bool = true,
    opts: scnet.Options = .{},
    /// Segment by segment from this frame, as served.
    from: ?usize = null,

    /// Loads the model and writes the stems; seconds spent loading, warming up, separating.
    fn separate(r: Run, stereo: []const f32) !struct { load: f64, warm_up: f64, separate: f64 } {
        const io = r.io;
        const t0 = Io.Timestamp.now(io, .awake);
        const model = scnet.Model.load(r.gpa, io, r.weights, r.dtype) catch |err| return mlxFailed(err, "loading the weights");
        defer model.deinit();
        var compiled: ?scnet.Compiled = if (r.compile) try scnet.Compiled.init(r.gpa, model) else null;
        defer if (compiled) |c| c.deinit();
        const c: ?*const scnet.Compiled = if (compiled) |*x| x else null;
        const t1 = Io.Timestamp.now(io, .awake);
        scnet.warmUp(model, r.gpa, c, if (r.from == null) r.opts.batch else 1) catch |err| return mlxFailed(err, "compiling");
        const t2 = Io.Timestamp.now(io, .awake);

        var dir = try Io.Dir.cwd().createDirPathOpen(io, r.out_dir, .{});
        defer dir.close(io);
        var out: Output = .{ .io = io };
        defer out.deinit();
        // File.Atomic keeps the name it is given: these are static.
        const names = comptime blk: {
            var a: [4][]const u8 = undefined;
            for (&a, scnet.sources) |*x, s| x.* = s ++ ".wav";
            break :blk a;
        };
        for (&out.files, &out.writers, &out.bufs, names) |*f, *fw, *b, name| {
            f.* = try dir.createFileAtomic(io, name, .{ .replace = true });
            out.open += 1;
            fw.* = f.file.writer(io, b);
            try fw.interface.writeAll(&try djinn.wav.headerF32(2, scnet.sample_rate, stereo.len / 2));
        }
        mlx.resetPeakMemory();
        if (r.from) |from| {
            try anyOrder(r.gpa, model, c, stereo, from, r.opts.overlap, &out);
        } else scnet.separate(model, r.gpa, c, stereo, r.opts, .{ .ptr = &out, .write = Output.write }) catch |err| return mlxFailed(err, "separating");
        for (&out.files, &out.writers) |*f, *fw| {
            try fw.interface.flush();
            try f.replace(io);
        }
        return .{ .load = secs(t0, t1), .warm_up = secs(t1, t2), .separate = secs(t2, Io.Timestamp.now(io, .awake)) };
    }
};

/// The four stem files, written as the separation finishes each block and
/// moved into place only once complete.
const Output = struct {
    io: Io,
    files: [4]Io.File.Atomic = undefined,
    writers: [4]Io.File.Writer = undefined,
    bufs: [4][1 << 16]u8 = undefined,
    open: usize = 0,

    fn write(ptr: *anyopaque, _: usize, stems: [4][]const f32) anyerror!void {
        const o: *Output = @ptrCast(@alignCast(ptr));
        for (&o.writers, stems) |*fw, s| try fw.interface.writeAll(std.mem.sliceAsBytes(s));
    }

    fn deinit(o: *Output) void {
        for (o.files[0..o.open]) |*f| f.deinit(o.io);
    }
};

/// Separates as --serve does, segment by segment from `from`, and writes the
/// pieces in order once all are in.
fn anyOrder(gpa: std.mem.Allocator, model: *scnet.Model, c: ?*const scnet.Compiled, stereo: []const f32, from: usize, overlap: f32, out: *Output) !void {
    const Whole = struct {
        stems: [4][]f32,
        fn write(ptr: *anyopaque, start: usize, stems: [4][]const f32) anyerror!void {
            const w: *@This() = @ptrCast(@alignCast(ptr));
            for (w.stems, stems) |d, x| @memcpy(d[2 * start ..][0..x.len], x);
        }
    };
    var whole: Whole = .{ .stems = undefined };
    for (&whole.stems) |*x| x.* = try gpa.alloc(f32, stereo.len);
    defer for (whole.stems) |x| gpa.free(x);
    var job = try scnet.Job.init(gpa, try gpa.dupe(f32, stereo), overlap);
    defer job.deinit();
    job.from = from;
    while (job.next()) |k| job.run(model, c, k, .{ .ptr = &whole, .write = Whole.write }) catch |err| return mlxFailed(err, "separating");
    try Output.write(out, 0, .{ whole.stems[0], whole.stems[1], whole.stems[2], whole.stems[3] });
}

/// Decodes `path` to interleaved stereo at the model's rate, without copies
/// when the file already is.
fn decodeStereo44k(gpa: std.mem.Allocator, io: Io, path: []const u8) ![]f32 {
    const d = try djinn.decode.file(gpa, io, path);
    var st = d.samples;
    if (d.channels != 2) {
        defer gpa.free(d.samples);
        const frames = d.samples.len / d.channels;
        st = try gpa.alloc(f32, 2 * frames);
        for (0..frames) |k| {
            st[2 * k] = d.samples[k * d.channels];
            st[2 * k + 1] = d.samples[k * d.channels + @min(1, d.channels - 1)];
        }
    }
    if (d.sample_rate == scnet.sample_rate) return st;
    defer gpa.free(st);
    return djinn.resample.resampleStereo(gpa, io, st, d.sample_rate, scnet.sample_rate);
}

fn secs(a: Io.Timestamp, b: Io.Timestamp) f64 {
    return @as(f64, @floatFromInt(b.toNanoseconds() - a.toNanoseconds())) / 1e9;
}

fn mlxFailed(err: anyerror, what: []const u8) anyerror {
    if (err == error.Mlx and mlx.lastError().len > 0) std.debug.print("MLX error while {s}: {s}\n", .{ what, mlx.lastError() });
    return err;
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
