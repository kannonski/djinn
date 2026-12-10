#!/usr/bin/env bash
# The bundle's FFmpeg on Linux, configured as on a Mac (zig/bundle/ffmpeg/
# config.h holds that line) for arm64 and x86-64, in a Debian container with
# Zig as the compiler: zig/bundle/ffmpeg/linux-*/config.h and
# zig/bundle/ffmpeg_sources_linux.zig, from what make builds. For a new
# FFmpeg: change build.zig.zon, `zig build --fetch`, then run this.
#   scripts/ffmpeg-linux.sh ZIG_LINUX_DIR   (an unpacked zig-<host arch>-linux-0.17.1)
set -euo pipefail
zig_dir="$(cd "${1:?usage: scripts/ffmpeg-linux.sh ZIG_LINUX_DIR}" && pwd)"
cd "$(dirname "$0")/.."
hash=$(sed -n '/\.ffmpeg = /,/}/s/.*\.hash = "\(.*\)".*/\1/p' build.zig.zon)
src="$PWD/zig-pkg/$hash"
[ -f "$src/configure" ] || { echo "no FFmpeg in $src: zig build --fetch" >&2; exit 1; }
# Under the repository: Docker on a Mac shares the home, not /var/folders.
mkdir -p zig-out
out="$(mktemp -d "$PWD/zig-out/ffmpeg-linux.XXXX")"
trap 'rm -rf "$out"' EXIT

docker run --rm -v "$src:/src:ro" -v "$out:/out" -v "$zig_dir:/zig:ro" debian:bookworm-slim sh -euc '
apt-get -qq update >/dev/null && apt-get -qq install -y make >/dev/null
for t in aarch64 x86_64 host; do
  target=; [ $t = host ] || target="-target $t-linux-gnu"
  printf "#!/bin/sh\nexec /zig/zig cc $target \"\$@\"\n" > /usr/local/bin/zcc-$t; chmod +x /usr/local/bin/zcc-$t
done
printf "#!/bin/sh\nexec /zig/zig ar \"\$@\"\n" > /usr/local/bin/zar; chmod +x /usr/local/bin/zar
printf "#!/bin/sh\nexec /zig/zig ranlib \"\$@\"\n" > /usr/local/bin/zranlib; chmod +x /usr/local/bin/zranlib
export ZIG_GLOBAL_CACHE_DIR=/tmp/zc ZIG_LOCAL_CACHE_DIR=/tmp/zl
for arch in aarch64 x86_64; do
  mkdir -p /out/$arch && cd /out/$arch
  [ $arch = aarch64 ] && extra=--enable-neon || extra=--disable-x86asm
  /src/configure --prefix=/usr/local --cc=zcc-$arch --host-cc=zcc-host --enable-cross-compile --arch=$arch --target-os=linux $extra \
    --enable-static --disable-shared --enable-pthreads --disable-everything --disable-programs --disable-doc --disable-network \
    --disable-autodetect --disable-avdevice --disable-avfilter --disable-swscale \
    --enable-demuxer=mov,ogg,matroska,mp3,flac,wav,aiff,aac \
    --enable-decoder=aac,alac,vorbis,opus,mp3float,flac,pcm_s16le,pcm_s24le,pcm_s32le,pcm_f32le,pcm_s16be,pcm_s24be,pcm_s32be,pcm_f32be \
    --enable-parser=aac,mpegaudio,flac,vorbis,opus --enable-protocol=file --ar=zar --ranlib=zranlib >/dev/null
  # Zig'"'"'s glibc links sysctl() but has no sys/sysctl.h any more.
  sed -i "s/^#define HAVE_SYSCTL 1$/#define HAVE_SYSCTL 0/" config.h
  make -j"$(nproc)" libavcodec/libavcodec.a libavformat/libavformat.a libavutil/libavutil.a libswresample/libswresample.a >/dev/null
  find . -name "*.o" | sed "s|^\./||" | sort > objects.txt
done'

python3 - "$src" "$out" <<'PY'
import os, sys
src, out = sys.argv[1], sys.argv[2]
lines = ["//! FFmpeg's sources for the bundle on Linux, as configure picks them for",
         "//! each architecture (zig/bundle/ffmpeg/linux-*/config.h holds its line;",
         "//! scripts/ffmpeg-linux.sh makes both).", ""]
for arch in ["aarch64", "x86_64"]:
    libs = {}
    for o in open(f"{out}/{arch}/objects.txt").read().split():
        base = o[:-2]
        ext = next(e for e in (".c", ".S") if os.path.exists(f"{src}/{base}{e}"))
        libs.setdefault(o.split("/")[0], []).append(base + ext)
    lines.append(f"pub const {arch} = .{{")
    for lib in ["libavformat", "libavcodec", "libswresample", "libavutil"]:
        lines.append(f'    .{{ "{lib}", &[_][]const u8{{')
        lines += [f'        "{f}",' for f in sorted(libs[lib])]
        lines.append("    } },")
    lines.append("};")
    lines.append("")
    os.makedirs(f"zig/bundle/ffmpeg/linux-{arch}", exist_ok=True)
    os.replace(f"{out}/{arch}/config.h", f"zig/bundle/ffmpeg/linux-{arch}/config.h")
open("zig/bundle/ffmpeg_sources_linux.zig", "w").write("\n".join(lines))
PY
echo "zig/bundle/ffmpeg/linux-*/config.h and zig/bundle/ffmpeg_sources_linux.zig made"
