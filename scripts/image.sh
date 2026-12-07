#!/usr/bin/env bash
# djinn --analyse as a Linux x86-64 container image, built and pushed:
#   scripts/image.sh ghcr.io/OWNER/djinn:TAG
# The host, the five tools once a CPU level, ONNX Runtime and OpenBLAS; no
# weights: fetch-weights.sh, in the image, puts them in $HOME/.cache/djinn.
set -euo pipefail
image="${1:?usage: scripts/image.sh IMAGE:TAG}"
ort=1.32.0
ort_sha256=bb169b7e374731730d2ae406fb39de7be4b315f413a9132efe896261c31bb503

cd "$(dirname "$0")/.."
out=zig-out/image
rm -rf "$out"
zig build -Dtarget=x86_64-linux-gnu -Dcpu=x86_64_v2 --prefix "$out"
zig build tools -Dtarget=x86_64-linux-gnu -Dlevels --prefix "$out"
cp scripts/fetch-weights.sh "$out/"

curl -fsSL -o "$out/ort.tgz" "https://github.com/microsoft/onnxruntime/releases/download/v$ort/onnxruntime-linux-x64-$ort.tgz"
echo "$ort_sha256  $out/ort.tgz" | shasum -a 256 -c - >/dev/null
mkdir -p "$out/lib"
tar -xzf "$out/ort.tgz" -C "$out/lib" --strip-components 2 \
  "onnxruntime-linux-x64-$ort/lib/libonnxruntime.so.$ort" "onnxruntime-linux-x64-$ort/lib/libonnxruntime_providers_shared.so"
rm "$out/ort.tgz"

docker buildx build --platform linux/amd64 -f scripts/image.Dockerfile -t "$image" --push "$out"
