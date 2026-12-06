//! ONNX Runtime through its C API, opened at run time: djinn builds without
//! it, and runs a model on whatever this build of it can run on, the CPU or a
//! GPU. Only the calls djinn makes, by their place in OrtApi, which ONNX
//! Runtime only appends to.

const std = @import("std");
const builtin = @import("builtin");

/// The OrtApi these places are from (onnxruntime_c_api.h, ONNX Runtime 1.31).
const api_version = 31;

const Status = opaque {};
const Env = opaque {};
const Session = opaque {};
const Options = opaque {};
const Value = opaque {};
const MemoryInfo = opaque {};
const Fn = ?*const anyopaque;

const ApiBase = extern struct {
    get_api: *const fn (u32) callconv(.c) ?[*]const Fn,
    get_version_string: *const fn () callconv(.c) [*:0]const u8,
};

const at = struct {
    const GetErrorMessage = 2;
    const CreateEnv = 3;
    const CreateSessionFromArray = 8;
    const Run = 9;
    const CreateSessionOptions = 10;
    const DisableMemPattern = 17;
    const SetSessionGraphOptimizationLevel = 23;
    const SetIntraOpNumThreads = 24;
    const CreateTensorWithDataAsOrtValue = 49;
    const GetTensorMutableData = 51;
    const CreateCpuMemoryInfo = 69;
    const ReleaseEnv = 92;
    const ReleaseStatus = 93;
    const ReleaseMemoryInfo = 94;
    const ReleaseSession = 95;
    const ReleaseValue = 96;
    const ReleaseSessionOptions = 100;
    const GetAvailableProviders = 125;
    const ReleaseAvailableProviders = 126;
    const SessionOptionsAppendExecutionProvider = 216;
};

const S = ?*Status;
const T = struct {
    const GetErrorMessage = *const fn (*const Status) callconv(.c) [*:0]const u8;
    const CreateEnv = *const fn (c_int, [*:0]const u8, *?*Env) callconv(.c) S;
    const CreateSessionFromArray = *const fn (*const Env, *const anyopaque, usize, *const Options, *?*Session) callconv(.c) S;
    const Run = *const fn (*Session, ?*const anyopaque, [*]const [*:0]const u8, [*]const *const Value, usize, [*]const [*:0]const u8, usize, [*]?*Value) callconv(.c) S;
    const CreateSessionOptions = *const fn (*?*Options) callconv(.c) S;
    const DisableMemPattern = *const fn (*Options) callconv(.c) S;
    const AppendOnDevice = *const fn (*Options, c_int) callconv(.c) S;
    const SetSessionGraphOptimizationLevel = *const fn (*Options, c_int) callconv(.c) S;
    const SetIntraOpNumThreads = *const fn (*Options, c_int) callconv(.c) S;
    const CreateTensorWithDataAsOrtValue = *const fn (*const MemoryInfo, *anyopaque, usize, [*]const i64, usize, c_int, *?*Value) callconv(.c) S;
    const GetTensorMutableData = *const fn (*Value, *?*anyopaque) callconv(.c) S;
    const CreateCpuMemoryInfo = *const fn (c_int, c_int, *?*MemoryInfo) callconv(.c) S;
    const GetAvailableProviders = *const fn (*?[*][*:0]u8, *c_int) callconv(.c) S;
    const ReleaseAvailableProviders = *const fn ([*][*:0]u8, c_int) callconv(.c) S;
    const SessionOptionsAppendExecutionProvider = *const fn (*Options, [*:0]const u8, [*]const [*:0]const u8, [*]const [*:0]const u8, usize) callconv(.c) S;
    fn Release(comptime X: type) type {
        return *const fn (*X) callconv(.c) void;
    }
};

const log_warning = 2;
const optimize_all = 99;
const arena_allocator = 1;
const mem_default = 0;
const tensor_float = 1;

pub const Error = error{ NoOnnxRuntime, Ort, NoProvider };

/// Where ONNX Runtime runs a model: the CPU, which every build has, or a GPU
/// through a provider only some builds have.
pub const Provider = enum {
    cpu,
    coreml,
    cuda,
    directml,

    fn listed(p: Provider) []const u8 {
        return switch (p) {
            .cpu => "CPUExecutionProvider",
            .coreml => "CoreMLExecutionProvider",
            .cuda => "CUDAExecutionProvider",
            .directml => "DmlExecutionProvider",
        };
    }

    /// CUDA and DirectML are added by functions outside OrtApi, which only
    /// the builds that have them export.
    fn appender(p: Provider) ?[:0]const u8 {
        return switch (p) {
            .cuda => "OrtSessionOptionsAppendExecutionProvider_CUDA",
            .directml => "OrtSessionOptionsAppendExecutionProvider_DML",
            else => null,
        };
    }
};

