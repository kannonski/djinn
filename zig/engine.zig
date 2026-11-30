//! The engine: two decks, mixer parameters, meters, and the realtime render.
//! Ported from crates/engine/src/{lib,deck,audio}.rs with two changes:
//!
//! - Seek, load and play go through a command queue and the audio thread owns
//!   the playhead. In the Rust engine the callback writes its playhead back at
//!   the end of each block, which drops a seek or load that lands mid-block.
//! - A replaced track is handed back to the control side to be freed; the
//!   audio thread never frees memory.
//!
//! Continuous controls (gain, EQ, pitch...) stay plain atomics: last write wins.

const std = @import("std");
const mixer = @import("mixer.zig");
const Ring = @import("ring.zig").Ring;
const resample = @import("resample.zig");
const Analysis = @import("analysis.zig").Analysis;
const Allocator = std.mem.Allocator;
const F32 = std.atomic.Value(f32);
const V4 = mixer.V4;

pub const fp_shift = 32;
pub const fp_one: u64 = 1 << fp_shift;

pub const eq_low = 0;
pub const eq_mid = 1;
pub const eq_high = 2;

/// A decoded track: interleaved stereo f32 at the engine rate.
pub const Track = struct {
    samples: []f32,
    frames: u64,
    sample_rate: u32,
    name: []u8,
    analysis: Analysis,

    pub fn destroy(t: *Track, gpa: Allocator) void {
        gpa.free(t.samples);
        gpa.free(t.name);
        t.analysis.deinit(gpa);
        gpa.destroy(t);
    }

    pub fn durationSecs(t: *const Track) f32 {
        return @as(f32, @floatFromInt(t.frames)) / @as(f32, @floatFromInt(t.sample_rate));
    }
};

/// Peak since last read. One writer (audio), one reader (control).
pub const Meter = struct {
    bits: std.atomic.Value(u32) = .init(0),

    pub fn bump(self: *Meter, peak: f32) void {
        if (peak > @as(f32, @bitCast(self.bits.load(.monotonic)))) self.bits.store(@bitCast(peak), .monotonic);
    }

    pub fn take(self: *Meter) f32 {
        return @bitCast(self.bits.swap(0, .monotonic));
    }
};

pub const Deck = struct {
    // Written by control, read by audio
    gain: F32 = .init(0.8),
    trim: F32 = .init(1.0),
    pitch: F32 = .init(0.0),
    keylock: std.atomic.Value(bool) = .init(false),
    eq: [3]F32 = @splat(.init(1.0)),
    // Published by audio
    playing: std.atomic.Value(bool) = .init(false),
    playhead: std.atomic.Value(u64) = .init(0),

    pub fn setGain(d: *Deck, g: f32) void {
        d.gain.store(mixer.clamp(g, 0, 1), .monotonic);
    }
    pub fn setTrim(d: *Deck, t: f32) void {
        d.trim.store(mixer.clamp(t, 0, 2), .monotonic);
    }
    pub fn setPitch(d: *Deck, p: f32) void {
        d.pitch.store(mixer.clamp(p, -0.5, 0.5), .monotonic);
    }
    pub fn setEq(d: *Deck, band: usize, v: f32) void {
        if (band < 3) d.eq[band].store(mixer.clamp(v, 0, 2), .monotonic);
    }
    pub fn frame(d: *const Deck) u64 {
        return d.playhead.load(.monotonic) >> fp_shift;
    }
};

pub const Cmd = union(enum) {
    load: struct { deck: u1, track: ?*Track },
    seek: struct { deck: u1, frame: u64 },
    play: struct { deck: u1, on: bool },
};

