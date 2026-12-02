// A file's or buffer's first audio stream as interleaved float, sample for
// sample what `ffmpeg -map 0:a:0 -f wav -acodec pcm_f32le` writes.
#include <dlfcn.h>
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

// FFmpeg's math, called djinn_libm_* when built (zig/bundle/ffmpeg.zig), from
// Apple's libm as in the ffmpeg that made the track ids: Zig's compiler_rt
// has musl's, a bit off at times, which would change AAC's.
#define LIBM(X)                                                                            \
    X(double, atan, (double a), (a)) X(float, atanf, (float a), (a))                       \
    X(double, atan2, (double a, double b), (a, b)) X(float, atan2f, (float a, float b), (a, b)) \
    X(double, cbrt, (double a), (a)) X(float, cbrtf, (float a), (a))                       \
    X(double, cos, (double a), (a)) X(double, cosh, (double a), (a))                       \
    X(double, exp, (double a), (a)) X(double, exp2, (double a), (a)) X(float, exp2f, (float a), (a)) \
    X(double, fmod, (double a, double b), (a, b)) X(double, frexp, (double a, int *b), (a, b)) \
    X(double, hypot, (double a, double b), (a, b)) X(float, ldexpf, (float a, int b), (a, b)) \
    X(double, log, (double a), (a)) X(double, log10, (double a), (a)) X(float, log2f, (float a), (a)) \
    X(double, pow, (double a, double b), (a, b)) X(float, powf, (float a, float b), (a, b)) \
    X(double, sin, (double a), (a)) X(float, sinf, (float a), (a)) X(double, sinh, (double a), (a)) \
    X(double, tan, (double a), (a)) X(double, tanh, (double a), (a))

