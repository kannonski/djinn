// Zig port of the djinn engine, beside the Rust crates. See zig/README.md.

const std = @import("std");
const bundle_ffmpeg = @import("zig/bundle/ffmpeg.zig");
const bundle_mlx = @import("zig/bundle/mlx.zig");
const version = @import("build.zig.zon").version;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const djinn = b.addModule("djinn", .{
        .root_source_file = b.path("zig/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    addPffft(b, djinn);
    addSoxr(b, djinn);
    addMiniaudio(b, djinn);
    addConfig(b, djinn, false);

    const test_step = b.step("test", "Run the unit tests");
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = djinn })).step);
    // The weight readers, MAEST's windows and EffNet's front end are plain Zig; the rest of zig/stems needs MLX.
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("zig/stems/torch.zig"), .target = target }) })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("zig/stems/safetensors.zig"), .target = target }) })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("zig/stems/maest.zig"), .target = target }) })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("zig/stems/allin1.zig"), .target = target }) })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("zig/stems/onnx.zig"), .target = target }) })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("zig/stems/effnet.zig"), .target = target, .imports = &.{.{ .name = "djinn", .module = djinn }} }) })).step);

    // Always ReleaseFast, whatever -Doptimize says.
    const fast = b.createModule(.{
        .root_source_file = b.path("zig/root.zig"),
        .target = target,
        .optimize = .ReleaseFast,
    });
    addPffft(b, fast);
    addSoxr(b, fast);
    addMiniaudio(b, fast);
    addConfig(b, fast, false);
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
    b.step("bench", "Time track loading and mixing").dependOn(&run.step);

    const mixcheck = b.addExecutable(.{
        .name = "djinn-mixcheck",
        .root_module = b.createModule(.{
            .root_source_file = b.path("zig/mixcheck.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .imports = &.{.{ .name = "djinn", .module = fast }},
        }),
    });
    b.step("mixcheck", "Build zig-out/bin/djinn-mixcheck: an armed mix from A to B rendered offline").dependOn(&b.addInstallArtifact(mixcheck, .{}).step);

    const play = b.addExecutable(.{ .name = "djinn-play", .root_module = appModule(b, "zig/play.zig", target, fast) });
    b.installArtifact(play);
    const run_play = b.addRunArtifact(play);
    run_play.addPassthruArgs();
    b.step("play", "Play a file: zig build play -- [options] FILE").dependOn(&run_play.step);

    const eval = b.addExecutable(.{ .name = "djinn-eval", .root_module = appModule(b, "zig/eval.zig", target, fast) });
    b.step("eval", "Build djinn-eval (analysis of files as TSV)").dependOn(&b.addInstallArtifact(eval, .{}).step);

    const host_mod = appModule(b, "zig/main.zig", target, fast);
    addHost(b, host_mod);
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
        const sections_mod = b.createModule(.{
            .root_source_file = b.path("zig/stems/sections.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .imports = &.{.{ .name = "djinn", .module = fast }},
            .link_libc = true,
        });
        sections_mod.addLibraryPath(.{ .cwd_relative = b.fmt("{s}/lib", .{prefix}) });
        sections_mod.linkSystemLibrary("mlxc", .{});
        const sections = b.addExecutable(.{ .name = "djinn-sections", .root_module = sections_mod });
        b.step("sections", "Build djinn-sections, All-In-One song sections on MLX (needs mlx-c)").dependOn(&b.addInstallArtifact(sections, .{}).step);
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

        addBundle(b, target);
    }
}