pub const Engine = struct {
    gpa: Allocator,
    io: std.Io,
    decks: [2]Deck = .{ .{}, .{} },
    xfade: F32 = .init(0.5),
    master: F32 = .init(0.9),
    meters: [3]Meter = .{ .{}, .{}, .{} }, // deck a, deck b, master
    sample_rate: std.atomic.Value(u32) = .init(0),

    /// Guards `loaded`, the producer end of `cmds` and the consumer end of
    /// `retired`. Hold it while reading a loaded track's fields: once
    /// replaced, a track is freed under this lock.
    lock: std.Io.Mutex = .init,
    /// What each deck holds, as seen from the control side.
    loaded: [2]?*Track = .{ null, null },
    cmds: Ring(Cmd, 256) = .{},
    retired: Ring(*Track, 256) = .{},

    pub fn init(gpa: Allocator, io: std.Io) Engine {
        return .{ .gpa = gpa, .io = io };
    }

    /// Frees every track. Call once the audio thread has stopped.
    pub fn deinit(e: *Engine, proc: *Proc) void {
        proc.apply(e);
        e.collectLocked();
        for (&proc.tracks) |*t| if (t.*) |tr| {
            tr.destroy(e.gpa);
            t.* = null;
        };
        e.loaded = .{ null, null };
    }

    fn sendLocked(e: *Engine, cmd: Cmd) void {
        e.collectLocked();
        // The ring outsizes any burst the control plane makes; spinning keeps
        // the command rather than drop it if the audio thread is stalled.
        while (!e.cmds.push(cmd)) std.atomic.spinLoopHint();
    }

    fn collectLocked(e: *Engine) void {
        while (e.retired.pop()) |t| t.destroy(e.gpa);
    }

    /// Free the tracks the audio thread has let go of.
    pub fn collect(e: *Engine) void {
        e.lock.lockUncancelable(e.io);
        defer e.lock.unlock(e.io);
        e.collectLocked();
    }

    /// Takes ownership of `track` unless it was built for another rate than
    /// the engine's: the output may have switched device while it was built.
    pub fn load(e: *Engine, deck: u1, track: *Track) error{SampleRateChanged}!void {
        e.lock.lockUncancelable(e.io);
        defer e.lock.unlock(e.io);
        if (track.sample_rate != e.sample_rate.load(.monotonic)) return error.SampleRateChanged;
        e.loaded[deck] = track;
        e.sendLocked(.{ .load = .{ .deck = deck, .track = track } });
    }

    pub fn play(e: *Engine, deck: u1, on: bool) void {
        e.lock.lockUncancelable(e.io);
        defer e.lock.unlock(e.io);
        e.sendLocked(.{ .play = .{ .deck = deck, .on = on } });
    }

    pub fn seekSecs(e: *Engine, deck: u1, secs: f32) void {
        e.lock.lockUncancelable(e.io);
        defer e.lock.unlock(e.io);
        const t = e.loaded[deck] orelse return;
        const f: u64 = @intFromFloat(@max(secs, 0) * @as(f32, @floatFromInt(t.sample_rate)));
        e.sendLocked(.{ .seek = .{ .deck = deck, .frame = @min(f, t.frames) } });
    }

    pub fn setXfade(e: *Engine, x: f32) void {
        e.xfade.store(mixer.clamp(x, 0, 1), .monotonic);
    }
    pub fn setMaster(e: *Engine, g: f32) void {
        e.master.store(mixer.clamp(g, 0, 1), .monotonic);
    }

    /// Hands the decks over to a new Proc at `sample_rate`, resampling the
    /// loaded tracks, for a switch to a device with another rate. Call with
    /// the audio thread stopped. On error `p` is still valid.
    pub fn rerate(e: *Engine, p: *Proc, sample_rate: u32) !*Proc {
        e.lock.lockUncancelable(e.io);
        defer e.lock.unlock(e.io);
        p.apply(e);
        const next = try Proc.create(e.gpa, sample_rate);
        errdefer e.gpa.destroy(next);
        for (p.tracks, &p.heads) |maybe, *head| if (maybe) |t| if (t.sample_rate != sample_rate) {
            const samples = try resample.resampleStereo(e.gpa, e.io, t.samples, t.sample_rate, sample_rate);
            const ratio = @as(f64, @floatFromInt(sample_rate)) / @as(f64, @floatFromInt(t.sample_rate));
            e.gpa.free(t.samples);
            t.samples = samples;
            t.frames = samples.len / 2;
            t.sample_rate = sample_rate;
            head.* = @min(@as(u64, @intFromFloat(@as(f64, @floatFromInt(head.*)) * ratio)), t.frames << fp_shift);
        };
        next.tracks = p.tracks;
        next.heads = p.heads;
        next.playing = p.playing;
        e.sample_rate.store(sample_rate, .monotonic);
        e.gpa.destroy(p);
        return next;
    }

    /// Caller holds `lock`.
    pub fn positionSecs(e: *const Engine, deck: u1) f32 {
        const t = e.loaded[deck] orelse return 0;
        return @as(f32, @floatFromInt(e.decks[deck].frame())) / @as(f32, @floatFromInt(t.sample_rate));
    }
};

