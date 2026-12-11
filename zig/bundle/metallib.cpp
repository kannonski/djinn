#include <mlx/backend/metal/metal.h>

extern "C" void seyir_mlx_metallib(const char *path) {
    mlx::core::metal::set_metallib_path(path);
}