/// One binary, zig-out/bundle/djinn: the host with its tools as subcommands,
/// their weights, MLX and FFmpeg built in, from source (zig/bundle/).
fn addBundle(b: *std.Build, native: std.Build.ResolvedTarget) void {
    // M1 baseline: the one binary runs on every Apple silicon Mac.
    var query = native.query;
    query.cpu_model = .{ .explicit = &std.Target.aarch64.cpu.apple_m1 };
    const target = b.resolveTargetQuery(query);
    const step = b.step("bundle", "Build djinn as one binary (needs Xcode's Metal compiler)");
    const home = b.graph.environ_map.get("HOME") orelse "";
    const weights = b.option([]const u8, "weights", "the tools' weights (default ~/.cache/djinn, then ~/.cache/torch/hub/checkpoints)") orelse b.fmt("{s}/.cache/djinn", .{home});
    const ffmpeg_dep = b.lazyDependency("ffmpeg", .{});
    const deps: [5]?*std.Build.Dependency = .{ b.lazyDependency("mlx", .{}), b.lazyDependency("mlx_c", .{}), b.lazyDependency("metal_cpp", .{}), b.lazyDependency("json", .{}), b.lazyDependency("fmt", .{}) };
    for (deps) |d| if (d == null) return;
    const mlx = bundle_mlx.build(b, target, .{ .mlx = deps[0].?, .mlx_c = deps[1].?, .metal_cpp = deps[2].?, .json = deps[3].?, .fmt = deps[4].? });

    const djinn = b.createModule(.{ .root_source_file = b.path("zig/root.zig"), .target = target, .optimize = .ReleaseFast });
    addPffft(b, djinn);
    addSoxr(b, djinn);
    addMiniaudio(b, djinn);
    addConfig(b, djinn, true);
    djinn.linkLibrary(bundle_ffmpeg.library(b, target, ffmpeg_dep orelse return));

    const mod = appModule(b, "zig/bundle.zig", target, djinn);
    addHost(b, mod);
    for (mlx.includes) |p| mod.addIncludePath(p);
    mod.addCSourceFile(.{ .file = b.path("zig/bundle/metallib.cpp"), .flags = &.{"-std=c++20"} });
    mod.linkLibrary(mlx.lib);
    mod.link_libcpp = true;
    mod.addAnonymousImport("mlx.metallib", .{ .root_source_file = mlx.metallib });

    var asm_src: std.Io.Writer.Allocating = .init(b.allocator);
    var zig_src: std.Io.Writer.Allocating = .init(b.allocator);
    const a = &asm_src.writer;
    const z = &zig_src.writer;
    a.writeAll("\t.section __TEXT,__const\n") catch @panic("OOM");
    z.writeAll("const std = @import(\"std\");\n") catch @panic("OOM");
    var table: std.Io.Writer.Allocating = .init(b.allocator);
    for (bundled_files, 0..) |name, i| {
        const path = found: {
            for ([_][]const u8{ weights, b.fmt("{s}/.cache/torch/hub/checkpoints", .{home}) }) |dir| {
                const p = b.fmt("{s}/{s}", .{ dir, name });
                if (std.Io.Dir.cwd().access(b.graph.io, p, .{})) |_| break :found p else |_| {}
            }
            step.dependOn(&b.addFail(b.fmt("bundle: no {s} in {s} or ~/.cache/torch/hub/checkpoints", .{ name, weights })).step);
            return;
        };
        a.print("\t.p2align 14\n\t.globl _djinn_file_{d}\n_djinn_file_{d}:\n\t.incbin \"{s}\"\n\t.globl _djinn_file_{d}_end\n_djinn_file_{d}_end:\n", .{ i, i, path, i, i }) catch @panic("OOM");
        z.print("extern const djinn_file_{d}: u8;\nextern const djinn_file_{d}_end: u8;\n", .{ i, i }) catch @panic("OOM");
        table.writer.print("    .{{ \"{s}\", &djinn_file_{d}, &djinn_file_{d}_end }},\n", .{ name, i, i }) catch @panic("OOM");
    }
    z.print(
        \\const files = [_]struct {{ []const u8, *const u8, *const u8 }}{{
        \\{s}}};
        \\
        \\pub fn get(name: []const u8) ?[]align(64) const u8 {{
        \\    for (files) |f| if (std.mem.eql(u8, f[0], name)) {{
        \\        const start: [*]align(64) const u8 = @ptrCast(@alignCast(f[1]));
        \\        return start[0 .. @intFromPtr(f[2]) - @intFromPtr(f[1])];
        \\    }};
        \\    return null;
        \\}}
        \\
    , .{table.written()}) catch @panic("OOM");
    const wf = b.addWriteFiles();
    mod.addAssemblyFile(wf.add("weights.S", asm_src.written()));
    mod.addImport("weights", b.createModule(.{ .root_source_file = wf.add("weights.zig", zig_src.written()), .target = target, .optimize = .ReleaseFast }));

    mod.linkFramework("AppKit", .{});
    mod.linkSystemLibrary("objc", .{});

    const exe = b.addExecutable(.{ .name = "djinn", .root_module = mod });
    step.dependOn(&b.addInstallArtifact(exe, .{ .dest_dir = .{ .override = .{ .custom = "bundle" } } }).step);
    addApp(b, exe);
}