/// Where ONNX Runtime may be, first found wins: $DJINN_ORT, beside the
/// executable, ~/.cache/djinn, then the system's own.
const lib_name = switch (builtin.os.tag) {
    .macos => "libonnxruntime.dylib",
    .windows => "onnxruntime.dll",
    else => "libonnxruntime.so",
};

/// std.DynLib, which has no Windows in Zig 0.17.
const Lib = if (builtin.os.tag == .windows) struct {
    h: *anyopaque,

    extern "kernel32" fn LoadLibraryW(name: [*:0]const u16) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn GetProcAddress(h: *anyopaque, name: [*:0]const u8) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn FreeLibrary(h: *anyopaque) callconv(.winapi) c_int;

    fn open(path: []const u8) !@This() {
        var buf: [1024]u16 = undefined;
        if (path.len >= buf.len) return error.NameTooLong;
        const n = try std.unicode.utf8ToUtf16Le(&buf, path);
        buf[n] = 0;
        return .{ .h = LoadLibraryW(buf[0..n :0]) orelse return error.FileNotFound };
    }

    fn close(l: *@This()) void {
        _ = FreeLibrary(l.h);
    }

    fn lookup(l: *@This(), comptime F: type, name: [:0]const u8) ?F {
        return @ptrCast(@alignCast(GetProcAddress(l.h, name) orelse return null));
    }
} else std.DynLib;

pub const Runtime = struct {
    lib: Lib,
    api: [*]const Fn,
    env: *Env,
    version: []const u8,

    pub fn open(gpa: std.mem.Allocator, io: std.Io, home: ?[]const u8) !Runtime {
        var lib = try openLib(gpa, io, home);
        errdefer lib.close();
        const base_fn = lib.lookup(*const fn (u32) callconv(.c) *const ApiBase, "OrtGetApiBase") orelse return error.NoOnnxRuntime;
        const base = base_fn(api_version);
        const api = base.get_api(api_version) orelse return error.NoOnnxRuntime;
        var r: Runtime = .{ .lib = lib, .api = api, .env = undefined, .version = std.mem.span(base.get_version_string()) };
        var env: ?*Env = null;
        try r.check(r.call(T.CreateEnv, at.CreateEnv)(log_warning, "djinn", &env));
        r.env = env.?;
        return r;
    }

    pub fn close(r: *Runtime) void {
        r.call(T.Release(Env), at.ReleaseEnv)(r.env);
        r.lib.close();
    }

    fn call(r: *const Runtime, comptime F: type, comptime i: usize) F {
        return @ptrCast(@alignCast(r.api[i].?));
    }

    fn check(r: *const Runtime, s: S) Error!void {
        const st = s orelse return;
        std.log.err("onnx runtime: {s}", .{r.call(T.GetErrorMessage, at.GetErrorMessage)(st)});
        r.call(T.Release(Status), at.ReleaseStatus)(st);
        return error.Ort;
    }

    /// Whether this build of ONNX Runtime can run models on `p`.
    pub fn offers(r: *Runtime, p: Provider) bool {
        if (p == .cpu) return true;
        if (p.appender()) |f| if (r.lib.lookup(T.AppendOnDevice, f) == null) return false;
        return r.has(p.listed());
    }

    fn has(r: *const Runtime, name: []const u8) bool {
        var list: ?[*][*:0]u8 = null;
        var n: c_int = 0;
        r.check(r.call(T.GetAvailableProviders, at.GetAvailableProviders)(&list, &n)) catch return false;
        defer r.check(r.call(T.ReleaseAvailableProviders, at.ReleaseAvailableProviders)(list.?, n)) catch {};
        for (list.?[0..@intCast(n)]) |p| if (std.mem.eql(u8, std.mem.span(p), name)) return true;
        return false;
    }
};

