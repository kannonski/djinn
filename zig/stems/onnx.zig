//! Just enough ONNX to run EffNet-Discogs and its heads on MLX: the graph's
//! nodes and float initializers, read from the protobuf wire format, and an
//! interpreter for the operators they use. Four-dimensional values are kept
//! channels-last (MLX's layout), so a convolution's weights are turned from
//! (O, I, kh, kw) to (O, kh, kw, I) when loaded.

const std = @import("std");
const mlx = @import("mlx.zig");
const store = @import("store.zig");
const Allocator = std.mem.Allocator;
const Array = mlx.Array;
const Ctx = mlx.Ctx;

/// Pad and Reshape are only read: `lower` makes them a Conv's pads and a
/// Flatten.
pub const Op = enum { Conv, Sigmoid, Mul, Add, GlobalAveragePool, Unsqueeze, Flatten, Gemm, Identity, MatMul, Relu, Softmax, Pad, Reshape };

pub const Node = struct {
    op: Op,
    in: []const []const u8,
    out: []const []const u8,
    strides: [2]c_int = .{ 1, 1 },
    pads: [4]c_int = @splat(0),
    dilations: [2]c_int = .{ 1, 1 },
    group: c_int = 1,
    /// Flatten, Softmax.
    axis: i64 = -1,
    axes: [4]i64 = undefined,
    n_axes: usize = 0,
    trans_b: bool = false,
    alpha: f32 = 1,
    beta: f32 = 1,
};

/// A tensor as stored: its shape and little-endian bytes, which may point
/// into the file; f32, or i64 for a Pad's pads, an Unsqueeze's axes, a
/// Reshape's shape.
pub const Tensor = struct { dims: []const i64, data: []const u8, int64: bool = false };

pub const Graph = struct {
    arena: std.heap.ArenaAllocator,
    nodes: []Node,
    /// The weights, on the GPU, convolutions' in MLX's layout and Gemm's
    /// transposed when it asks for it.
    weights: std.StringHashMapUnmanaged(Array) = .empty,
    input: []const u8,
    outputs: []const []const u8,

    /// Reads `path`; the weights are owned by `ctx`.
    pub fn load(gpa: Allocator, io: std.Io, path: []const u8, ctx: *Ctx) !Graph {
        const f = try store.read(io, gpa, path, .limited(1 << 30));
        defer f.deinit(gpa);
        return parse(gpa, f.bytes, ctx) catch |err| {
            if (err == error.BadOnnx) std.log.err("{s}: not an ONNX graph this reader understands", .{path});
            return err;
        };
    }

    pub fn deinit(g: *Graph) void {
        g.arena.deinit();
    }

    pub fn parse(gpa: Allocator, bytes: []const u8, ctx: *Ctx) !Graph {
        var g: Graph = .{ .arena = .init(gpa), .nodes = &.{}, .input = "", .outputs = &.{} };
        errdefer g.arena.deinit();
        const a = g.arena.allocator();
        var graph: ?[]const u8 = null;
        var top: Reader = .{ .b = bytes };
        while (try top.next()) |f| if (f.num == 7) {
            graph = f.bytes;
        };
        var nodes: std.ArrayList(Node) = .empty;
        var inits: std.StringHashMapUnmanaged(Tensor) = .empty;
        var consts: std.StringHashMapUnmanaged(Tensor) = .empty;
        var inputs: std.ArrayList([]const u8) = .empty;
        var outputs: std.ArrayList([]const u8) = .empty;
        var r: Reader = .{ .b = graph orelse return error.BadOnnx };
        while (try r.next()) |f| switch (f.num) {
            1 => try nodes.append(a, try parseNode(a, f.bytes)),
            5 => {
                const t = try parseTensor(a, f.bytes);
                try (if (t.tensor.int64) &consts else &inits).put(a, t.name, t.tensor);
            },
            11 => try inputs.append(a, try valueName(a, f.bytes)),
            12 => try outputs.append(a, try valueName(a, f.bytes)),
            else => {},
        };
        g.nodes = try lower(a, nodes.items, &consts);
        g.outputs = outputs.items;
        for (inputs.items) |name| if (!inits.contains(name) and !consts.contains(name)) {
            g.input = name;
            break;
        };
        if (g.input.len == 0) return error.BadOnnx;

        // How each initializer is used decides its layout.
        var conv_w: std.StringHashMapUnmanaged(void) = .empty;
        var gemm_t: std.StringHashMapUnmanaged(void) = .empty;
        for (g.nodes) |n| {
            if (n.op == .Conv and n.in.len > 1) try conv_w.put(a, n.in[1], {});
            if (n.op == .Gemm and n.trans_b and n.in.len > 1) try gemm_t.put(a, n.in[1], {});
        }
        var it = inits.iterator();
        while (it.next()) |e| {
            const t = e.value_ptr.*;
            var shape: [8]c_int = undefined;
            if (t.dims.len > shape.len) return error.BadOnnx;
            for (shape[0..t.dims.len], t.dims) |*s, d| s.* = std.math.cast(c_int, d) orelse return error.BadOnnx;
            var x = try ctx.fromBytes(.float32, t.data, shape[0..t.dims.len]);
            if (conv_w.contains(e.key_ptr.*)) {
                if (t.dims.len != 4) return error.BadOnnx;
                x = try ctx.contiguous(try ctx.transpose(x, &.{ 0, 2, 3, 1 }));
            } else if (gemm_t.contains(e.key_ptr.*)) {
                if (t.dims.len != 2) return error.BadOnnx;
                x = try ctx.contiguous(try ctx.transpose(x, &.{ 1, 0 }));
            }
            try g.weights.put(a, e.key_ptr.*, x);
        }
        return g;
    }

    /// The value the first `op` node makes, if there is one.
    pub fn outputOf(g: *const Graph, op: Op) ?[]const u8 {
        for (g.nodes) |n| if (n.op == op and n.out.len == 1) return n.out[0];
        return null;
    }

    /// Runs the graph on `x` (its one input) and puts the values named
    /// `want` in `out`, owned by `ctx`, unevaluated.
    pub fn run(g: *const Graph, ctx: *Ctx, gpa: Allocator, x: Array, want: []const []const u8, out: []Array) !void {
        var vals: std.StringHashMapUnmanaged(Array) = .empty;
        defer vals.deinit(gpa);
        try vals.put(gpa, g.input, x);
        for (g.nodes) |n| {
            var in: [3]Array = undefined;
            for (n.in, 0..) |name, k| {
                if (k == in.len) return error.BadOnnx;
                in[k] = vals.get(name) orelse g.weights.get(name) orelse {
                    std.log.err("onnx: {s} needs {s}, unknown", .{ @tagName(n.op), name });
                    return error.BadOnnx;
                };
            }
            const y = try apply(ctx, n, in[0..n.in.len]);
            if (n.out.len != 1) return error.BadOnnx;
            try vals.put(gpa, n.out[0], y);
        }
        for (want, out) |name, *o| o.* = vals.get(name) orelse return error.BadOnnx;
    }
};

