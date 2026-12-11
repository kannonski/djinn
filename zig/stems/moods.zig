//! seyir-moods: vocals, timbre, danceability and moods with EffNet-Discogs
//! and Essentia's classifier heads on the GPU (MLX), or on ONNX Runtime
//! (engine.zig). One line per file: path,
//! then per head its positive class's probability averaged over the patches
//! (voice, bright, danceable, happy, sad, aggressive, relaxed, party), then
//! the milliseconds from decoding to scores.

const std = @import("std");
const seyir = @import("seyir");
const mlx = @import("mlx.zig");
const effnet = @import("effnet.zig");
const effnet_ort = @import("effnet_ort.zig");
const engine = @import("engine.zig");
const ort = @import("ort.zig");
const audio = @import("audio.zig");
const store = @import("store.zig");
const Io = std.Io;

const weights_dir = "effnet";
const models_url = "https://essentia.upf.edu/models";

const usage =
    \\usage: seyir-moods [options] FILE...
    \\
    \\  prints: path, voice, bright, dance, happy, sad, aggressive, relaxed,
    \\  party (each 0-1), ms (decoding included), tab-separated
    \\
    \\  --weights DIR    discogs-effnet-bsdynamic-1.onnx and the heads
    \\                   <head>-discogs-effnet-1.onnx, each with its .json
    \\                   (default: ~/.cache/seyir/effnet)
    \\  --batch N        patches (2 s each) per forward pass, 1 to 256
    \\                   (default: 32; on ONNX Runtime always 64, the label
    \\                   model's)
    \\  --patches N      at most N patches a track, spread over it; 0 for all,
    \\                   as Essentia (default: 0)
    \\  --embed          also print each track's embedding (1280 float16,
    \\                   little-endian, base64) before ms
    \\  --label          then the label model's (discogs_label_embeddings-
    \\                   effnet-bs64-1.onnx in the weights), as --embed; empty
    \\                   without it
    \\  --dump DIR       also write each file's 16 kHz samples, log-mel frames,
    \\                   patch starts and per-patch outputs to
    \\                   DIR/<name>.{pcm,mel,starts,out}
++ engine.backends_usage;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    // With libc malloc (init.gpa here) the process grew by each track's
    // decoded audio, +150 MB a 7-minute track; this one unmaps big blocks.
    const gpa = std.heap.smp_allocator;
    const arena = init.arena.allocator();
    var buf: [1 << 16]u8 = undefined;
    var stdout = Io.File.stdout().writer(io, &buf);
    const w = &stdout.interface;

    const args = try init.minimal.args.toSlice(arena);
    var files: std.ArrayList([]const u8) = .empty;
    var weights: ?[]const u8 = null;
    var dump_dir: ?[]const u8 = null;
    var batch: usize = 32;
    var max_patches: usize = 0;
    var embed = false;
    var label = false;
    var backend: engine.Backend = .auto;
    var which = false;
    var threads: u32 = 0;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (eql(a, "--weights")) {
            weights = try value(args, &i);
        } else if (eql(a, "--dump")) {
            dump_dir = try value(args, &i);
        } else if (eql(a, "--batch")) {
            batch = try number(args, &i, 1, 256);
        } else if (eql(a, "--patches")) {
            max_patches = try number(args, &i, 0, 100000);
        } else if (eql(a, "--embed")) {
            embed = true;
        } else if (eql(a, "--label")) {
            label = true;
        } else if (eql(a, "--engine")) {
            which = true;
        } else if (eql(a, "--backend")) {
            backend = std.meta.stringToEnum(engine.Backend, try value(args, &i)) orelse return usageError();
        } else if (eql(a, "--threads")) {
            threads = engine.parseThreads(try value(args, &i)) catch return usageError();
        } else if (a.len > 0 and a[0] == '-') {
            return usageError();
        } else {
            try files.append(arena, a);
        }
    }
    if (!which and files.items.len == 0) return usageError();
    const dir = try weightsDir(init, arena, weights);

    const home = init.environ_map.get("HOME") orelse init.environ_map.get("USERPROFILE");
    const b = pick(gpa, io, arena, home, dir, backend, threads);
    if (which) {
        try w.print("engine {t}\n", .{b});
        return w.flush();
    }
    var rt: ?ort.Runtime = null;
    defer if (rt) |*r| r.close();
    if (engine.provider(b)) |p| rt = try engine.runtime(gpa, io, home, p);
    const model = try Feel.load(gpa, io, dir, b, if (rt) |*r| r else null, threads);
    defer model.deinit();

    var dump: effnet.Dump = .{};
    defer dump.deinit(gpa);
    for (files.items) |file| {
        const t0 = Io.Timestamp.now(io, .awake);
        const mono = audio.file(gpa, io, file, effnet.sample_rate) catch |err| {
            std.debug.print("{s}: {t}\n", .{ file, err });
            continue;
        };
        defer gpa.free(mono);
        const mel = try effnet.melFrames(gpa, mono, max_patches);
        defer gpa.free(mel);
        dump.clear();
        const s = model.classify(gpa, mel, batch, max_patches, if (dump_dir != null) &dump else null) catch |err| {
            std.debug.print("{s}: {t}: {s}\n", .{ file, err, model.lastError() });
            continue;
        };
        const ms = @as(f64, @floatFromInt(Io.Timestamp.now(io, .awake).toNanoseconds() - t0.toNanoseconds())) / 1e6;
        if (s.patches == 0) {
            std.debug.print("{s}: shorter than one patch (2 s)\n", .{file});
            continue;
        }
        try w.print("{s}", .{file});
        for (s.mean) |p| try w.print("\t{d:.3}", .{p});
        if (embed) {
            try w.writeByte('\t');
            try effnet.writeHalves(w, &s.embedding);
        }
        if (label) {
            try w.writeByte('\t');
            if (s.label) |*e| try effnet.writeHalves(w, e);
        }
        try w.print("\t{d:.0}\n", .{ms});
        try w.flush();
        if (dump_dir) |d| {
            const base = std.fs.path.basename(file);
            try writeDump(gpa, io, d, base, "pcm", std.mem.sliceAsBytes(mono));
            try writeDump(gpa, io, d, base, "mel", std.mem.sliceAsBytes(mel));
            const starts = try gpa.alloc(i32, dump.starts.items.len);
            defer gpa.free(starts);
            for (starts, dump.starts.items) |*o, x| o.* = @intCast(x);
            try writeDump(gpa, io, d, base, "starts", std.mem.sliceAsBytes(starts));
            try writeDump(gpa, io, d, base, "out", std.mem.sliceAsBytes(dump.rows.items));
        }
    }
}

