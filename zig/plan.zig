//! A planned transition: the deck coming in starts on a bar of the deck
//! playing out, and both decks' controls move as its kind says, over the
//! outgoing deck's beats, until that deck stops. The audio thread runs it
//! (`Proc.plan` in engine.zig); this says what it moves, and where to.

const std = @import("std");
const fx = @import("fx.zig");
const scratch = @import("scratch.zig");

pub const Kind = enum(u8) {
    /// The incoming deck starts on the bar, the outgoing one stops there.
    cut,
    /// The incoming deck fades in with its lows cut, the lows swap on the
    /// middle bar, the outgoing deck fades out; the tempo glides across.
    blend,
    /// The outgoing deck's echo comes on a beat before the bar, its sound
    /// stops on the bar while the echo rings on; the incoming deck starts.
    echo,
    /// By stems, a quarter at a time: drums swap, bass swaps on a bar, the
    /// outgoing vocals and rest go while the incoming rest comes, then the
    /// incoming vocals; the tempo glides across.
    stems,
    /// As its `Shape` says, made in Settings; the tempo glides across.
    custom,
    /// The outgoing deck rolls `roll_beats` from the bar `beats` before,
    /// and stops on the bar, the incoming deck starting there.
    roll,
    /// The incoming deck's sound at its entry is scratched over the
    /// outgoing deck's last `beats`, as its `Shape`'s session says, and let
    /// go on the bar, the outgoing deck stopping there.
    scratch,
};

/// A roll plan's slice: 3/4 of a beat, across the beat.
pub const roll_beats = 0.75;

/// What a custom transition moves on each deck: the gain and EQ, or the
/// gain and stems.
pub const Lane = enum { gain, low, mid, high, drums, bass, vocals, other };
pub const lanes = @typeInfo(Lane).@"enum".field_names.len;

/// A control going from one level to another between two points of a
/// transition, fractions of its length; from one point, over a beat.
pub const Ramp = struct { s: f32, e: f32, from: f32, to: f32 };

/// An effect on between two points of a transition, at an amount, over
/// `beats` (0: the deck's own).
pub const Effect = struct { kind: fx.Kind, s: f32, e: f32, amount: f32, beats: f32 = 0 };

const no_shape: Shape = .{};

pub const Shape = struct {
    /// The stems move instead of the EQ.
    stems: bool = false,
    /// The outgoing deck's, then the incoming one's; null leaves it.
    ramps: [2][lanes]?Ramp = @splat(@splat(null)),
    effects: [2]?Effect = .{ null, null },
    /// The page's name for it.
    id: [24]u8 = @splat(0),
    /// For `scratch`: the techniques, in turn.
    session: scratch.Session = @splat(scratch.none),
};

pub const Plan = struct {
    kind: Kind,
    /// The deck coming in; the other plays out.
    to: u1,
    /// The outgoing deck's grid beat it starts on, a bar's first; null for
    /// its next bar.
    at: ?f64,
    /// The incoming deck's grid beat that lands there, a bar's first.
    entry: f64,
    /// How long both decks play, in the outgoing deck's beats; for `echo`,
    /// how long its echo rings; for `roll`, how long it rolls before.
    beats: f64,
    /// For `custom` and `scratch`. Not inline: the plan goes through the engine's
    /// command ring, and a larger one measured the mix 4% slower.
    shape: *const Shape = &no_shape,

    /// Beats before `at` it moves anything.
    pub fn pre(p: Plan) f64 {
        return switch (p.kind) {
            .echo => 1,
            .roll, .scratch => @max(p.beats, 1),
            else => 0,
        };
    }

    /// Its length in beats from the bar: none for a cut, a roll or a scratch.
    pub fn len(p: Plan) f64 {
        return if (p.kind == .cut or p.kind == .roll or p.kind == .scratch) 0 else @max(p.beats, 1);
    }

    /// Whether the tempo glides from the outgoing deck's to the incoming
    /// one's across it.
    pub fn glides(p: Plan) bool {
        return p.kind == .blend or p.kind == .stems or p.kind == .custom;
    }

    /// The effect it turns on for the incoming deck (`in`), else the
    /// outgoing one.
    pub fn effect(p: Plan, in: bool) ?fx.Kind {
        return switch (p.kind) {
            .echo => if (in) null else .echo,
            .roll => if (in) null else .roll,
            .custom => if (p.shape.effects[@intFromBool(in)]) |x| x.kind else null,
            else => null,
        };
    }
};

