#!/bin/sh
# Runs ps5-dmafence-test once per boot (ps5-dmafence.service; installed as /usr/local/sbin/ps5-dmafence-run).
# /etc/default/ps5-dmafence may set:
#   PS5_DMAFENCE_USB_DEV          a USB disk for the USB stage, as /dev/disk/by-id/usb-...: on a controller
#                                 listed in xhci_pci.dma_bounce_skip, never the root disk's. Only read: it is
#                                 set read-only here first.
#   PS5_DMAFENCE_USB_OFFSET       a region of it holding data (few all-zero pages), in bytes
#   PS5_DMAFENCE_USB_LENGTH
#   PS5_DMAFENCE_RELEASE=--release  once the bad-page lists agree over several boots
# The NVMe stages read the M.2's first GiB (read-only) and write a scratch file on /data.
set -eu
PS5_DMAFENCE_USB_DEV= PS5_DMAFENCE_USB_OFFSET=0 PS5_DMAFENCE_USB_LENGTH=0 PS5_DMAFENCE_RELEASE=
if [ -r /etc/default/ps5-dmafence ]; then . /etc/default/ps5-dmafence; fi
fail() { echo "ps5-dmafence-run: $*: no test, nothing released" >&2; exit 1; }

SCRATCH=/data/.ps5-dmafence-scratch
mountpoint -q /data || fail "/data is not mounted"
if [ ! -f "$SCRATCH" ]; then fallocate -l 256M "$SCRATCH"; fi
set -- --nvme /dev/nvme0n1 --nvme-length 1073741824 --nvme-scratch "$SCRATCH"

# The xHCI controller (PCI name) a block device hangs off.
controller() { readlink -f "/sys/class/block/$1" | sed -n 's|.*/\([0-9a-f]*:[0-9a-f]*:[0-9a-f]*\.[0-9a-f]\)/usb[0-9]*/.*|\1|p'; }

wait_for() {
    i=0
    while [ ! -e "$1" ] && [ $i -lt "$2" ]; do sleep 1; i=$((i + 1)); done
    [ -e "$1" ]
}

if [ -n "$PS5_DMAFENCE_USB_DEV" ]; then
    root=$(lsblk -no PKNAME "$(findmnt -no SOURCE /)")
    root_ctl=$(controller "$root")
    skip=$(cat /sys/module/xhci_pci/parameters/dma_bounce_skip 2>/dev/null || true)
    case ",$skip," in *",$root_ctl,"*) fail "the root disk's controller $root_ctl is in xhci_pci.dma_bounce_skip" ;; esac
    # At a cold boot the PHILIPS stick once came up with a fallback identity (ffff:1201 "NAND USB2DISK",
    # no medium; 2026-12-15) and only a power cycle of its port brought it back. So: every occupied
    # port of the unbounced controllers (never the root disk's, checked above) powered off and on.
    if ! wait_for "$PS5_DMAFENCE_USB_DEV" 15; then
        for port in $(for c in $(echo "$skip" | tr , ' '); do ls -d /sys/bus/pci/devices/"$c"/usb*/*-0:1.0/usb*-port* 2>/dev/null; done); do
            [ -e "$port/device" ] || continue
            echo 1 > "$port/disable"
            sleep 3
            echo 0 > "$port/disable"
            echo "usb: $PS5_DMAFENCE_USB_DEV absent, power-cycled port $(basename "$port")"
        done
        wait_for "$PS5_DMAFENCE_USB_DEV" 20 || fail "$PS5_DMAFENCE_USB_DEV is not plugged in"
    fi
    usb=$(basename "$(readlink -f "$PS5_DMAFENCE_USB_DEV")")
    usb_ctl=$(controller "$usb")
    [ -n "$usb_ctl" ] || fail "$usb is on no xHCI controller"
    [ "$usb" != "$root" ] && [ "$usb_ctl" != "$root_ctl" ] || fail "$usb is on the root disk's controller $root_ctl"
    case ",$skip," in
        *",$usb_ctl,"*) ;;
        *) fail "$usb's controller $usb_ctl is bounced (not in xhci_pci.dma_bounce_skip=$skip): the test would prove nothing" ;;
    esac
    for d in "$PS5_DMAFENCE_USB_DEV" "$PS5_DMAFENCE_USB_DEV"-part*; do
        if [ -e "$d" ]; then blockdev --setro "$d"; fi
    done
    echo "usb: $usb on $usb_ctl (unbounced), read-only; root disk $root on $root_ctl"
    set -- "$@" --usb "$PS5_DMAFENCE_USB_DEV" --usb-offset "$PS5_DMAFENCE_USB_OFFSET" --usb-length "$PS5_DMAFENCE_USB_LENGTH"
fi
# shellcheck disable=SC2086 # PS5_DMAFENCE_RELEASE is empty or one word
exec /usr/local/sbin/ps5-dmafence-test "$@" $PS5_DMAFENCE_RELEASE
