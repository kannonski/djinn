//! djinn-styles: music styles with MAEST on the GPU (MLX). One line per file:
//! path, the top styles with their scores ("Category---Style:score",
//! semicolon-separated: some labels have commas), with --embed the track's
//! embedding, with --moods its moods from the same decoded audio, analysis
//! milliseconds.

const std = @import("std");
const djinn = @import("djinn");
const mlx = @import("mlx.zig");
const maest = @import("maest.zig");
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
    \\  --weights DIR    MAEST's model.safetensors and config.json (default:
    \\                   ~/.cache/djinn/maest-519l)
    \\  --batch N        30 s windows per forward pass, 1 to 64 (default: 4)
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
    var files: std.ArrayList([]const u8) = .empty;
    var weights: ?[]const u8 = null;
    var dump_dir: ?[]const u8 = null;
    var batch: usize = 4;
    var max_windows: usize = 16;
    var top: usize = 5;
    var embed = false;
    var mood_patches: ?usize = null;
    var label = false;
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
        } else if (eql(a, "--top")) {
            top = try number(args, &i, 1, 1000);
        } else if (a.len > 0 and a[0] == '-') {
            return usageError();
        } else {
            try files.append(arena, a);
        }
    }
    if (files.items.len == 0) return usageError();
    const dir = weights orelse blk: {
        if (store.embedded(weights_dir ++ "/model.safetensors") != null) break :blk store.builtin ++ weights_dir;
        const home = init.environ_map.get("HOME") orelse return usageError();
        const p = try std.fmt.allocPrint(arena, "{s}/.cache/djinn/{s}", .{ home, weights_dir });
        if (Io.Dir.cwd().access(io, try std.fs.path.join(arena, &.{ p, "model.safetensors" }), .{})) |_| break :blk p else |_| {}
        std.debug.print("No MAEST weights found. The authors' are 348 MB:\n", .{});
        for ([_][]const u8{ "config.json", "model.safetensors" }) |f|
            std.debug.print("  curl -fL --create-dirs -o ~/.cache/djinn/{s}/{s} {s}/{s}\n", .{ weights_dir, f, weights_url, f });
        return error.NoWeights;
    };

    mlx.init();
    // As fast (beats 9% slower), a third of the memory or less.
    mlx.limitCache(4 << 30);
    const model = maest.Model.load(gpa, io, dir) catch |err| {
        std.debug.print("loading {s}: {t}: {s}\n", .{ dir, err, mlx.lastError() });
        return err;
    };
    defer model.deinit();
    // Without its models the styles still go out.
    const feel: ?*effnet.Model = if (mood_patches == null) null else blk: {
        const d = moods.weightsDir(init, arena, null) catch break :blk null;
        break :blk effnet.Model.load(gpa, io, d) catch |err| {
            std.debug.print("loading {s}: {t}: {s}\n", .{ d, err, mlx.lastError() });
            break :blk null;
        };
    };
    defer if (feel) |m| m.deinit();

    const order = try gpa.alloc(usize, model.labels.len);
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
        const s = maest.classify(model, gpa, mono, batch, max_windows, if (dump_dir != null) &dump else null) catch |err| {
            std.debug.print("{s}: {t}: {s}\n", .{ file, err, mlx.lastError() });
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
        for (order[0..@min(top, order.len)], 0..) |k, n| try w.print("{s}{s}:{d:.3}", .{ if (n > 0) ";" else "", model.labels[k], s.mean[k] });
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
                if (effnet.classify(m, gpa, mel, 32, patches, null)) |f| {
                    if (f.patches > 0) for (f.mean, 0..) |p, k| try w.print("{s}{d:.3}", .{ if (k > 0) " " else "", p });
                    if (f.patches > 0) lab = f.label;
                } else |err| {
                    std.debug.print("{s}: moods: {t}: {s}\n", .{ file, err, mlx.lastError() });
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
