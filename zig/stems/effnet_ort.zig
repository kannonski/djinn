//! EffNet-Discogs, its heads and the label model on ONNX Runtime: Essentia's
//! graphs as they are, but the label model's, which gets its 1280-d Flatten
//! (a Reshape) added to its outputs when loaded. Front end: effnet.melFrames.

const std = @import("std");
const ort = @import("ort.zig");
const store = @import("store.zig");
const effnet = @import("effnet.zig");
const Allocator = std.mem.Allocator;

const n_heads = effnet.heads.len;
const patch = effnet.patch_frames * effnet.n_mels;
/// The label model's one batch size.
pub const batch = 64;

pub const Model = struct {
    gpa: Allocator,
    net: ort.Session,
    heads: [n_heads]ort.Session,
    positive: [n_heads]usize,
    label: ?ort.Session = null,
    label_out: [:0]const u8 = "",

    /// As effnet.Model.load.
    pub fn load(gpa: Allocator, io: std.Io, rt: *ort.Runtime, dir: []const u8, provider: ort.Provider, threads: u32) !*Model {
        const m = try gpa.create(Model);
        errdefer gpa.destroy(m);
        m.* = .{ .gpa = gpa, .net = undefined, .heads = undefined, .positive = undefined };
        m.net = try session(gpa, io, rt, dir, effnet.net_file, provider, threads);
        errdefer m.net.deinit();
        var loaded: usize = 0;
        errdefer for (m.heads[0..loaded]) |*h| h.deinit();
        for (effnet.heads, 0..) |h, i| {
            const name = try std.fmt.allocPrint(gpa, "{s}-discogs-effnet-1", .{h.file});
            defer gpa.free(name);
            m.positive[i] = try effnet.positiveClass(gpa, io, dir, name, h.positive);
            m.heads[i] = try session(gpa, io, rt, dir, name, provider, threads);
            loaded += 1;
        }
        const path = try std.fmt.allocPrint(gpa, "{s}/{s}.onnx", .{ dir, effnet.label_file });
        defer gpa.free(path);
        const f = store.read(io, gpa, path, .limited(1 << 30)) catch |err| switch (err) {
            error.FileNotFound => return m,
            else => return err,
        };
        defer f.deinit(gpa);
        const exposed = exposeOutput(gpa, f.bytes, "Reshape") catch |err| {
            std.log.err("{s}: no 1280-d Flatten ({t})", .{ path, err });
            return error.BadLabelModel;
        };
        defer gpa.free(exposed.model);
        errdefer gpa.free(exposed.name);
        m.label = try ort.Session.load(rt, exposed.model, provider, threads);
        m.label_out = exposed.name;
        return m;
    }

    pub fn deinit(m: *Model) void {
        m.net.deinit();
        for (&m.heads) |*h| h.deinit();
        if (m.label) |*g| {
            g.deinit();
            m.gpa.free(m.label_out);
        }
        m.gpa.destroy(m);
    }

    fn width(m: *const Model) usize {
        return effnet.embedding_size + 2 * n_heads + @as(usize, if (m.label != null) effnet.embedding_size else 0);
    }
};

fn session(gpa: Allocator, io: std.Io, rt: *ort.Runtime, dir: []const u8, name: []const u8, provider: ort.Provider, threads: u32) !ort.Session {
    const path = try std.fmt.allocPrint(gpa, "{s}/{s}.onnx", .{ dir, name });
    defer gpa.free(path);
    const f = try store.read(io, gpa, path, .limited(1 << 30));
    defer f.deinit(gpa);
    return ort.Session.load(rt, f.bytes, provider, threads);
}

