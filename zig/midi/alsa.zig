//! Linux: not written yet, so controllers are not seen. The way in is ALSA's
//! sequencer (snd_seq_*, loaded with dlopen("libasound.so.2") as miniaudio
//! loads ALSA, so djinn still builds without its headers): a client and a
//! port subscribed to the device's, events read on a thread and turned back
//! into bytes with snd_midi_event_decode for midi.Parser, and the announce
//! port (SND_SEQ_PORT_SYSTEM_ANNOUNCE) for Watch. See midi.zig and
//! docs/porting.md.

const none = @import("none.zig");
pub const supported = none.supported;
pub const Device = none.Device;
pub const Watch = none.Watch;