const Params = struct {
    playing: [2]bool,
    gain: [2]f32,
    trim: [2]f32,
    pitch: [2]f32,
    keylock: [2]bool,
    eq: [2][3]f32,
    xfade: f32,
    master: f32,

    fn read(e: *const Engine, playing: [2]bool) Params {
        var p: Params = undefined;
        p.playing = playing;
        for (0..2) |d| {
            const k = &e.decks[d];
            p.gain[d] = k.gain.load(.monotonic);
            p.trim[d] = k.trim.load(.monotonic);
            p.pitch[d] = k.pitch.load(.monotonic);
            p.keylock[d] = k.keylock.load(.monotonic);
            for (0..3) |b| p.eq[d][b] = k.eq[b].load(.monotonic);
        }
        p.xfade = e.xfade.load(.monotonic);
        p.master = e.master.load(.monotonic);
        return p;
    }
};

/// Everything the audio thread owns. Allocate once, before audio starts.
pub const Proc = struct {
    iso: mixer.Isolator,
    key: mixer.KeyShifter,
    s_keymix: mixer.Smoother(V4),
    s_gain: mixer.Smoother(V4),
    s_trim: mixer.Smoother(V4),
    s_eq: [3]mixer.Smoother(V4),
    s_pitch: [2]mixer.Smoother(f32),
    s_xfade: mixer.Smoother(f32),
    s_master: mixer.Smoother(f32),
    tracks: [2]?*Track = .{ null, null },
    heads: [2]u64 = .{ 0, 0 },
    playing: [2]bool = .{ false, false },

    pub fn create(gpa: Allocator, sample_rate: u32) !*Proc {
        const p = try gpa.create(Proc);
        const sr: f32 = @floatFromInt(sample_rate);
        const smooth_ms = 8.0;
        p.* = .{
            .iso = .init(sr),
            .key = .{},
            .s_keymix = .init(0.0, sr, 50.0),
            .s_gain = .init(0.8, sr, smooth_ms),
            .s_trim = .init(1.0, sr, smooth_ms),
            .s_eq = @splat(.init(1.0, sr, smooth_ms)),
            .s_pitch = @splat(.init(0.0, sr, 30.0)),
            .s_xfade = .init(0.5, sr, smooth_ms),
            .s_master = .init(0.9, sr, smooth_ms),
        };
        return p;
    }

    fn apply(p: *Proc, e: *Engine) void {
        while (e.cmds.pop()) |cmd| switch (cmd) {
            .load => |c| {
                if (p.tracks[c.deck]) |old| {
                    // Cannot fail: each load in `cmds` retires at most one track
                    // and both rings have the same capacity.
                    _ = e.retired.push(old);
                }
                p.tracks[c.deck] = c.track;
                p.heads[c.deck] = 0;
            },
            .seek => |c| if (p.tracks[c.deck]) |t| {
                p.heads[c.deck] = @min(c.frame, t.frames) << fp_shift;
            },
            .play => |c| p.playing[c.deck] = c.on,
        };
    }

    /// Render `out.len / channels` frames. Realtime-safe: no allocation, no
    /// locks, no blocking.
    pub fn render(p: *Proc, e: *Engine, out: []f32, channels: usize) void {
        p.apply(e);
        const par = Params.read(e, p.playing);
        const gain = mixer.perDeck(par.gain[0], par.gain[1]);
        const trim = mixer.perDeck(par.trim[0], par.trim[1]);
        var eq: [3]V4 = undefined;
        for (&eq, 0..) |*v, band| v.* = mixer.perDeck(par.eq[0][band], par.eq[1][band]);
        var heads = p.heads;
        var deck_peak: V4 = @splat(0);
        var master_peak: f32 = 0;

        var i: usize = 0;
        while (i + channels <= out.len) : (i += channels) {
            const xg = mixer.xfadeGains(p.s_xfade.next(par.xfade));

            var x: V4 = @splat(0);
            var key_on: [2]f32 = .{ 0, 0 };
            var shift: [2]f32 = .{ 1, 1 };
            inline for (0..2) |d| {
                const rate = 1.0 + p.s_pitch[d].next(par.pitch[d]);
                if (par.playing[d]) if (p.tracks[d]) |t| {
                    if (heads[d] < t.frames << fp_shift) {
                        const f = readFrame(t, heads[d]);
                        x[2 * d] = f[0];
                        x[2 * d + 1] = f[1];
                        heads[d] +|= @intFromFloat(rate * @as(f32, @floatFromInt(fp_one)));
                    }
                };
                if (par.keylock[d] and @abs(rate - 1.0) > 1e-3) {
                    key_on[d] = 1;
                    shift[d] = 1.0 / rate;
                }
            }

            const mix = p.s_keymix.next(mixer.perDeck(key_on[0], key_on[1]));
            const wet_mix = @select(f32, mix > @as(V4, @splat(1e-4)), mix, @as(V4, @splat(0)));
            const wet_on = @reduce(.Max, wet_mix) > 0;
            const wet = p.key.process(x, shift, wet_on);
            if (wet_on) x += (wet - x) * wet_mix;

            x *= p.s_trim.next(trim);
            x = p.iso.process(x, p.s_eq[0].next(eq[0]), p.s_eq[1].next(eq[1]), p.s_eq[2].next(eq[2]));
            x *= p.s_gain.next(gain);
            deck_peak = @max(deck_peak, @abs(x));

            const y = x * mixer.perDeck(xg[0], xg[1]);
            const mst = p.s_master.next(par.master);
            const out_l = mixer.softClip((y[0] + y[2]) * mst);
            const out_r = mixer.softClip((y[1] + y[3]) * mst);
            master_peak = @max(@max(master_peak, @abs(out_l)), @abs(out_r));
            writeFrame(out[i..][0..channels], out_l, out_r);
        }

        const peaks: [4]f32 = deck_peak;
        for (0..2) |d| {
            if (p.tracks[d]) |t| {
                const end = t.frames << fp_shift;
                if (heads[d] >= end) {
                    heads[d] = end;
                    p.playing[d] = false;
                }
            }
            e.decks[d].playhead.store(heads[d], .monotonic);
            e.decks[d].playing.store(p.playing[d], .monotonic);
            e.meters[d].bump(@max(peaks[2 * d], peaks[2 * d + 1]));
        }
        e.meters[2].bump(master_peak);
        p.heads = heads;
    }
};