fn openLib(gpa: std.mem.Allocator, io: std.Io, home: ?[]const u8) !Lib {
    if (std.c.getenv("DJINN_ORT")) |p| return Lib.open(std.mem.span(p)) catch error.NoOnnxRuntime;
    if (std.process.executableDirPathAlloc(io, gpa)) |dir| {
        defer gpa.free(dir);
        const p = try std.fs.path.join(gpa, &.{ dir, lib_name });
        defer gpa.free(p);
        if (Lib.open(p)) |l| return l else |_| {}
    } else |_| {}
    if (home) |h| {
        const p = try std.fs.path.join(gpa, &.{ h, ".cache", "djinn", "onnxruntime", lib_name });
        defer gpa.free(p);
        if (Lib.open(p)) |l| return l else |_| {}
    }
    return Lib.open(lib_name) catch error.NoOnnxRuntime;
}

/// One model with one float32 input and one float32 output of fixed shapes.
pub const Model = struct {
    rt: *Runtime,
    session: *Session,
    mem: *MemoryInfo,
    input: [:0]const u8,
    output: [:0]const u8,

    /// On `provider`, the CPU taking what it can't run. `threads`, the CPU's:
    /// 0 lets ONNX Runtime choose (one per physical core).
    pub fn load(rt: *Runtime, bytes: []const u8, input: [:0]const u8, output: [:0]const u8, provider: Provider, threads: u32) !Model {
        var opts: ?*Options = null;
        try rt.check(rt.call(T.CreateSessionOptions, at.CreateSessionOptions)(&opts));
        defer rt.call(T.Release(Options), at.ReleaseSessionOptions)(opts.?);
        try rt.check(rt.call(T.SetSessionGraphOptimizationLevel, at.SetSessionGraphOptimizationLevel)(opts.?, optimize_all));
        try rt.check(rt.call(T.SetIntraOpNumThreads, at.SetIntraOpNumThreads)(opts.?, @intCast(threads)));
        switch (provider) {
            .cpu => {},
            .coreml => try rt.check(rt.call(T.SessionOptionsAppendExecutionProvider, at.SessionOptionsAppendExecutionProvider)(
                opts.?,
                "CoreML",
                &[2][*:0]const u8{ "ModelFormat", "MLComputeUnits" },
                &[2][*:0]const u8{ "MLProgram", "CPUAndGPU" },
                2,
            )),
            .cuda, .directml => {
                const append = rt.lib.lookup(T.AppendOnDevice, provider.appender().?) orelse return error.NoProvider;
                // DirectML takes no memory pattern (dml_provider_factory.h).
                if (provider == .directml) try rt.check(rt.call(T.DisableMemPattern, at.DisableMemPattern)(opts.?));
                try rt.check(append(opts.?, 0));
            },
        }
        var session: ?*Session = null;
        try rt.check(rt.call(T.CreateSessionFromArray, at.CreateSessionFromArray)(rt.env, bytes.ptr, bytes.len, opts.?, &session));
        errdefer rt.call(T.Release(Session), at.ReleaseSession)(session.?);
        var mem: ?*MemoryInfo = null;
        try rt.check(rt.call(T.CreateCpuMemoryInfo, at.CreateCpuMemoryInfo)(arena_allocator, mem_default, &mem));
        return .{ .rt = rt, .session = session.?, .mem = mem.?, .input = input, .output = output };
    }

    pub fn deinit(m: *Model) void {
        m.rt.call(T.Release(MemoryInfo), at.ReleaseMemoryInfo)(m.mem);
        m.rt.call(T.Release(Session), at.ReleaseSession)(m.session);
    }

    /// Runs the model on `x` (of shape `shape`) and copies its output into `y`.
    pub fn run(m: *Model, x: []f32, shape: []const i64, y: []f32) !void {
        const rt = m.rt;
        var in: ?*Value = null;
        try rt.check(rt.call(T.CreateTensorWithDataAsOrtValue, at.CreateTensorWithDataAsOrtValue)(m.mem, x.ptr, x.len * 4, shape.ptr, shape.len, tensor_float, &in));
        defer rt.call(T.Release(Value), at.ReleaseValue)(in.?);
        var out: [1]?*Value = .{null};
        const ins = [1]*const Value{in.?};
        try rt.check(rt.call(T.Run, at.Run)(m.session, null, &[1][*:0]const u8{m.input.ptr}, &ins, 1, &[1][*:0]const u8{m.output.ptr}, 1, &out));
        defer rt.call(T.Release(Value), at.ReleaseValue)(out[0].?);
        var data: ?*anyopaque = null;
        try rt.check(rt.call(T.GetTensorMutableData, at.GetTensorMutableData)(out[0].?, &data));
        const src: [*]const f32 = @ptrCast(@alignCast(data.?));
        @memcpy(y, src[0..y.len]);
    }
};
