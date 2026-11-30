#!/usr/bin/env bash
# Build djinn-dsp to WASM + JS bindings for the phone PWA, into web/pkg/.
#
# This machine has two Rust toolchains (Homebrew + rustup). A toolchain-direct
# cargo resolves `rustc` from PATH (Homebrew's, which lacks the wasm std), so we
# pin RUSTC to the rustup toolchain that has the wasm32 target installed.
set -euo pipefail

cd "$(dirname "$0")/.."
TCBIN="$(rustup which cargo | xargs dirname)"     # ~/.rustup/toolchains/<tc>/bin
OUT_WASM="target/wasm32-unknown-unknown/release/djinn_dsp.wasm"

echo "==> compiling djinn-dsp -> wasm"
RUSTC="$TCBIN/rustc" "$TCBIN/cargo" build \
  -p djinn-dsp \
  --target wasm32-unknown-unknown \
  --no-default-features --features wasm \
  --release

echo "==> generating JS bindings -> web/pkg"
wasm-bindgen "$OUT_WASM" --target web --out-dir web/pkg --no-typescript

# Optional size pass if wasm-opt is installed.
if command -v wasm-opt >/dev/null 2>&1; then
  echo "==> wasm-opt"
  wasm-opt -Oz web/pkg/djinn_dsp_bg.wasm -o web/pkg/djinn_dsp_bg.wasm
fi

echo "done: web/pkg/  ($(ls -lh web/pkg/djinn_dsp_bg.wasm | awk '{print $5}'))"