/// EffNet's engine for `b`: for auto, the one it ran fastest on here
/// (engine.choose), seyir-moods' and seyir-styles --moods' alike.
pub fn pick(gpa: std.mem.Allocator, io: Io, arena: std.mem.Allocator, home: ?[]const u8, dir: []const u8, b: engine.Backend, threads: u32) engine.Backend {
    const timer: Timer = .{ .gpa = gpa, .io = io, .home = home, .dir = dir, .threads = threads };
    return engine.choose(gpa, io, arena, home, "moods", b, &timer);
}

/// A minute of noise on each engine; both run Essentia's own graphs.
const Timer = struct {
    gpa: std.mem.Allocator,
    io: Io,
    home: ?[]const u8,
    dir: []const u8,
    threads: u32,

    pub fn can(_: *const Timer, _: engine.Backend) bool {
        return true;
    }

    pub fn time(t: *const Timer, b: engine.Backend) !f64 {
        var rt: ?ort.Runtime = null;
        defer if (rt) |*r| r.close();
        if (engine.provider(b)) |p| rt = try engine.runtime(t.gpa, t.io, t.home, p);
        defer if (comptime engine.has_mlx) if (b == .mlx) mlx.clearCache();
        const f = try Feel.load(t.gpa, t.io, t.dir, b, if (rt) |*r| r else null, t.threads);
        defer f.deinit();
        const mono = try engine.noise(t.gpa, 60 * effnet.sample_rate);
        defer t.gpa.free(mono);
        const mel = try effnet.melFrames(t.gpa, mono, 0);
        defer t.gpa.free(mel);
        _ = try f.classify(t.gpa, mel, 32, 0, null);
        const t0 = Io.Timestamp.now(t.io, .awake);
        _ = try f.classify(t.gpa, mel, 32, 0, null);
        return engine.since(t.io, t0);
    }
};

