// Zig port of the djinn engine, beside the Rust crates. See zig/README.md.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const djinn = b.addModule("djinn", .{
        .root_source_file = b.path("zig/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    addPffft(b, djinn);
    addMiniaudio(b, djinn);

    const test_step = b.step("test", "Run the unit tests");
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = djinn })).step);
    // The weight readers, MAEST's windows and EffNet's front end are plain Zig; the rest of zig/stems needs MLX.
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("zig/stems/torch.zig"), .target = target }) })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("zig/stems/safetensors.zig"), .target = target }) })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("zig/stems/maest.zig"), .target = target }) })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("zig/stems/onnx.zig"), .target = target }) })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("zig/stems/effnet.zig"), .target = target, .imports = &.{.{ .name = "djinn", .module = djinn }} }) })).step);

    // Always ReleaseFast, whatever -Doptimize says.
    const fast = b.createModule(.{
        .root_source_file = b.path("zig/root.zig"),
        .target = target,
        .optimize = .ReleaseFast,
    });
    addPffft(b, fast);
    addMiniaudio(b, fast);
    const bench = b.addExecutable(.{
        .name = "djinn-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("zig/bench.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .imports = &.{.{ .name = "djinn", .module = fast }},
        }),
    });
    const run = b.addRunArtifact(bench);
    run.setCwd(b.path("."));
    run.addArg(".zig-cache/bench");
    run.has_side_effects = true;
    b.step("bench", "Time track loading and mixing against the Rust engine's numbers").dependOn(&run.step);

    const play = b.addExecutable(.{ .name = "djinn-play", .root_module = appModule(b, "zig/play.zig", target, fast) });
    b.installArtifact(play);
    const run_play = b.addRunArtifact(play);
    run_play.addPassthruArgs();
    b.step("play", "Play a file: zig build play -- [options] FILE").dependOn(&run_play.step);

    const eval = b.addExecutable(.{ .name = "djinn-eval", .root_module = appModule(b, "zig/eval.zig", target, fast) });
    b.step("eval", "Build djinn-eval (analysis of files as TSV)").dependOn(&b.addInstallArtifact(eval, .{}).step);

    const host_mod = appModule(b, "zig/main.zig", target, fast);
    const web = b.addOptions();
    web.addOption([]const []const u8, "files", &web_files);
    host_mod.addOptions("web", web);
    for (web_files) |f| host_mod.addAnonymousImport(b.fmt("web/{s}", .{f}), .{ .root_source_file = b.path(b.fmt("web/{s}", .{f})) });
    if (target.result.os.tag == .macos) {
        // Controller mode (--rane) talks MIDI through CoreMIDI.
        host_mod.linkFramework("CoreMIDI", .{});
        host_mod.linkFramework("CoreFoundation", .{});
    }
    const host = b.addExecutable(.{ .name = "djinn", .root_module = host_mod });
    b.installArtifact(host);
    const run_host = b.addRunArtifact(host);
    run_host.addPassthruArgs();
    b.step("run", "Run the engine host: zig build run -- [options]").dependOn(&run_host.step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = host_mod })).step);

    // Stem separation on Apple GPUs through mlx-c; built only by `zig build stems`.
    if (target.result.os.tag == .macos) {
        const prefix = b.option([]const u8, "mlx", "mlx-c install prefix (default /opt/homebrew)") orelse "/opt/homebrew";
        const mod = b.createModule(.{
            .root_source_file = b.path("zig/stems/main.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .imports = &.{.{ .name = "djinn", .module = fast }},
            .link_libc = true,
        });
        mod.addLibraryPath(.{ .cwd_relative = b.fmt("{s}/lib", .{prefix}) });
        mod.linkSystemLibrary("mlxc", .{});
        const stems = b.addExecutable(.{ .name = "djinn-stems", .root_module = mod });
        b.step("stems", "Build djinn-stems (needs mlx-c: brew install mlx-c)").dependOn(&b.addInstallArtifact(stems, .{}).step);
        const beats_mod = b.createModule(.{
            .root_source_file = b.path("zig/stems/beats.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .imports = &.{.{ .name = "djinn", .module = fast }},
            .link_libc = true,
        });
        beats_mod.addLibraryPath(.{ .cwd_relative = b.fmt("{s}/lib", .{prefix}) });
        beats_mod.linkSystemLibrary("mlxc", .{});
        const beats = b.addExecutable(.{ .name = "djinn-beats", .root_module = beats_mod });
        b.step("beats", "Build djinn-beats, Beat This! on MLX (needs mlx-c)").dependOn(&b.addInstallArtifact(beats, .{}).step);
        const styles_mod = b.createModule(.{
            .root_source_file = b.path("zig/stems/styles.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .imports = &.{.{ .name = "djinn", .module = fast }},
            .link_libc = true,
        });
        styles_mod.addLibraryPath(.{ .cwd_relative = b.fmt("{s}/lib", .{prefix}) });
        styles_mod.linkSystemLibrary("mlxc", .{});
        const styles = b.addExecutable(.{ .name = "djinn-styles", .root_module = styles_mod });
        b.step("styles", "Build djinn-styles, MAEST music styles on MLX (needs mlx-c)").dependOn(&b.addInstallArtifact(styles, .{}).step);
        const moods_mod = b.createModule(.{
            .root_source_file = b.path("zig/stems/moods.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .imports = &.{.{ .name = "djinn", .module = fast }},
            .link_libc = true,
        });
        moods_mod.addLibraryPath(.{ .cwd_relative = b.fmt("{s}/lib", .{prefix}) });
        moods_mod.linkSystemLibrary("mlxc", .{});
        const moods = b.addExecutable(.{ .name = "djinn-moods", .root_module = moods_mod });
        b.step("moods", "Build djinn-moods, EffNet-Discogs vocals, timbre and moods on MLX (needs mlx-c)").dependOn(&b.addInstallArtifact(moods, .{}).step);
    }
}

/// Served by the host, embedded in its binary.
const web_files = [_][]const u8{ "index.html", "sw.js", "manifest.webmanifest", "icon.svg", "pkg/djinn_dsp.js", "pkg/djinn_dsp_bg.wasm" };

/// An executable's module, ReleaseFast like the engine it links, with the
/// audio output.
fn appModule(b: *std.Build, root: []const u8, target: std.Build.ResolvedTarget, djinn: *std.Build.Module) *std.Build.Module {
    const mod = b.createModule(.{
        .root_source_file = b.path(root),
        .target = target,
        .optimize = .ReleaseFast,
        .imports = &.{.{ .name = "djinn", .module = djinn }},
        .link_libc = true,
    });
    mod.addIncludePath(b.dependency("miniaudio", .{}).path(""));
    mod.addCSourceFile(.{ .file = b.path("zig/ma_out.c"), .flags = &ma_flags });
    return mod;
}

fn addPffft(b: *std.Build, mod: *std.Build.Module) void {
    const dep = b.dependency("pffft", .{});
    mod.link_libc = true;
    mod.addIncludePath(dep.path("include/pffft"));
    mod.addCSourceFiles(.{
        .root = dep.path("src"),
        .files = &.{ "pffft.c", "pffft_common.c" },
        .flags = &.{"-D_USE_MATH_DEFINES"},
    });
}

const ma_flags = [_][]const u8{ "-DMA_NO_ENCODING", "-DMA_NO_GENERATION", "-DMA_NO_RESOURCE_MANAGER", "-DMA_NO_NODE_GRAPH", "-DMA_NO_ENGINE" };

fn addMiniaudio(b: *std.Build, mod: *std.Build.Module) void {
    mod.link_libc = true;
    mod.addIncludePath(b.dependency("miniaudio", .{}).path(""));
    mod.addCSourceFiles(.{ .root = b.path("zig"), .files = &.{ "miniaudio.c", "ma_decode.c" }, .flags = &ma_flags });
    if (mod.resolved_target.?.result.os.tag == .macos) {
        mod.addCSourceFile(.{ .file = b.path("zig/at_length.c") });
        mod.linkFramework("AudioToolbox", .{});
        mod.linkFramework("CoreFoundation", .{});
    }
    if (mod.resolved_target.?.result.os.tag == .linux) {
        // miniaudio loads libasound with dlopen: no ALSA headers or library needed to build.
        for ([_][]const u8{ "dl", "pthread", "m" }) |lib| mod.linkSystemLibrary(lib, .{});
    }
}