/// Stereo frame at a Q32.32 playhead, linear interpolation.
inline fn readFrame(t: *const Track, fp: u64) [2]f32 {
    const idx: usize = @intCast(fp >> fp_shift);
    const frac = @as(f32, @floatFromInt(fp & (fp_one - 1))) / @as(f32, @floatFromInt(fp_one));
    const s = t.samples;
    const base = idx * 2;
    const l0 = s[base];
    const r0 = s[base + 1];
    if (idx + 1 < t.frames) {
        return .{ l0 + (s[base + 2] - l0) * frac, r0 + (s[base + 3] - r0) * frac };
    }
    return .{ l0, r0 };
}

inline fn writeFrame(frame: []f32, l: f32, r: f32) void {
    switch (frame.len) {
        0 => {},
        1 => frame[0] = (l + r) * 0.5,
        else => {
            frame[0] = l;
            frame[1] = r;
            @memset(frame[2..], 0);
        },
    }
}

test "seek clamps to the track and survives a render" {
    const gpa = std.testing.allocator;
    var e: Engine = .init(gpa, std.testing.io);
    const proc = try Proc.create(gpa, 44100);
    defer gpa.destroy(proc);
    defer e.deinit(proc);

    const t = try gpa.create(Track);
    t.* = .{
        .samples = try gpa.alloc(f32, 44100 * 2),
        .frames = 44100,
        .sample_rate = 44100,
        .name = try gpa.dupe(u8, "test"),
        .analysis = .{ .sample_rate = 44100, .duration_secs = 1, .bpm = 0, .beat_offset_secs = 0, .beats = &.{}, .key = .{ .tonic = "C", .mode = "major", .camelot = "8B", .confidence = 0 }, .loudness_dbfs = 0, .peak_dbfs = 0, .waveform = &.{} },
    };
    @memset(t.samples, 0);
    e.sample_rate.store(44100, .monotonic);
    try e.load(0, t);

    var buf: [64 * 2]f32 = undefined;
    e.seekSecs(0, 0.5);
    proc.render(&e, &buf, 2);
    try std.testing.expectEqual(@as(u64, 22050), e.decks[0].frame());
    e.seekSecs(0, 99);
    proc.render(&e, &buf, 2);
    try std.testing.expectEqual(@as(u64, 44100), e.decks[0].frame());
    e.seekSecs(0, -3);
    e.play(0, true);
    proc.render(&e, &buf, 2);
    try std.testing.expectEqual(@as(u64, 64), e.decks[0].frame());
}

