//! MLX and mlx-c as one static library, built as MLX's CMake builds them
//! (mlx_sources.zig): for the bundle on Apple's GPU, whose Metal kernels go
//! through Xcode's compiler and MLX's own scripts turn the rest into source for
//! first use; and on the CPU alone for Linux's tools (buildCpu).

const std = @import("std");
const sources = @import("mlx_sources.zig");
const LazyPath = std.Build.LazyPath;

pub const Deps = struct {
    mlx: *std.Build.Dependency,
    mlx_c: *std.Build.Dependency,
    metal_cpp: *std.Build.Dependency,
    json: *std.Build.Dependency,
    fmt: *std.Build.Dependency,
};

pub const Mlx = struct {
    lib: *std.Build.Step.Compile,
    /// The kernels compiled ahead; MLX loads it from a file.
    metallib: LazyPath,
    /// For C++ that includes MLX's headers.
    includes: []const LazyPath,
};

const mlx_c = [_][]const u8{ "array", "closure", "compile", "cuda", "device", "distributed", "distributed_group", "error", "export", "fast", "fft", "graph_utils", "io", "io_types", "linalg", "map", "memory", "metal", "ops", "random", "stream", "string", "transforms", "transforms_impl", "vector", "version" };

const flags = [_][]const u8{ "-std=gnu++20", "-O3", "-DNDEBUG", "-fPIC", "-w", "-DACCELERATE_NEW_LAPACK", "-DMLX_USE_ACCELERATE" };
const core_flags = flags ++ [_][]const u8{ "-fvisibility=hidden", "-fvisibility-inlines-hidden", "-DFMT_HEADER_ONLY=1", "-DMETAL_PATH=\"\"", "-DMLX_STATIC" };

pub fn build(b: *std.Build, target: std.Build.ResolvedTarget, d: Deps) Mlx {
    const root = d.mlx.path("");
    const min = b.fmt("-mmacosx-version-min={f}", .{target.result.os.version_range.semver.min});
    const includes = b.allocator.dupe(LazyPath, &.{ d.mlx_c.path(""), root, d.metal_cpp.path(""), d.json.path("single_include/nlohmann"), d.mlx.path("mlx/distributed/jaccl/lib"), d.fmt.path("include") }) catch @panic("OOM");
    const mod = b.createModule(.{ .target = target, .optimize = .ReleaseFast, .link_libc = true, .link_libcpp = true });
    for (includes) |p| mod.addIncludePath(p);
    mod.addCSourceFiles(.{ .root = root, .files = &sources.core, .flags = &core_flags });
    mod.addCSourceFile(.{ .file = d.mlx.path("mlx/version.cpp"), .flags = &(core_flags ++ [_][]const u8{"-DMLX_VERSION=\"0.32.5\""}) });
    mod.addCSourceFiles(.{ .root = root, .files = &sources.jaccl, .flags = &flags });
    const fast_flags = b.allocator.dupe([]const u8, &(core_flags ++ [_][]const u8{ "-include", b.root.joinString(b.allocator, "zig/bundle/mlx_c_fast.h") catch @panic("OOM") })) catch @panic("OOM");
    for (mlx_c) |f| mod.addCSourceFile(.{ .file = d.mlx_c.path(b.fmt("mlx/c/{s}.cpp", .{f})), .flags = if (std.mem.eql(u8, f, "fast")) fast_flags else &core_flags });

    const metal_preamble = d.mlx.path("mlx/backend/metal/make_compiled_preamble.sh");
    for (sources.jit) |name| {
        const run = b.addSystemCommand(&.{"bash"});
        run.addFileArg(metal_preamble);
        const dir = run.addOutputDirectoryArg("jit");
        run.addArg("/usr/bin/cc");
        run.addDirectoryArg(root);
        run.addArg(name);
        mod.addCSourceFile(.{ .file = dir.path(b, b.fmt("{s}.cpp", .{std.fs.path.basename(name)})), .flags = &core_flags });
    }
    const cpu = b.addSystemCommand(&.{"bash"});
    cpu.addFileArg(d.mlx.path("mlx/backend/cpu/make_compiled_preamble.sh"));
    const cpu_preamble = cpu.addOutputFileArg("compiled_preamble.cpp");
    cpu.addArg("/usr/bin/cc");
    cpu.addDirectoryArg(root);
    cpu.addArgs(&.{ "TRUE", "arm64", "" });
    mod.addCSourceFile(.{ .file = cpu_preamble, .flags = &core_flags });

    const link = b.addSystemCommand(&.{ "xcrun", "-sdk", "macosx", "metal", min });
    for (sources.metallib) |k| {
        const air = b.addSystemCommand(&.{ "xcrun", "-sdk", "macosx", "metal", "-x", "metal", "-fno-fast-math", "-w", min, "-c" });
        air.addFileArg(d.mlx.path(b.fmt("mlx/backend/metal/kernels/{s}.metal", .{k})));
        air.addPrefixedDirectoryArg("-I", root);
        air.addArg("-o");
        link.addFileArg(air.addOutputFileArg(b.fmt("{s}.air", .{k})));
    }
    link.addArg("-o");
    const metallib = link.addOutputFileArg("mlx.metallib");

    const lib = b.addLibrary(.{ .name = "mlx", .root_module = mod, .linkage = .static });
    for ([_][]const u8{ "Metal", "Foundation", "QuartzCore", "Accelerate", "IOKit" }) |f| mod.linkFramework(f, .{});
    return .{ .lib = lib, .metallib = metallib, .includes = includes };
}