/// zig-out/djinn.app: the one binary as a Mac app (zig/app.zig), signed ad
/// hoc unless -Dsign names an identity of the keychain's.
fn addApp(b: *std.Build, exe: *std.Build.Step.Compile) void {
    const step = b.step("app", "Build djinn.app, the one binary as a Mac app");
    const sign = b.option([]const u8, "sign", "codesign identity for djinn.app (default: ad hoc)") orelse "-";
    const contents = "djinn.app/Contents";
    const plist = b.addWriteFiles().add("Info.plist", b.fmt(
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        \\<plist version="1.0">
        \\<dict>
        \\  <key>CFBundleName</key><string>djinn</string>
        \\  <key>CFBundleIdentifier</key><string>com.kannonski.djinn</string>
        \\  <key>CFBundleExecutable</key><string>djinn</string>
        \\  <key>CFBundleIconFile</key><string>djinn</string>
        \\  <key>CFBundlePackageType</key><string>APPL</string>
        \\  <key>CFBundleShortVersionString</key><string>{s}</string>
        \\  <key>CFBundleVersion</key><string>{s}</string>
        \\  <key>LSMinimumSystemVersion</key><string>13.0</string>
        \\  <key>LSUIElement</key><true/>
        \\  <key>NSHighResolutionCapable</key><true/>
        \\  <key>NSLocalNetworkUsageDescription</key><string>Phones on the network play djinn.</string>
        \\</dict>
        \\</plist>
        \\
    , .{ version, version }));
    const parts = [_]*std.Build.Step{
        &b.addInstallArtifact(exe, .{ .dest_dir = .{ .override = .{ .custom = contents ++ "/MacOS" } } }).step,
        &b.addInstallFile(plist, contents ++ "/Info.plist").step,
        &b.addInstallFile(b.path("zig/app/djinn.icns"), contents ++ "/Resources/djinn.icns").step,
    };
    const codesign = b.addSystemCommand(&.{ "codesign", "--force", "--sign", sign });
    codesign.addDirectoryArg(.{ .relative = .{ .base = .install_prefix, .sub_path = "djinn.app" } });
    codesign.has_side_effects = true;
    for (parts) |p| codesign.step.dependOn(p);
    step.dependOn(&codesign.step);
}

/// The tools' weights zig build bundle builds in, named as the tools look
/// for them.
const bundled_files = [_][]const u8{
    "scnet_roformer_fp16_musdb_moises_sdr_9.3759.ckpt",
    "beat_this-final0.ckpt",
    "maest-519l/model.safetensors",
    "maest-519l/config.json",
    "effnet/discogs-effnet-bsdynamic-1.onnx",
    "effnet/discogs_label_embeddings-effnet-bs64-1.onnx",
} ++ effnet_heads ++ allin1_folds;

/// As zig/stems/allin1.zig names them.
const allin1_folds = [_][]const u8{
    "allin1/harmonix-fold0-0vra4ys2.pth", "allin1/harmonix-fold1-3ozjhtsj.pth",
    "allin1/harmonix-fold2-gmgo0nsy.pth", "allin1/harmonix-fold3-i92b7m8p.pth",
    "allin1/harmonix-fold4-1bql5qo0.pth", "allin1/harmonix-fold5-x4z5zeef.pth",
    "allin1/harmonix-fold6-x7t226rq.pth", "allin1/harmonix-fold7-qwwskhg6.pth",
    "allin1/raveform-fold3-mrkbf2f8.pth", "allin1/all-fold0-40pa2vpn.pth",
};

const effnet_heads = blk: {
    const heads = [_][]const u8{ "voice_instrumental", "timbre", "danceability", "mood_happy", "mood_sad", "mood_aggressive", "mood_relaxed", "mood_party" };
    var out: [2 * heads.len][]const u8 = undefined;
    for (heads, 0..) |h, i| {
        out[2 * i] = "effnet/" ++ h ++ "-discogs-effnet-1.onnx";
        out[2 * i + 1] = "effnet/" ++ h ++ "-discogs-effnet-1.json";
    }
    break :blk out;
};

/// The host's page, served from its binary, and CoreMIDI for --rane.
fn addHost(b: *std.Build, mod: *std.Build.Module) void {
    const web = b.addOptions();
    web.addOption([]const []const u8, "files", &web_files);
    mod.addOptions("web", web);
    const dist = webDist(b);
    for (web_built) |f| mod.addAnonymousImport(b.fmt("web/{s}", .{f}), .{ .root_source_file = dist.path(b, f) });
    embedDir(b, mod, "controllers");
    embedDir(b, mod, "transitions");
    if (mod.resolved_target.?.result.os.tag == .macos) {
        mod.linkFramework("CoreMIDI", .{});
        mod.linkFramework("CoreFoundation", .{});
    }
}

/// Every .json in `sub` built in: `@import(sub).files` names them, and
/// `@embedFile(sub ++ "/" ++ name)` reads one. Contributors add a file; no list to edit.
fn embedDir(b: *std.Build, mod: *std.Build.Module, comptime sub: []const u8) void {
    const io = b.graph.io;
    var names: std.ArrayList([]const u8) = .empty;
    b.dependOnDirectoryMetadata(b.path(sub));
    if (b.root.openDir(io, sub, .{ .iterate = true })) |d| {
        var dir = d;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch |e| std.debug.panic("{s}: {t}", .{ sub, e })) |e| {
            if (e.kind != .file or !std.mem.endsWith(u8, e.name, ".json")) continue;
            const name = b.dupe(e.name);
            names.append(b.allocator, name) catch @panic("OOM");
            mod.addAnonymousImport(b.fmt(sub ++ "/{s}", .{name}), .{ .root_source_file = b.path(b.fmt(sub ++ "/{s}", .{name})) });
        }
    } else |_| {}
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    const o = b.addOptions();
    o.addOption([]const []const u8, "files", names.items);
    mod.addOptions(sub, o);
}

