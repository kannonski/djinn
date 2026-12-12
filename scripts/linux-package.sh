#!/usr/bin/env bash
# The bundle (zig build bundle) as a tarball and a .deb, into dist/:
#   scripts/linux-package.sh VERSION
set -euo pipefail
version="${1:?usage: scripts/linux-package.sh VERSION}"
cd "$(dirname "$0")/.."
bin=zig-out/bundle/seyir
[ -x "$bin" ] || { echo "no $bin: zig build bundle" >&2; exit 1; }
case "$(uname -m)" in
  x86_64) arch=x86_64 deb_arch=amd64 ;;
  aarch64 | arm64) arch=arm64 deb_arch=arm64 ;;
  *) echo "unknown machine $(uname -m)" >&2; exit 1 ;;
esac
glibc=$(ldd --version | sed -n '1s/.* \([0-9][0-9.]*\)$/\1/p')
mkdir -p dist
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

name="seyir-$version-linux-$arch"
mkdir "$work/$name"
cp "$bin" README.md LICENSE THIRD_PARTY_NOTICES.md "$work/$name/"
tar -C "$work" -czf "dist/$name.tar.gz" "$name"

root="$work/deb"
install -Dm755 "$bin" "$root/usr/bin/seyir"
install -Dm644 web/public/icon.svg "$root/usr/share/icons/hicolor/scalable/apps/seyir.svg"
install -Dm644 README.md "$root/usr/share/doc/seyir/README.md"
install -Dm644 THIRD_PARTY_NOTICES.md "$root/usr/share/doc/seyir/THIRD_PARTY_NOTICES.md"
install -Dm644 LICENSE "$root/usr/share/doc/seyir/copyright"
mkdir -p "$root/usr/share/applications" "$root/DEBIAN"
# seyir serves its page; the browser opens it once the host is up.
cat > "$root/usr/share/applications/seyir.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=seyir
Comment=A DJ app that listens to your music first
Exec=sh -c "(sleep 3; xdg-open http://localhost:8080) & exec seyir"
Icon=seyir
Terminal=true
Categories=AudioVideo;Audio;Music;
EOF
cat > "$root/DEBIAN/control" <<EOF
Package: seyir
Version: $version
Architecture: $deb_arch
Maintainer: kannonski <3988283+kannonski@users.noreply.github.com>
Installed-Size: $(du -sk "$root/usr" | cut -f1)
Depends: libc6 (>= $glibc), libasound2 | libasound2t64
Recommends: xdg-utils
Section: sound
Priority: optional
Homepage: https://github.com/kannonski/seyir
Description: DJ app that listens to your music first
 Beats, sections, stems, key and styles found ahead; transitions you
 design; next-track journeys; scratching from pads. Run seyir and open
 http://localhost:8080. Two of the built-in models are for non-commercial
 use only: /usr/share/doc/seyir/THIRD_PARTY_NOTICES.md.
EOF
dpkg-deb --root-owner-group -Zxz --build "$root" "dist/seyir_${version}_$deb_arch.deb" >/dev/null
(cd dist && sha256sum "$name.tar.gz" "seyir_${version}_$deb_arch.deb" > "$name.sha256")
ls -l dist
