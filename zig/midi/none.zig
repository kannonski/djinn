//! No MIDI on this OS yet: controllers are not seen, everything else works.
//! alsa.zig and winmm.zig start from this; see midi.zig for the contract.

const std = @import("std");
const midi = @import("../midi.zig");
const Allocator = std.mem.Allocator;

pub const supported = false;

pub const Device = struct {
    pub fn open(_: Allocator, _: []const u8, _: midi.Handler) !*Device {
        return error.MidiUnsupported;
    }
    pub fn close(_: *Device) void {}
    pub fn send(_: *Device, _: []const u8) void {}
};

pub const Watch = struct {
    pub fn open() !Watch {
        return error.MidiUnsupported;
    }
    pub fn close(_: *Watch) void {}
    pub fn wait(_: *const Watch, _: f64) void {}
    pub fn has(_: *const Watch, _: []const u8) bool {
        return false;
    }
    pub fn sources(_: *const Watch, ctx: anytype, f: fn (@TypeOf(ctx), []const u8) void) void {
        _ = f;
    }
};
