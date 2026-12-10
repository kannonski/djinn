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
// the system's libm as in the ffmpeg that made the track ids (Apple's, or
// glibc's): Zig's compiler_rt has musl's, a bit off at times, which would
// change AAC's.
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
#if defined(__APPLE__)
    void *sys = dlopen("/usr/lib/libSystem.B.dylib", RTLD_LAZY | RTLD_NOLOAD);
#else
    void *sys = dlopen("libm.so.6", RTLD_LAZY);
#endif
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
    // The first frame's pts, and where the next frame should start by them,
    // in samples: `gap` once a frame does not.
    int64_t base, pos;
    int gap;
} DjinnAv;

int djinn_aac_plain(const AVCodecContext *c);
int djinn_aac_noise(const AVCodecContext *c);

// A frame's pts in samples; INT64_MIN when it has none.
static int64_t ptsOf(const AVFrame *f, AVRational tb, int rate) {
    return f->pts == AV_NOPTS_VALUE ? INT64_MIN : av_rescale_q(f->pts, tb, (AVRational){1, rate});
}

// Whether a decoder's output is what it would be decoding from any earlier
// frame on, given the frame before and, for AAC, the noise generator.
static int stateless(const AVCodecContext *c) {
    return c->codec_id != AV_CODEC_ID_AAC || djinn_aac_plain(c);
}

// Whether its output so far depends on that generator.
static int noisy(const AVCodecContext *c) {
    return c->codec_id == AV_CODEC_ID_AAC && djinn_aac_noise(c);
}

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

// `a->fmt` from `path`, or else from `a->mem`, at its first audio stream.
static int openFormat(DjinnAv *a, const char *path) {
    if (!path) {
        uint8_t *buf = av_malloc(1 << 16);
        a->avio = buf ? avio_alloc_context(buf, 1 << 16, 0, a, memRead, NULL, memSeek) : NULL;
        if (!a->avio) {
            av_free(buf);
            return -1;
        }
        a->fmt = avformat_alloc_context();
        if (!a->fmt) return -1;
        a->fmt->pb = a->avio;
    }
    if (avformat_open_input(&a->fmt, path, NULL, NULL) < 0) return -1;
    if (avformat_find_stream_info(a->fmt, NULL) < 0) return -1;
    a->stream = -1;
    for (unsigned i = 0; i < a->fmt->nb_streams; i++) {
        if (a->stream < 0 && a->fmt->streams[i]->codecpar->codec_type == AVMEDIA_TYPE_AUDIO) a->stream = (int)i;
        else a->fmt->streams[i]->discard = AVDISCARD_ALL;
    }
    return a->stream < 0 ? -1 : 0;
}

