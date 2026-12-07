// MLX's linear algebra (QR, SVD, eigenvalues, inverses) needs LAPACK; djinn's
// models never call it, so blas.c defines these to stop with a message.
#pragma once

#ifdef __cplusplus
extern "C" {
#endif

#define DJINN_LAPACK(X) \
  X(sgeqrf_) X(dgeqrf_) X(sorgqr_) X(dorgqr_) X(ssyevd_) X(dsyevd_) \
  X(spotrf_) X(dpotrf_) X(sgetrf_) X(dgetrf_) X(sgetri_) X(dgetri_) \
  X(strtri_) X(dtrtri_) X(cheevd_) X(zheevd_) X(sgeev_) X(dgeev_) \
  X(cgeev_) X(zgeev_) X(sgesdd_) X(dgesdd_) X(cgesdd_) X(zgesdd_)

#define DJINN_LAPACK_DECLARE(f) void f(...);
#ifdef __cplusplus
DJINN_LAPACK(DJINN_LAPACK_DECLARE)
#endif

#ifdef __cplusplus
}
#endif
