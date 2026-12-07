#pragma once

#include "mlx/backend/cpu/simd/base_simd.h"

#ifdef MLX_USE_ACCELERATE
#if defined(__x86_64__)
// the accelerate_simd implementation require neon -- use base implementation
#else
#include "mlx/backend/cpu/simd/accelerate_simd.h"
#endif
#elif defined(__GNUC__) || defined(__clang__)
// djinn's: without Accelerate, MLX's loops are scalar (base_simd.h alone).
#include "mlx/backend/cpu/simd/vec_simd.h"
#endif