// `path`, or else `mem_len` bytes at `mem`.
DjinnAv *djinn_av_open(const char *path, const uint8_t *mem, size_t mem_len, int *channels, int *rate) {
    pthread_once(&libm_once, resolveLibm);
    av_log_set_level(AV_LOG_ERROR);
    DjinnAv *a = calloc(1, sizeof *a);
    if (!a) return NULL;
    a->mem = mem;
    a->mem_len = (int64_t)mem_len;
    if (openFormat(a, path) < 0) goto fail;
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
    a->base = ptsOf(a->frame, st->time_base, a->rate);
    a->pos = a->frame->nb_samples;
    a->gap = a->base == INT64_MIN;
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
            if (a->frame->ch_layout.nb_channels != a->channels) {
                a->at = a->frame->nb_samples;
                continue;
            }
            if (!a->gap) {
                const int64_t pts = ptsOf(a->frame, a->dec->pkt_timebase, a->rate);
                a->gap = pts == INT64_MIN || pts - a->base != a->pos;
            }
            a->pos += a->frame->nb_samples;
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

// Whether every frame so far came where its pts says, and nothing carries
// from one to the next but what the frame before holds and AAC's noise:
// the parts of a `djinn_av_parts` start where this decode would have them.
int djinn_av_clean(const DjinnAv *a) {
    return !a->gap && stateless(a->dec);
}

// Whether it drew AAC's noise: a part after it that draws some does not
// start with the generator this decode has there.
int djinn_av_noise(const DjinnAv *a) {
    return noisy(a->dec);
}

// AAC-LC or ALAC in an MP4 file in memory, decoded in parts side by side:
// every packet read first, each part a decoder of its own fed from a couple
// of packets before it starts (an AAC frame overlaps the one before), its
// start found by pts. Exact while the parts before are clean, and draws no
// AAC noise unless they drew none.
typedef struct {
    AVPacket **pkt;
    int64_t *pos; // where each packet's frame starts in the whole decode
    int n;
    AVCodecParameters *par;
    AVRational tb;
    int channels, rate;
    int64_t base; // the whole decode's first pts, in samples
} DjinnAvParts;

typedef struct {
    const DjinnAvParts *f;
    AVCodecContext *dec;
    AVFrame *frame;
    int next, flushed, have, at, started, dead, gap;
    int64_t start, pos;
} DjinnAvPart;

enum { preroll = 2 };

void djinn_av_parts_close(DjinnAvParts *f) {
    if (!f) return;
    for (int i = 0; i < f->n; i++) av_packet_free(&f->pkt[i]);
    free(f->pkt);
    free(f->pos);
    avcodec_parameters_free(&f->par);
    free(f);
}

// Up to `want` parts of `frames` frames: where each starts, in `starts`.
int djinn_av_parts_open(const uint8_t *data, size_t len, uint64_t frames, uint32_t want, DjinnAvParts **out, uint64_t *starts, uint32_t *n) {
    int channels = 0, rate = 0;
    DjinnAv *probe = djinn_av_open(NULL, data, len, &channels, &rate);
    if (!probe) return -1;
    const AVCodecParameters *par = probe->fmt->streams[probe->stream]->codecpar;
    const AVRational tb = probe->fmt->streams[probe->stream]->time_base;
    // Not HE-AAC, nor anything else that carries more from frame to frame.
    const int codec = par->codec_id == AV_CODEC_ID_ALAC || (par->codec_id == AV_CODEC_ID_AAC && stateless(probe->dec));
    const int ok = codec && !probe->gap && tb.num == 1 && tb.den == rate;
    const int64_t base = probe->base;
    DjinnAvParts *f = ok ? calloc(1, sizeof *f) : NULL;
    if (f && (f->par = avcodec_parameters_alloc()) && avcodec_parameters_copy(f->par, par) < 0) avcodec_parameters_free(&f->par);
    djinn_av_close(probe);
    if (!f || !f->par) goto fail;
    f->tb = tb;
    f->channels = channels;
    f->rate = rate;
    f->base = base;

    DjinnAv d = {.mem = data, .mem_len = (int64_t)len};
    if (openFormat(&d, NULL) < 0) goto fail_d;
    int cap = 0;
    AVPacket *p = av_packet_alloc();
    // To the end or the first packet it cannot read, as `next`.
    while (p && av_read_frame(d.fmt, p) >= 0) {
        if (p->stream_index != d.stream) {
            av_packet_unref(p);
            continue;
        }
        if (f->n == cap) {
            cap = cap ? 2 * cap : 4096;
            AVPacket **more = realloc(f->pkt, sizeof *more * cap);
            int64_t *pos = realloc(f->pos, sizeof *pos * cap);
            if (more) f->pkt = more;
            if (pos) f->pos = pos;
            if (!more || !pos) {
                av_packet_free(&p);
                goto fail_d;
            }
        }
        f->pos[f->n] = p->pts == AV_NOPTS_VALUE ? INT64_MIN : p->pts - base;
        f->pkt[f->n++] = p;
        p = av_packet_alloc();
    }
    if (!p) goto fail_d;
    av_packet_free(&p);
    avformat_close_input(&d.fmt);
    av_freep(&d.avio->buffer);
    avio_context_free(&d.avio);

    *n = 1;
    starts[0] = 0;
    for (int i = preroll; i < f->n && *n < want; i++) {
        const int64_t at = f->pos[i];
        if (at > (int64_t)starts[*n - 1] && at >= (int64_t)(frames * *n / want) && at < (int64_t)frames && !(f->pkt[i]->flags & AV_PKT_FLAG_DISCARD)) starts[(*n)++] = (uint64_t)at;
    }
    *out = f;
    return 0;
fail_d:
    avformat_close_input(&d.fmt);
    if (d.avio) {
        av_freep(&d.avio->buffer);
        avio_context_free(&d.avio);
    }
fail:
    djinn_av_parts_close(f);
    return -1;
}

void djinn_av_part_close(DjinnAvPart *p) {
    if (!p) return;
    av_frame_free(&p->frame);
    avcodec_free_context(&p->dec);
    free(p);
}

// From frame `at` on, which a packet starts.
int djinn_av_part_open(const DjinnAvParts *f, uint64_t at, DjinnAvPart **out) {
    int i = 0;
    while (i < f->n && f->pos[i] != (int64_t)at) i++;
    if (i == f->n) return -1;
    DjinnAvPart *p = calloc(1, sizeof *p);
    if (!p) return -1;
    p->f = f;
    p->next = i > preroll ? i - preroll : 0;
    p->start = (int64_t)at;
    const AVCodec *codec = avcodec_find_decoder(f->par->codec_id);
    if (!codec || !(p->dec = avcodec_alloc_context3(codec))) goto fail;
    if (avcodec_parameters_to_context(p->dec, f->par) < 0) goto fail;
    p->dec->pkt_timebase = f->tb;
    if (avcodec_open2(p->dec, codec, NULL) < 0) goto fail;
    if (!(p->frame = av_frame_alloc())) goto fail;
    *out = p;
    return 0;
fail:
    djinn_av_part_close(p);
    return -1;
}

// As `next`, from the packets.
static int partNext(DjinnAvPart *p) {
    for (;;) {
        int r = avcodec_receive_frame(p->dec, p->frame);
        if (r == 0) return 1;
        if (r == AVERROR_EOF) return 0;
        if (r != AVERROR(EAGAIN)) continue;
        if (p->flushed) return 0;
        if (p->next < p->f->n) avcodec_send_packet(p->dec, p->f->pkt[p->next++]);
        else {
            p->flushed = 1;
            avcodec_send_packet(p->dec, NULL);
        }
    }
}

// Up to `frames` frames into `out`, 0 at the end: from `at` on, frames one
// after the other as the whole decode has them, whatever their pts say.
uint64_t djinn_av_part_read(DjinnAvPart *p, float *out, uint64_t frames) {
    const int ch = p->f->channels;
    uint64_t n = 0;
    while (n < frames && !p->dead) {
        if (!p->have || p->at >= p->frame->nb_samples) {
            av_frame_unref(p->frame);
            p->have = 0;
            p->at = 0;
            if (partNext(p) != 1) break;
            p->have = 1;
            // Skipped as `djinn_av_read` skips it.
            if (p->frame->ch_layout.nb_channels != ch) {
                p->at = p->frame->nb_samples;
                continue;
            }
            const int64_t pts = ptsOf(p->frame, p->f->tb, p->f->rate);
            const int64_t pos = pts == INT64_MIN ? INT64_MIN : pts - p->f->base;
            if (!p->started) {
                if (pos == INT64_MIN || pos > p->start) {
                    p->dead = 1;
                    break;
                }
                p->at = (int)FFMIN(p->start - pos, p->frame->nb_samples);
                if (p->at == p->frame->nb_samples) continue;
                p->started = 1;
                p->pos = pos;
            } else if (pos != p->pos) p->gap = 1;
            p->pos += p->frame->nb_samples;
        }
        while (n < frames && p->at < p->frame->nb_samples) {
            for (int c = 0; c < ch; c++) out[n * ch + c] = sample(p->frame, c, p->at, ch);
            p->at++;
            n++;
        }
    }
    return n;
}

int djinn_av_part_clean(const DjinnAvPart *p) {
    return p->started && !p->gap && stateless(p->dec);
}

int djinn_av_part_noise(const DjinnAvPart *p) {
    return noisy(p->dec);
}