/// What of a deck a plan moves; `fx`, `fx_amount` and `fx_beats` are its
/// `effect`'s.
pub const Control = enum { gain, low, drums, bass, vocals, other, fx, fx_amount, trim, mid, high, fx_beats };
pub const controls = @typeInfo(Control).@"enum".field_names.len;

/// The echo's level while an echo plan has it on.
pub const echo_amount = 0.7;

/// Where control `c` of the incoming deck (`in`), else the outgoing one,
/// is `b` beats into plan `p`; null where the plan leaves it. A fraction
/// of its level for gain, EQ and stems (the incoming deck's gain: of the
/// outgoing deck's; its trim: of the one matching the outgoing deck's
/// loudness); on (1) or off (0) for an effect.
pub fn level(p: Plan, in: bool, c: Control, b: f64) ?f32 {
    const n = p.len();
    if (c == .trim) return if (in) 1 else null;
    return switch (p.kind) {
        .cut => if (in and c == .gain) 1 else null,
        // The incoming deck heard from its scratch's first beat.
        .scratch => if (in and c == .gain) 1 else null,
        .roll => if (in) (if (c == .gain) 1 else null) else switch (c) {
            // On from its first beat, on until the deck stops.
            .fx => @floatFromInt(@intFromBool(b >= -p.pre())),
            .fx_amount => 1,
            .fx_beats => roll_beats,
            else => null,
        },
        .echo => switch (c) {
            .gain => if (in or b >= 0) @floatFromInt(@intFromBool(in)) else null,
            // On for a beat before the bar, then off: it rings on.
            .fx => if (in) null else @floatFromInt(@intFromBool(b < 0)),
            .fx_amount => if (in) null else echo_amount,
            else => null,
        },
        .blend => blk: {
            const half = bars(n / 2);
            const g_in = ease(b, 0, half);
            const g_out = 1 - ease(b, half, n);
            break :blk switch (c) {
                .gain => side(in, g_in, g_out),
                .low => side(in, ease(b, half, half + 1), 1 - ease(b, half, half + 1)),
                // Both decks' mids and highs dip as much as their sum would
                // rise: as loud as one deck all along.
                .mid, .high => @floatCast(1 / @sqrt(@max(g_in * g_in + g_out * g_out, 1))),
                else => null,
            };
        },
        .stems => blk: {
            const q = bars(n / 4);
            break :blk switch (c) {
                .gain => if (in) 1 else null,
                .drums => side(in, ease(b, 0, q), 1 - ease(b, 0, q)),
                .bass => side(in, ease(b, q, q + 1), 1 - ease(b, q, q + 1)),
                .other => side(in, ease(b, q, 3 * q), 1 - ease(b, q, 3 * q)),
                .vocals => side(in, ease(b, 3 * q, n), 1 - ease(b, q, 3 * q)),
                .low, .mid, .high => if (in) 1 else null,
                else => null,
            };
        },
        .custom => custom(p.shape, in, c, b, n),
    };
}

fn custom(sh: *const Shape, in: bool, c: Control, b: f64, n: f64) ?f32 {
    const d = @intFromBool(in);
    const lane: Lane = switch (c) {
        .fx => {
            const x = sh.effects[d] orelse return null;
            return @floatFromInt(@intFromBool(b >= @as(f64, x.s) * n and b < @as(f64, x.e) * n));
        },
        .fx_amount => return if (sh.effects[d]) |x| x.amount else null,
        .fx_beats => return if (sh.effects[d]) |x| (if (x.beats > 0) x.beats else null) else null,
        .trim => unreachable,
        .gain => .gain,
        .drums => .drums,
        .bass => .bass,
        .vocals => .vocals,
        .other => .other,
        inline .low, .mid, .high => |x| {
            // With stems, the incoming deck's EQ flat, the outgoing one's left.
            if (sh.stems) return if (in) 1 else null;
            const r = sh.ramps[d][@intFromEnum(@field(Lane, @tagName(x)))] orelse return null;
            const v = ramp(r, b, n);
            if (x == .low) return @floatCast(v);
            return @floatCast(v * hold(sh, b, n));
        },
    };
    if (!sh.stems and lane != .gain) return null;
    return @floatCast(ramp(sh.ramps[d][@intFromEnum(lane)] orelse return null, b, n));
}

