//! Turning decoded audio into a deck-ready Track (crates/engine/src/deck.rs
//! `build_track`): analyze the original, convert to engine-rate stereo.

const std = @import("std");
const analysis = @import("analysis.zig");
const resample = @import("resample.zig");
const sync = @import("sync.zig");
const marks = @import("marks.zig");
const engine = @import("engine.zig");
const netbeats = @import("netbeats.zig");
const Track = engine.Track;
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Decoded = struct {
    samples: []f32, // interleaved
    channels: u16,
    sample_rate: u32,

    pub fn deinit(d: *Decoded, gpa: Allocator) void {
        gpa.free(d.samples);
    }
};

/// Beats found elsewhere (djinn-beats) for a track, given its audio and its
/// id; null keeps the analysis' own. Owned by the caller.
pub const BeatSource = struct {
    ctx: *anyopaque,
    get: *const fn (ctx: *anyopaque, gpa: Allocator, io: Io, decoded: Decoded, id: u64) ?netbeats.NetBeats,
};

/// CPU-heavy: call off the audio thread. Analysis, the kick envelope,
/// resampling and `beats` run concurrently on `io`.
pub fn build(gpa: Allocator, io: Io, decoded: Decoded, name: []const u8, engine_sr: u32, beats_from: ?BeatSource) !*Track {
    var an_task = io.async(analysis.analyzeInterleaved, .{ gpa, io, decoded.samples, decoded.channels, decoded.sample_rate, .{} });
    var kick_task = io.async(sync.KickEnvelope.init, .{ gpa, io, decoded.samples, decoded.channels, decoded.sample_rate });
    const id = marks.trackId(decoded.samples, decoded.channels, decoded.sample_rate);
    var net_task = if (beats_from) |src| io.async(fetchBeats, .{ src, gpa, io, decoded, id }) else null;
    var net_done = false;
    defer if (!net_done) if (net_task) |*f| if (f.cancel(io)) |n| n.deinit(gpa);
    defer if (kick_task.await(io)) |k| {
        var kk = k;
        kk.deinit(gpa);
    } else |_| {};
    const samples = engineRate(gpa, io, decoded, engine_sr) catch |err| {
        if (an_task.await(io)) |an| {
            var a = an;
            a.deinit(gpa);
        } else |_| {}
        return err;
    };
    errdefer gpa.free(samples);
    var an = try an_task.await(io);
    errdefer an.deinit(gpa);
    if (net_task) |*f| {
        net_done = true;
        if (f.await(io)) |n| {
            defer n.deinit(gpa);
            try an.useBeats(gpa, n);
        }
    }

    const kicks = try kick_task.await(io);
    const beats = try sync.onKicks(gpa, kicks, an.beats, an.steady);
    defer gpa.free(beats);
    var grid = try sync.Grid.init(gpa, beats, engine_sr);
    errdefer grid.deinit(gpa);
    const t = try gpa.create(Track);
    errdefer gpa.destroy(t);
    t.* = .{
        .samples = samples,
        .frames = samples.len / 2,
        .sample_rate = engine_sr,
        .name = try gpa.dupe(u8, name),
        .analysis = an,
        .grid = grid,
        .marks = .{ .cue = .init(@as(u64, firstSound(samples)) << engine.fp_shift) },
        .id = id,
    };
    return t;
}

/// A track's analysis and beats, made apart from its samples.
pub const Analysed = struct {
    analysis: analysis.Analysis,
    /// Seconds.
    beats: []f64,

    pub fn deinit(a: *Analysed, gpa: Allocator) void {
        a.analysis.deinit(gpa);
        gpa.free(a.beats);
    }
};

