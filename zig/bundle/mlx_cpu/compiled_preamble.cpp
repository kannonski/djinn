// What MLX's compile JIT prepends to its kernels, which seyir leaves out: on
// the CPU it turns compile off (zig/stems/mlx.zig).
const char* get_prebuilt_preamble() {
  return "";
}