pub const CpuDeps = struct {
    mlx: *std.Build.Dependency,
    mlx_c: *std.Build.Dependency,
    json: *std.Build.Dependency,
    fmt: *std.Build.Dependency,
};

const cpu_flags = [_][]const u8{ "-std=gnu++20", "-O3", "-DNDEBUG", "-fPIC", "-w", "-fvisibility=hidden", "-fvisibility-inlines-hidden", "-DFMT_HEADER_ONLY=1", "-DMLX_STATIC" };

/// Patched by mlx_cpu/*.patch: depthwise and 1×1 convolutions, contiguous copies.
const patched = [_][]const u8{ "conv", "copy" };

/// MLX and mlx-c on the CPU alone, for Linux, as its CMake builds them there,
/// with djinn's changes in mlx_cpu/: vector loops for any CPU (vec_simd.h),
/// the patches, and a BLAS loaded at run time (blas.c), or linked in with the
/// executable (`static_blas`).
pub fn buildCpu(b: *std.Build, target: std.Build.ResolvedTarget, d: CpuDeps, static_blas: bool) *std.Build.Step.Compile {
    const root = d.mlx.path("");
    const own = b.path("zig/bundle/mlx_cpu");
    // Its debug info would be 140 MB of each tool's 165.
    const mod = b.createModule(.{ .target = target, .optimize = .ReleaseFast, .strip = true, .link_libc = true, .link_libcpp = true });
    // Ahead of MLX's own: our simd/type.h, cblas.h and lapack.h.
    for ([_]LazyPath{ own.path(b, "include"), d.mlx_c.path(""), root, d.json.path("single_include/nlohmann"), d.fmt.path("include") }) |p| mod.addIncludePath(p);

    var files: std.ArrayList([]const u8) = .empty;
    for (sources.core) |f| {
        if (std.mem.startsWith(u8, f, "mlx/backend/metal/") or std.mem.startsWith(u8, f, "mlx/backend/gpu/")) continue;
        if (eql(f, "mlx/backend/cpu/gemms/bnns.cpp") or eql(f, "mlx/distributed/jaccl/jaccl.cpp")) continue;
        if (for (patched) |p| {
            if (eql(f, b.fmt("mlx/backend/cpu/{s}.cpp", .{p}))) break true;
        } else false) continue;
        files.append(b.allocator, f) catch @panic("OOM");
    }
    files.appendSlice(b.allocator, &sources.cpu_only) catch @panic("OOM");
    mod.addCSourceFiles(.{ .root = root, .files = files.items, .flags = &cpu_flags });
    mod.addCSourceFile(.{ .file = d.mlx.path("mlx/version.cpp"), .flags = &(cpu_flags ++ [_][]const u8{"-DMLX_VERSION=\"0.32.5\""}) });
    for (patched) |p| {
        const run = b.addSystemCommand(&.{ "patch", "-s", "-o" });
        const out = run.addOutputFileArg(b.fmt("{s}.cpp", .{p}));
        run.addFileArg(d.mlx.path(b.fmt("mlx/backend/cpu/{s}.cpp", .{p})));
        run.addFileArg(own.path(b, b.fmt("{s}.patch", .{p})));
        mod.addCSourceFile(.{ .file = out, .flags = &cpu_flags });
    }
    mod.addCSourceFile(.{ .file = own.path(b, "compiled_preamble.cpp"), .flags = &cpu_flags });
    mod.addCSourceFile(.{ .file = own.path(b, "blas.c"), .flags = if (static_blas) &.{ "-O2", "-DDJINN_BLAS_STATIC" } else &.{"-O2"} });

    const fast_flags = b.allocator.dupe([]const u8, &(cpu_flags ++ [_][]const u8{ "-include", b.root.joinString(b.allocator, "zig/bundle/mlx_c_fast.h") catch @panic("OOM") })) catch @panic("OOM");
    for (mlx_c) |f| mod.addCSourceFile(.{ .file = d.mlx_c.path(b.fmt("mlx/c/{s}.cpp", .{f})), .flags = if (eql(f, "fast")) fast_flags else &cpu_flags });
    for ([_][]const u8{ "dl", "pthread", "m" }) |l| mod.linkSystemLibrary(l, .{});
    return b.addLibrary(.{ .name = "mlx", .root_module = mod, .linkage = .static });
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