/// TensorFlow's exports (Essentia's bs64 models) as the others are: a
/// constant zero Pad before a Conv becomes its pads, an Unsqueeze's axes
/// input its attribute, a Reshape to (B, C) a Flatten.
fn lower(a: Allocator, nodes: []Node, consts: *const std.StringHashMapUnmanaged(Tensor)) ![]Node {
    const Padded = struct { from: []const u8, pads: [4]c_int };
    var padded: std.StringHashMapUnmanaged(Padded) = .empty;
    var out: std.ArrayList(Node) = .empty;
    for (nodes) |node| {
        var n = node;
        switch (n.op) {
            .Pad => {
                if (n.in.len != 2 or n.out.len != 1) return error.BadOnnx;
                const p = try constInts(consts, n.in[1]);
                // (N, C, H, W) begins, then ends: only H and W padded.
                if (p.len != 8 or p[0] != 0 or p[1] != 0 or p[4] != 0 or p[5] != 0) return error.BadOnnx;
                try padded.put(a, n.out[0], .{ .from = n.in[0], .pads = .{ @intCast(p[2]), @intCast(p[3]), @intCast(p[6]), @intCast(p[7]) } });
                continue;
            },
            .Conv => if (padded.get(n.in[0])) |p| {
                const in = try a.dupe([]const u8, n.in);
                in[0] = p.from;
                n.in = in;
                for (&n.pads, p.pads) |*x, y| x.* += y;
            },
            .Unsqueeze => if (n.in.len == 2) {
                const axes = try constInts(consts, n.in[1]);
                if (axes.len > n.axes.len) return error.BadOnnx;
                @memcpy(n.axes[0..axes.len], axes);
                n.n_axes = axes.len;
                n.in = n.in[0..1];
            },
            .Reshape => {
                const shape = if (n.in.len == 2) try constInts(consts, n.in[1]) else return error.BadOnnx;
                if (shape.len != 2 or shape[1] <= 0) return error.BadOnnx;
                n.op = .Flatten;
                n.axis = 1;
                n.in = n.in[0..1];
            },
            else => {},
        }
        // A padded value read by anything but a Conv would lose its padding.
        for (n.in) |name| if (padded.contains(name)) return error.BadOnnx;
        try out.append(a, n);
    }
    return out.items;
}