/// The analysis of `decoded`, track `id`, its beats from `beats_from` when
/// it has them. CPU-heavy.
pub fn analyse(gpa: Allocator, io: Io, decoded: Decoded, id: u64, beats_from: ?BeatSource, key: ?analysis.KeyResult) !Analysed {
    var an_task = io.async(analysis.analyzeInterleaved, .{ gpa, io, decoded.samples, decoded.channels, decoded.sample_rate, .{ .key = key } });
    var kick_task = io.async(sync.KickEnvelope.init, .{ gpa, io, decoded.samples, decoded.channels, decoded.sample_rate });
    var net_task = if (beats_from) |src| io.async(fetchBeats, .{ src, gpa, io, decoded, id }) else null;
    var net_done = false;
    defer if (!net_done) if (net_task) |*f| if (f.cancel(io)) |n| n.deinit(gpa);
    defer if (kick_task.await(io)) |k| {
        var kk = k;
        kk.deinit(gpa);
    } else |_| {};
    var an = try an_task.await(io);
    errdefer an.deinit(gpa);
    if (net_task) |*f| {
        net_done = true;
        if (f.await(io)) |n| {
            defer n.deinit(gpa);
            try an.useBeats(gpa, n);
        }
    }
    const kicks = try kick_task.await(io);
    return .{ .analysis = an, .beats = try sync.onKicks(gpa, kicks, an.beats, an.steady) };
}

/// An analysis of nothing yet, for a track streaming in.
pub fn unanalysed(sample_rate: u32, duration_secs: f32) analysis.Analysis {
    return .{ .sample_rate = sample_rate, .duration_secs = duration_secs, .bpm = 0, .beat_offset_secs = 0, .steady = true, .beats = &.{}, .key = .{ .tonic = "", .mode = "", .camelot = "", .confidence = 0 }, .loudness_dbfs = 0, .peak_dbfs = 0, .waveform = &.{} };
}

/// A track of `frames` silent frames at `engine_sr`, its audio to come:
/// see `Track.paged` and `Track.analysed`.
pub fn silent(gpa: Allocator, name: []const u8, frames: usize, engine_sr: u32, src_sr: u32) !*Track {
    const samples = try std.heap.page_allocator.alloc(f32, 2 * frames);
    errdefer std.heap.page_allocator.free(samples);
    const t = try gpa.create(Track);
    errdefer gpa.destroy(t);
    t.* = .{
        .samples = samples,
        .frames = frames,
        .sample_rate = engine_sr,
        .name = try gpa.dupe(u8, name),
        .analysis = unanalysed(src_sr, @as(f32, @floatFromInt(frames)) / @as(f32, @floatFromInt(engine_sr))),
        .paged = true,
        .analysed = .init(false),
    };
    return t;
}

/// Puts `a` on `t`, which streamed in, at its rate now; takes `a`'s
/// analysis. Call with `Engine.lock`, once.
pub fn publish(gpa: Allocator, t: *Track, a: *Analysed) !void {
    t.grid = try sync.Grid.init(gpa, a.beats, t.sample_rate);
    t.analysis.deinit(gpa);
    t.analysis = a.analysis;
    a.analysis = unanalysed(0, 0);
    t.analysed.store(true, .release);
}

fn fetchBeats(src: BeatSource, gpa: Allocator, io: Io, decoded: Decoded, id: u64) ?netbeats.NetBeats {
    return src.get(src.ctx, gpa, io, decoded, id);
}

/// The first frame above -60 dBFS, where the cue point starts.
pub fn firstSound(samples: []const f32) usize {
    for (samples, 0..) |x, i| if (@abs(x) > 1e-3) return i / 2;
    return 0;
}

fn engineRate(gpa: Allocator, io: Io, decoded: Decoded, engine_sr: u32) ![]f32 {
    if (decoded.channels == 2) return resample.resampleStereo(gpa, io, decoded.samples, decoded.sample_rate, engine_sr);
    const stereo = try toStereo(gpa, decoded.samples, decoded.channels);
    if (decoded.sample_rate == engine_sr) return stereo;
    defer gpa.free(stereo);
    return resample.resampleStereo(gpa, io, stereo, decoded.sample_rate, engine_sr);
}

fn toStereo(gpa: Allocator, interleaved: []const f32, channels: u16) ![]f32 {
    const ch: usize = @max(channels, 1);
    if (ch == 2) return gpa.dupe(f32, interleaved);
    const frames = interleaved.len / ch;
    const out = try gpa.alloc(f32, frames * 2);
    for (0..frames) |f| {
        const l = interleaved[f * ch];
        out[2 * f] = l;
        out[2 * f + 1] = if (ch >= 2) interleaved[f * ch + 1] else l;
    }
    return out;
}
