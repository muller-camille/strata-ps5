# The southbridge's 512 MiB of DDR4: readable by the GPU, too slow to use

The PS5's southbridge (Salina) has its own DDR4. Linux sees it as a 512 MiB window: BAR 2 of the PCI function
`104d:90ec` (`40:00.1`), which the `tpcie` driver leaves alone. The question was whether it can hold a part of the model
or of the conversation, to free the shared 16 GB.

A small kernel module (not in this repository) exported the window as dma-bufs, and the GPU's copy engine (SDMA) copied
from it into ordinary RAM. The window was mapped without write permission: **nothing was ever written to it.** One
console, kernel 7.3.8, 30 Dec 2026, the model server stopped:

| Reading | Speed |
| --- | ---: |
| the window by the CPU, plain reads | 0.01 GB/s |
| the window by the CPU, 8 threads, streaming loads | 0.16 GB/s |
| the window by the GPU (SDMA), 64 MiB | **0.64 GB/s** |
| the window by two GPU copies at once, together | ~0.65 GB/s |
| the M.2 (`O_DIRECT`, 4 MiB blocks) | **4.8 GB/s** |

- **It works.** Three pieces of 1 MiB with real contents were identical to what the CPU reads. No GPU hang, no kernel error.
- **The path to the memory is the limit**, not the copy engine: two copies at once share the same speed.
- **It cannot help.** The engine already streams experts from the M.2, 7 times faster. A tier in this memory would be a
  step back, and it would need writes.
- **The contents are not ours.** About a quarter of the 131,072 pages held something other than the fill value, and none
  changed in three looks over some 15 seconds. Whether the southbridge's firmware (USB, network) needs any of it is not
  known, which is the other reason not to write there.
