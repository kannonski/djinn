//! FFmpeg's libraries for the bundle, as configure would build them (its
//! output is in ffmpeg/, the sources it picks in ffmpeg_sources.zig; on
//! Linux ffmpeg/linux-*/config.h and ffmpeg_sources_linux.zig), and av.c,
//! seyir's way into them (av_aac.c into the AAC decoder's state).

const std = @import("std");
const sources = @import("ffmpeg_sources.zig");
const linux = @import("ffmpeg_sources_linux.zig");

/// Its math, called seyir_libm_* here and taken from the system's libm by av.c.
pub const libm = [_][]const u8{ "atan", "atanf", "atan2", "atan2f", "cbrt", "cbrtf", "cos", "cosh", "exp", "exp2", "exp2f", "fmod", "frexp", "hypot", "ldexpf", "log", "log10", "log2f", "pow", "powf", "sin", "sinf", "sinh", "tan", "tanh" };

const defines = [_][]const u8{ "-D_ISOC11_SOURCE", "-D_FILE_OFFSET_BITS=64", "-D_LARGEFILE_SOURCE", "-DPIC", "-fPIC" };
const base_flags = defines ++ [_][]const u8{ "-DHAVE_AV_CONFIG_H", "-std=c17", "-fno-common", "-fomit-frame-pointer", "-pthread", "-O3", "-fno-math-errno", "-fno-signed-zeros", "-mstack-alignment=16", "-w" };
const c_flags = base_flags ++ renames: {
    var out: [libm.len][]const u8 = undefined;
    for (libm, &out) |f, *o| o.* = "-D" ++ f ++ "=seyir_libm_" ++ f;
    break :renames out;
};

pub fn library(b: *std.Build, target: std.Build.ResolvedTarget, dep: *std.Build.Dependency) *std.Build.Step.Compile {
    const mod = b.createModule(.{ .target = target, .optimize = .ReleaseFast, .link_libc = true });
    const t = target.result;
    const linux_os = t.os.tag == .linux;
    if (linux_os) mod.addIncludePath(b.path(b.fmt("zig/bundle/ffmpeg/linux-{t}", .{t.cpu.arch})));
    mod.addIncludePath(b.path("zig/bundle/ffmpeg"));
    mod.addIncludePath(dep.path(""));
    if (!linux_os) {
        mod.addIncludePath(dep.path("compat/dispatch_semaphore"));
        mod.addIncludePath(dep.path("compat/stdbit"));
    }
    const extra: []const []const u8 = if (linux_os) &linux_flags else &.{};
    const libm_h = b.root.joinString(b.allocator, "zig/bundle/ffmpeg/libm.h") catch @panic("OOM");
    const cf: []const []const u8 = if (linux_os) std.mem.concat(b.allocator, []const u8, &.{ &base_flags, &.{ "-include", libm_h } }) catch @panic("OOM") else &c_flags;
    if (!linux_os) addLibs(b, mod, dep, sources.libs, cf, extra) else switch (t.cpu.arch) {
        .aarch64 => addLibs(b, mod, dep, linux.aarch64, cf, extra),
        .x86_64 => addLibs(b, mod, dep, linux.x86_64, cf, extra),
        else => @panic("the bundle's FFmpeg is configured for arm64 and x86-64 Linux"),
    }
    mod.addCSourceFile(.{ .file = b.path("zig/av.c"), .flags = &.{"-std=c17"} });
    mod.addCSourceFile(.{ .file = b.path("zig/av_aac.c"), .flags = std.mem.concat(b.allocator, []const u8, &.{ cf, extra }) catch @panic("OOM") });
    return b.addLibrary(.{ .name = "ffmpeg", .root_module = mod, .linkage = .static });
}

/// What configure adds on Linux (and libm.h for the renames).
const linux_flags = [_][]const u8{ "-D_POSIX_C_SOURCE=200112", "-D_XOPEN_SOURCE=600" };

fn addLibs(b: *std.Build, mod: *std.Build.Module, dep: *std.Build.Dependency, comptime libs: anytype, cf: []const []const u8, extra: []const []const u8) void {
    inline for (libs) |l| {
        var c: std.ArrayList([]const u8) = .empty;
        var s: std.ArrayList([]const u8) = .empty;
        for (l[1]) |f| (if (std.mem.endsWith(u8, f, ".S")) &s else &c).append(b.allocator, f) catch @panic("OOM");
        mod.addCSourceFiles(.{ .root = dep.path(""), .files = c.items, .flags = std.mem.concat(b.allocator, []const u8, &.{ cf, extra }) catch @panic("OOM") });
        mod.addCSourceFiles(.{ .root = dep.path(""), .files = s.items, .flags = std.mem.concat(b.allocator, []const u8, &.{ &defines, extra }) catch @panic("OOM") });
    }
}
