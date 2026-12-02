// What FFmpeg's AAC decoder carries from frame to frame beyond the frame
// before. Built with FFmpeg's flags, for its decoder's private context.
#include "libavcodec/aac/aacdec.h"

// Plain AAC-LC: no SBR or PS, whose state carries on.
int djinn_aac_plain(const AVCodecContext *c) {
    const MPEG4AudioConfig *m = &((const AACDecContext *)c->priv_data)->oc[1].m4ac;
    return m->object_type == AOT_AAC_LC && m->sbr != 1 && m->ps != 1 && !m->frame_length_short;
}

// Whether it drew noise (PNS) since it opened: its generator carries on.
int djinn_aac_noise(const AVCodecContext *c) {
    return ((const AACDecContext *)c->priv_data)->random_state != 0x1f2e3d4c;
}