/// `av`: FFmpeg's libraries built in (av.c), not ffmpeg on PATH.
fn addConfig(b: *std.Build, mod: *std.Build.Module, av: bool) void {
    const o = b.addOptions();
    o.addOption(bool, "av", av);
    mod.addOptions("config", o);
}

/// Served by the host, embedded in its binary: the page as Vite builds it.
const web_built = [_][]const u8{ "index.html", "app.js", "app.css", "sw.js", "manifest.webmanifest", "icon.svg", "favicon.svg" };
const web_files = web_built;

var web_dist: ?std.Build.LazyPath = null;

/// web/ (Svelte + TypeScript) built by Vite, once per build and again only when its sources change.
fn webDist(b: *std.Build) std.Build.LazyPath {
    if (web_dist) |d| return d;
    const vite = b.addSystemCommand(&.{ "npm", "exec", "--", "vite", "build", "--emptyOutDir", "--outDir" });
    const out = vite.addOutputDirectoryArg("web");
    vite.setCwd(b.path("web"));
    vite.removeEnvironmentVariable("FORCE_COLOR");
    vite.expectExitCode(0);
    for ([_][]const u8{ "index.html", "package.json", "package-lock.json", "vite.config.ts", "svelte.config.js", "tsconfig.json" }) |f|
        vite.addFileInput(b.path(b.fmt("web/{s}", .{f})));
    const io = b.graph.io;
    for ([_][]const u8{ "web/src", "web/public" }) |sub| {
        var dir = b.root.openDir(io, sub, .{ .iterate = true }) catch |e| std.debug.panic("{s}: {t}", .{ sub, e });
        defer dir.close(io);
        var walker = dir.walk(b.allocator) catch @panic("OOM");
        defer walker.deinit();
        // The configure phase is cached: a file added or removed must rerun it.
        b.dependOnDirectoryMetadata(b.path(sub));
        while (walker.next(io) catch |e| std.debug.panic("{s}: {t}", .{ sub, e })) |e| switch (e.kind) {
            .file => vite.addFileInput(b.path(b.fmt("{s}/{s}", .{ sub, e.path }))),
            .directory => b.dependOnDirectoryMetadata(b.path(b.fmt("{s}/{s}", .{ sub, e.path }))),
            else => {},
        };
    }
    web_dist = out;
    return out;
}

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
        .flags = &.{ "-D_USE_MATH_DEFINES", "-DPFFFT_STATIC_DEFINE" },
    });
}

fn addSoxr(b: *std.Build, mod: *std.Build.Module) void {
    const dep = b.dependency("soxr", .{});
    mod.link_libc = true;
    mod.addIncludePath(b.path("zig/soxr"));
    mod.addIncludePath(dep.path("soxr-0.1.3-Source/src"));
    mod.addCSourceFiles(.{
        .root = dep.path("soxr-0.1.3-Source/src"),
        .files = &.{ "soxr.c", "data-io.c", "dbesi0.c", "filter.c", "fft4g64.c", "cr.c", "cr32.c", "fft4g32.c", "cr64.c" },
        .flags = &.{ "-std=gnu89", "-DSOXR_LIB", "-w" },
    });
    mod.addCSourceFile(.{ .file = b.path("zig/soxr/soxr_hq.c") });
}

const ma_flags = [_][]const u8{ "-DMA_NO_ENCODING", "-DMA_NO_GENERATION", "-DMA_NO_RESOURCE_MANAGER", "-DMA_NO_NODE_GRAPH", "-DMA_NO_ENGINE" };

fn addMiniaudio(b: *std.Build, mod: *std.Build.Module) void {
    mod.link_libc = true;
    mod.addIncludePath(b.dependency("miniaudio", .{}).path(""));
    mod.addCSourceFiles(.{ .root = b.path("zig"), .files = &.{ "miniaudio.c", "ma_decode.c" }, .flags = &ma_flags });
    if (mod.resolved_target.?.result.os.tag == .macos) {
        mod.addCSourceFile(.{ .file = b.path("zig/at_length.c") });
        mod.linkFramework("AudioToolbox", .{});
        mod.linkFramework("CoreAudio", .{});
        mod.linkFramework("CoreFoundation", .{});
    }
    if (mod.resolved_target.?.result.os.tag == .linux) {
        // miniaudio loads libasound with dlopen: no ALSA headers or library needed to build.
        for ([_][]const u8{ "dl", "pthread", "m" }) |lib| mod.linkSystemLibrary(lib, .{});
    }
}
