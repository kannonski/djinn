// A WAV, FLAC or MP3 file in memory decoded in parts, side by side, each the
// samples a whole decode gives there. WAV and FLAC frames stand alone; an MP3
// part starts at a seek point, where dr_mp3 first decodes the 16 frames before
// it so its bit reservoir and filters hold what a whole decode's do.
typedef struct {
    const void* data;
    size_t len;
    int kind; // 0 WAV, 1 FLAC, 2 MP3, as ma_decoder tries them
    ma_uint32 points;
    ma_dr_mp3_seek_point* seek;
} seyir_parts;

typedef struct {
    int kind;
    ma_dr_wav wav;
    ma_dr_flac* flac;
    ma_dr_mp3 mp3;
} seyir_part;

static int part_init(seyir_part* p, const seyir_parts* f) {
    p->kind = f->kind;
    switch (f->kind) {
    case 0: return ma_dr_wav_init_memory(&p->wav, f->data, f->len, NULL) ? 0 : -1;
    case 1: return (p->flac = ma_dr_flac_open_memory(f->data, f->len, NULL)) ? 0 : -1;
    default:
        if (!ma_dr_mp3_init_memory(&p->mp3, f->data, f->len, NULL)) return -1;
        ma_dr_mp3_bind_seek_table(&p->mp3, f->points, f->seek);
        return 0;
    }
}

static void part_uninit(seyir_part* p) {
    switch (p->kind) {
    case 0: ma_dr_wav_uninit(&p->wav); break;
    case 1: ma_dr_flac_close(p->flac); break;
    default: ma_dr_mp3_uninit(&p->mp3); break;
    }
}

// Up to `want` parts of `frames` frames: where each starts, in `starts`.
int seyir_parts_open(const void* data, size_t len, ma_uint64 frames, ma_uint32 want, seyir_parts** out, ma_uint64* starts, ma_uint32* n) {
    seyir_parts* f = calloc(1, sizeof *f);
    seyir_part p;
    if (!f) return MA_OUT_OF_MEMORY;
    f->data = data;
    f->len = len;
    for (f->kind = 0; f->kind < 3; f->kind++) if (part_init(&p, f) == 0) break;
    if (f->kind == 3) {
        free(f);
        return MA_INVALID_FILE;
    }
    *n = 1;
    starts[0] = 0;
    if (f->kind < 2) {
        for (ma_uint32 i = 1; i < want; i++) starts[i] = frames * i / want;
        *n = want;
    } else if (want > 1 && (f->seek = malloc(sizeof *f->seek * (want - 1)))) {
        f->points = want - 1;
        if (!ma_dr_mp3_calculate_seek_points(&p.mp3, &f->points, f->seek)) f->points = 0;
        for (ma_uint32 i = 0; i < f->points; i++) {
            ma_uint64 at = f->seek[i].pcmFrameIndex;
            if (at <= p.mp3.delayInPCMFrames + starts[*n - 1] || at - p.mp3.delayInPCMFrames >= frames) continue;
            starts[(*n)++] = at - p.mp3.delayInPCMFrames;
        }
    }
    part_uninit(&p);
    *out = f;
    return MA_SUCCESS;
}

void seyir_parts_close(seyir_parts* f) {
    free(f->seek);
    free(f);
}

int seyir_part_open(const seyir_parts* f, ma_uint64 at, seyir_part** out) {
    seyir_part* p = malloc(sizeof *p);
    if (!p) return MA_OUT_OF_MEMORY;
    if (part_init(p, f) != 0) {
        free(p);
        return MA_INVALID_FILE;
    }
    ma_bool32 ok = p->kind == 0 ? ma_dr_wav_seek_to_pcm_frame(&p->wav, at) : p->kind == 1 ? ma_dr_flac_seek_to_pcm_frame(p->flac, at) : ma_dr_mp3_seek_to_pcm_frame(&p->mp3, at);
    if (!ok) {
        part_uninit(p);
        free(p);
        return MA_ERROR;
    }
    *out = p;
    return MA_SUCCESS;
}

ma_uint64 seyir_part_read(seyir_part* p, float* out, ma_uint64 frames) {
    switch (p->kind) {
    case 0: return ma_dr_wav_read_pcm_frames_f32(&p->wav, frames, out);
    case 1: return ma_dr_flac_read_pcm_frames_f32(p->flac, frames, out);
    default: return ma_dr_mp3_read_pcm_frames_f32(&p->mp3, frames, out);
    }
}

void seyir_part_close(seyir_part* p) {
    part_uninit(p);
    free(p);
}
