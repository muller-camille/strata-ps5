# ps5_dmafence: low memory under PS5 Linux, fenced until devices prove it

On a PS5 (firmware 13.60, ps5-linux loader v2.5, kernels 7.3.3 and 7.3.8 of this setup), some pages that the
loader's e820 map calls System RAM refuse device DMA: the write is dropped, a correctable machine
check is logged (MCA status `dc2030000002085b`, banks 31-38, 256-byte slices of the 4 KiB page), and
the transfer completes without its data. The M.2's reads into such page-cache pages produced
zero-filled files and `Buffer I/O error`s under a heavy compile (2026-12-14, 189 pages between 150
and 280 MiB). The same refusal was described for a USB controller in
[ps5-linux-dma-bounce-fix](https://github.com/muftiomar/ps5-linux-dma-bounce-fix).

`memmap=1008M$16M` on the boot line would keep Linux off 16 MiB-1 GiB entirely, costing about 1 GB of
the console's RAM. `ps5_dmafence=1008M@16M` (in [`../ssd-os/cmdline.txt`](../ssd-os/cmdline.txt))
fences the same window at boot, and a boot test gives back the pages devices prove:

| File | What |
| --- | --- |
| [`ps5-dmafence.patch`](ps5-dmafence.patch) | the kernel patch: `mm/ps5_dmafence.c`, `include/linux/ps5_dmafence.h`, the hook after `e820__memblock_setup()` in `arch/x86/kernel/setup.c`, `mm/Makefile`. `ps5_dmafence=SIZE@START` reserves the window's free memblock ranges right after the e820 map is loaded (never the kernel or initrd); `/dev/ps5_dmafence` maps fenced pages for tests; `/sys/kernel/ps5_dmafence/{window,ranges,status,bad,release}` |
| [`xhci-dma-bounce.patch`](xhci-dma-bounce.patch) | [muftiomar's patch](https://github.com/muftiomar/ps5-linux-dma-bounce-fix): every xHCI controller's streaming DMA bounced through the swiotlb buffer (above the window), so no USB transfer lands in an unproven page; `xhci_pci.force_dma_bounce`, default on |
| [`xhci-dma-bounce-skip.patch`](xhci-dma-bounce-skip.patch) | `xhci_pci.dma_bounce_skip=PCI names`: controllers left unbounced, for the USB stage only; never the root disk's |
| [`ps5-dmafence-test.hip`](../ssd-os/overlay/usr/local/src/ps5-dmafence/ps5-dmafence-test.hip) | the boot test, in stages, the window filled with poison before each: `nvme` writes every fenced page (`O_DIRECT` reads of the M.2's first GiB, read-only); then, on the pages no stage has found bad yet, `nvme-read` reads them (`O_DIRECT` writes into a scratch file on `/data`, read back; a refused read fails with EIO), `gpu` reads then writes them (`hipHostRegister`), and `usb` writes them (`O_DIRECT` reads of a second USB disk, read-only); a page that differs anywhere is bad; machine checks logged meanwhile mark their pages bad; `--release` frees the rest. Built by `configure.sh` into `/usr/local/sbin/ps5-dmafence-test` |
| [`ps5-dmafence-run`](../ssd-os/overlay/usr/local/sbin/ps5-dmafence-run) | builds the test's arguments from `/etc/default/ps5-dmafence`; runs the USB stage only for a disk on a controller listed in `xhci_pci.dma_bounce_skip` and not the root disk's, set read-only first |
| [`ps5-dmafence.service`](../ssd-os/overlay/etc/systemd/system/ps5-dmafence.service) | runs it once per boot, after `/data` is mounted and before the server starts |
| [`/etc/default/ps5-dmafence`](../ssd-os/overlay/etc/default/ps5-dmafence) | `PS5_DMAFENCE_RELEASE=--release` (on here): free the pages every stage passed; the optional USB stage's disk |

`make-kernel.sh` applies the three patches after `gfx1013-runlist-flush.patch`; `configure.sh` installs
the service and its settings and builds the test when it installs ROCm (`ROCM=1`, the default).

Fail-safe: no test, a test that cannot run, an error, or a machine check outside the window
releases nothing, and the window stays fenced as `memmap=` would keep it.

On a running system: `cat /sys/kernel/ps5_dmafence/status` (after the release, for example
`fenced 19840 bad 19840 released 238204 untracked 0`), `journalctl -b -u ps5-dmafence`,
`grep MemTotal /proc/meminfo`.

To build the test by hand on the console: `/opt/rocm/bin/hipcc -O2 --offload-arch=gfx1013 -o
/usr/local/sbin/ps5-dmafence-test /usr/local/src/ps5-dmafence/ps5-dmafence-test.hip`.

### USB

A refused DMA write hangs the xHCI controller. Validation boot 1 (2026-12-15) ran the USB stage on
the root disk's own controller and the console never finished booting. Since then the USB stage
needs a second disk on the other controller. On that console the rear USB-A ports are on
`0000:20:00.4` (the root disk), the front ports on `0000:20:00.5`, and `0000:40:00.6` (Salina) carries
the wireless module. For the USB stage, add `xhci_pci.dma_bounce_skip=0000:20:00.5` to the boot line,
and name the disk (by-id), an offset and a length of a region holding data in `/etc/default/ps5-dmafence`.
The disk is only read. Without the USB stage the xHCI controllers stay bounced (no USB DMA into the
window at all), so the stage is a check, not a requirement.

## Validation, before trusting it on another console

1. Comment out `PS5_DMAFENCE_RELEASE` in `/etc/default/ps5-dmafence` and boot: the service only
   measures, Linux sees the same memory as with `memmap=`, the status shows the window fenced.
2. Over several boots, compare the bad-page lists (`journalctl -b -u ps5-dmafence`): does the test find
   pages in 150-320 MiB, and are they the same each boot? Does any later stage (NVMe reads, the
   GPU, USB) find a page the NVMe's writes passed?
3. Enable release, then repeat a heavy compile (the engine build) watching machine checks
   (`journalctl -k | grep -c "Hardware Error"`) and zero-filled objects.

## Results (one console, 2026-12-15)

Validation boot 2 (kernel with the fence, the USB bounce and the skip option), two runs 4
minutes apart, both measure-only:

| Stage | Pages | Bad |
| --- | --- | --- |
| nvme (device writes) | 258044 | 19840, both runs: `b7a0000-c45ffff` (3264), `ecf0000-ecfffff` (16), `f5e0000-1167ffff` (8352), `11800000-1380ffff` (8208), i.e. 183-312 MiB |
| nvme-read (device reads) | 238204 | 0 (first run, before the stages skipped known pages: EIO on the first refused page) |
| gpu (reads, writes) | 238204 | 0, 0 |
| usb (device writes, front port, unbounced) | 238204 | 0 |

A third run with `--release` (release on since) found the same set and freed the rest:
`fenced 19840 bad 19840 released 238204`, RAM (MemTotal) 14421 → 15352 MiB. Every boot
looked at since finds 19840 pages in the same four blocks (3264, 16, 8352 and 8208 pages), but **not at the same
address**: the group moves from boot to boot, so a fixed `memmap=` list of bad pages would not work.

| Boot | Kernel | First and last bad page |
| --- | --- | --- |
| 2026-12-15 | 7.3.3 | `b7a0000` - `1380ffff` (183-312 MiB) |
| 2026-12-29 | 7.3.3 | `1f770000` - `2780ffff` (503-632 MiB) |
| 2026-12-30 | 7.3.8 | `c6c0000` - `1480ffff` (198-328 MiB) |

Stress after the release, same boot: no machine check and no I/O or ext4 error in any of it, and none
on a released page since.

- The engine build into a fresh directory, the server stopped (-j10, 9 min): exit 0; on disk, after
  dropping the page cache, the 74 host objects byte-identical to the server's build, and the 70 HIP
  objects different only in their `__hip_cuid_*` IDs, which depend on the build directory. But it
  used under 2.5 GB, so only ~1400 released pages ever held its data: a weak test of them.
- With the server up (it holds most of the RAM, so the kernel uses the low pages): 88% of the
  released pages already held data (mostly the model files) and up to 90% during 6 GiB of random files
  written, synced, the page cache dropped, and read back. All checksums matched, from the M.2 and from
  the page cache. The server answers correctly at 76 tok/s with its data in those pages.
- The 250K needle test ([docs/08-tests.md](../../docs/08-tests.md) 8.2) with the released memory: the
  needle found, prompt reading 514.5 tok/s, time to first token 506 s, lowest MemAvailable 917 MiB.
  With `memmap=1008M$16M` the console had 931 MiB less: that run would have bottomed out near zero.
  The release is what makes the 256K context usable with the window fenced. Later the same console ran a
  360K context (367,207-token prompt) with the lowest MemAvailable at 1.1 GiB.

The refusal is by address, not by device: every page the NVMe's writes passed also passed reads and
the GPU and USB. Machine checks named only 14 (run 1) and 52 (run 2) of the 19840 pages, all inside
the set; some were logged a minute after the stage that caused them (the kernel's 300 s poll), so the
data comparison is the test, the machine-check count only a backstop.

Open risks: pages a device refuses only later than the boot test (a page that turns bad while the
console runs is not caught); anything allocated from memblock before the hook; another console's bad
pages may lie elsewhere in the window (the test finds them wherever they are inside it, but not outside it).
