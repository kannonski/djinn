//! FFmpeg's libraries for the bundle, as configure would build them (its
//! output is in ffmpeg/, the sources it picks in ffmpeg_sources.zig), and
//! av.c, djinn's way into them (av_aac.c into the AAC decoder's state).

const std = @import("std");
const sources = @import("ffmpeg_sources.zig");

/// Its math, called djinn_libm_* here and taken from Apple's libm by av.c.
pub const libm = [_][]const u8{ "atan", "atanf", "atan2", "atan2f", "cbrt", "cbrtf", "cos", "cosh", "exp", "exp2", "exp2f", "fmod", "frexp", "hypot", "ldexpf", "log", "log10", "log2f", "pow", "powf", "sin", "sinf", "sinh", "tan", "tanh" };

const defines = [_][]const u8{ "-D_ISOC11_SOURCE", "-D_FILE_OFFSET_BITS=64", "-D_LARGEFILE_SOURCE", "-DPIC", "-fPIC" };
const c_flags = defines ++ [_][]const u8{ "-DHAVE_AV_CONFIG_H", "-std=c17", "-fno-common", "-fomit-frame-pointer", "-pthread", "-O3", "-fno-math-errno", "-fno-signed-zeros", "-mstack-alignment=16", "-w" } ++ renames: {
    var out: [libm.len][]const u8 = undefined;
    for (libm, &out) |f, *o| o.* = "-D" ++ f ++ "=djinn_libm_" ++ f;
    break :renames out;
};

pub fn library(b: *std.Build, target: std.Build.ResolvedTarget, dep: *std.Build.Dependency) *std.Build.Step.Compile {
    const mod = b.createModule(.{ .target = target, .optimize = .ReleaseFast, .link_libc = true });
    mod.addIncludePath(b.path("zig/bundle/ffmpeg"));
    mod.addIncludePath(dep.path(""));
    mod.addIncludePath(dep.path("compat/dispatch_semaphore"));
    mod.addIncludePath(dep.path("compat/stdbit"));
    inline for (sources.libs) |l| {
        const files = l[1];
        var c: std.ArrayList([]const u8) = .empty;
        var s: std.ArrayList([]const u8) = .empty;
        for (files) |f| (if (std.mem.endsWith(u8, f, ".S")) &s else &c).append(b.allocator, f) catch @panic("OOM");
        mod.addCSourceFiles(.{ .root = dep.path(""), .files = c.items, .flags = &c_flags });
        mod.addCSourceFiles(.{ .root = dep.path(""), .files = s.items, .flags = &defines });
    }
    mod.addCSourceFile(.{ .file = b.path("zig/av.c"), .flags = &.{"-std=c17"} });
    mod.addCSourceFile(.{ .file = b.path("zig/av_aac.c"), .flags = &c_flags });
    return b.addLibrary(.{ .name = "ffmpeg", .root_module = mod, .linkage = .static });
}
