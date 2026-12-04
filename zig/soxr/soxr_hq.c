#include <soxr.h>

/* One channel of float32 at soxr's "HQ", as python-soxr's resample() asks
 * for it (soxr_oneshot alone would use "LQ"). */
const char *djinn_soxr_hq(double in_rate, double out_rate, const float *in, size_t ilen, float *out, size_t olen, size_t *odone) {
  soxr_io_spec_t io = soxr_io_spec(SOXR_FLOAT32_I, SOXR_FLOAT32_I);
  soxr_quality_spec_t q = soxr_quality_spec(SOXR_HQ, 0);
  return soxr_oneshot(in_rate, out_rate, 1, in, ilen, NULL, out, olen, odone, &io, &q, NULL);
}
