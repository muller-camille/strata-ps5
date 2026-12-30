#!/bin/bash
# Put the kernel from make-kernel.sh onto the PS5 LLM SSD. Run as root on the PC with the SSD's two partitions mounted:
#
#   sudo ./install-kernel.sh ROOT_MOUNT FAT_MOUNT [STAGING]     STAGING default: /var/tmp/ps5-kernel/staging
#
# Modules go to ROOT/usr/lib/modules/7.3.8, the kernel files to ROOT/boot; bzImage and initrd.img on the FAT partition
# are replaced. The kernel they held is kept beside them under its own version (bzImage-7.3.3, initrd.img-7.3.3,
# cmdline-7.3.3.txt); one that has the same version as the new one is not.
set -euo pipefail
R=${1:?root mount}; B=${2:?FAT mount}; ST=${3:-/var/tmp/ps5-kernel/staging}
[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 1; }
test -f "$ST/boot/vmlinuz-7.3.8" -a -f "$ST/boot/initrd.img-7.3.8" -a -d "$ST/lib/modules/7.3.8" \
  || { echo "no kernel in $ST (run make-kernel.sh)" >&2; exit 1; }
# the version a bzImage says it is (x86 boot protocol: the string at 0x200 + the 16-bit value at 0x20e)
kver() { local o; o=$(od -An -tu2 -j 526 -N 2 "$1" | tr -d ' '); dd if="$1" bs=1 skip=$((o + 512)) count=64 2>/dev/null | tr '\0' '\n' | sed -n '1s/ .*//p' | tr -cd 'A-Za-z0-9._-'; }
test -f "$R/etc/os-release" || { echo "$R is not a root file system" >&2; exit 1; }
test -f "$B/cmdline.txt" || { echo "$B has no cmdline.txt: not the PS5 boot partition" >&2; exit 1; }
mkdir -p "$R/usr/lib/modules" "$R/boot"          # a fresh root (no kernel package) has neither
rsync -a --chown=root:root "$ST/lib/modules/7.3.8/" "$R/usr/lib/modules/7.3.8/"
install -o root -g root -m 0644 "$ST/boot/vmlinuz-7.3.8" "$ST/boot/config-7.3.8" "$ST/boot/System.map-7.3.8" \
  "$ST/boot/initrd.img-7.3.8" "$R/boot/"
if [ -f "$B/bzImage" ] && ! cmp -s "$B/bzImage" "$ST/boot/vmlinuz-7.3.8"; then
  OLD=$(kver "$B/bzImage"); OLD=${OLD:-prev}
  if [ "$OLD" != 7.3.8 ] && [ ! -e "$B/bzImage-$OLD" ]; then
    # bzImage-$OLD last and by rename: it exists only when the whole copy does (a full partition stops the script here)
    if [ -f "$B/initrd.img" ]; then cp "$B/initrd.img" "$B/initrd.img-$OLD"; fi
    cp "$B/cmdline.txt" "$B/cmdline-$OLD.txt"
    cp "$B/bzImage" "$B/bzImage.part"; mv "$B/bzImage.part" "$B/bzImage-$OLD"
    echo "kept the kernel that was there: bzImage-$OLD, initrd.img-$OLD, cmdline-$OLD.txt"
  fi
fi
cp "$ST/boot/vmlinuz-7.3.8" "$B/bzImage"
cp "$ST/boot/initrd.img-7.3.8" "$B/initrd.img"
sync
ls -la "$B" "$R/boot"; du -sh "$R/usr/lib/modules/7.3.8"
echo "kernel 7.3.8 installed; boot line: $B/cmdline.txt"