#define THUNK(T, f, params, args) \
    static T(*sys_##f) params;    \
    T djinn_libm_##f params { return sys_##f args; }
LIBM(THUNK)

static pthread_once_t libm_once = PTHREAD_ONCE_INIT;

static void resolveLibm(void) {
    void *sys = dlopen("/usr/lib/libSystem.B.dylib", RTLD_LAZY | RTLD_NOLOAD);
#define RESOLVE(T, f, params, args) sys_##f = (T(*) params)dlsym(sys, #f);
    LIBM(RESOLVE)
}

typedef struct {
    AVFormatContext *fmt;
    AVCodecContext *dec;
    AVIOContext *avio;
    const uint8_t *mem;
    int64_t mem_len, mem_pos;
    AVPacket *pkt;
    AVFrame *frame;
    int stream, channels, rate, at, have, eof;
} DjinnAv;

static int memRead(void *op, uint8_t *buf, int n) {
    DjinnAv *a = op;
    int64_t left = a->mem_len - a->mem_pos;
    if (left <= 0) return AVERROR_EOF;
    if (n > left) n = (int)left;
    memcpy(buf, a->mem + a->mem_pos, n);
    a->mem_pos += n;
    return n;
}

static int64_t memSeek(void *op, int64_t off, int whence) {
    DjinnAv *a = op;
    if (whence == AVSEEK_SIZE) return a->mem_len;
    int64_t p = (whence & ~AVSEEK_FORCE) == SEEK_CUR ? a->mem_pos + off : (whence & ~AVSEEK_FORCE) == SEEK_END ? a->mem_len + off : off;
    if (p < 0 || p > a->mem_len) return -1;
    return a->mem_pos = p;
}

// The next frame into a->frame: 1, 0 at the end, -1 on failure.
static int next(DjinnAv *a) {
    for (;;) {
        int r = avcodec_receive_frame(a->dec, a->frame);
        if (r == 0) return 1;
        if (r == AVERROR_EOF) return 0;
        if (r != AVERROR(EAGAIN)) continue; // as ffmpeg: a bad frame is skipped
        if (a->eof) return 0;
        r = av_read_frame(a->fmt, a->pkt);
        if (r < 0) {
            a->eof = 1;
            avcodec_send_packet(a->dec, NULL);
            continue;
        }
        if (a->pkt->stream_index == a->stream) avcodec_send_packet(a->dec, a->pkt);
        av_packet_unref(a->pkt);
    }
}

void djinn_av_close(DjinnAv *a) {
    if (!a) return;
    av_frame_free(&a->frame);
    av_packet_free(&a->pkt);
    avcodec_free_context(&a->dec);
    avformat_close_input(&a->fmt);
    if (a->avio) {
        av_freep(&a->avio->buffer);
        avio_context_free(&a->avio);
    }
    free(a);
}

// `path`, or else `mem_len` bytes at `mem`.
DjinnAv *djinn_av_open(const char *path, const uint8_t *mem, size_t mem_len, int *channels, int *rate) {
    pthread_once(&libm_once, resolveLibm);
    av_log_set_level(AV_LOG_ERROR);
    DjinnAv *a = calloc(1, sizeof *a);
    if (!a) return NULL;
    if (!path) {
        a->mem = mem;
        a->mem_len = (int64_t)mem_len;
        uint8_t *buf = av_malloc(1 << 16);
        a->avio = buf ? avio_alloc_context(buf, 1 << 16, 0, a, memRead, NULL, memSeek) : NULL;
        if (!a->avio) { av_free(buf); goto fail; }
        a->fmt = avformat_alloc_context();
        if (!a->fmt) goto fail;
        a->fmt->pb = a->avio;
    }
    if (avformat_open_input(&a->fmt, path, NULL, NULL) < 0) goto fail;
    if (avformat_find_stream_info(a->fmt, NULL) < 0) goto fail;
    a->stream = -1;
    for (unsigned i = 0; i < a->fmt->nb_streams; i++) {
        if (a->stream < 0 && a->fmt->streams[i]->codecpar->codec_type == AVMEDIA_TYPE_AUDIO) a->stream = (int)i;
        else a->fmt->streams[i]->discard = AVDISCARD_ALL;
    }
    if (a->stream < 0) goto fail;
    AVStream *st = a->fmt->streams[a->stream];
    const AVCodec *codec = avcodec_find_decoder(st->codecpar->codec_id);
    if (!codec || !(a->dec = avcodec_alloc_context3(codec))) goto fail;
    if (avcodec_parameters_to_context(a->dec, st->codecpar) < 0) goto fail;
    a->dec->pkt_timebase = st->time_base;
    if (avcodec_open2(a->dec, codec, NULL) < 0) goto fail;
    if (!(a->pkt = av_packet_alloc()) || !(a->frame = av_frame_alloc())) goto fail;
    if (next(a) != 1) goto fail;
    a->have = 1;
    a->channels = a->frame->ch_layout.nb_channels;
    a->rate = a->frame->sample_rate;
    if (a->channels <= 0 || a->rate <= 0) goto fail;
    *channels = a->channels;
    *rate = a->rate;
    return a;
fail:
    djinn_av_close(a);
    return NULL;
}

static float sample(const AVFrame *f, int ch, int i, int channels) {
    const int planar = av_sample_fmt_is_planar(f->format);
    const uint8_t *p = planar ? f->extended_data[ch] : f->extended_data[0];
    const int k = planar ? i : i * channels + ch;
    switch (av_get_packed_sample_fmt(f->format)) {
    case AV_SAMPLE_FMT_FLT: return ((const float *)p)[k];
    case AV_SAMPLE_FMT_S16: return ((const int16_t *)p)[k] * (1.0f / (1 << 15));
    case AV_SAMPLE_FMT_S32: return ((const int32_t *)p)[k] * (1.0f / (1U << 31));
    case AV_SAMPLE_FMT_U8: return (((const uint8_t *)p)[k] - 0x80) * (1.0f / (1 << 7));
    case AV_SAMPLE_FMT_DBL: return (float)((const double *)p)[k];
    case AV_SAMPLE_FMT_S64: return (float)(((const int64_t *)p)[k] * (1.0 / (1ULL << 63)));
    default: return 0;
    }
}

// Up to `frames` frames into `out`; `*got` 0 at the end. -1 on failure.
int djinn_av_read(DjinnAv *a, float *out, size_t frames, size_t *got) {
    size_t n = 0;
    while (n < frames) {
        if (!a->have || a->at >= a->frame->nb_samples) {
            av_frame_unref(a->frame);
            a->have = 0;
            a->at = 0;
            int r = next(a);
            if (r < 0) return -1;
            if (r == 0) break;
            a->have = 1;
            if (a->frame->ch_layout.nb_channels != a->channels) continue;
        }
        while (n < frames && a->at < a->frame->nb_samples) {
            for (int c = 0; c < a->channels; c++) out[n * a->channels + c] = sample(a->frame, c, a->at, a->channels);
            a->at++;
            n++;
        }
    }
    *got = n;
    return 0;
}
