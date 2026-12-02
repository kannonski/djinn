// File decoding with miniaudio's built-in decoders (WAV, FLAC, MP3), read
// into buffers that zig/decode.zig owns.

#include "miniaudio.h"
#include <stdlib.h>

typedef struct {
    ma_decoder dec;
} djinn_dec;

// From a file when `path` is set, else from `data`, which must outlive the decoder.
int djinn_dec_open(const char* path, const void* data, size_t len, djinn_dec** out, ma_uint32* channels, ma_uint32* rate) {
    djinn_dec* d = malloc(sizeof *d);
    if (!d) return MA_OUT_OF_MEMORY;
    ma_decoder_config c = ma_decoder_config_init(ma_format_f32, 0, 0);
    ma_result r = path ? ma_decoder_init_file(path, &c, &d->dec) : ma_decoder_init_memory(data, len, &c, &d->dec);
    if (r != MA_SUCCESS) {
        free(d);
        return r;
    }
    *channels = d->dec.outputChannels;
    *rate = d->dec.outputSampleRate;
    *out = d;
    return MA_SUCCESS;
}

int djinn_dec_read(djinn_dec* d, float* out, ma_uint64 frames, ma_uint64* read) {
    *read = 0;
    return ma_decoder_read_pcm_frames(&d->dec, out, frames, read);
}

void djinn_dec_close(djinn_dec* d) {
    ma_decoder_uninit(&d->dec);
    free(d);
}

// Frames in the stream, when the decoder knows (MP3 from its Xing header or a
// scan of the frame headers, FLAC and WAV from theirs); else 0.
ma_uint64 djinn_dec_length(djinn_dec* d) {
    ma_uint64 n = 0;
    if (ma_decoder_get_length_in_pcm_frames(&d->dec, &n) != MA_SUCCESS) return 0;
    return n;
}
