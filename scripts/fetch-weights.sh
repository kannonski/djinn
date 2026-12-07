#!/usr/bin/env bash
# The models' weights `zig build bundle` builds in, from where their authors
# publish them, into ~/.cache/djinn (or $1). About 500 MB. Licences:
# THIRD_PARTY_NOTICES.md. `--check` only asks each server the file is there.
set -euo pipefail

check=0
[ "${1:-}" = "--check" ] && { check=1; shift; }
dir="${1:-$HOME/.cache/djinn}"

ess=https://essentia.upf.edu/models
hf=https://huggingface.co
files=(
  "scnet_roformer_fp16_musdb_moises_sdr_9.3759.ckpt https://github.com/ZFTurbo/Music-Source-Separation-Training/releases/download/v1.0.24/scnet_roformer_fp16_musdb_moises_sdr_9.3759.ckpt"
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
    curl -fL $progress -o "$dir/$name.part" "$url" && mv "$dir/$name.part" "$dir/$name"
  fi
done
exit $failed
