//! The tensors of a PyTorch checkpoint in torch.save's zip format: a pickled
//! dict of parameter names to tensors stored uncompressed beside the pickle,
//! bare or under "state" or "state_dict" (as PyTorch Lightning saves models).
//! Integer tensors (batch counters) are skipped. The unpickler runs the
//! opcodes torch.save emits and builds values only as far as finding the
//! tensors needs; anything else in the pickle becomes an opaque object.

const std = @import("std");
const store = @import("store.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Dtype = enum { float16, bfloat16, float32 };

pub const Tensor = struct {
    dtype: Dtype,
    shape: []const c_int,
    /// Little-endian elements in C order.
    data: []const u8,
};

pub const Error = error{BadCheckpoint} || Allocator.Error;

pub const Checkpoint = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    file: store.File,
    tensors: std.StringHashMapUnmanaged(Tensor) = .empty,

    /// Reads `path`. A torch hub file name ends in the first 8 hex digits of
    /// the file's SHA-256 (`955717e8-8726e21a.th`); those are checked when present.
    pub fn load(gpa: Allocator, io: Io, path: []const u8) !Checkpoint {
        const f = try store.read(io, gpa, path, .limited(1 << 32));
        checkHash(path, f.bytes) catch |err| {
            f.deinit(gpa);
            return err;
        };
        return fromFile(gpa, f) catch |err| {
            if (err == error.BadCheckpoint) std.log.err("{s}: not a PyTorch checkpoint this reader understands", .{path});
            return err;
        };
    }

    /// Takes ownership of `bytes`.
    pub fn fromOwned(gpa: Allocator, bytes: []align(64) u8) Error!Checkpoint {
        return fromFile(gpa, .{ .bytes = bytes, .owned = true });
    }

    /// Takes ownership of `f`.
    pub fn fromFile(gpa: Allocator, f: store.File) Error!Checkpoint {
        errdefer f.deinit(gpa);
        var c: Checkpoint = .{ .gpa = gpa, .arena = .init(gpa), .file = f };
        errdefer c.arena.deinit();
        try c.parse();
        return c;
    }

    pub fn deinit(c: *Checkpoint) void {
        c.arena.deinit();
        c.file.deinit(c.gpa);
    }

    fn parse(c: *Checkpoint) Error!void {
        const a = c.arena.allocator();
        var files: std.StringHashMapUnmanaged([]const u8) = .empty;
        var pickle: ?[]const u8 = null;
        var prefix: []const u8 = "";
        var it = try ZipIterator.init(c.file.bytes);
        while (try it.next()) |e| {
            try files.put(a, e.name, e.data);
            if (std.mem.endsWith(u8, e.name, "/data.pkl")) {
                pickle = e.data;
                prefix = e.name[0 .. e.name.len - "data.pkl".len];
            }
        }
        var vm: Unpickler = .{ .a = a, .files = &files, .prefix = prefix };
        const root = try vm.run(pickle orelse return error.BadCheckpoint);
        const wrapped = root.get("state") orelse root.get("state_dict");
        const state = (if (wrapped) |w| w.asDict() else root.asDict()) orelse return error.BadCheckpoint;
        for (state.items) |kv| {
            if (kv.k == .str and kv.v == .tensor) try c.tensors.put(a, kv.k.str, kv.v.tensor);
        }
    }
};

fn checkHash(path: []const u8, bytes: []const u8) !void {
    const base = std.fs.path.stem(std.fs.path.basename(path));
    const dash = std.mem.lastIndexOfScalar(u8, base, '-') orelse return;
    const want = base[dash + 1 ..];
    if (want.len != 8) return;
    for (want) |ch| if (!std.ascii.isHex(ch)) return;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const got = std.fmt.bytesToHex(digest[0..4], .lower);
    if (!std.ascii.eqlIgnoreCase(&got, want)) {
        std.log.err("{s}: SHA-256 starts with {s}, not {s}: damaged or incomplete download", .{ path, &got, want });
        return error.BadChecksum;
    }
}

