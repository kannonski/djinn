//! Windows: not written yet, so controllers are not seen. The way in is
//! WinMM: midiInGetDevCapsW and midiOutGetDevCapsW for the names,
//! midiInOpen with a callback (MIM_DATA bytes and MIM_LONGDATA SysEx into
//! midi.Parser), midiOutShortMsg and midiOutLongMsg for `send`, and the
//! device lists read again in Watch.wait. See midi.zig and docs/porting.md.

const none = @import("none.zig");
pub const supported = none.supported;
pub const Device = none.Device;
pub const Watch = none.Watch;
