//! A record on a motorised platter, from its sensor: about once a
//! millisecond while it turns, a 7-bit count of steps and the 14-bit time of
//! the last step (Rane ONE MKII: CC 6, then pitch bend). Made into where the
//! record is and how fast it turns, for a deck to follow (engine.Vinyl).

const std = @import("std");
const Vinyl = @import("engine.zig").Vinyl;

/// Ticks per second of the step clock: 64 × 44.1 kHz (measured: 2822.36 per ms).
pub const tick_hz = 2_822_400.0;

pub const Platter = struct {
    /// Steps a turn takes per second at the motor's speed, 33⅓ rpm (2700 at 45).
    nominal: f64 = 2000,
    /// The rate (1 = the track's tempo) the motor turns the record at, or 0
    /// when it is off. Set by whoever drives the motor.
    target: f64 = 0,

    count: ?u7 = null,
    stamp: u14 = 0,
    steps: i64 = 0,
    /// The step clock, unwrapped.
    ticks: i64 = 0,
    host: i64 = 0,
    /// Host time less step time (ns), at its lowest lately: the message that
    /// waited least says best when its step was.
    offset: ?f64 = null,
    /// Recent steps and their times, newest at `n - 1` (mod len).
    hist: [16]Point = undefined,
    n: usize = 0,
    /// Since when (host ns) the record has turned at the motor's speed.
    steady_since: ?i64 = null,

    const Point = struct { steps: i64, ticks: i64 };

    /// Speed is measured over the steps of about this long.
    const window_ticks: i64 = @intFromFloat(0.004 * tick_hz);
    /// Messages closer than this follow the stamp; it is used no further.
    const stamped_ns = 4 * std.time.ns_per_ms;
    /// A pause this long and the record is taken as having stopped meanwhile.
    const stopped_ns = 50 * std.time.ns_per_ms;
    /// The motor's speed, give or take this share, and for this long: it is the motor.
    const steady_share = 0.01;
    const steady_ns = 100 * std.time.ns_per_ms;
    /// How fast the lowest offset is let rise, to follow the clocks' drift.
    const offset_drift = 1e-3;

    /// One message: `count` and `stamp`, received at `host` (ns, Io.Clock.awake).
    pub fn update(p: *Platter, count: u7, stamp: u14, host: i64) Vinyl.State {
        const dh = host - p.host;
        if (p.count) |c| {
            p.steps += @as(i7, @bitCast(count -% c));
            if (dh < stamped_ns) {
                var dk: i64 = stamp -% p.stamp;
                // The stamp wraps every 5.8 ms: count the wraps from host time.
                const wraps = @round((@as(f64, @floatFromInt(dh)) * tick_hz / 1e9 - @as(f64, @floatFromInt(dk))) / 16384);
                if (wraps > 0) dk += @as(i64, @intFromFloat(wraps)) * 16384;
                p.ticks += dk;
            } else {
                // Across a pause the stamp says nothing (it does not run on:
                // measured 15 ms off after 0.5 s): the step's time is the
                // message's, less the least wait.
                p.ticks = @intFromFloat((@as(f64, @floatFromInt(host)) - p.offset.?) * tick_hz / 1e9);
                if (dh > stopped_ns) p.n = 0;
            }
        }
        p.count = count;
        p.stamp = stamp;
        p.host = host;

        const step_ns = @as(f64, @floatFromInt(p.ticks)) * 1e9 / tick_hz;
        const off = @as(f64, @floatFromInt(host)) - step_ns;
        p.offset = if (p.offset) |o| @min(o + offset_drift * @as(f64, @floatFromInt(@max(dh, 0))), off) else off;

        p.hist[p.n % p.hist.len] = .{ .steps = p.steps, .ticks = p.ticks };
        p.n += 1;
        const speed = p.stepsPerSec();

        const target = p.target * p.nominal;
        if (target != 0 and @abs(speed - target) < steady_share * @abs(target)) {
            if (p.steady_since == null) p.steady_since = host;
        } else p.steady_since = null;
        const steady = if (p.steady_since) |s| host - s >= steady_ns else false;

        return .{
            .pos = @as(f64, @floatFromInt(p.steps)) / p.nominal,
            .rate = speed / p.nominal,
            .at = @intFromFloat(step_ns + p.offset.?),
            .step = 1 / p.nominal,
            .steady = if (steady) p.target else 0,
        };
    }

    /// Steps per second from the oldest step within the window, else the
    /// one before the last; 0 after a stop.
    fn stepsPerSec(p: *const Platter) f64 {
        if (p.n < 2) return 0;
        const now = p.hist[(p.n - 1) % p.hist.len];
        var from = p.hist[(p.n - 2) % p.hist.len];
        var k: usize = 3;
        while (k <= @min(p.n, p.hist.len)) : (k += 1) {
            const q = p.hist[(p.n - k) % p.hist.len];
            if (now.ticks - q.ticks > window_ticks) break;
            from = q;
        }
        const dk = now.ticks - from.ticks;
        if (dk <= 0) return 0;
        return @as(f64, @floatFromInt(now.steps - from.steps)) * tick_hz / @as(f64, @floatFromInt(dk));
    }
};