fn constInts(consts: *const std.StringHashMapUnmanaged(Tensor), name: []const u8) ![]align(1) const i64 {
    const t = consts.get(name) orelse return error.BadOnnx;
    return std.mem.bytesAsSlice(i64, t.data);
}

fn apply(ctx: *Ctx, n: Node, in: []const Array) !Array {
    const need: usize = switch (n.op) {
        .Mul, .Add, .MatMul => 2,
        .Conv, .Gemm => 2,
        else => 1,
    };
    if (in.len < need) return error.BadOnnx;
    return switch (n.op) {
        .Pad, .Reshape => error.BadOnnx,
        .Identity => in[0],
        .Sigmoid => ctx.sigmoid(in[0]),
        .Mul => ctx.mul(in[0], in[1]),
        .Add => ctx.add(in[0], in[1]),
        .Relu => ctx.maximum(in[0], try ctx.scalar(0)),
        .Softmax => ctx.softmax(in[0], @intCast(n.axis)),
        .MatMul => ctx.matmul(in[0], in[1]),
        .GlobalAveragePool => blk: {
            if (mlx.shape(in[0]).len != 4) return error.BadOnnx;
            break :blk ctx.mean(in[0], &.{ 1, 2 });
        },
        .Flatten => blk: {
            const s = mlx.shape(in[0]);
            // Channels-last flattens as channels-first only when nothing else is left.
            if (n.axis != 1 or (s.len == 4 and (s[1] != 1 or s[2] != 1))) return error.BadOnnx;
            break :blk ctx.reshape(in[0], &.{ s[0], -1 });
        },
        .Unsqueeze => blk: {
            const s = mlx.shape(in[0]);
            // (B, H, W) → (B, 1, H, W) channels-first is (B, H, W, 1) channels-last.
            if (n.n_axes != 1 or n.axes[0] != 1 or s.len != 3) return error.BadOnnx;
            break :blk ctx.reshape(in[0], &.{ s[0], s[1], s[2], 1 });
        },
        .Conv => blk: {
            if (n.pads[0] != n.pads[2] or n.pads[1] != n.pads[3]) return error.BadOnnx;
            var y = try ctx.conv2dGroups(in[0], in[1], n.strides, .{ n.pads[0], n.pads[1] }, n.dilations, n.group);
            if (in.len > 2) y = try ctx.add(y, in[2]);
            break :blk y;
        },
        .Gemm => blk: {
            var y = try ctx.matmul(in[0], in[1]);
            if (n.alpha != 1) y = try ctx.mul(y, try ctx.scalar(n.alpha));
            if (in.len > 2) y = try ctx.add(y, if (n.beta != 1) try ctx.mul(in[2], try ctx.scalar(n.beta)) else in[2]);
            break :blk y;
        },
    };
}

// ── protobuf ────────────────────────────────────────────

const Field = struct { num: u32, wire: u3, int: u64 = 0, bytes: []const u8 = &.{} };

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
        const key = try r.varint();
        var f: Field = .{ .num = @intCast(key >> 3), .wire = @intCast(key & 7) };
        switch (f.wire) {
            0 => f.int = try r.varint(),
            1 => f.int = std.mem.readInt(u64, (try r.take(8))[0..8], .little),
            2 => f.bytes = try r.take(@intCast(try r.varint())),
            5 => f.int = std.mem.readInt(u32, (try r.take(4))[0..4], .little),
            else => return error.BadOnnx,
        }
        return f;
    }
};

/// A repeated int64 field, packed or not, appended to `out`.
fn ints(a: Allocator, out: *std.ArrayList(i64), f: Field) !void {
    if (f.wire == 0) return out.append(a, @bitCast(f.int));
    var r: Reader = .{ .b = f.bytes };
    while (r.i < r.b.len) try out.append(a, @bitCast(try r.varint()));
}

