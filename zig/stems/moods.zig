//! djinn-moods: vocals, timbre, danceability and moods with EffNet-Discogs
//! and Essentia's classifier heads on the GPU (MLX). One line per file: path,
//! then per head its positive class's probability averaged over the patches
//! (voice, bright, danceable, happy, sad, aggressive, relaxed, party), then
//! the milliseconds from decoding to scores.

const std = @import("std");
const djinn = @import("djinn");
const mlx = @import("mlx.zig");
const effnet = @import("effnet.zig");
const store = @import("store.zig");
const Io = std.Io;

const weights_dir = "effnet";
const models_url = "https://essentia.upf.edu/models";

const usage =
    \\usage: djinn-moods [options] FILE...
    \\
    \\  prints: path, voice, bright, dance, happy, sad, aggressive, relaxed,
    \\  party (each 0-1), ms (decoding included), tab-separated
    \\
    \\  --weights DIR    discogs-effnet-bsdynamic-1.onnx and the heads
    \\                   <head>-discogs-effnet-1.onnx, each with its .json
    \\                   (default: ~/.cache/djinn/effnet)
    \\  --batch N        patches (2 s each) per forward pass, 1 to 256
    \\                   (default: 32)
    \\  --patches N      at most N patches a track, spread over it; 0 for all,
    \\                   as Essentia (default: 0)
    \\  --embed          also print each track's embedding (1280 float16,
    \\                   little-endian, base64) before ms
    \\  --dump DIR       also write each file's 16 kHz samples, log-mel frames,
    \\                   patch starts and per-patch outputs to
    \\                   DIR/<name>.{pcm,mel,starts,out}
    \\
;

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
        } else if (a.len > 0 and a[0] == '-') {
            return usageError();
        } else {
            try files.append(arena, a);
        }
    }
    if (files.items.len == 0) return usageError();
    const dir = weights orelse blk: {
        if (store.embedded(weights_dir ++ "/" ++ effnet.net_file ++ ".onnx") != null) break :blk store.builtin ++ weights_dir;
        const home = init.environ_map.get("HOME") orelse return usageError();
        const p = try std.fmt.allocPrint(arena, "{s}/.cache/djinn/{s}", .{ home, weights_dir });
        if (Io.Dir.cwd().access(io, try std.fmt.allocPrint(arena, "{s}/{s}.onnx", .{ p, effnet.net_file }), .{})) |_| break :blk p else |_| {}
        std.debug.print("No EffNet-Discogs models found (Essentia's, 22 MB in all):\n", .{});
        std.debug.print("  curl -fL --create-dirs -o ~/.cache/djinn/{s}/{s}.onnx {s}/feature-extractors/discogs-effnet/{s}.onnx\n", .{ weights_dir, effnet.net_file, models_url, effnet.net_file });
        for (effnet.heads) |h| std.debug.print("  curl -fL -o ~/.cache/djinn/{s}/{s}-discogs-effnet-1.onnx {s}/classification-heads/{s}/{s}-discogs-effnet-1.onnx\n", .{ weights_dir, h.file, models_url, h.file, h.file });
        std.debug.print("  (and each .json beside its .onnx)\n", .{});
        return error.NoWeights;
    };

    mlx.init();
    const model = effnet.Model.load(gpa, io, dir) catch |err| {
        std.debug.print("loading {s}: {t}: {s}\n", .{ dir, err, mlx.lastError() });
        return err;
    };
    defer model.deinit();

    var dump: effnet.Dump = .{};
    defer dump.deinit(gpa);
    for (files.items) |file| {
        const t0 = Io.Timestamp.now(io, .awake);
        const mono = decodeMono(gpa, io, file, effnet.sample_rate) catch |err| {
            std.debug.print("{s}: {t}\n", .{ file, err });
            continue;
        };
        defer gpa.free(mono);
        const mel = try effnet.melFrames(gpa, mono);
        defer gpa.free(mel);
        dump.clear();
        const s = effnet.classify(model, gpa, mel, batch, max_patches, if (dump_dir != null) &dump else null) catch |err| {
            std.debug.print("{s}: {t}: {s}\n", .{ file, err, mlx.lastError() });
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
            var half: [effnet.embedding_size]f16 = undefined;
            for (&half, s.embedding) |*h, x| h.* = @floatCast(x);
            var b64: [std.base64.standard.Encoder.calcSize(@sizeOf(@TypeOf(half)))]u8 = undefined;
            try w.print("\t{s}", .{std.base64.standard.Encoder.encode(&b64, std.mem.asBytes(&half))});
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

/// Decodes `path` to mono (the channels' mean) at `rate`.
fn decodeMono(gpa: std.mem.Allocator, io: Io, path: []const u8, rate: u32) ![]f32 {
    const d = try djinn.decode.file(gpa, io, path);
    defer gpa.free(d.samples);
    const n = d.samples.len / d.channels;
    const mono = try gpa.alloc(f32, n);
    for (mono, 0..) |*m, k| {
        var s: f32 = 0;
        for (d.samples[k * d.channels ..][0..d.channels]) |x| s += x;
        m.* = s / @as(f32, @floatFromInt(d.channels));
    }
    if (d.sample_rate == rate) return mono;
    defer gpa.free(mono);
    const st = try gpa.alloc(f32, 2 * n);
    defer gpa.free(st);
    for (mono, 0..) |m, k| {
        st[2 * k] = m;
        st[2 * k + 1] = m;
    }
    const r = try djinn.resample.resampleStereo(gpa, io, st, d.sample_rate, rate);
    defer gpa.free(r);
    const out = try gpa.alloc(f32, r.len / 2);
    for (out, 0..) |*o, k| o.* = r[2 * k];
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

fn number(args: []const []const u8, i: *usize, lo: usize, hi: usize) !usize {
    const n = std.fmt.parseInt(usize, try value(args, i), 10) catch return usageError();
    if (n < lo or n > hi) return usageError();
    return n;
}

fn usageError() error{Usage} {
    std.debug.print("{s}", .{usage});
    return error.Usage;
}
