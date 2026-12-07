//! djinn-styles: music styles with MAEST on the GPU (MLX), or on ONNX Runtime
//! (engine.zig). One line per file:
//! path, the top styles with their scores ("Category---Style:score",
//! semicolon-separated: some labels have commas), with --embed the track's
//! embedding, with --moods its moods from the same decoded audio, analysis
//! milliseconds.

const std = @import("std");
const djinn = @import("djinn");
const mlx = @import("mlx.zig");
const maest = @import("maest.zig");
const maest_ort = @import("maest_ort.zig");
const engine = @import("engine.zig");
const ort = @import("ort.zig");
const effnet = @import("effnet.zig");
const moods = @import("moods.zig");
const audio = @import("audio.zig");
const store = @import("store.zig");
const Io = std.Io;

comptime {
    // One mono for both models.
    std.debug.assert(maest.sample_rate == effnet.sample_rate);
}

const weights_dir = "maest-519l";
const weights_url = "https://huggingface.co/mtg-upf/discogs-maest-30s-pw-129e-519l/resolve/main";

const usage =
    \\usage: djinn-styles [options] FILE...
    \\
    \\  --weights DIR    MAEST's model.safetensors and config.json, and
    \\                   model.onnx for ONNX Runtime (scripts/onnx/maest.py)
    \\                   (default: ~/.cache/djinn/maest-519l)
    \\  --batch N        30 s windows per forward pass, 1 to 64 (default: 4,
    \\                   1 on ONNX Runtime: 1.2 GB a window on the CPU)
    \\  --windows N      at most N windows a track, spread over it (default: 16)
    \\  --top N          styles printed a track (default: 5)
    \\  --embed          also print each track's embedding (2304 float16,
    \\                   little-endian, base64), for tracks that sound alike
    \\  --moods N        also print what djinn-moods --patches N would for each
    \\                   track, space-separated ("-": no EffNet models; empty:
    \\                   shorter than a patch)
    \\  --label          with --moods, then the label model's embedding as
    \\                   djinn-moods --label prints it (empty without it)
    \\  --dump DIR       also write each file's spectrogram windows, their
    \\                   logits and their embeddings to DIR/<name>.f32
