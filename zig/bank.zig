//! The scratch sounds: short files kept in the config folder's scratch/,
//! each loaded onto a deck as a track from its pads.

const std = @import("std");

pub const dir = "scratch";
pub const len = 8;
pub const max_bytes = 64 << 20;

/// Whether `name` is a file the bank takes.
pub fn audio(name: []const u8) bool {
    if (name.len == 0 or name[0] == '.') return false;
    const ext = std.fs.path.extension(name);
    inline for (.{ ".wav", ".aif", ".aiff", ".flac", ".mp3", ".m4a", ".ogg", ".opus" }) |x| if (std.ascii.eqlIgnoreCase(ext, x)) return true;
    return false;
}

test "the bank takes sound files only" {
    try std.testing.expect(audio("fresh.WAV") and !audio("notes.txt") and !audio(".hidden.wav"));
}