/// As effnet.classify, `batch` patches a pass; the dump's rows the same.
pub fn classify(m: *Model, gpa: Allocator, mel: []const f32, max_patches: usize, dump: ?*effnet.Dump) !effnet.Scores {
    const starts = try effnet.patchStarts(gpa, mel.len / effnet.n_mels, max_patches);
    defer gpa.free(starts);
    var s: effnet.Scores = .{ .mean = @splat(0), .embedding = @splat(0), .label = if (m.label != null) @splat(0) else null, .patches = starts.len };
    if (starts.len == 0) return s;
    if (dump) |d| try d.starts.appendSlice(gpa, starts);
    const in = try gpa.alloc(f32, batch * patch);
    defer gpa.free(in);
    const emb = try gpa.alloc(f32, batch * effnet.embedding_size);
    defer gpa.free(emb);
    const lab = try gpa.alloc(f32, batch * effnet.embedding_size);
    defer gpa.free(lab);
    var act: [n_heads][2 * batch]f32 = undefined;
    const row = m.width();
    const rows = try gpa.alloc(f32, batch * row);
    defer gpa.free(rows);
    var i: usize = 0;
    while (i < starts.len) : (i += batch) {
        const n: usize = @min(batch, starts.len - i);
        for (starts[i..][0..n], 0..) |f, k| @memcpy(in[k * patch ..][0..patch], mel[f * effnet.n_mels ..][0..patch]);
        try m.net.run(
            &.{.{ .name = "melspectrogram", .data = in[0 .. n * patch], .shape = &.{ @intCast(n), effnet.patch_frames, effnet.n_mels } }},
            &.{.{ .name = "embeddings", .data = emb[0 .. n * effnet.embedding_size] }},
        );
        for (&m.heads, &act) |*h, *a| try h.run(
            &.{.{ .name = "embeddings", .data = emb[0 .. n * effnet.embedding_size], .shape = &.{ @intCast(n), effnet.embedding_size } }},
            &.{.{ .name = "activations", .data = a[0 .. 2 * n] }},
        );
        if (m.label) |*g| {
            @memset(in[n * patch ..], 0);
            try g.run(
                &.{.{ .name = "melspectrogram", .data = in, .shape = &.{ batch, effnet.patch_frames, effnet.n_mels } }},
                &.{.{ .name = m.label_out, .data = lab }},
            );
        }
        for (0..n) |k| {
            const r = rows[k * row ..][0..row];
            @memcpy(r[0..effnet.embedding_size], emb[k * effnet.embedding_size ..][0..effnet.embedding_size]);
            for (act, 0..) |a, h| @memcpy(r[effnet.embedding_size + 2 * h ..][0..2], a[2 * k ..][0..2]);
            if (m.label != null) @memcpy(r[effnet.embedding_size + 2 * n_heads ..][0..effnet.embedding_size], lab[k * effnet.embedding_size ..][0..effnet.embedding_size]);
            for (&s.embedding, r[0..effnet.embedding_size]) |*e, v| e.* += v;
            for (&s.mean, m.positive, 0..) |*p, c, h| p.* += r[effnet.embedding_size + 2 * h + c];
            if (s.label) |*l| for (l, r[effnet.embedding_size + 2 * n_heads ..][0..effnet.embedding_size]) |*e, v| {
                e.* += v;
            };
        }
        if (dump) |d| try d.rows.appendSlice(gpa, rows[0 .. n * row]);
    }
    const inv = 1 / @as(f32, @floatFromInt(starts.len));
    for (&s.mean) |*p| p.* *= inv;
    for (&s.embedding) |*e| e.* *= inv;
    if (s.label) |*l| for (l) |*e| {
        e.* *= inv;
    };
    return s;
}

// ── the label model's extra output ──────────────────────

const Field = struct { num: u64, wire: u3, start: usize, bytes: []const u8 = &.{} };

const Reader = struct {
    b: []const u8,
    i: usize = 0,

    fn varint(r: *Reader) !u64 {
        var v: u64 = 0;
        var shift: u7 = 0;
        while (true) {
            if (r.i >= r.b.len or shift > 63) return error.BadOnnx;
            const c = r.b[r.i];
            r.i += 1;
            v |= @as(u64, c & 0x7f) << @intCast(shift);
            if (c < 0x80) return v;
            shift += 7;
        }
    }

    fn take(r: *Reader, n: usize) ![]const u8 {
        if (n > r.b.len - r.i) return error.BadOnnx;
        defer r.i += n;
        return r.b[r.i..][0..n];
    }

    fn next(r: *Reader) !?Field {
        if (r.i >= r.b.len) return null;
        const start = r.i;
        const key = try r.varint();
        var f: Field = .{ .num = key >> 3, .wire = @truncate(key & 7), .start = start };
        switch (f.wire) {
            0 => _ = try r.varint(),
            1 => _ = try r.take(8),
            2 => f.bytes = try r.take(@intCast(try r.varint())),
            5 => _ = try r.take(4),
            else => return error.BadOnnx,
        }
        return f;
    }
};