/// Messages as a platter turning at `steps_per_sec` sends them, from `t0` ns:
/// one a millisecond, stamped (from `stamp0`) at its last step, arriving
/// 0.3-0.8 ms later.
fn simulate(p: *Platter, t0: i64, ms: usize, steps_per_sec: f64, seed: u64, stamp0: u64) Vinyl.State {
    var rng = std.Random.DefaultPrng.init(seed);
    var s: Vinyl.State = undefined;
    for (1..ms + 1) |i| {
        const t = @as(f64, @floatFromInt(i)) * 1e-3;
        const steps = @floor(t * steps_per_sec);
        const step_t = steps / steps_per_sec;
        const ticks: u64 = stamp0 + @as(u64, @intFromFloat(step_t * tick_hz));
        const lag = 0.3e-3 + 0.5e-3 * rng.random().float(f64);
        const host = t0 + @as(i64, @intFromFloat((t + lag) * 1e9));
        const count: i64 = @intFromFloat(steps);
        s = p.update(@truncate(@as(u64, @bitCast(count))), @truncate(ticks), host);
    }
    return s;
}

test "a platter at the motor's speed: its speed, where it is, steady" {
    var p: Platter = .{ .target = 1 };
    const s = simulate(&p, 1_000_000_000, 500, 1998.6, 1, 0);
    try std.testing.expectApproxEqAbs(0.9993, s.rate, 2e-4);
    try std.testing.expectApproxEqAbs(0.5 * 0.9993, s.pos, 1e-3);
    try std.testing.expectEqual(@as(f64, 1), s.steady);
    // The last step's host time, give or take the least wait for a message.
    const last_step_ns = 1_000_000_000 + @as(i64, @intFromFloat(@floor(0.5 * 1998.6) / 1998.6 * 1e9));
    try std.testing.expect(@abs(s.at - last_step_ns) < 1_000_000);
}

test "a platter turned backwards, faster than the counter's half-turn is not" {
    var p: Platter = .{};
    const s = simulate(&p, 0, 100, -12000, 2, 0);
    try std.testing.expectApproxEqAbs(-6.0, s.rate, 0.01);
    // From the first message's step.
    try std.testing.expectApproxEqAbs(-0.594, s.pos, 1e-3);
    try std.testing.expectEqual(@as(f64, 0), s.steady);
}

test "a platter that stopped, then turns again" {
    var p: Platter = .{};
    _ = simulate(&p, 0, 100, 2000, 3, 0);
    const steps = p.steps;
    const s = p.update(p.count.? +% 1, p.stamp, 2_000_000_000);
    try std.testing.expectEqual(steps + 1, p.steps);
    try std.testing.expectEqual(@as(f64, 0), s.rate);
}

test "a platter stopped and started again: its stamp is not followed across the pause" {
    var p: Platter = .{ .target = 1 };
    _ = simulate(&p, 0, 200, 2000, 4, 0);
    const t0 = 700 * std.time.ns_per_ms;
    const s = simulate(&p, t0, 300, 2000, 5, 12000);
    try std.testing.expectApproxEqAbs(1.0, s.rate, 0.01);
    try std.testing.expect(@abs(s.at - (t0 + 300 * std.time.ns_per_ms)) < 1_000_000);
}
