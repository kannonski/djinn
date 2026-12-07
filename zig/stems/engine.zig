//! Which engine runs the models here: MLX where this build has it (Apple's
//! GPU, the CPU on Linux, or NVIDIA's GPU with an mlx-c built for CUDA), else
//! ONNX Runtime on what djinn-stems timed fastest. Every tool takes --backend;
//! auto is that pick.

const std = @import("std");
const options = @import("build_options");
const ort = @import("ort.zig");
const store = @import("store.zig");
const Io = std.Io;

/// Built with mlx-c (zig build -Dmlx on Linux; always on macOS).
pub const has_mlx = options.mlx;

pub const Backend = enum { auto, mlx, cpu, coreml, cuda, directml };

pub const backends_usage =
    \\  --backend B      mlx (Apple GPU, the CPU on Linux, or NVIDIA with mlx-c
    \\                   built for CUDA), cuda (NVIDIA GPU), directml (GPU on
    \\                   Windows), coreml or cpu (ONNX Runtime), auto: what
    \\                   djinn-stems --engine picked here (default)
    \\  --threads N      ONNX Runtime's CPU threads (default: one a core)
    \\
;

pub fn provider(b: Backend) ?ort.Provider {
    return switch (b) {
        .auto, .mlx => null,
        .cpu => .cpu,
        .coreml => .coreml,
        .cuda => .cuda,
        .directml => .directml,
    };
}

/// Where djinn-stems keeps its pick, in ~/.cache/djinn.
pub const kept_name = "stems-engine";

/// `b`, or for auto djinn-stems' kept pick (whichever djinn-stems timed it),
/// else MLX where built in, else ONNX Runtime on the CPU.
pub fn resolve(io: Io, arena: std.mem.Allocator, home: ?[]const u8, b: Backend) Backend {
    if (b != .auto) return b;
    if (kept(io, arena, home)) |k| if (k != .mlx or has_mlx) return k;
    return if (has_mlx) .mlx else .cpu;
}

/// The backend of "<id> <backend> <ms a segment>".
fn kept(io: Io, arena: std.mem.Allocator, home: ?[]const u8) ?Backend {
    const h = home orelse return null;
    const path = std.fmt.allocPrint(arena, "{s}/.cache/djinn/{s}", .{ h, kept_name }) catch return null;
    const f = store.read(io, arena, path, .limited(256)) catch return null;
    var it = std.mem.tokenizeAny(u8, f.bytes, " \r\n");
    _ = it.next() orelse return null;
    const b = std.meta.stringToEnum(Backend, it.next() orelse return null) orelse return null;
    return if (b == .auto) null else b;
}

/// ONNX Runtime, or why not, said once.
pub fn runtime(gpa: std.mem.Allocator, io: Io, home: ?[]const u8, p: ort.Provider) !ort.Runtime {
    var rt = ort.Runtime.open(gpa, io, home) catch |err| {
        std.debug.print("No ONNX Runtime found ({t}): put its library beside the tool or in ~/.cache/djinn/onnxruntime/, or set DJINN_ORT.\n", .{err});
        return err;
    };
    if (!rt.offers(p)) {
        std.debug.print("This ONNX Runtime {s} has no {t}: get a build that does.\n", .{ rt.version, p });
        rt.close();
        return error.NoProvider;
    }
    return rt;
}

/// ~/.cache/djinn/`name`, a graph for ONNX Runtime, or how to make it.
pub fn graph(io: Io, arena: std.mem.Allocator, home: ?[]const u8, name: []const u8) ![]const u8 {
    const p = try std.fmt.allocPrint(arena, "{s}/.cache/djinn/{s}", .{ home orelse "~", name });
    if (Io.Dir.cwd().access(io, p, .{})) |_| return p else |_| {}
    std.debug.print("No {s} for ONNX Runtime: docs/porting.md says how to make it.\n", .{p});
    return error.NoGraph;
}

pub fn parseThreads(s: []const u8) !u32 {
    return std.fmt.parseInt(u32, s, 10) catch error.Usage;
}
