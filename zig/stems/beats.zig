//! djinn-beats: beats and downbeats with Beat This! on the GPU (MLX). One line
//! per file: path, beat times, downbeat times (seconds, comma-separated),
//! analysis milliseconds.

const std = @import("std");
const djinn = @import("djinn");
const mlx = @import("mlx.zig");
const beatthis = @import("beatthis.zig");
const store = @import("store.zig");
const Io = std.Io;

const checkpoint = "beat_this-final0.ckpt";
const checkpoint_url = "https://cloud.cp.jku.at/public.php/dav/files/7ik4RrBKTS273gp/final0.ckpt";

const usage =
    \\usage: djinn-beats [options] FILE...
    \\
    \\  --weights FILE   Beat This! checkpoint (default: beat_this-final0.ckpt in
    \\                   ~/.cache/djinn, else in ~/.cache/torch/hub/checkpoints)
    \\  --batch N        30 s chunks per forward pass, 1 to 64 (default: 4)
    \\  --logits DIR     also write each file's frame logits, 50 a second, to
    \\                   DIR/<name>.f32: all beat logits, then all downbeat ones
    \\  --out-dir DIR    also keep each file's beats in DIR/<name>.beats
    \\  --out FILE       keep the beats of the one FILE given there (for the host)
    \\  --ids DIR        keep each file's beats in DIR/<id>.beats, under the hash of
    \\                   its audio as the decks find them, and answer "FILE<tab>id";
    \\                   kept ones are not found again
    \\
    \\FILE - takes the files from stdin, a line each. A file that fails is
    \\answered "FILE<tab>-".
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
    var logits_dir: ?[]const u8 = null;
    var out_dir: ?[]const u8 = null;
    var out_file: ?[]const u8 = null;
    var ids_path: ?[]const u8 = null;
    var batch: usize = 4;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (eql(a, "--weights")) {
            weights = try value(args, &i);
        } else if (eql(a, "--logits")) {
            logits_dir = try value(args, &i);
        } else if (eql(a, "--out-dir")) {
            out_dir = try value(args, &i);
        } else if (eql(a, "--out")) {
            out_file = try value(args, &i);
        } else if (eql(a, "--ids")) {
            ids_path = try value(args, &i);
        } else if (eql(a, "--batch")) {
            batch = try std.fmt.parseInt(usize, try value(args, &i), 10);
            if (batch == 0 or batch > 64) return usageError();
        } else if (a.len > 1 and a[0] == '-') {
            return usageError();
        } else {
            try files.append(arena, a);
        }
    }
    if (files.items.len == 0 or (out_file != null and files.items.len != 1)) return usageError();
    const path = weights orelse blk: {
        if (store.embedded(checkpoint) != null) break :blk store.builtin ++ checkpoint;
        const home = init.environ_map.get("HOME") orelse return usageError();
        for ([_][]const u8{ ".cache/djinn", ".cache/torch/hub/checkpoints" }) |dir| {
            const p = try std.fmt.allocPrint(arena, "{s}/{s}/{s}", .{ home, dir, checkpoint });
            if (Io.Dir.cwd().access(io, p, .{})) |_| break :blk p else |_| {}
        }
        std.debug.print("No Beat This! checkpoint found. The authors' is 81 MB:\n  curl -fL --create-dirs -o ~/.cache/djinn/{s} {s}\n", .{ checkpoint, checkpoint_url });
        return error.NoWeights;
    };

    mlx.init();
    const model = beatthis.Model.load(gpa, io, path) catch |err| {
        std.debug.print("loading {s}: {t}: {s}\n", .{ path, err, mlx.lastError() });
        return err;
    };
    defer model.deinit();

    var ids: ?Io.Dir = if (ids_path) |p| try Io.Dir.cwd().createDirPathOpen(io, p, .{}) else null;
    defer if (ids) |*d| d.close(io);
    const o: Opts = .{ .model = model, .batch = batch, .ids = ids, .out_dir = out_dir, .out_file = out_file, .logits_dir = logits_dir };
    const piped = files.items.len == 1 and eql(files.items[0], "-");
    var in_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    var stdin = Io.File.stdin().readerStreaming(io, &in_buf);
    var k: usize = 0;
    while (true) : (k += 1) {
        const file = if (piped)
            (stdin.interface.takeDelimiter('\n') catch break) orelse break
        else if (k < files.items.len) files.items[k] else break;
        if (file.len == 0) continue;
        one(gpa, io, w, o, file) catch |err| {
            std.debug.print("{s}: {t} {s}\n", .{ file, err, mlx.lastError() });
            try w.print("{s}\t-\n", .{file});
        };
        try w.flush();
    }
}