/// Stored (uncompressed) zip entries, with zip64 sizes and offsets.
const ZipIterator = struct {
    bytes: []const u8,
    pos: usize,
    left: u64,

    const Entry = struct { name: []const u8, data: []const u8 };

    fn init(b: []const u8) Error!ZipIterator {
        if (b.len < 22) return error.BadCheckpoint;
        var e = b.len - 22;
        while (int(u32, b, e) catch 0 != 0x06054b50) {
            if (e == 0 or b.len - e > 22 + 0xffff) return error.BadCheckpoint;
            e -= 1;
        }
        var count: u64 = try int(u16, b, e + 10);
        var offset: u64 = try int(u32, b, e + 16);
        if (offset == 0xffffffff or count == 0xffff) {
            if (e < 20 or try int(u32, b, e - 20) != 0x07064b50) return error.BadCheckpoint;
            const z: usize = std.math.cast(usize, try int(u64, b, e - 20 + 8)) orelse return error.BadCheckpoint;
            if (try int(u32, b, z) != 0x06064b50) return error.BadCheckpoint;
            count = try int(u64, b, z + 32);
            offset = try int(u64, b, z + 48);
        }
        return .{ .bytes = b, .pos = std.math.cast(usize, offset) orelse return error.BadCheckpoint, .left = count };
    }

    fn next(it: *ZipIterator) Error!?Entry {
        if (it.left == 0) return null;
        it.left -= 1;
        const b = it.bytes;
        const p = it.pos;
        if (try int(u32, b, p) != 0x02014b50) return error.BadCheckpoint;
        if (try int(u16, b, p + 10) != 0) return error.BadCheckpoint; // compressed
        var size: u64 = try int(u32, b, p + 20);
        const usize32: u32 = try int(u32, b, p + 24);
        var local: u64 = try int(u32, b, p + 42);
        const name_len = try int(u16, b, p + 28);
        const extra_len = try int(u16, b, p + 30);
        const comment_len = try int(u16, b, p + 32);
        const name = try slice(b, p + 46, name_len);
        const extra = try slice(b, p + 46 + name_len, extra_len);
        it.pos = p + 46 + name_len + extra_len + comment_len;

        // Zip64: the 32-bit fields set to all ones are in this extra field, in order.
        var x: usize = 0;
        while (x + 4 <= extra.len) {
            const id = try int(u16, extra, x);
            const len = try int(u16, extra, x + 2);
            if (id == 1) {
                var f = x + 4;
                if (usize32 == 0xffffffff) f += 8;
                if (size == 0xffffffff) {
                    size = try int(u64, extra, f);
                    f += 8;
                }
                if (local == 0xffffffff) local = try int(u64, extra, f);
            }
            x += 4 + len;
        }
        const l = std.math.cast(usize, local) orelse return error.BadCheckpoint;
        if (try int(u32, b, l) != 0x04034b50) return error.BadCheckpoint;
        const start = l + 30 + @as(usize, try int(u16, b, l + 26)) + try int(u16, b, l + 28);
        return .{ .name = name, .data = try slice(b, start, std.math.cast(usize, size) orelse return error.BadCheckpoint) };
    }
};

fn int(comptime T: type, b: []const u8, at: usize) Error!T {
    const s = try slice(b, at, @sizeOf(T));
    return std.mem.readInt(T, s[0..@sizeOf(T)], .little);
}

fn slice(b: []const u8, at: usize, len: usize) Error![]const u8 {
    if (at > b.len or len > b.len - at) return error.BadCheckpoint;
    return b[at..][0..len];
}