++ engine.backends_usage;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    var buf: [1 << 16]u8 = undefined;
    var stdout = Io.File.stdout().writer(io, &buf);
    const w = &stdout.interface;

    const args = try init.minimal.args.toSlice(arena);
    var files: std.ArrayList([]const u8) = .empty;
    var weights: ?[]const u8 = null;
    var dump_dir: ?[]const u8 = null;
    var batch: ?usize = null;
    var max_windows: usize = 16;
    var top: usize = 5;
    var embed = false;
    var mood_patches: ?usize = null;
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
            batch = try number(args, &i, 1, 64);
        } else if (eql(a, "--windows")) {
            max_windows = try number(args, &i, 1, 1000);
        } else if (eql(a, "--embed")) {
            embed = true;
        } else if (eql(a, "--moods")) {
            mood_patches = try number(args, &i, 0, 100000);
        } else if (eql(a, "--label")) {
            label = true;
        } else if (eql(a, "--engine")) {
            which = true;
        } else if (eql(a, "--backend")) {
            backend = std.meta.stringToEnum(engine.Backend, try value(args, &i)) orelse return usageError();
        } else if (eql(a, "--threads")) {
            threads = engine.parseThreads(try value(args, &i)) catch return usageError();
        } else if (eql(a, "--top")) {
            top = try number(args, &i, 1, 1000);
        } else if (a.len > 0 and a[0] == '-') {
            return usageError();
        } else {
            try files.append(arena, a);
        }
    }
    if (!which and files.items.len == 0) return usageError();
    const home = init.environ_map.get("HOME") orelse init.environ_map.get("USERPROFILE");
    const timer: Timer = .{ .gpa = gpa, .io = io, .arena = arena, .home = home, .threads = threads };
    const picked = if (weights == null) engine.choose(gpa, io, arena, home, "styles", backend, &timer) else engine.resolve(io, arena, home, backend);
    if (which) {
        // For --moods this program times EffNet too, kept apart from djinn-moods'.
        if (moods.weightsDir(init, arena, null)) |d| _ = moods.pick(gpa, io, arena, home, d, backend, threads) else |_| {}
        try w.print("engine {t}\n", .{picked});
        return w.flush();
    }
    var rt: ?ort.Runtime = null;
    defer if (rt) |*r| r.close();
    if (engine.provider(picked)) |p| rt = try engine.runtime(gpa, io, home, p);
    const model = try load(gpa, io, arena, home, weights, picked, if (rt) |*r| r else null, threads);
    defer model.deinit();
    const per_pass = batch orelse @as(usize, if (model == .ort) 1 else 4);
    // Without its models the styles still go out. EffNet on its own pick.
    var feel_rt: ?ort.Runtime = null;
    defer if (feel_rt) |*r| r.close();
    const feel: ?moods.Feel = if (mood_patches == null) null else blk: {
        const d = moods.weightsDir(init, arena, null) catch break :blk null;
        const fb = moods.pick(gpa, io, arena, home, d, backend, threads);
        var r: ?*ort.Runtime = null;
        if (engine.provider(fb)) |p| r = if (rt) |*x| x else rb: {
            feel_rt = engine.runtime(gpa, io, home, p) catch break :blk null;
            break :rb &feel_rt.?;
        };
        break :blk moods.Feel.load(gpa, io, d, fb, r, threads) catch null;
    };
    defer if (feel) |m| m.deinit();
    const labels = model.labels();

    const order = try gpa.alloc(usize, labels.len);
    defer gpa.free(order);
    var dump: maest.Dump = .{};
    defer dump.deinit(gpa);
    for (files.items) |file| {
        const mono = audio.file(gpa, io, file, maest.sample_rate) catch |err| {
            std.debug.print("{s}: {t}\n", .{ file, err });
            continue;
        };
        defer gpa.free(mono);
        const t0 = Io.Timestamp.now(io, .awake);
        dump.clear();
        const s = model.classify(gpa, mono, per_pass, max_windows, if (dump_dir != null) &dump else null) catch |err| {
            std.debug.print("{s}: {t}: {s}\n", .{ file, err, model.lastError() });
            continue;
        };
        defer s.deinit(gpa);
        const ms = @as(f64, @floatFromInt(Io.Timestamp.now(io, .awake).toNanoseconds() - t0.toNanoseconds())) / 1e6;
        for (order, 0..) |*o, k| o.* = k;
        std.mem.sort(usize, order, s.mean, struct {
            fn more(p: []f32, a: usize, b: usize) bool {
                return p[a] > p[b];
            }
        }.more);
        try w.print("{s}\t", .{file});
        for (order[0..@min(top, order.len)], 0..) |k, n| try w.print("{s}{s}:{d:.3}", .{ if (n > 0) ";" else "", labels[k], s.mean[k] });
        if (embed) {
            var half: [maest.embedding_size]f16 = undefined;
            for (&half, s.embedding) |*h, x| h.* = @floatCast(x);
            var b64: [std.base64.standard.Encoder.calcSize(@sizeOf(@TypeOf(half)))]u8 = undefined;
            try w.print("\t{s}", .{std.base64.standard.Encoder.encode(&b64, std.mem.asBytes(&half))});
        }
        if (mood_patches) |patches| {
            try w.writeAll("\t");
            var lab: ?[effnet.embedding_size]f32 = null;
            if (feel) |m| {
                const mel = try effnet.melFrames(gpa, mono, patches);
                defer gpa.free(mel);
                if (m.classify(gpa, mel, 32, patches, null)) |f| {
                    if (f.patches > 0) for (f.mean, 0..) |p, k| try w.print("{s}{d:.3}", .{ if (k > 0) " " else "", p });
                    if (f.patches > 0) lab = f.label;
                } else |err| {
                    std.debug.print("{s}: moods: {t}: {s}\n", .{ file, err, m.lastError() });
                    try w.writeAll("-");
                }
            } else try w.writeAll("-");
            if (label) {
                try w.writeAll("\t");
                if (lab) |*e| try effnet.writeHalves(w, e);
            }
        }
        try w.print("\t{d:.0}\n", .{ms});
        try w.flush();
        if (dump_dir) |d| {
            const name = try std.fmt.allocPrint(gpa, "{s}/{s}.f32", .{ d, std.fs.path.basename(file) });
            defer gpa.free(name);
            const f = try Io.Dir.cwd().createFile(io, name, .{});
            defer f.close(io);
            var fb: [1 << 16]u8 = undefined;
            var fw = f.writer(io, &fb);
            try fw.interface.writeAll(std.mem.sliceAsBytes(dump.spect.items));
            try fw.interface.writeAll(std.mem.sliceAsBytes(dump.logits.items));
            try fw.interface.writeAll(std.mem.sliceAsBytes(dump.embedding.items));
            try fw.interface.flush();
        }
    }
}