fn parseNode(a: Allocator, b: []const u8) !Node {
    var in: std.ArrayList([]const u8) = .empty;
    var out: std.ArrayList([]const u8) = .empty;
    var op: ?Op = null;
    var n: Node = .{ .op = .Identity, .in = &.{}, .out = &.{} };
    var r: Reader = .{ .b = b };
    var attrs: std.ArrayList([]const u8) = .empty;
    while (try r.next()) |f| switch (f.num) {
        1 => try in.append(a, try a.dupe(u8, f.bytes)),
        2 => try out.append(a, try a.dupe(u8, f.bytes)),
        4 => op = std.meta.stringToEnum(Op, f.bytes) orelse {
            std.log.err("onnx: no {s} here", .{f.bytes});
            return error.BadOnnx;
        },
        5 => try attrs.append(a, f.bytes),
        else => {},
    };
    n.op = op orelse return error.BadOnnx;
    n.in = in.items;
    n.out = out.items;
    for (attrs.items) |ab| {
        var name: []const u8 = "";
        var list: std.ArrayList(i64) = .empty;
        var int: ?i64 = null;
        var float: ?f32 = null;
        var ar: Reader = .{ .b = ab };
        while (try ar.next()) |f| switch (f.num) {
            1 => name = f.bytes,
            2 => float = @bitCast(@as(u32, @truncate(f.int))),
            3 => int = @bitCast(f.int),
            8 => try ints(a, &list, f),
            else => {},
        };
        const eq = std.mem.eql;
        if (eq(u8, name, "strides")) {
            if (list.items.len != 2) return error.BadOnnx;
            for (&n.strides, list.items) |*s, v| s.* = @intCast(v);
        } else if (eq(u8, name, "dilations")) {
            if (list.items.len != 2) return error.BadOnnx;
            for (&n.dilations, list.items) |*s, v| s.* = @intCast(v);
        } else if (eq(u8, name, "pads")) {
            if (list.items.len != 4) return error.BadOnnx;
            for (&n.pads, list.items) |*s, v| s.* = @intCast(v);
        } else if (eq(u8, name, "group")) {
            n.group = @intCast(int orelse return error.BadOnnx);
        } else if (eq(u8, name, "axis")) {
            n.axis = int orelse return error.BadOnnx;
        } else if (eq(u8, name, "axes")) {
            if (list.items.len > n.axes.len) return error.BadOnnx;
            @memcpy(n.axes[0..list.items.len], list.items);
            n.n_axes = list.items.len;
        } else if (eq(u8, name, "transB")) {
            n.trans_b = (int orelse 0) != 0;
        } else if (eq(u8, name, "transA")) {
            if ((int orelse 0) != 0) return error.BadOnnx;
        } else if (eq(u8, name, "alpha")) {
            n.alpha = float orelse return error.BadOnnx;
        } else if (eq(u8, name, "beta")) {
            n.beta = float orelse return error.BadOnnx;
        } else if (eq(u8, name, "mode")) {
            // A Pad's: zeros only.
            var s: []const u8 = "";
            var sr: Reader = .{ .b = ab };
            while (try sr.next()) |f| if (f.num == 4) {
                s = f.bytes;
            };
            if (!eq(u8, s, "constant")) return error.BadOnnx;
        } else if (eq(u8, name, "auto_pad")) {
            // NOTSET only: the pads are spelled out.
            var s: []const u8 = "";
            var sr: Reader = .{ .b = ab };
            while (try sr.next()) |f| if (f.num == 4) {
                s = f.bytes;
            };
            if (s.len > 0 and !eq(u8, s, "NOTSET")) return error.BadOnnx;
        }
    }
    if (n.op == .Flatten and n.axis == -1) n.axis = 1;
    return n;
}

const Named = struct { name: []const u8, tensor: Tensor };

fn parseTensor(a: Allocator, b: []const u8) !Named {
    var dims: std.ArrayList(i64) = .empty;
    var dtype: u64 = 1;
    var name: []const u8 = "";
    var raw: ?[]const u8 = null;
    var floats: std.ArrayList(u8) = .empty;
    var r: Reader = .{ .b = b };
    while (try r.next()) |f| switch (f.num) {
        1 => try ints(a, &dims, f),
        2 => dtype = f.int,
        8 => name = try a.dupe(u8, f.bytes),
        9 => raw = f.bytes,
        4 => if (f.wire == 2) try floats.appendSlice(a, f.bytes) else {
            var v: [4]u8 = undefined;
            std.mem.writeInt(u32, &v, @truncate(f.int), .little);
            try floats.appendSlice(a, &v);
        },
        else => {},
    };
    // float32, or int64 (raw only).
    if (dtype != 1 and !(dtype == 7 and raw != null)) {
        std.log.err("onnx: {s} is neither float32 nor int64", .{name});
        return error.BadOnnx;
    }
    const data = raw orelse floats.items;
    var count: i64 = 1;
    for (dims.items) |d| count *= d;
    if (count * @as(i64, if (dtype == 7) 8 else 4) != data.len) return error.BadOnnx;
    return .{ .name = name, .tensor = .{ .dims = dims.items, .data = data, .int64 = dtype == 7 } };
}

