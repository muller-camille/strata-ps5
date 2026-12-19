# Porting the PS5 patch to Strata v0.2.35

Status (19 Dec 2026): `qwen4/ps5-qwen4-strata-v0235.patch` applies to Strata tag v0.2.35 (`1503ce9f3b2b`). It is the
17 Dec patch (`ps5-qwen4-strata-v0229.patch`, `c009afd`) carried over. **Not compiled or run on the console yet.** The
console keeps running v0.2.29 until the steps below pass.

## What v0.2.35 changes for the console

The console runs `strata` built at `STRATA_GEOMETRY=q4_lite` (`strata --serve`), not the `strata-q4-lite` program that
0.2.34 removed from the packages; v0.2.35 still builds Qwen4 exactly this way. The "prompts up to 3x faster on AMD" of
0.2.33 / 0.2.34 compares the main engine with `strata-q4-lite`, so it says nothing about the console: what v0.2.35 gives
here has to be measured.

## How the patch was carried over

169 of the 200 hunks applied as they were (32 of 44 files whole). The other 31, by file:

| File | Hunks | What was done |
| --- | --- | --- |
| `terminal/strata_control/qwen4_family.py` | 1 | dropped: v0.2.35 removed `STRATA_SERVE_FLAGS`, the flag table of the standalone `strata-q4-lite` start; the console never took that route |
| `terminal/serve/server.py` | 1 | a picture already cached does not start the elastic encoder; the reader may stop after reading (placed after v0.2.35's new `retain_cache` block) |
| `engine/src/core/verify.cpp` | 1 | the verify window's embedding rows staged (`STRATA_PS5_EMBED_STAGED`) |
| `engine/src/kernels/cuda/qsa_prompt_attn.cu` | 1 | the WMMA batch path refuses the q5_1 K/V (`pools.q5`) |
| `engine/src/core/mtp.cpp` | 2 | staged rows: `record_front` became a per-stream lambda (gather there); the round's slot switch moved into the new `record_round_body` |
| `engine/src/kernels/cuda/qsa_decode_attn.cu` | 2 | `kv_q5.hpp`; the slot batch refuses q5_1 |
| `engine/src/prefill/gemm.cu` | 1 | `ps5_expert_batch`, `ps5_gemm16_grouped`; the PS5 GEMM first in `Gemm::f16` (before v0.2.35's R9700 path), as tested |
| `engine/src/prefill/prefill.cpp` | 2 | `lm_release` frees the batched experts' matrices; the PS5 prompt attention (pattn) in `lm_run` |
| `engine/src/core/expert_source.cpp` | 2 | `STRATA_PS5_STAGE_PCIE` and `STRATA_PS5_RAM_EARLY` in the dispatch: v0.2.35 split the Foresight case into its own branch, so they sit in the branch without Foresight (the stage path needs `d.fs == nullptr` anyway); `pinned` became `pcie_pinned` there (the same for the file source) |
| `engine/src/kernels/cuda/qsa_select.cu` | 3 | the gfx1013 decode scorer and its two call sites; upstream's `block_scores_multi_body`, whose bits it reproduces, is unchanged since v0.2.29 |
| `engine/src/core/layer.cpp` | 7 | the elastic K/V (below) |
| `engine/src/program/generate.cpp` | 8 | the Linux stall stacks include, `STRATA_PS5_STAGE_CAP`, `STRATA_PS5_KV_DEMOTE` / RAM follow, the request's quiet point, `STRATA_PS5_KVG_STRESS` |

`layer.cpp`: v0.2.35 rewrote the elastic K/V's growth for AMD (every array mapped before the first write: an R9700
faulted otherwise) and added a multi-slot mode that keeps the indexer keys in the range, as the PS5 patch did. The PS5
parts are merged into that code, not over it: the keys' extra slots past the K/V (`STRATA_PS5_POOLED_ELASTIC`), the
eviction check between the maps and the first write (`STRATA_PS5_MAP_GUARD`), and a K/V grow mapping every pool before it
clears any. Builds without HIP keep upstream's code.

## Differences to watch on the console

- **New K/V chunks: only the scale arrays are zeroed.** v0.2.35 does this on every Linux HIP q4_lite build
  (`STRATA_Q4_OPT`; RX 7900 XT: 0 faults in 30 starts against 4); the v0.2.29 console zeroed every new chunk. The PS5
  keys' array is still zeroed (its rows per slot are fewer than the K/V's).
- `STRATA_Q4_OPT`'s run-time paths stay off on gfx1013 (they need `STRATA_RDNA23=1`); `STRATA_Q4_OPT=0` turns off the rest.
- The build passes `-DSTRATA_Q4S=OFF` (the `.strata` expert route needs zstd; the console runs GGUF).
- `STRATA_PS5_KV_DEMOTE` (off by default) stays off when a layer's experts differ in size (only with Q4S).

## Building and testing it beside the running setup

Nothing below replaces the v0.2.29 source, build or config.

1. Source (the console has no internet): on a PC, `git clone --depth 1 --branch v0.2.35 https://github.com/Niko1221/Strata.git`,
   then `git -C Strata archive HEAD | ssh ps5@CONSOLE 'mkdir -p /data/build/q4/Strata-v0235 && tar -x -C /data/build/q4/Strata-v0235'`;
   on the console `cd /data/build/q4/Strata-v0235 && git init -q && git add -A && git commit -qm v0.2.35` (so the script can
   check and apply the patch).
2. Stop the server (the build needs the RAM): `sudo systemctl stop qwen4` (and the watchdog timer, if installed).
3. `STRATA_VERSION=0.2.35 JOBS=10 ~/strata-ps5/qwen4/scripts/build-engine.sh` → `/data/build/q4/build-engine-v0235-gfx1013/strata`.
4. A copy of the config with `"exe"` pointing at the new binary, started with the new tree's server:
   `Q4_SRC=/data/build/q4/Strata-v0235 q4serve.sh start <the copy> --lan-open` (`--lan-open`: reachable from the LAN, as the service).
5. Tests ([docs/08-tests.md](../../docs/08-tests.md)): `tests/validate.sh`, `tests/exact/exact-check.sh` (the exact
   references are v0.2.29's: upstream changes can move bits, so a difference is a finding to explain, not a failure by
   itself), the 250K needle, `bench.py` against the v0.2.29 numbers, `tests/soak.py`.
6. Back: `q4serve.sh stop`, `sudo systemctl start qwen4` (the v0.2.29 setup, unchanged).