/// MAEST on `b`, from `weights` or where it is kept; `rt` for ONNX Runtime's.
fn load(gpa: std.mem.Allocator, io: Io, arena: std.mem.Allocator, home: ?[]const u8, weights: ?[]const u8, b: engine.Backend, rt: ?*ort.Runtime, threads: u32) !Net {
    if (engine.provider(b)) |p| {
        const dir = weights orelse try std.fmt.allocPrint(arena, "{s}/.cache/djinn/{s}", .{ home orelse "~", weights_dir });
        const graph = if (weights) |d| try std.fs.path.join(arena, &.{ d, maest_ort.file }) else try engine.graph(io, arena, home, weights_dir ++ "/" ++ maest_ort.file);
        return .{ .ort = maest_ort.Model.load(gpa, io, rt.?, dir, graph, p, threads) catch |err| {
            std.debug.print("loading {s}: {t}\n", .{ graph, err });
            return err;
        } };
    }
    if (comptime !engine.has_mlx) {
        std.debug.print("This djinn-styles is built without MLX: --backend cpu, cuda, directml or coreml.\n", .{});
        return error.NoMlx;
    }
    const dir = weights orelse safetensorsDir(io, arena, home) orelse {
        std.debug.print("No MAEST weights found. The authors' are 348 MB:\n", .{});
        for ([_][]const u8{ "config.json", "model.safetensors" }) |f|
            std.debug.print("  curl -fL --create-dirs -o ~/.cache/djinn/{s}/{s} {s}/{s}\n", .{ weights_dir, f, weights_url, f });
        return error.NoWeights;
    };
    mlx.init();
    // As fast (beats 9% slower), a third of the memory or less.
    mlx.limitCache(4 << 30);
    return .{ .mlx = maest.Model.load(gpa, io, dir) catch |err| {
        std.debug.print("loading {s}: {t}: {s}\n", .{ dir, err, mlx.lastError() });
        return err;
    } };
}

/// MAEST's weights for MLX: built in, or in ~/.cache/djinn.
fn safetensorsDir(io: Io, arena: std.mem.Allocator, home: ?[]const u8) ?[]const u8 {
    if (store.embedded(weights_dir ++ "/model.safetensors") != null) return store.builtin ++ weights_dir;
    const p = std.fmt.allocPrint(arena, "{s}/.cache/djinn/{s}", .{ home orelse return null, weights_dir }) catch return null;
    return if (engine.exists(io, std.fs.path.join(arena, &.{ p, "model.safetensors" }) catch return null)) p else null;
}

/// For --backend auto: two windows of noise on each engine (engine.choose).
const Timer = struct {
    gpa: std.mem.Allocator,
    io: Io,
    arena: std.mem.Allocator,
    home: ?[]const u8,
    threads: u32,

    pub fn can(t: *const Timer, b: engine.Backend) bool {
        if (engine.provider(b) != null) return engine.exists(t.io, std.fmt.allocPrint(t.arena, "{s}/.cache/djinn/{s}/{s}", .{ t.home orelse return false, weights_dir, maest_ort.file }) catch return false);
        return safetensorsDir(t.io, t.arena, t.home) != null;
    }

    pub fn time(t: *const Timer, b: engine.Backend) !f64 {
        var rt: ?ort.Runtime = null;
        defer if (rt) |*r| r.close();
        if (engine.provider(b)) |p| rt = try engine.runtime(t.gpa, t.io, t.home, p);
        defer if (comptime engine.has_mlx) if (b == .mlx) mlx.clearCache();
        const net = try load(t.gpa, t.io, t.arena, t.home, null, b, if (rt) |*r| r else null, t.threads);
        defer net.deinit();
        const mono = try engine.noise(t.gpa, 60 * maest.sample_rate);
        defer t.gpa.free(mono);
        const per_pass: usize = if (net == .ort) 1 else 4;
        (try net.classify(t.gpa, mono, per_pass, 2, null)).deinit(t.gpa);
        const t0 = Io.Timestamp.now(t.io, .awake);
        (try net.classify(t.gpa, mono, per_pass, 2, null)).deinit(t.gpa);
        return engine.since(t.io, t0);
    }
};

/// MAEST on the engine picked.
const Net = union(enum) {
    mlx: if (engine.has_mlx) *maest.Model else void,
    ort: *maest_ort.Model,

    fn labels(n: Net) []const []const u8 {
        return switch (n) {
            .mlx => |m| if (comptime engine.has_mlx) m.labels else unreachable,
            .ort => |m| m.labels,
        };
    }

    fn classify(n: Net, gpa: std.mem.Allocator, mono: []const f32, batch: usize, max_windows: usize, dump: ?*maest.Dump) !maest.Scores {
        return switch (n) {
            .mlx => |m| if (comptime engine.has_mlx) maest.classify(m, gpa, mono, batch, max_windows, dump) else unreachable,
            .ort => |m| maest_ort.classify(m, gpa, mono, batch, max_windows, dump),
        };
    }

    fn lastError(n: Net) []const u8 {
        return if (comptime engine.has_mlx) (if (n == .mlx) mlx.lastError() else "") else "";
    }

    fn deinit(n: Net) void {
        switch (n) {
            .mlx => |m| if (comptime engine.has_mlx) m.deinit(),
            .ort => |m| m.deinit(),
        }
    }
};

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