/// EffNet on the engine picked.
pub const Feel = union(enum) {
    mlx: if (engine.has_mlx) *effnet.Model else void,
    ort: *effnet_ort.Model,

    /// From `dir`; `rt` given for ONNX Runtime's backends.
    pub fn load(gpa: std.mem.Allocator, io: Io, dir: []const u8, b: engine.Backend, rt: ?*ort.Runtime, threads: u32) !Feel {
        if (engine.provider(b)) |p| return .{ .ort = effnet_ort.Model.load(gpa, io, rt.?, dir, p, threads) catch |err| {
            std.debug.print("loading {s}: {t}\n", .{ dir, err });
            return err;
        } };
        if (comptime !engine.has_mlx) {
            std.debug.print("Built without MLX: --backend cpu, cuda, directml or coreml.\n", .{});
            return error.NoMlx;
        } else {
            mlx.init();
            // As fast (beats 9% slower), a third of the memory or less.
            mlx.limitCache(4 << 30);
            return .{ .mlx = effnet.Model.load(gpa, io, dir) catch |err| {
                std.debug.print("loading {s}: {t}: {s}\n", .{ dir, err, mlx.lastError() });
                return err;
            } };
        }
    }

    pub fn classify(f: Feel, gpa: std.mem.Allocator, mel: []const f32, batch: usize, max_patches: usize, dump: ?*effnet.Dump) !effnet.Scores {
        return switch (f) {
            .mlx => |m| if (comptime engine.has_mlx) effnet.classify(m, gpa, mel, batch, max_patches, dump) else unreachable,
            .ort => |m| effnet_ort.classify(m, gpa, mel, max_patches, dump),
        };
    }

    pub fn lastError(f: Feel) []const u8 {
        return if (comptime engine.has_mlx) (if (f == .mlx) mlx.lastError() else "") else "";
    }

    pub fn deinit(f: Feel) void {
        switch (f) {
            .mlx => |m| if (comptime engine.has_mlx) m.deinit(),
            .ort => |m| m.deinit(),
        }
    }
};

fn writeDump(gpa: std.mem.Allocator, io: Io, dir: []const u8, base: []const u8, ext: []const u8, bytes: []const u8) !void {
    const name = try std.fmt.allocPrint(gpa, "{s}/{s}.{s}", .{ dir, base, ext });
    defer gpa.free(name);
    const f = try Io.Dir.cwd().createFile(io, name, .{});
    defer f.close(io);
    var fb: [1 << 16]u8 = undefined;
    var fw = f.writer(io, &fb);
    try fw.interface.writeAll(bytes);
    try fw.interface.flush();
}

/// EffNet's models: in `given`, built in, or in ~/.cache/seyir/effnet.
pub fn weightsDir(init: std.process.Init, arena: std.mem.Allocator, given: ?[]const u8) ![]const u8 {
    if (given) |d| return d;
    if (store.embedded(weights_dir ++ "/" ++ effnet.net_file ++ ".onnx") != null) return store.builtin ++ weights_dir;
    const home = init.environ_map.get("HOME") orelse return error.NoWeights;
    const p = try std.fmt.allocPrint(arena, "{s}/.cache/seyir/{s}", .{ home, weights_dir });
    if (Io.Dir.cwd().access(init.io, try std.fmt.allocPrint(arena, "{s}/{s}.onnx", .{ p, effnet.net_file }), .{})) |_| return p else |_| {}
    std.debug.print("No EffNet-Discogs models found (Essentia's, 22 MB in all):\n", .{});
    std.debug.print("  curl -fL --create-dirs -o ~/.cache/seyir/{s}/{s}.onnx {s}/feature-extractors/discogs-effnet/{s}.onnx\n", .{ weights_dir, effnet.net_file, models_url, effnet.net_file });
    for (effnet.heads) |h| std.debug.print("  curl -fL -o ~/.cache/seyir/{s}/{s}-discogs-effnet-1.onnx {s}/classification-heads/{s}/{s}-discogs-effnet-1.onnx\n", .{ weights_dir, h.file, models_url, h.file, h.file });
    std.debug.print("  (and each .json beside its .onnx)\n", .{});
    std.debug.print("And for the journey's picks, the label model (19 MB):\n", .{});
    std.debug.print("  curl -fL -o ~/.cache/seyir/{s}/{s}.onnx {s}/feature-extractors/discogs-effnet/{s}.onnx\n", .{ weights_dir, effnet.label_file, models_url, effnet.label_file });
    return error.NoWeights;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn value(args: []const []const u8, i: *usize) ![]const u8 {
    i.* += 1;
    if (i.* >= args.len) return usageError();
    return args[i.*];
}

fn number(args: []const []const u8, i: *usize, lo: usize, hi: usize) !usize {
    const n = std.fmt.parseInt(usize, try value(args, i), 10) catch return usageError();
    if (n < lo or n > hi) return usageError();
    return n;
}

fn usageError() error{Usage} {
    std.debug.print("{s}", .{usage});
    return error.Usage;
}
