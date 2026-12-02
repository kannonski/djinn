// miniaudio's implementation, built once; the MA_NO_* flags come from build.zig.
#define MINIAUDIO_IMPLEMENTATION
#include "miniaudio.h"

// dr_wav, dr_flac and dr_mp3 are declared with the implementation only.
#include "ma_parts.c"