/// Ramp `r` `b` beats into `n`.
fn ramp(r: Ramp, b: f64, n: f64) f64 {
    const lo = @as(f64, r.s) * n;
    const hi = if (r.e > r.s) @as(f64, r.e) * n else lo + 1;
    const from: f64 = r.from;
    return from + (@as(f64, r.to) - from) * ease(b, lo, hi);
}

/// The dip of both decks' mids and highs that keeps them as loud as one
/// deck while both gains are up.
fn hold(sh: *const Shape, b: f64, n: f64) f64 {
    var g: [2]f64 = undefined;
    for (&g, sh.ramps) |*x, r| x.* = if (r[@intFromEnum(Lane.gain)]) |y| ramp(y, b, n) else 1;
    return 1 / @sqrt(@max(g[0] * g[0] + g[1] * g[1], 1));
}

/// How much of the outgoing deck still sounds `b` beats into plan `p`, 1
/// to 0: how closely the incoming deck's tone keeps to its.
pub fn presence(p: Plan, b: f64) f32 {
    const n = p.len();
    return @floatCast(switch (p.kind) {
        .cut, .echo, .roll, .scratch => 0,
        .blend => 1 - ease(b, bars(n / 2), n),
        .stems => blk: {
            const q = bars(n / 4);
            // Its four stems' levels, on average.
            break :blk (4 - ease(b, 0, q) - ease(b, q, q + 1) - 2 * ease(b, q, 3 * q)) / 4;
        },
        .custom => blk: {
            const r = p.shape.ramps[0];
            var v: f64 = if (r[@intFromEnum(Lane.gain)]) |x| ramp(x, b, n) else 1;
            if (p.shape.stems) {
                var sum: f64 = 0;
                for (r[@intFromEnum(Lane.drums)..]) |x| sum += if (x) |y| ramp(y, b, n) else 1;
                v *= sum / 4;
            }
            break :blk v;
        },
    });
}

fn side(in: bool, incoming: f64, outgoing: f64) f32 {
    return @floatCast(if (in) incoming else outgoing);
}

/// 0 before `lo`, 1 from `hi` on, eased between.
fn ease(b: f64, lo: f64, hi: f64) f64 {
    if (hi <= lo) return @floatFromInt(@intFromBool(b >= lo));
    const x = std.math.clamp((b - lo) / (hi - lo), 0, 1);
    return x * x * (3 - 2 * x);
}

/// `beats` to whole bars of four, at least one beat.
fn bars(beats: f64) f64 {
    return if (beats >= 4) 4 * @round(beats / 4) else @max(beats, 1);
}

test "a blend swaps the lows on its middle bar, each deck fading on its side of it" {
    const p: Plan = .{ .kind = .blend, .to = 1, .at = 64, .entry = 0, .beats = 64 };
    try std.testing.expectEqual(@as(?f32, 0), level(p, true, .gain, 0));
    try std.testing.expectEqual(@as(?f32, 1), level(p, true, .gain, 32));
    try std.testing.expectEqual(@as(?f32, 0), level(p, true, .low, 31.9));
    try std.testing.expectEqual(@as(?f32, 1), level(p, true, .low, 33));
    try std.testing.expectEqual(@as(?f32, 1), level(p, false, .gain, 32));
    try std.testing.expectEqual(@as(?f32, 0), level(p, false, .gain, 64));
    try std.testing.expectEqual(@as(?f32, 0), level(p, false, .low, 33));
    try std.testing.expectEqual(@as(?f32, null), level(p, false, .vocals, 10));
}

