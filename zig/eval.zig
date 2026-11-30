//! djinn-eval FILE...: the engine's analysis of each file as TSV
//! (file, seconds, bpm, beat offset, tonic, mode, camelot, key confidence),
//! for scoring against reference annotations.

const std = @import("std");
const djinn = @import("djinn");
const Io = std.Io;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var buf: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writer(io, &buf);
    const w = &stdout.interface;
    for (args[1..]) |path| {
        var d = djinn.decode.file(gpa, io, path) catch |err| {
            std.debug.print("{s}: {t}\n", .{ path, err });
            continue;
        };
        defer d.deinit(gpa);
        var a = try djinn.analysis.analyzeInterleaved(gpa, io, d.samples, d.channels, d.sample_rate, .{});
        defer a.deinit(gpa);
        try w.print("{s}\t{d:.3}\t{d:.4}\t{d:.4}\t{s}\t{s}\t{s}\t{d:.3}\n", .{ path, a.duration_secs, a.bpm, a.beat_offset_secs, a.key.tonic, a.key.mode, a.key.camelot, a.key.confidence });
        try w.flush();
    }
}
