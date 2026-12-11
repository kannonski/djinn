//! What differs between macOS, Linux and Windows outside audio and MIDI
//! (miniaudio and midi/ hold those): mapping a file, ending a child process,
//! the computer's name, quitting on Ctrl-C. Porting seyir starts here.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const windows = builtin.os.tag == .windows;

pub const Map = []align(std.heap.page_size_min) const u8;

/// The first `size` bytes of `f`, read only.
pub fn map(gpa: Allocator, io: Io, f: Io.File, size: usize) !Map {
    if (!windows) return std.posix.mmap(null, size, .{ .READ = true }, .{ .TYPE = .SHARED }, f.handle, 0);
    // Read whole rather than mapped (MapViewOfFile would save the memory).
    const buf = try gpa.alignedAlloc(u8, .fromByteUnits(std.heap.page_size_min), size);
    errdefer gpa.free(buf);
    if (try f.readPositionalAll(io, buf, 0) != size) return error.EndOfStream;
    return buf;
}

pub fn unmap(gpa: Allocator, m: Map) void {
    if (m.len == 0) return;
    if (windows) gpa.free(m) else std.posix.munmap(m);
}

extern "kernel32" fn TerminateProcess(process: std.os.windows.HANDLE, code: c_uint) callconv(.winapi) std.os.windows.BOOL;

/// Asks a child to end; `now` when it may be blocked writing to a pipe no
/// one reads. Windows has only the second.
pub fn kill(pid: std.process.Child.Id, now: bool) void {
    if (windows) {
        _ = TerminateProcess(pid, 1);
        return;
    }
    std.posix.kill(pid, if (now) .KILL else .TERM) catch {};
}

/// The user's home folder: HOME, or USERPROFILE on Windows.
pub fn home(env: *const std.process.Environ.Map) ?[]const u8 {
    return env.get("HOME") orelse if (windows) env.get("USERPROFILE") else null;
}

/// This computer's name, as `<name>.local` answers for it on the LAN.
pub fn hostName(buf: *[256]u8) []const u8 {
    if (windows) return "localhost";
    return std.posix.gethostname(buf[0..std.posix.HOST_NAME_MAX]) catch "localhost";
}

/// Calls `f` on Ctrl-C and on a polite kill.
pub fn onQuit(f: *const fn (c_int) callconv(.c) void) void {
    if (windows) return; // SetConsoleCtrlHandler, once someone needs it
    const act: std.posix.Sigaction = .{ .handler = .{ .handler = @ptrCast(f) }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.INT, &act, null);
    std.posix.sigaction(.TERM, &act, null);
}
