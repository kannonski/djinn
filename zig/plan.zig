//! A planned transition: the deck coming in starts on a bar of the deck
//! playing out, and both decks' controls move as its kind says, over the
//! outgoing deck's beats, until that deck stops. The audio thread runs it
//! (`Proc.plan` in engine.zig); this says what it moves, and where to.

const std = @import("std");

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
    /// how long its echo rings.
    beats: f64,

    /// Beats before `at` it moves anything.
    pub fn pre(p: Plan) f64 {
        return if (p.kind == .echo) 1 else 0;
    }

    /// Its length in beats: none for a cut.
    pub fn len(p: Plan) f64 {
        return if (p.kind == .cut) 0 else @max(p.beats, 1);
    }

    /// Whether the tempo glides from the outgoing deck's to the incoming
    /// one's across it.
    pub fn glides(p: Plan) bool {
        return p.kind == .blend or p.kind == .stems;
    }
};

/// What of a deck a plan moves.
pub const Control = enum { gain, low, drums, bass, vocals, other, echo, echo_amount, trim, mid, high };
pub const controls = @typeInfo(Control).@"enum".field_names.len;

/// The echo's level while a plan has it on.
pub const echo_amount = 0.7;

/// Where control `c` of the incoming deck (`in`), else the outgoing one,
/// is `b` beats into plan `p`; null where the plan leaves it. A fraction
/// of its level for gain, EQ and stems (the incoming deck's gain: of the
/// outgoing deck's; its trim: of the one matching the outgoing deck's
/// loudness); on (1) or off (0) for the echo.
pub fn level(p: Plan, in: bool, c: Control, b: f64) ?f32 {
    const n = p.len();
    if (c == .trim) return if (in) 1 else null;
    return switch (p.kind) {
        .cut => if (in and c == .gain) 1 else null,
        .echo => switch (c) {
            .gain => if (in or b >= 0) @floatFromInt(@intFromBool(in)) else null,
            // On for a beat before the bar, then off: it rings on.
            .echo => if (in) null else @floatFromInt(@intFromBool(b < 0)),
            .echo_amount => if (in) null else echo_amount,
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
    };
}

/// How much of the outgoing deck still sounds `b` beats into plan `p`, 1
/// to 0: how closely the incoming deck's tone keeps to its.
pub fn presence(p: Plan, b: f64) f32 {
    const n = p.len();
    return @floatCast(switch (p.kind) {
        .cut, .echo => 0,
        .blend => 1 - ease(b, bars(n / 2), n),
        .stems => blk: {
            const q = bars(n / 4);
            // Its four stems' levels, on average.
            break :blk (4 - ease(b, 0, q) - ease(b, q, q + 1) - 2 * ease(b, q, 3 * q)) / 4;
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
    try std.testing.expectEqual(@as(?f32, 1), level(p, false, .echo, -0.5));
    try std.testing.expectEqual(@as(?f32, null), level(p, false, .gain, -0.5));
    try std.testing.expectEqual(@as(?f32, 0), level(p, false, .echo, 0));
    try std.testing.expectEqual(@as(?f32, 0), level(p, false, .gain, 0));
    try std.testing.expectEqual(@as(?f32, 1), level(p, true, .gain, 0));
}