fn valueName(a: Allocator, b: []const u8) ![]const u8 {
    var r: Reader = .{ .b = b };
    while (try r.next()) |f| if (f.num == 1) return a.dupe(u8, f.bytes);
    return error.BadOnnx;
}

test "a node's operator, names and attributes from the wire format" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    // Conv(x, w) → y with group 4 and pads [1,1,1,1], packed.
    const bytes = [_]u8{ 0x0a, 1, 'x', 0x0a, 1, 'w', 0x12, 1, 'y', 0x22, 4, 'C', 'o', 'n', 'v' } ++
        [_]u8{ 0x2a, 9, 0x0a, 5, 'g', 'r', 'o', 'u', 'p', 0x18, 4 } ++
        [_]u8{ 0x2a, 12, 0x0a, 4, 'p', 'a', 'd', 's', 0x42, 4, 1, 1, 1, 1 };
    const n = try parseNode(arena.allocator(), &bytes);
    try std.testing.expectEqual(Op.Conv, n.op);
    try std.testing.expectEqual(@as(usize, 2), n.in.len);
    try std.testing.expectEqualStrings("y", n.out[0]);
    try std.testing.expectEqual(@as(c_int, 4), n.group);
    try std.testing.expectEqualSlices(c_int, &.{ 1, 1, 1, 1 }, &n.pads);
}

test "a Pad becomes its Conv's pads, an Unsqueeze's axes input its attribute, a Reshape a Flatten" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var consts: std.StringHashMapUnmanaged(Tensor) = .empty;
    const pads = [8]i64{ 0, 0, 2, 1, 0, 0, 2, 1 };
    const axes = [1]i64{1};
    const shape = [2]i64{ -1, 1280 };
    try consts.put(a, "p", .{ .dims = &.{8}, .data = std.mem.asBytes(&pads), .int64 = true });
    try consts.put(a, "ax", .{ .dims = &.{1}, .data = std.mem.asBytes(&axes), .int64 = true });
    try consts.put(a, "sh", .{ .dims = &.{2}, .data = std.mem.asBytes(&shape), .int64 = true });
    var nodes = [_]Node{
        .{ .op = .Unsqueeze, .in = &.{ "mel", "ax" }, .out = &.{"u"} },
        .{ .op = .Pad, .in = &.{ "u", "p" }, .out = &.{"up"} },
        .{ .op = .Conv, .in = &.{ "up", "w" }, .out = &.{"c"} },
        .{ .op = .GlobalAveragePool, .in = &.{"c"}, .out = &.{"m"} },
        .{ .op = .Reshape, .in = &.{ "m", "sh" }, .out = &.{"e"} },
    };
    const out = try lower(a, &nodes, &consts);
    try std.testing.expectEqual(@as(usize, 4), out.len);
    try std.testing.expectEqual(@as(usize, 1), out[0].in.len);
    try std.testing.expectEqualSlices(i64, &.{1}, out[0].axes[0..out[0].n_axes]);
    try std.testing.expectEqualStrings("u", out[1].in[0]);
    try std.testing.expectEqualSlices(c_int, &.{ 2, 1, 2, 1 }, &out[1].pads);
    try std.testing.expectEqual(Op.Flatten, out[3].op);
    try std.testing.expectEqual(@as(i64, 1), out[3].axis);
    // A padded value read other than by a Conv.
    var bad = [_]Node{ nodes[1], .{ .op = .Relu, .in = &.{"up"}, .out = &.{"r"} } };
    try std.testing.expectError(error.BadOnnx, lower(a, &bad, &consts));
}

test "a float tensor's dims and raw bytes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const v = std.mem.toBytes([2]f32{ 1.5, -2 });
    const t = try parseTensor(arena.allocator(), &([_]u8{ 0x0a, 2, 2, 1, 0x10, 1, 0x42, 1, 'w', 0x4a, 8 } ++ v));
    try std.testing.expectEqualStrings("w", t.name);
    try std.testing.expectEqualSlices(i64, &.{ 2, 1 }, t.tensor.dims);
    try std.testing.expectEqual(@as(f32, -2), std.mem.bytesAsSlice(f32, t.tensor.data)[1]);
}
