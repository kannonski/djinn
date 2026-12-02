//! The tensors of a .safetensors file (Hugging Face): a little-endian u64
//! header length, a JSON header mapping each name to its dtype, shape and
//! byte range, then the data. Read into a `torch.Checkpoint` so the loaders
//! work on either format.

const std = @import("std");
const torch = @import("torch.zig");
const store = @import("store.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub fn load(gpa: Allocator, io: Io, path: []const u8) !torch.Checkpoint {
    return fromFile(gpa, try store.read(io, gpa, path, .limited(1 << 32))) catch |err| {
        if (err == error.BadCheckpoint) std.log.err("{s}: not a safetensors file this reader understands", .{path});
        return err;
    };
}

/// Takes ownership of `bytes`.
pub fn fromOwned(gpa: Allocator, bytes: []align(64) u8) torch.Error!torch.Checkpoint {
    return fromFile(gpa, .{ .bytes = bytes, .owned = true });
}

/// Takes ownership of `f`.
pub fn fromFile(gpa: Allocator, f: store.File) torch.Error!torch.Checkpoint {
    errdefer f.deinit(gpa);
    const bytes = f.bytes;
    var c: torch.Checkpoint = .{ .gpa = gpa, .arena = .init(gpa), .file = f };
    errdefer c.arena.deinit();
    const a = c.arena.allocator();
    if (bytes.len < 8) return error.BadCheckpoint;
    const n = std.mem.readInt(u64, bytes[0..8], .little);
    if (n > bytes.len - 8) return error.BadCheckpoint;
    const data = bytes[8 + n ..];
    const header = std.json.parseFromSliceLeaky(std.json.Value, a, bytes[8..][0..n], .{}) catch return error.BadCheckpoint;
    if (header != .object) return error.BadCheckpoint;
    var it = header.object.iterator();
    while (it.next()) |e| {
        if (std.mem.eql(u8, e.key_ptr.*, "__metadata__")) continue;
        const t = e.value_ptr.*;
        if (t != .object) return error.BadCheckpoint;
        const dtype: torch.Dtype = blk: {
            const s = (t.object.get("dtype") orelse return error.BadCheckpoint);
            if (s != .string) return error.BadCheckpoint;
            if (std.mem.eql(u8, s.string, "F32")) break :blk .float32;
            if (std.mem.eql(u8, s.string, "F16")) break :blk .float16;
            if (std.mem.eql(u8, s.string, "BF16")) break :blk .bfloat16;
            continue;
        };
        const sh = t.object.get("shape") orelse return error.BadCheckpoint;
        const off = t.object.get("data_offsets") orelse return error.BadCheckpoint;
        if (sh != .array or off != .array or off.array.items.len != 2) return error.BadCheckpoint;
        const shape = try a.alloc(c_int, sh.array.items.len);
        for (shape, sh.array.items) |*d, v| d.* = std.math.cast(c_int, int(v) orelse return error.BadCheckpoint) orelse return error.BadCheckpoint;
        const lo = int(off.array.items[0]) orelse return error.BadCheckpoint;
        const hi = int(off.array.items[1]) orelse return error.BadCheckpoint;
        if (lo > hi or hi > data.len) return error.BadCheckpoint;
        try c.tensors.put(a, e.key_ptr.*, .{ .dtype = dtype, .shape = shape, .data = data[lo..hi] });
    }
    return c;
}

fn int(v: std.json.Value) ?usize {
    return if (v == .integer) std.math.cast(usize, v.integer) else null;
}

test "a tensor's name, shape and bytes" {
    const gpa = std.testing.allocator;
    const header = "{\"__metadata__\":{\"format\":\"pt\"},\"w\":{\"dtype\":\"F32\",\"shape\":[2,1],\"data_offsets\":[0,8]}}";
    const bytes = try gpa.alignedAlloc(u8, .@"64", 8 + header.len + 8);
    std.mem.writeInt(u64, bytes[0..8], header.len, .little);
    @memcpy(bytes[8..][0..header.len], header);
    @memcpy(bytes[8 + header.len ..], std.mem.sliceAsBytes(&[2]f32{ 1.5, -2 }));
    var c = try fromOwned(gpa, bytes);
    defer c.deinit();
    const t = c.tensors.get("w").?;
    try std.testing.expectEqualSlices(c_int, &.{ 2, 1 }, t.shape);
    try std.testing.expectEqual(@as(f32, -2), std.mem.bytesAsSlice(f32, t.data)[1]);
}