const Opts = struct {
    model: *beatthis.Model,
    batch: usize,
    ids: ?Io.Dir,
    out_dir: ?[]const u8,
    out_file: ?[]const u8,
    logits_dir: ?[]const u8,
};

fn one(gpa: std.mem.Allocator, io: Io, w: *Io.Writer, o: Opts, file: []const u8) !void {
    const in = try decodeMono22k(gpa, io, file);
    defer gpa.free(in.mono);
    var id_buf: [32]u8 = undefined;
    const id_name = std.fmt.bufPrint(&id_buf, "{x:0>16}.beats", .{in.id}) catch unreachable;
    if (o.ids) |dir| if (dir.access(io, id_name, .{})) |_| return w.print("{s}\t{x:0>16}\n", .{ file, in.id }) else |_| {};
    const t0 = Io.Timestamp.now(io, .awake);
    const l = try beatthis.logits(o.model, gpa, in.mono, o.batch);
    defer l.deinit(gpa);
    const b = try beatthis.peaks(gpa, l);
    defer b.deinit(gpa);
    const ms = @as(f64, @floatFromInt(Io.Timestamp.now(io, .awake).toNanoseconds() - t0.toNanoseconds())) / 1e6;
    if (o.ids) |dir| {
        try djinn.netbeats.write(io, dir, id_name, b.beats, b.downbeats);
        try w.print("{s}\t{x:0>16}\n", .{ file, in.id });
    } else {
        try w.print("{s}\t", .{file});
        for (b.beats, 0..) |x, k| try w.print("{s}{d:.2}", .{ if (k > 0) "," else "", x });
        try w.writeAll("\t");
        for (b.downbeats, 0..) |x, k| try w.print("{s}{d:.2}", .{ if (k > 0) "," else "", x });
        try w.print("\t{d:.0}\n", .{ms});
    }
    if (o.out_dir) |dir| {
        const name = try std.fmt.allocPrint(gpa, "{s}.beats", .{std.fs.path.basename(file)});
        defer gpa.free(name);
        var d = try Io.Dir.cwd().openDir(io, dir, .{});
        defer d.close(io);
        try djinn.netbeats.write(io, d, name, b.beats, b.downbeats);
    }
    if (o.out_file) |p| {
        var d = try Io.Dir.cwd().openDir(io, std.fs.path.dirname(p) orelse ".", .{});
        defer d.close(io);
        try djinn.netbeats.write(io, d, std.fs.path.basename(p), b.beats, b.downbeats);
    }
    if (o.logits_dir) |dir| {
        const name = try std.fmt.allocPrint(gpa, "{s}/{s}.f32", .{ dir, std.fs.path.basename(file) });
        defer gpa.free(name);
        const both = try std.mem.concat(gpa, f32, &.{ l.beat, l.downbeat });
        defer gpa.free(both);
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = name, .data = std.mem.sliceAsBytes(both) });
    }
}

/// Decodes `path` to mono (the channels' mean, as Beat This!) at 22050 Hz;
/// and its id, as the decks have it.
fn decodeMono22k(gpa: std.mem.Allocator, io: Io, path: []const u8) !struct { mono: []f32, id: u64 } {
    const d = try djinn.decode.file(gpa, io, path);
    defer gpa.free(d.samples);
    const id = djinn.marks.trackId(d.samples, d.channels, d.sample_rate);
    const frames = d.samples.len / d.channels;
    const mono = try gpa.alloc(f32, frames);
    for (mono, 0..) |*m, k| {
        var s: f32 = 0;
        for (d.samples[k * d.channels ..][0..d.channels]) |x| s += x;
        m.* = s / @as(f32, @floatFromInt(d.channels));
    }
    if (d.sample_rate == beatthis.sample_rate) return .{ .mono = mono, .id = id };
    defer gpa.free(mono);
    const st = try gpa.alloc(f32, 2 * frames);
    defer gpa.free(st);
    for (mono, 0..) |m, k| {
        st[2 * k] = m;
        st[2 * k + 1] = m;
    }
    const r = try djinn.resample.resampleStereo(gpa, io, st, d.sample_rate, beatthis.sample_rate);
    defer gpa.free(r);
    const out = try gpa.alloc(f32, r.len / 2);
    for (out, 0..) |*o, k| o.* = r[2 * k];
    return .{ .mono = out, .id = id };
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
