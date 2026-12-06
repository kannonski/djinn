#!/bin/sh
# zig/app/djinn.icns from zig/app/icon-full.svg (and icon-small.svg at 16 and
# 32 px, where the record's grooves would blur). Needs rsvg-convert (librsvg).
set -e
cd "$(dirname "$0")/../zig/app"
set_dir=$(mktemp -d)/djinn.iconset
mkdir -p "$set_dir"
png() { rsvg-convert -w "$2" -h "$2" "icon-$1.svg" -o "$set_dir/$3.png"; }
png small 16 icon_16x16
png small 32 icon_16x16@2x
png small 32 icon_32x32
png full 64 icon_32x32@2x
for s in 128 256 512; do
  png full $s icon_${s}x${s}
  png full $((s * 2)) icon_${s}x${s}@2x
done
iconutil -c icns "$set_dir" -o djinn.icns
echo "zig/app/djinn.icns"
