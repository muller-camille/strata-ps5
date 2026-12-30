#!/bin/bash
# Build the PS5 kernel used by this setup on a Linux PC with Docker: Linux 7.3.8 + ps5-linux-patches db267132 (its
# linux.patch, .config and ps5_vcn.bin) + gfx1013-runlist-flush.patch, then the low-memory DMA fence
# (ps5-dmafence.patch, xhci-dma-bounce.patch, xhci-dma-bounce-skip.patch; ps5-dmafence.md) from this folder.
# Every download is checked against the SHA-256 it had when this kernel was built (30 Dec 2026).
#
#   ./make-kernel.sh [WORKDIR]          default WORKDIR: /var/tmp/ps5-kernel  (needs ~12 GB free; 15-40 min)
#
# Result: WORKDIR/staging/boot/{vmlinuz,initrd.img,config,System.map}-7.3.8 and WORKDIR/staging/lib/modules/7.3.8.
# Install it with install-kernel.sh (on the SSD, from the PC) - see README.md.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
W=${1:-/var/tmp/ps5-kernel}
KVER=7.3.8
PATCHES=db267132be885e6c0589ed553aa73a517357f3d4           # github.com/ps5-linux/ps5-linux-patches, 2026-12-30
RAW=https://raw.githubusercontent.com/ps5-linux/ps5-linux-patches/$PATCHES
P=patches-${PATCHES:0:8}                                  # per commit: a WORKDIR from an older version keeps its own files

sha() { echo "$1  $2" | sha256sum -c --quiet - || { echo "checksum mismatch: $2" >&2; exit 1; }; }
get() { if [ ! -s "$2" ]; then curl -sfL --retry 3 -o "$2.part" "$1" && mv "$2.part" "$2"; fi; }

command -v docker >/dev/null || { echo "needs docker" >&2; exit 1; }
mkdir -p "$W/$P" "$W/ps5-linux-patches/firmware/amdgpu"
cd "$W"
echo "== sources into $W"
get https://cdn.kernel.org/pub/linux/kernel/v7.x/linux-$KVER.tar.xz linux-$KVER.tar.xz
sha 92e118f37ec9971bb20f91144cc5907fac4af7899f60109681ce2462e0e22eec linux-$KVER.tar.xz
get $RAW/linux.patch $P/linux.patch
sha 675da58f18e1f764f47569b4a5aef2476d7acf08aceecae45479eb60b8ed5b38 $P/linux.patch
get $RAW/.config $P/ps5.config
sha 2e6b6dd8ab039ebd573ba216e4b6443a0056a8f5309e35462bbc724b04560b90 $P/ps5.config
cp $P/ps5.config ps5.config
get $RAW/firmware/amdgpu/ps5_vcn.bin ps5-linux-patches/firmware/amdgpu/ps5_vcn.bin
sha bbd15ab65e76178c2918e8224b6ab4ab1711f1b59d935ee131ab188a9712e596 ps5-linux-patches/firmware/amdgpu/ps5_vcn.bin

echo "== unpack and patch"
rm -rf linux-$KVER
tar xf linux-$KVER.tar.xz
( cd linux-$KVER && patch -p1 -s < "../$P/linux.patch" && patch -p1 -s < "$HERE/gfx1013-runlist-flush.patch" \
    && patch -p1 -s < "$HERE/ps5-dmafence.patch" && patch -p1 -s < "$HERE/xhci-dma-bounce.patch" \
    && patch -p1 -s < "$HERE/xhci-dma-bounce-skip.patch" )
cp "$HERE/build-kernel.sh" "$HERE/build-initrd.sh" .

echo "== build the kernel (debian:trixie, gcc 14, as upstream); log: $W/kmake.log"
docker run --rm -e HOST_UID="$(id -u)" -e HOST_GID="$(id -g)" -v "$W":/build debian:trixie bash /build/build-kernel.sh
echo "== build the initrd (ubuntu:26.04, the SSD's userland)"
docker run --rm -e HOST_UID="$(id -u)" -e HOST_GID="$(id -g)" -v "$W":/build ubuntu:26.04 bash /build/build-initrd.sh
ls -la "$W/staging/boot"
echo "done: $W/staging"
