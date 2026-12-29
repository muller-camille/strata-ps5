# Linux 7.3.3 for the PS5

`make-kernel.sh` (PC, Docker) downloads Linux 7.3.3 and ps5-linux-patches `da36fbe` (`linux.patch`, `.config`,
`ps5_vcn.bin`), checks their SHA-256, applies them and `gfx1013-runlist-flush.patch`, and builds the kernel
(`build-kernel.sh` in `debian:trixie`) and the initrd (`build-initrd.sh` in `ubuntu:26.04`).
`install-kernel.sh` puts the result onto the SSD. Guide: [docs/03-linux-ssd.md](../../docs/03-linux-ssd.md).

`gfx1013-runlist-flush.patch`: an opt-in rebuild of the compute runlist after every KFD/SVM map and unmap on gfx1013
(module parameter `ps5_gfx1013_runlist_flush`: 0 off, 1 unmap, 2 map, 3 both; the SSD system sets 3). Written for
7.2.3 ([archive/docs/03-gpu-driver.md](../../archive/docs/03-gpu-driver.md)), applies to 7.3.3 with offsets.

`ps5-dmafence.patch`, `xhci-dma-bounce.patch`, `xhci-dma-bounce-skip.patch`: the low-memory DMA fence. Some low pages
the e820 map calls RAM silently drop device DMA writes (zero-filled files from the M.2). `ps5_dmafence=1008M@16M` on
the boot line fences 16 MiB-1 GiB at boot, `ps5-dmafence.service` proves the pages by NVMe and GPU DMA and gives the
good ones back (one console: 19840 bad pages, MemTotal 14421 → 15352 MiB against fencing the whole window), and USB DMA
is bounced above the window. Applied after the runlist patch. Details and measurements: [ps5-dmafence.md](ps5-dmafence.md).
