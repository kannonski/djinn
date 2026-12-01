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
    var kick_task = io.async(sync.KickEnvelope.init, .{ gpa, decoded.samples, decoded.channels, decoded.sample_rate });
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

fn fetchBeats(src: BeatSource, gpa: Allocator, io: Io, decoded: Decoded, id: u64) ?netbeats.NetBeats {
    return src.get(src.ctx, gpa, io, decoded, id);
}

/// The first frame above -60 dBFS, where the cue point starts.
fn firstSound(samples: []const f32) usize {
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
