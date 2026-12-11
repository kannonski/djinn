//! The transitions made in Settings, kept as the page sends them in
//! `transitions.json` beside the other settings: each a name, a length in
//! bars, EQ or stems, one ramp per control of each deck and an effect (its
//! beats: none, the deck's own), with points in bars from its start. An armed plan of kind `custom` takes one
//! as a `plan.Shape`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const plan = @import("plan.zig");
const fx = @import("fx.zig");

pub const file = "transitions.json";
/// The most the page may keep.
pub const max_bytes = 256 * 1024;

/// Start and end, in bars; level there, 0-1.
const Ramp = [4]f32;

const Lanes = struct {
    gain: ?Ramp = null,
    low: ?Ramp = null,
    mid: ?Ramp = null,
    high: ?Ramp = null,
    drums: ?Ramp = null,
    bass: ?Ramp = null,
    vocals: ?Ramp = null,
    other: ?Ramp = null,
};

const Effect = struct { kind: []const u8, s: f32, e: f32, amount: f32, beats: f32 = 0 };

pub const Transition = struct {
    id: []const u8,
    name: []const u8 = "",
    bars: f32,
    stems: bool = false,
    /// The outgoing deck's, then the incoming one's.
    a: Lanes = .{},
    b: Lanes = .{},
    fx: struct { a: ?Effect = null, b: ?Effect = null } = .{},
};

pub fn parse(a: Allocator, json: []const u8) ![]Transition {
    return std.json.parseFromSliceLeaky([]Transition, a, json, .{ .ignore_unknown_fields = true });
}

/// Transition `id` of those in `json` as a plan's shape; null if none.
pub fn find(a: Allocator, json: []const u8, id: []const u8) !?plan.Shape {
    for (try parse(a, json)) |t| if (std.mem.eql(u8, t.id, id)) return shapeOf(t);
    return null;
}

pub fn shapeOf(t: Transition) plan.Shape {
    var sh: plan.Shape = .{ .stems = t.stems };
    const n = if (t.bars > 0) t.bars else 1;
    const at = struct {
        fn f(x: f32, len: f32) f32 {
            return std.math.clamp(x / len, 0, 1);
        }
    }.f;
    for ([_]Lanes{ t.a, t.b }, &sh.ramps) |l, *rs| inline for (comptime std.meta.fieldNames(Lanes)) |name| {
        if (@field(l, name)) |r| {
            const s = at(r[0], n);
            rs[@intFromEnum(@field(plan.Lane, name))] = .{ .s = s, .e = @max(s, at(r[1], n)), .from = std.math.clamp(r[2], 0, 1), .to = std.math.clamp(r[3], 0, 1) };
        }
    };
    for ([_]?Effect{ t.fx.a, t.fx.b }, &sh.effects) |x, *y| {
        const v = x orelse continue;
        const kind = std.meta.stringToEnum(fx.Kind, v.kind) orelse continue;
        const s = at(v.s, n);
        const k = @intFromEnum(kind);
        const beats = if (v.beats > 0) std.math.clamp(v.beats, fx.beats_min[k], fx.beats_max[k]) else 0;
        y.* = .{ .kind = kind, .s = s, .e = @max(s, at(v.e, n)), .amount = std.math.clamp(v.amount, 0, 1), .beats = beats };
    }
    const len = @min(t.id.len, sh.id.len);
    @memcpy(sh.id[0..len], t.id[0..len]);
    return sh;
}

/// What the page keeps in `d`; "[]" when nothing yet.
pub fn load(a: Allocator, io: Io, d: []const u8) ![]const u8 {
    const p = try std.fs.path.join(a, &.{ d, file });
    return Io.Dir.cwd().readFileAlloc(io, p, a, .limited(max_bytes)) catch |err| switch (err) {
        error.FileNotFound => "[]",
        else => err,
    };
}

/// Keeps `json` in `d` once it reads as transitions.
pub fn save(a: Allocator, io: Io, d: []const u8, json: []const u8) !void {
    _ = try parse(a, json);
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, d);
    const p = try std.fs.path.join(a, &.{ d, file });
    const tmp = try std.fmt.allocPrint(a, "{s}.tmp", .{p});
    try cwd.writeFile(io, .{ .sub_path = tmp, .data = json });
    try cwd.rename(tmp, cwd, p, io);
}

const testing = std.testing;

test "a transition from the page: points to fractions of its bars, levels and effect kept in range" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const json =
        \\[{"id":"x1","name":"Club swap","bars":16,"stems":false,
        \\  "a":{"gain":[8,16,1,0],"low":[8,8,1,0]},
        \\  "b":{"gain":[0,8,0,1],"high":[0,20,2,-1]},
        \\  "fx":{"a":{"kind":"echo","s":12,"e":14,"amount":0.7},"b":{"kind":"nope","s":0,"e":1,"amount":1}}},
        \\ {"id":"r","bars":2,"fx":{"a":{"kind":"roll","s":1,"e":2,"amount":1,"beats":0.75},"b":{"kind":"echo","s":0,"e":1,"amount":1,"beats":99}}}]
    ;
    const sh = (try find(arena.allocator(), json, "x1")).?;
    try testing.expectEqual(plan.Ramp{ .s = 0.5, .e = 1, .from = 1, .to = 0 }, sh.ramps[0][@intFromEnum(plan.Lane.gain)].?);
    try testing.expectEqual(plan.Ramp{ .s = 0.5, .e = 0.5, .from = 1, .to = 0 }, sh.ramps[0][@intFromEnum(plan.Lane.low)].?);
    try testing.expectEqual(plan.Ramp{ .s = 0, .e = 1, .from = 1, .to = 0 }, sh.ramps[1][@intFromEnum(plan.Lane.high)].?);
    try testing.expectEqual(@as(?plan.Ramp, null), sh.ramps[1][@intFromEnum(plan.Lane.mid)]);
    try testing.expectEqual(fx.Kind.echo, sh.effects[0].?.kind);
    try testing.expectEqual(@as(f32, 0.75), sh.effects[0].?.s);
    try testing.expectEqual(@as(?plan.Effect, null), sh.effects[1]);
    try testing.expectEqual(@as(f32, 0), sh.effects[0].?.beats);
    // An effect's beats kept, in its range.
    const r = (try find(arena.allocator(), json, "r")).?;
    try testing.expectEqual(@as(f32, 0.75), r.effects[0].?.beats);
    try testing.expectEqual(fx.beats_max[@intFromEnum(fx.Kind.echo)], r.effects[1].?.beats);
    try testing.expectEqualStrings("x1", sh.id[0..2]);
    try testing.expectEqual(null, try find(arena.allocator(), json, "x2"));
    try testing.expectError(error.UnexpectedToken, parse(arena.allocator(), "{}"));
}