test "a replaced track is retired, not freed by the audio side" {
    const gpa = std.testing.allocator;
    var e: Engine = .init(gpa, std.testing.io);
    const proc = try Proc.create(gpa, 44100);
    defer gpa.destroy(proc);
    defer e.deinit(proc);
    var buf: [16]f32 = undefined;
    for (0..3) |_| {
        const t = try gpa.create(Track);
        t.* = .{ .samples = try gpa.alloc(f32, 8), .frames = 4, .sample_rate = 44100, .name = try gpa.dupe(u8, "x"), .analysis = .{ .sample_rate = 44100, .duration_secs = 0, .bpm = 0, .beat_offset_secs = 0, .beats = &.{}, .key = .{ .tonic = "C", .mode = "major", .camelot = "8B", .confidence = 0 }, .loudness_dbfs = 0, .peak_dbfs = 0, .waveform = &.{} } };
        @memset(t.samples, 0);
        e.sample_rate.store(44100, .monotonic);
        try e.load(1, t);
        proc.render(&e, &buf, 2);
    }
    // std.testing.allocator reports a leak if any retired track was not freed
}

test "rerate resamples loaded tracks and keeps the playhead's time" {
    const gpa = std.testing.allocator;
    var e: Engine = .init(gpa, std.testing.io);
    var proc = try Proc.create(gpa, 44100);
    defer gpa.destroy(proc);
    defer e.deinit(proc);
    e.sample_rate.store(44100, .monotonic);
    const t = try gpa.create(Track);
    t.* = .{ .samples = try gpa.alloc(f32, 44100 * 2), .frames = 44100, .sample_rate = 44100, .name = try gpa.dupe(u8, "x"), .analysis = .{ .sample_rate = 44100, .duration_secs = 1, .bpm = 0, .beat_offset_secs = 0, .beats = &.{}, .key = .{ .tonic = "C", .mode = "major", .camelot = "8B", .confidence = 0 }, .loudness_dbfs = 0, .peak_dbfs = 0, .waveform = &.{} } };
    @memset(t.samples, 0.25);
    try e.load(0, t);
    e.seekSecs(0, 0.5);
    e.play(0, true);

    proc = try e.rerate(proc, 48000);
    try std.testing.expectEqual(@as(u32, 48000), e.sample_rate.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 48000), t.sample_rate);
    try std.testing.expectEqual(@as(u64, 48000), t.frames);
    var buf: [2]f32 = undefined;
    proc.render(&e, &buf, 2);
    try std.testing.expectEqual(@as(u64, 24001), e.decks[0].frame());
    try std.testing.expect(e.decks[0].playing.load(.monotonic));

    const stale = try gpa.create(Track);
    stale.* = t.*;
    stale.sample_rate = 44100;
    stale.samples = try gpa.dupe(f32, t.samples);
    stale.name = try gpa.dupe(u8, "stale");
    stale.analysis.beats = &.{};
    stale.analysis.waveform = &.{};
    defer stale.destroy(gpa);
    try std.testing.expectError(error.SampleRateChanged, e.load(1, stale));
}