fn putVarint(out: *std.ArrayList(u8), gpa: Allocator, v: u64) !void {
    var x = v;
    while (x >= 0x80) : (x >>= 7) try out.append(gpa, @as(u8, @truncate(x)) | 0x80);
    try out.append(gpa, @truncate(x));
}

/// `model` (ONNX) with the output of its one `op` node also a graph output
/// (ModelProto.graph = 7; GraphProto.node = 1, .output = 12; NodeProto.output
/// = 2, .op_type = 4; ValueInfoProto.name = 1), and that output's name.
pub fn exposeOutput(gpa: Allocator, model: []const u8, op: []const u8) !struct { model: []u8, name: [:0]u8 } {
    var top: Reader = .{ .b = model };
    const graph = while (try top.next()) |f| {
        if (f.num == 7 and f.wire == 2) break f;
    } else return error.BadOnnx;
    var found: ?[]const u8 = null;
    var g: Reader = .{ .b = graph.bytes };
    while (try g.next()) |f| {
        if (f.num != 1 or f.wire != 2) continue;
        var n: Reader = .{ .b = f.bytes };
        var out: ?[]const u8 = null;
        var is_op = false;
        while (try n.next()) |x| {
            if (x.num == 2 and x.wire == 2 and out == null) out = x.bytes;
            if (x.num == 4 and x.wire == 2) is_op = std.mem.eql(u8, x.bytes, op);
        }
        if (!is_op) continue;
        if (found != null) return error.NotOne;
        found = out orelse return error.BadOnnx;
    }
    const name = found orelse return error.NotOne;
    var vi: std.ArrayList(u8) = .empty;
    defer vi.deinit(gpa);
    try vi.append(gpa, 1 << 3 | 2);
    try putVarint(&vi, gpa, name.len);
    try vi.appendSlice(gpa, name);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, model[0..graph.start]);
    try out.append(gpa, 7 << 3 | 2);
    try putVarint(&out, gpa, graph.bytes.len + 1 + varintLen(vi.items.len) + vi.items.len);
    try out.appendSlice(gpa, graph.bytes);
    try out.append(gpa, 12 << 3 | 2);
    try putVarint(&out, gpa, vi.items.len);
    try out.appendSlice(gpa, vi.items);
    try out.appendSlice(gpa, model[top.i..]);
    const owned = try out.toOwnedSlice(gpa);
    errdefer gpa.free(owned);
    return .{ .model = owned, .name = try gpa.dupeSentinel(u8, name, 0) };
}

fn varintLen(v: usize) usize {
    var n: usize = 1;
    var x = v;
    while (x >= 0x80) : (x >>= 7) n += 1;
    return n;
}

test "a node's output added to the graph's outputs" {
    const gpa = std.testing.allocator;
    // ModelProto{ ir_version 7, graph { node { output "y", op_type "Reshape" } }, opset }
    const node = [_]u8{ 0x12, 1, 'y', 0x22, 7 } ++ "Reshape".*;
    const graph = [_]u8{ 0x0a, node.len } ++ node;
    const model = [_]u8{ 0x08, 7, 0x3a, graph.len } ++ graph ++ [_]u8{ 0x42, 2, 0x10, 17 };
    const got = try exposeOutput(gpa, &model, "Reshape");
    defer gpa.free(got.model);
    defer gpa.free(got.name);
    try std.testing.expectEqualStrings("y", got.name);
    const extra = [_]u8{ 0x62, 3, 0x0a, 1, 'y' };
    const want = [_]u8{ 0x08, 7, 0x3a, graph.len + extra.len } ++ graph ++ extra ++ [_]u8{ 0x42, 2, 0x10, 17 };
    try std.testing.expectEqualSlices(u8, &want, got.model);
    try std.testing.expectError(error.NotOne, exposeOutput(gpa, &model, "Conv"));
}
