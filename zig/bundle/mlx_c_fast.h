// mlx-c 0.8.0 calls MLX 0.32.4's attention; 0.32.5 added window_size (-1 = none), as Homebrew's mlx-c passes.
#pragma once
#include <mlx/fast.h>

namespace mlx::core::fast {
inline array scaled_dot_product_attention(const array& q, const array& k, const array& v, const float scale, const std::string& mask_mode, std::optional<array> mask_arr, const std::optional<array>& sinks, bool force_fused, StreamOrDevice s) {
  return scaled_dot_product_attention(q, k, v, scale, -1, mask_mode, std::move(mask_arr), sinks, force_fused, s);
}
}