const Value = union(enum) {
    mark,
    none,
    boolean: bool,
    int: i64,
    float: f64,
    str: []const u8,
    list: *std.ArrayList(Value),
    tuple: []const Value,
    dict: *std.ArrayList(Pair),
    global: struct { module: []const u8, name: []const u8 },
    pid: *const Value,
    tensor: Tensor,
    object,

    const Pair = struct { k: Value, v: Value };

    fn asDict(v: Value) ?*std.ArrayList(Pair) {
        return if (v == .dict) v.dict else null;
    }

    fn get(v: Value, key: []const u8) ?Value {
        const d = v.asDict() orelse return null;
        for (d.items) |kv| {
            if (kv.k == .str and std.mem.eql(u8, kv.k.str, key)) return kv.v;
        }
        return null;
    }

    fn isGlobal(v: Value, module: []const u8, name: []const u8) bool {
        return v == .global and std.mem.eql(u8, v.global.module, module) and std.mem.eql(u8, v.global.name, name);
    }
};

const Unpickler = struct {
    a: Allocator,
    files: *const std.StringHashMapUnmanaged([]const u8),
    prefix: []const u8,
    stack: std.ArrayList(Value) = .empty,
    memo: std.AutoHashMapUnmanaged(u32, Value) = .empty,
    data: []const u8 = &.{},
    pos: usize = 0,

    fn run(vm: *Unpickler, data: []const u8) Error!Value {
        vm.data = data;
        while (true) {
            const op = (try vm.take(1))[0];
            switch (op) {
                0x80 => _ = try vm.take(1), // PROTO
                0x95 => _ = try vm.take(8), // FRAME
                '.' => return vm.pop(), // STOP
                '(' => try vm.push(.mark),
                'N' => try vm.push(.none),
                0x88 => try vm.push(.{ .boolean = true }),
                0x89 => try vm.push(.{ .boolean = false }),
                'K' => try vm.push(.{ .int = (try vm.take(1))[0] }),
                'M' => try vm.push(.{ .int = try vm.le(u16) }),
                'J' => try vm.push(.{ .int = try vm.le(i32) }),
                0x8a => { // LONG1
                    const n = (try vm.take(1))[0];
                    const b = try vm.take(n);
                    if (n > 8) return error.BadCheckpoint;
                    var x: u64 = 0;
                    for (b, 0..) |byte, i| x |= @as(u64, byte) << @intCast(8 * i);
                    if (n > 0 and n < 8 and b[n - 1] & 0x80 != 0) x |= ~@as(u64, 0) << @intCast(8 * n);
                    try vm.push(.{ .int = @bitCast(x) });
                },
                'G' => try vm.push(.{ .float = @bitCast(std.mem.readInt(u64, (try vm.take(8))[0..8], .big)) }),
                'X' => try vm.push(.{ .str = try vm.take(try vm.le(u32)) }),
                0x8c, 'C' => try vm.push(.{ .str = try vm.take((try vm.take(1))[0]) }),
                'B' => try vm.push(.{ .str = try vm.take(try vm.le(u32)) }),
                ')' => try vm.push(.{ .tuple = &.{} }),
                ']' => {
                    const l = try vm.a.create(std.ArrayList(Value));
                    l.* = .empty;
                    try vm.push(.{ .list = l });
                },
                '}' => {
                    const d = try vm.a.create(std.ArrayList(Value.Pair));
                    d.* = .empty;
                    try vm.push(.{ .dict = d });
                },
                't' => try vm.push(.{ .tuple = try vm.a.dupe(Value, try vm.popMark()) }),
                0x85, 0x86, 0x87 => {
                    const n = op - 0x84;
                    if (vm.stack.items.len < n) return error.BadCheckpoint;
                    const t = try vm.a.dupe(Value, vm.stack.items[vm.stack.items.len - n ..]);
                    vm.stack.items.len -= n;
                    try vm.push(.{ .tuple = t });
                },
                'q' => try vm.memo.put(vm.a, (try vm.take(1))[0], try vm.top()),
                'r' => try vm.memo.put(vm.a, try vm.le(u32), try vm.top()),
                0x94 => try vm.memo.put(vm.a, vm.memo.count(), try vm.top()), // MEMOIZE
                'h' => try vm.push(vm.memo.get((try vm.take(1))[0]) orelse return error.BadCheckpoint),
                'j' => try vm.push(vm.memo.get(try vm.le(u32)) orelse return error.BadCheckpoint),
                'c' => {
                    const module = try vm.line();
                    try vm.push(.{ .global = .{ .module = module, .name = try vm.line() } });
                },
                0x93 => { // STACK_GLOBAL
                    const name = try vm.pop();
                    const module = try vm.pop();
                    if (name != .str or module != .str) return error.BadCheckpoint;
                    try vm.push(.{ .global = .{ .module = module.str, .name = name.str } });
                },
                'Q' => { // BINPERSID
                    const p = try vm.a.create(Value);
                    p.* = try vm.pop();
                    try vm.push(.{ .pid = p });
                },
                'a' => {
                    const v = try vm.pop();
                    const l = try vm.top();
                    if (l == .list) try l.list.append(vm.a, v);
                },
                'e' => {
                    const items = try vm.popMark();
                    const l = try vm.top();
                    if (l == .list) try l.list.appendSlice(vm.a, items);
                },
                's' => {
                    const v = try vm.pop();
                    const k = try vm.pop();
                    const d = try vm.top();
                    if (d == .dict) try d.dict.append(vm.a, .{ .k = k, .v = v });
                },
                'u' => {
                    const items = try vm.popMark();
                    if (items.len % 2 != 0) return error.BadCheckpoint;
                    const d = try vm.top();
                    if (d == .dict) {
                        var i: usize = 0;
                        while (i < items.len) : (i += 2) try d.dict.append(vm.a, .{ .k = items[i], .v = items[i + 1] });
                    }
                },
                'R' => {
                    const args = try vm.pop();
                    const f = try vm.pop();
                    try vm.push(try vm.reduce(f, args));
                },
                0x81 => { // NEWOBJ
                    _ = try vm.pop();
                    _ = try vm.pop();
                    try vm.push(.object);
                },
                'b' => _ = try vm.pop(), // BUILD: the object's state is not needed
                else => {
                    std.log.err("checkpoint pickle: unsupported opcode 0x{x} at byte {d}", .{ op, vm.pos - 1 });
                    return error.BadCheckpoint;
                },
            }
        }
    }

    fn reduce(vm: *Unpickler, f: Value, args: Value) Error!Value {
        if (f.isGlobal("collections", "OrderedDict")) {
            const d = try vm.a.create(std.ArrayList(Value.Pair));
            d.* = .empty;
            return .{ .dict = d };
        }
        if (!f.isGlobal("torch._utils", "_rebuild_tensor_v2")) return .object;

        // (storage, offset, size, stride, requires_grad, hooks); storage is the
        // persistent id ('storage', torch.<Type>Storage, key, device, numel).
        if (args != .tuple or args.tuple.len < 4 or args.tuple[0] != .pid) return error.BadCheckpoint;
        const pid = args.tuple[0].pid.*;
        if (pid != .tuple or pid.tuple.len < 5 or pid.tuple[1] != .global or pid.tuple[2] != .str) return error.BadCheckpoint;
        const storage = pid.tuple[1].global.name;
        const dtype: Dtype, const width: usize = if (std.mem.eql(u8, storage, "HalfStorage"))
            .{ .float16, 2 }
        else if (std.mem.eql(u8, storage, "BFloat16Storage"))
            .{ .bfloat16, 2 }
        else if (std.mem.eql(u8, storage, "FloatStorage"))
            .{ .float32, 4 }
        else if (std.mem.eql(u8, storage, "LongStorage"))
            return .object
        else {
            std.log.err("checkpoint: unsupported tensor storage {s}", .{storage});
            return error.BadCheckpoint;
        };
        const offset = try vm.count(args.tuple[1]);
        const size = args.tuple[2];
        const stride = args.tuple[3];
        if (size != .tuple or stride != .tuple or size.tuple.len != stride.tuple.len) return error.BadCheckpoint;
        const shape = try vm.a.alloc(c_int, size.tuple.len);
        var numel: usize = 1;
        var i = shape.len;
        while (i > 0) {
            i -= 1;
            const n = try vm.count(size.tuple[i]);
            if (n > 0 and try vm.count(stride.tuple[i]) != numel) return error.BadCheckpoint; // not C order
            shape[i] = std.math.cast(c_int, n) orelse return error.BadCheckpoint;
            numel *= n;
        }
        const name = try std.mem.concat(vm.a, u8, &.{ vm.prefix, "data/", pid.tuple[2].str });
        const file = vm.files.get(name) orelse return error.BadCheckpoint;
        return .{ .tensor = .{ .dtype = dtype, .shape = shape, .data = try slice(file, offset * width, numel * width) } };
    }

    fn count(_: *Unpickler, v: Value) Error!usize {
        if (v != .int or v.int < 0) return error.BadCheckpoint;
        return @intCast(v.int);
    }

    fn take(vm: *Unpickler, n: usize) Error![]const u8 {
        const s = try slice(vm.data, vm.pos, n);
        vm.pos += n;
        return s;
    }

    fn le(vm: *Unpickler, comptime T: type) Error!T {
        return std.mem.readInt(T, (try vm.take(@sizeOf(T)))[0..@sizeOf(T)], .little);
    }

    fn line(vm: *Unpickler) Error![]const u8 {
        const rest = vm.data[vm.pos..];
        const n = std.mem.indexOfScalar(u8, rest, '\n') orelse return error.BadCheckpoint;
        vm.pos += n + 1;
        return rest[0..n];
    }

    fn push(vm: *Unpickler, v: Value) Error!void {
        try vm.stack.append(vm.a, v);
    }

    fn pop(vm: *Unpickler) Error!Value {
        return vm.stack.pop() orelse error.BadCheckpoint;
    }

    fn top(vm: *Unpickler) Error!Value {
        if (vm.stack.items.len == 0) return error.BadCheckpoint;
        return vm.stack.items[vm.stack.items.len - 1];
    }

    /// The values above the topmost mark, which is removed with them; valid
    /// until the next push.
    fn popMark(vm: *Unpickler) Error![]const Value {
        var i = vm.stack.items.len;
        while (i > 0) {
            i -= 1;
            if (vm.stack.items[i] == .mark) {
                const items = vm.stack.items[i + 1 ..];
                vm.stack.items.len = i;
                return items;
            }
        }
        return error.BadCheckpoint;
    }
};

