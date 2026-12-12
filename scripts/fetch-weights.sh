#!/usr/bin/env bash
# The models' weights `zig build bundle` builds in, from where their authors
# publish them, into ~/.cache/seyir (or $1). About 500 MB. Licences:
# THIRD_PARTY_NOTICES.md. `--check` only asks each server the file is there.
# `--onnx` (Linux) then gets Microsoft's ONNX Runtime and makes the graphs it
# runs from these weights (docs/porting.md), with uv and git; torch is ~1 GB.
set -euo pipefail

check=0 onnx=0
[ "${1:-}" = "--check" ] && { check=1; shift; }
[ "${1:-}" = "--onnx" ] && { onnx=1; shift; }
dir="${1:-$HOME/.cache/seyir}"

ess=https://essentia.upf.edu/models
hf=https://huggingface.co
files=(
  "scnet_roformer_fp16_musdb_moises_sdr_9.3759.ckpt https://github.com/ZFTurbo/Music-Source-Separation-Training/releases/download/v1.0.24/scformer_fp16_musdb_moises_sdr_9.3759.ckpt"
  "beat_this-final0.ckpt https://cloud.cp.jku.at/public.php/dav/files/7ik4RrBKTS273gp/final0.ckpt"
  "maest-519l/model.safetensors $hf/mtg-upf/discogs-maest-30s-pw-129e-519l/resolve/main/model.safetensors"
  "maest-519l/config.json $hf/mtg-upf/discogs-maest-30s-pw-129e-519l/resolve/main/config.json"
  "effnet/discogs-effnet-bsdynamic-1.onnx $ess/feature-extractors/discogs-effnet/discogs-effnet-bsdynamic-1.onnx"
  "effnet/discogs_label_embeddings-effnet-bs64-1.onnx $ess/feature-extractors/discogs-effnet/discogs_label_embeddings-effnet-bs64-1.onnx"
)
for h in voice_instrumental timbre danceability mood_happy mood_sad mood_aggressive mood_relaxed mood_party; do
  for ext in onnx json; do files+=("effnet/$h-discogs-effnet-1.$ext $ess/classification-heads/$h/$h-discogs-effnet-1.$ext"); done
done
for f in harmonix-fold0-0vra4ys2 harmonix-fold1-3ozjhtsj harmonix-fold2-gmgo0nsy harmonix-fold3-i92b7m8p \
         harmonix-fold4-1bql5qo0 harmonix-fold5-x4z5zeef harmonix-fold6-x7t226rq harmonix-fold7-qwwskhg6 \
         raveform-fold3-mrkbf2f8 all-fold0-40pa2vpn; do
  files+=("allin1/$f.pth $hf/taejunkim/allinone/resolve/main/$f.pth")
done

failed=0
progress=--progress-bar
[ -t 2 ] || progress=-sS
for entry in "${files[@]}"; do
  name="${entry%% *}" url="${entry#* }"
  if [ $check = 1 ]; then
    code=$(curl -sIL -o /dev/null -w '%{http_code}' "$url")
    [ "$code" = 200 ] && echo "ok   $name" || { echo "$code  $name  $url"; failed=1; }
  elif [ -s "$dir/$name" ]; then
    echo "have $name"
  else
    mkdir -p "$(dirname "$dir/$name")"
    echo "get  $name"
    curl -fL $progress -o "$dir/$name.part" "$url" && mv "$dir/$name.part" "$dir/$name" || { echo "failed $name  $url" >&2; failed=1; }
  fi
done
[ $failed = 0 ] && [ $onnx = 1 ] || exit $failed

ort=1.32.0
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64) pkg=linux-x64 sum=bb169b7e374731730d2ae406fb39de7be4b315f413a9132efe896261c31bb503 ;;
  Linux-aarch64) pkg=linux-aarch64 sum=81a46251dd90da4122f4b9ceb4433f836fbc79ee1eddffca7c09033af81a1939 ;;
  *) echo "--onnx: Linux x86-64 or arm64 only (macOS runs MLX)" >&2; exit 1 ;;
esac
if [ -s "$dir/onnxruntime/libonnxruntime.so" ]; then
  echo "have onnxruntime"
else
  echo "get  onnxruntime $ort"
  tgz="$dir/onnxruntime-$ort.tgz"
  curl -fL $progress -o "$tgz" "https://github.com/microsoft/onnxruntime/releases/download/v$ort/onnxruntime-$pkg-$ort.tgz"
  echo "$sum  $tgz" | sha256sum -c - >/dev/null
  mkdir -p "$dir/onnxruntime"
  tar -xzf "$tgz" -C "$dir/onnxruntime" --strip-components 2 \
    "onnxruntime-$pkg-$ort/lib/libonnxruntime.so.$ort" "onnxruntime-$pkg-$ort/lib/libonnxruntime_providers_shared.so"
  mv "$dir/onnxruntime/libonnxruntime.so.$ort" "$dir/onnxruntime/libonnxruntime.so"
  rm "$tgz"
fi

command -v uv >/dev/null && command -v git >/dev/null || { echo "--onnx: the graphs need uv and git" >&2; exit 1; }
here="$(cd "$(dirname "$0")" && pwd)/onnx"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
py() { uv run -q --no-project --python 3.12 --with torch --with onnx --with onnxruntime --with numpy "$@"; }

[ -s "$dir/beat_this-final0.onnx" ] && echo "have beat_this-final0.onnx" || {
  echo "make beat_this-final0.onnx"
  py --with "beat_this @ git+https://github.com/CPJKU/beat_this@b95c8ab0c58c2d9fcfd40508ae8dffbc05ac4f5c" \
    python "$here/beatthis.py" "$dir/beat_this-final0.ckpt" "$dir/beat_this-final0.onnx"
}
[ -s "$dir/maest-519l/model.onnx" ] && echo "have maest-519l/model.onnx" || {
  echo "make maest-519l/model.onnx"
  py --with transformers --with safetensors python "$here/maest.py" "$dir/maest-519l"
}
[ -s "$dir/allin1/all-fold0-40pa2vpn.onnx" ] && echo "have allin1/*.onnx" || {
  echo "make allin1/*.onnx"
  py python "$here/allin1.py" "$dir/allin1"
}
[ -s "$dir/scnet_roformer.onnx" ] && echo "have scnet_roformer.onnx" || {
  echo "make scnet_roformer.onnx"
  git clone -q https://github.com/ZFTurbo/Music-Source-Separation-Training "$work/msst"
  git -C "$work/msst" checkout -q 0c0ab10
  py --with einops python "$here/scnet.py" "$dir/scnet_roformer_fp16_musdb_moises_sdr_9.3759.ckpt" "$work/msst" "$dir/scnet_roformer.onnx"
}
