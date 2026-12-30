# Linux 7.3.8 for the PS5

`make-kernel.sh` (PC, Docker) downloads Linux 7.3.8 and ps5-linux-patches `db267132` (`linux.patch`, `.config`,
`ps5_vcn.bin`), checks their SHA-256, applies them and this folder's four patches, and builds the kernel
(`build-kernel.sh` in `debian:trixie`) and the initrd (`build-initrd.sh` in `ubuntu:26.04`).
`install-kernel.sh` puts the result onto the SSD and keeps the kernel it replaces beside it.
Guide: [docs/03-linux-ssd.md](../../docs/03-linux-ssd.md).

`gfx1013-runlist-flush.patch`: an opt-in rebuild of the compute runlist after every KFD/SVM map and unmap on gfx1013
(module parameter `ps5_gfx1013_runlist_flush`: 0 off, 1 unmap, 2 map, 3 both; the SSD system sets 3). Written for
7.2.3 ([archive/docs/03-gpu-driver.md](../../archive/docs/03-gpu-driver.md)), applies to 7.3.8 with offsets.

`ps5-dmafence.patch`, `xhci-dma-bounce.patch`, `xhci-dma-bounce-skip.patch`: the low-memory DMA fence. Some low pages
the e820 map calls RAM silently drop device DMA writes (zero-filled files from the M.2). `ps5_dmafence=1008M@16M` on
the boot line fences 16 MiB-1 GiB at boot, `ps5-dmafence.service` proves the pages by NVMe and GPU DMA and gives the
good ones back (one console: 19840 bad pages, MemTotal 14421 → 15352 MiB against fencing the whole window), and USB DMA
is bounced above the window. Applied after the runlist patch, with offsets only. Details and measurements:
[ps5-dmafence.md](ps5-dmafence.md).

[southbridge-ddr4.md](southbridge-ddr4.md): can the console's extra 512 MiB of DDR4 help the model? Measured: no.

## 7.3.8 against 7.3.3

ps5-linux-patches went from `da36fbe` (9 Dec 2026) to `db267132` (30 Dec 2026). What it brings to this setup:

| Upstream change | Here |
| --- | --- |
| GPU clock gating, power sensors ([#110](https://github.com/ps5-linux/ps5-linux-patches/pull/110)) | on by default. The hwmon device `ps5_power` gives the CPU and GPU rails in µW (`power1_input` = `Pcpu`, `power2_input` = `Pgfx`): about 2-4 W together at idle with the model loaded, up to about 120 W while it reads a prompt. 7.3.3 had no sensor, so upstream's savings (68 % at idle, 23 % under load) could not be checked |
| kexec handover off by default ([#107](https://github.com/ps5-linux/ps5-linux-patches/pull/107)) | 7.3.3 set aside 1428 MiB at boot for it, which Linux could use for programs and files but not for the GPU's buffers. To get the same on 7.3.3: `kho=off` on the boot line |
| graphics core reset after a hang (`56904f01`) | **not tested**: after a GPU fault, still power off and on ([docs/10](../../docs/10-troubleshooting.md)) |
| kexec into Linux without the loader ([#109](https://github.com/ps5-linux/ps5-linux-patches/pull/109)), experimental S3 suspend ([#95](https://github.com/ps5-linux/ps5-linux-patches/pull/95)) | **not tested**, not used |
| black screen after a mode change fixed ([#105](https://github.com/ps5-linux/ps5-linux-patches/pull/105)) | not tested on its own |

One console, 30 Dec 2026, the same server, model and settings before and after; two prompts of about 12K tokens with
200-token answers. The new kernel ran with `vram.txt` at 64 MiB
([why](../../docs/03-linux-ssd.md#the-dedicated-gpu-memory-vramtxt)), the old one at 512:

| | 7.3.3 | 7.3.8 |
| --- | ---: | ---: |
| Prompt reading (tok/s) | 666.6, 675.2 | 664.5, 686.4 |
| Answer (tok/s) | 42.0, 46.8 | 42.8, 46.7 |
| MemTotal | 15352 MiB | 15791 MiB |
| Main chip after the test | 68 °C | 61 °C |

The speed is the same. The temperature is not a fair comparison: the 7.3.8 console had been on for a few minutes only.