test "a blend's mids and highs stay as loud as one deck; the incoming deck's tone lets go as the outgoing one fades" {
    const p: Plan = .{ .kind = .blend, .to = 1, .at = 64, .entry = 0, .beats = 64 };
    try std.testing.expectEqual(@as(?f32, 1), level(p, true, .mid, 0));
    try std.testing.expectApproxEqAbs(@as(f32, std.math.sqrt1_2), level(p, true, .high, 32).?, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, std.math.sqrt1_2), level(p, false, .mid, 32).?, 1e-6);
    try std.testing.expectEqual(@as(?f32, 1), level(p, false, .mid, 64));
    try std.testing.expectEqual(@as(?f32, 1), level(p, true, .trim, 10));
    try std.testing.expectEqual(@as(?f32, null), level(p, false, .trim, 10));
    try std.testing.expectEqual(@as(f32, 1), presence(p, 20));
    try std.testing.expectEqual(@as(f32, 0), presence(p, 64));
    try std.testing.expectEqual(@as(f32, 0), presence(.{ .kind = .cut, .to = 1, .at = 64, .entry = 0, .beats = 64 }, 0));
    const st: Plan = .{ .kind = .stems, .to = 1, .at = 64, .entry = 0, .beats = 64 };
    try std.testing.expectEqual(@as(f32, 1), presence(st, 0));
    try std.testing.expectEqual(@as(f32, 0), presence(st, 48));
}

test "stems swap drums, then bass on a bar, then the rest, then vocals come" {
    const p: Plan = .{ .kind = .stems, .to = 0, .at = 0, .entry = 0, .beats = 64 };
    try std.testing.expectEqual(@as(?f32, 1), level(p, true, .drums, 16));
    try std.testing.expectEqual(@as(?f32, 0), level(p, false, .drums, 16));
    try std.testing.expectEqual(@as(?f32, 0), level(p, true, .bass, 15.9));
    try std.testing.expectEqual(@as(?f32, 1), level(p, true, .bass, 17));
    try std.testing.expectEqual(@as(?f32, 0), level(p, false, .vocals, 48));
    try std.testing.expectEqual(@as(?f32, 0), level(p, true, .vocals, 48));
    try std.testing.expectEqual(@as(?f32, 1), level(p, true, .vocals, 64));
}

test "an echo comes on a beat early and the outgoing deck stops on the bar" {
    const p: Plan = .{ .kind = .echo, .to = 1, .at = 32, .entry = 0, .beats = 8 };
    try std.testing.expectEqual(@as(f64, 1), p.pre());
    try std.testing.expectEqual(@as(?f32, 1), level(p, false, .fx, -0.5));
    try std.testing.expectEqual(@as(?f32, null), level(p, false, .gain, -0.5));
    try std.testing.expectEqual(@as(?f32, 0), level(p, false, .fx, 0));
    try std.testing.expectEqual(@as(?f32, 0), level(p, false, .gain, 0));
    try std.testing.expectEqual(@as(?f32, 1), level(p, true, .gain, 0));
}

test "a roll repeats 3/4 of a beat from a bar before, and the outgoing deck stops on the bar" {
    const p: Plan = .{ .kind = .roll, .to = 1, .at = 32, .entry = 0, .beats = 4 };
    try std.testing.expectEqual(@as(f64, 4), p.pre());
    try std.testing.expectEqual(@as(f64, 0), p.len());
    try std.testing.expect(!p.glides());
    try std.testing.expectEqual(fx.Kind.roll, p.effect(false).?);
    try std.testing.expectEqual(@as(?fx.Kind, null), p.effect(true));
    try std.testing.expectEqual(@as(?f32, 0), level(p, false, .fx, -4.01));
    try std.testing.expectEqual(@as(?f32, 1), level(p, false, .fx, -4));
    try std.testing.expectEqual(@as(?f32, 1), level(p, false, .fx, 0));
    try std.testing.expectEqual(@as(?f32, roll_beats), level(p, false, .fx_beats, -2));
    try std.testing.expectEqual(@as(?f32, null), level(p, false, .gain, -2));
    try std.testing.expectEqual(@as(?f32, 1), level(p, true, .gain, 0));
    try std.testing.expectEqual(@as(?f32, null), level(p, true, .fx, 0));
}

