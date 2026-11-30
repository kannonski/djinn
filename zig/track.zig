//! Turning decoded audio into a deck-ready Track (crates/engine/src/deck.rs
//! `build_track`): analyze the original, convert to engine-rate stereo.

const std = @import("std");
const analysis = @import("analysis.zig");
const resample = @import("resample.zig");
const sync = @import("sync.zig");
const marks = @import("marks.zig");
const engine = @import("engine.zig");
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

/// CPU-heavy: call off the audio thread. Analysis, the kick envelope and
/// resampling run concurrently on `io`.
pub fn build(gpa: Allocator, io: Io, decoded: Decoded, name: []const u8, engine_sr: u32) !*Track {
    var an_task = io.async(analysis.analyzeInterleaved, .{ gpa, io, decoded.samples, decoded.channels, decoded.sample_rate, .{} });
    var kick_task = io.async(sync.KickEnvelope.init, .{ gpa, decoded.samples, decoded.channels, decoded.sample_rate });
    var id_task = io.async(marks.trackId, .{ decoded.samples, decoded.channels, decoded.sample_rate });
    defer _ = id_task.await(io);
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
        .id = id_task.await(io),
    };
    return t;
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