test "reads a torch.save checkpoint" {
    const gpa = std.testing.allocator;
    const file = @embedFile("testdata/tiny.th");
    const bytes = try gpa.alignedAlloc(u8, .@"64", file.len);
    @memcpy(bytes, file);
    var c = try Checkpoint.fromOwned(gpa, bytes);
    defer c.deinit();
    try std.testing.expectEqual(@as(u32, 2), c.tensors.count());

    const w = c.tensors.get("enc.weight").?;
    try std.testing.expectEqual(Dtype.float16, w.dtype);
    try std.testing.expectEqualSlices(c_int, &.{ 2, 3 }, w.shape);
    for (0..6) |i| {
        const h: f16 = @bitCast(std.mem.readInt(u16, w.data[2 * i ..][0..2], .little));
        try std.testing.expectEqual(@as(f16, @floatFromInt(i)) / 4, h);
    }

    const b = c.tensors.get("enc.bias").?;
    try std.testing.expectEqual(Dtype.float32, b.dtype);
    try std.testing.expectEqualSlices(c_int, &.{4}, b.shape);
    for ([_]f32{ -1.5, 2.25, 1e6, -3e-5 }, 0..) |want, i| {
        try std.testing.expectEqual(want, @as(f32, @bitCast(std.mem.readInt(u32, b.data[4 * i ..][0..4], .little))));
    }
}

test "rejects what is not a checkpoint" {
    const gpa = std.testing.allocator;
    const bytes = try gpa.alignedAlloc(u8, .@"64", 100);
    @memset(bytes, 7);
    try std.testing.expectError(error.BadCheckpoint, Checkpoint.fromOwned(gpa, bytes));
}