/// A blend as a custom shape, 4 bars of 16.
fn blendShape() Shape {
    var sh: Shape = .{};
    const g = @intFromEnum(Lane.gain);
    sh.ramps[1][g] = .{ .s = 0, .e = 0.5, .from = 0, .to = 1 };
    sh.ramps[0][g] = .{ .s = 0.5, .e = 1, .from = 1, .to = 0 };
    sh.ramps[1][@intFromEnum(Lane.low)] = .{ .s = 0.5, .e = 0.5, .from = 0, .to = 1 };
    sh.ramps[0][@intFromEnum(Lane.low)] = .{ .s = 0.5, .e = 0.5, .from = 1, .to = 0 };
    for ([_]Lane{ .mid, .high }) |l| for (&sh.ramps) |*r| {
        r[@intFromEnum(l)] = .{ .s = 0, .e = 0, .from = 1, .to = 1 };
    };
    return sh;
}

test "a custom shape made like a blend moves as one, at any length" {
    for ([_]f64{ 64, 32 }) |beats| {
        const bl: Plan = .{ .kind = .blend, .to = 1, .at = 0, .entry = 0, .beats = beats };
        const sh = blendShape();
        const cu: Plan = .{ .kind = .custom, .to = 1, .at = 0, .entry = 0, .beats = beats, .shape = &sh };
        var b: f64 = 0;
        while (b <= beats) : (b += 0.5) for ([_]bool{ false, true }) |in| for ([_]Control{ .gain, .low, .mid, .high }) |c| {
            try std.testing.expectApproxEqAbs(level(bl, in, c, b).?, level(cu, in, c, b).?, 1e-6);
        };
        try std.testing.expectEqual(@as(?f32, null), level(cu, false, .vocals, 4));
        try std.testing.expectEqual(@as(?f32, null), level(cu, true, .fx, 4));
        try std.testing.expectApproxEqAbs(presence(bl, beats * 0.7), presence(cu, beats * 0.7), 1e-6);
    }
}

test "a custom shape's effect plays its stretch; with stems the incoming EQ goes flat and the stems move" {
    var sh: Shape = .{ .stems = true };
    sh.effects[0] = .{ .kind = .reverb, .s = 0.75, .e = 1, .amount = 0.4 };
    sh.effects[1] = .{ .kind = .roll, .s = 0, .e = 0.25, .amount = 1, .beats = 0.75 };
    sh.ramps[0][@intFromEnum(Lane.drums)] = .{ .s = 0, .e = 0.25, .from = 1, .to = 0 };
    sh.ramps[0][@intFromEnum(Lane.low)] = .{ .s = 0, .e = 1, .from = 1, .to = 0 };
    const p: Plan = .{ .kind = .custom, .to = 1, .at = 0, .entry = 0, .beats = 32, .shape = &sh };
    try std.testing.expectEqual(fx.Kind.reverb, p.effect(false).?);
    try std.testing.expectEqual(fx.Kind.roll, p.effect(true).?);
    try std.testing.expectEqual(@as(?f32, null), level(p, false, .fx_beats, 24));
    try std.testing.expectEqual(@as(?f32, 0.75), level(p, true, .fx_beats, 0));
    try std.testing.expectEqual(@as(?f32, 0), level(p, false, .fx, 23.9));
    try std.testing.expectEqual(@as(?f32, 1), level(p, false, .fx, 24));
    try std.testing.expectEqual(@as(?f32, 0.4), level(p, false, .fx_amount, 0));
    try std.testing.expectEqual(@as(?f32, 0), level(p, false, .drums, 8));
    try std.testing.expectEqual(@as(?f32, null), level(p, false, .low, 8));
    try std.testing.expectEqual(@as(?f32, 1), level(p, true, .mid, 8));
    try std.testing.expectEqual(@as(?f32, null), level(p, true, .gain, 8));
    try std.testing.expectEqual(@as(f32, 0.75), presence(p, 8));
}

