# Porting the PS5 patch to Strata v0.2.35

Status (30 Dec 2026): built, measured and **in service on one console since 30 Dec 2026** with an IQ4_XS build of the 35B-A3B
model and a 360K window. `qwen4/ps5-qwen4-strata-v0235.patch` applies to Strata tag v0.2.35 (`1503ce9f3b2b`): the 17 Dec
patch (`ps5-qwen4-strata-v0229.patch`, `c009afd`) carried over, plus three PS5 changes made on this version, the
[slim build](#slim-build), the [hybrid RAM tier](#hybrid-ram-tier) and
[conversations kept on the SSD](#conversations-kept-on-the-ssd). Not done yet: the server
with the default IQ3_XXS model. `build-engine.sh` still builds v0.2.29 unless asked.

## What v0.2.35 changes for the console

The console runs `strata` built at `STRATA_GEOMETRY=q4_lite` (`strata --serve`), not the `strata-q4-lite` program that
0.2.34 removed from the packages; v0.2.35 still builds Qwen4 exactly this way. The "prompts up to 3x faster on AMD" of
0.2.33 / 0.2.34 compares the main engine with `strata-q4-lite`, so it says nothing about the console: what v0.2.35 gives
here had to be measured ([results](#measured-on-the-console-30-dec-2026)).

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

## Slim build

The first v0.2.35 build left 73-228 MiB less free RAM than v0.2.29, so the cache of M.2 experts stopped growing earlier
(432 read buffers instead of 511) and the engine read more. The GPU code had grown from 33.7 to 72.2 MiB, and ROCm keeps
every loaded code object twice in RAM. Most of the growth is kernels this GPU never launches: the interleaved MMVQ
family (~500 variants, 15 MiB) and the R9700 / Strix Halo variants of the grouped experts (~15 MiB).

`STRATA_PS5_SLIM` (a CMake option, ON by default, only acts on gfx1013-only builds) leaves them out:

| | before | slim |
| --- | ---: | ---: |
| engine binary | 91.3 MB | 57.1 MB |
| build time on the console | 70 min | 7.5 min |
| read buffers reached | 432 | 504 |

`exact-check.sh` gives the same three hashes with and without it.

## Hybrid RAM tier

`STRATA_PS5_KV_DEMOTE=1` with `STRATA_RAM_ADAPT=1` keeps the RAM tier on the experts the conversation uses. That helps a
long conversation, whose K/V has taken GPU cache slots, and costs a little in a short one. Two new switches (both off
by default) give each its own mode, inside the same conversation:

- `STRATA_PS5_RAM_FOLLOW_CELLS=N`: the two switches above act only while the K/V holds N cells or more. When the K/V is
  trimmed back under N, the RAM places go back to the profile's experts (1,146 places in 854 ms). The K/V grows in steps
  of 16,384 cells, so `32768` starts at about 16K tokens.
- `STRATA_PS5_RAM_ADAPT_MAX=N`: at most N experts move per verify window, the largest gain first.

Neither is meant to change a weight or the routing. What was checked: with the configuration in service and a
265K-token prompt, 1,024 of 1,024 blobs taken from the GPU cache were equal to the file's (`STRATA_PS5_KV_DEMOTE_CHECK=1`).
`exact-check.sh` says nothing about these switches: it passes with the two base switches set, but its engine counters are
then the same to the digit as without them, so its short prompts never use them.

So a longer comparison was made: one conversation of 1.7K, 35K and 102K tokens, then a new short chat, answers forced to the
same tokens, a hash of the whole logit vector at each of the 1,710 answer positions (`STRATA_LOGPOS_HASH=1`):

| against the run without following | experts moved | positions that differ |
| --- | ---: | ---: |
| the same run again | 0 | 0 |
| the configuration in service (from 32,768 cells, at most 6 moves) | 4,592 | 0 |
| always following, no cap | 15,248 | 0 |

`LM_FORCE` was on in all four runs, so this says nothing about that switch.

## Conversations kept on the SSD

The console has room for one conversation in the GPU's memory. When another one takes its place, going back to the first means
reading it again from the start: 154 s at 112K tokens. Strata v0.2.35 can keep conversations (`--conversation-cache-mib`,
`--conversation-spill-dir`), but it copies each one to RAM first. On this console that is not safe: with a 116K-token
conversation kept, reading a 160K-token prompt left 121 MiB free and the test's memory guard stopped the engine.

`STRATA_SPILL_DIRECT=1` (off by default) keeps them on the SSD only. The K/V goes from the GPU to the file in 16 MiB blocks and
comes back the same way. RAM holds one block and one copy of the running state (about 66 MB). The RAM pools upstream reserves
for its cache are not made: they took 1.3 GiB from the experts and slowed the answers by 8-15%.

```
"env":  "STRATA_SPILL_DIRECT": "1"
"args": "--conversation-cache-mib", "4096", "--conversation-cache-min-free-mib", "200",
        "--conversation-spill-dir", "/data/build/q4/conversation-cache", "--conversation-spill-mib", "20480",
        "--conversation-spill-persist"
```

- `--conversation-cache-mib` only has to be above 0 here: nothing is kept in RAM.
- `--conversation-spill-persist` keeps the conversations across restarts. With `STRATA_SPILL_DIRECT` the one in progress is saved
  too when the engine stops normally. After a crash, what was not yet written is read again.
- One GPU, no batch slots, no shared K/V. Conversations under 1,024 tokens are not kept.
- A damaged file is refused (checksum) and the prompt is read from the start.
- `STRATA_SPILL_VERIFY=1` (tests) compares each restored conversation with its file.

**Privacy: the files hold the conversations, not encrypted.** Deleting a chat in the client does not delete its file: it stays
until the size limit pushes out the oldest ones. Make the folder yourself, for the server's account only (`mkdir`, then
`chmod 700`). The patch also makes upstream's index files (`*.meta`, which hold the token ids) private, as the session files
already were.

Measured with made-up text (IQ4_XS, whole request with a short answer, another conversation in between):

| conversation | read again | from the SSD | file written in | file read in |
| ---: | ---: | ---: | ---: | ---: |
| 112,469 tokens | 154 s | 2.6 s | 0.6 s | 0.7 s |
| 241,216 tokens | 355 s | 3.8 s | 1.1 s | 1.2 s |

"Read again" is the time of the conversation's first full read. Speed without a switch, two runs each of two prompts, the
engine without the cache against this one with it:

| | without | with |
| --- | ---: | ---: |
| reading 11,619 tokens (tokens/s) | 667 / 665 | 666 / 669 |
| reading 12,199 tokens | 693 / 686 | 681 / 681 |
| answers, first prompt | 42.8 / 43.0 | 42.6 / 42.4 |
| answers, second prompt | 46.7 / 46.5 | 46.7 / 46.5 |

Checks:

- [x] whole restores of 10K-13K tokens and a prefix of 19.5K: 0 bytes differ, apart from the spare index rows that a restore
      rebuilds. On an earlier build that did not tell those rows apart, 248K tokens were identical and 159K differed in 4,872
      bytes of 2.4 GB; these long comparisons were not run again
- [x] one byte changed in a file: refused, the prompt read again, the right answer
- [x] a restart, for a conversation written before the stop and for the one in progress
- [x] on the console, the session and index files are created private (0600)
- [x] conversations with pictures: 8 of 8 answers right
- [x] lowest `MemAvailable` with the 241K conversation: 1,361 MiB
- [x] the engine's unit tests for the files and the SSD tier, also with the address and undefined-behaviour sanitizers
- [ ] a long run with many conversations; the size limit reached on the console

At 241K tokens the model swapped two codes hidden in the text. The engine without the cache gives the same two wrong answers.
An answer after a restore can be worded differently from one given without the switch. The engine without the change does the same
(see [the same prompt after other prompts](#the-same-prompt-after-other-prompts)).

Each switch writes the conversation left behind: about 14-23 MB per 1,000 tokens, 3.4 GB at 241K.

## Configuration in service

The switches of `config/q4-default.json` without `STRATA_UNBUFFERED_LOAD`, plus those below (`STRATA_PS5_LM_IMAGE` only since
the measurements [with a picture](#prompts-with-a-picture)). The
arguments differ for the larger model and window: `--expert-cache 2000`, `--resident-budget-gib 2.6`, `--max-context 368640`,
`--prompt-cache 4`, no `--ple-row-cache`.

```
"STRATA_PREFILL_LM_FORCE": "1",
"STRATA_PS5_KV_DEMOTE": "1",
"STRATA_RAM_ADAPT": "1",
"STRATA_PS5_RAM_ADAPT_MAX": "6",
"STRATA_PS5_RAM_FOLLOW_CELLS": "32768",
"STRATA_PS5_STAGE_KEEP_MIB": "1300",
"STRATA_PS5_STAGE_LOW_MIB": "1100",
"STRATA_PS5_RAM_RESTORE_MIB": "1300",
"STRATA_CACHE_MESSAGE_BOUNDARY": "1"
```

`STRATA_PREFILL_LM_FORCE` is upstream's switch: short prompts take the layer-by-layer path that long ones already take. Its
results are **not** bit-identical to the short path's (rounding order).

Since the evening of 30 Dec 2026 the service also [keeps conversations on the SSD](#conversations-kept-on-the-ssd). Its engine
is built from this patch, private index files included.

## Measured on the console (30 Dec 2026)

IQ4_XS model, 2.23 GHz, mostly single runs. The server ran on a second port with the service stopped.

**The v0.2.29 engine compared here is a build of 15 Dec, before the 17 Dec patch: it has no `STRATA_PS5_PATTN` or
`STRATA_PS5_GEMM_TAIL`, and ran without `STRATA_SCORES_THREAD`.** The v0.2.35 runs below use all three. The faster reading of
long prompts probably comes mostly from them, and v0.2.29 with the current patch has them too. That pair was not measured.

A 160K-token conversation, three answers of 450 tokens:

| | prompt read | answers, tokens/s |
| --- | ---: | --- |
| v0.2.29 (15 Dec build) | 531 tokens/s | 28.1 / 24.9 / 25.9 |
| v0.2.35 | 702 tokens/s | 28.5 / 25.0 / 25.2 |
| v0.2.35, demote + adapt (no threshold or cap) | 699 tokens/s | 34.3 / 30.2 / 31.5 |

Short chats (warm medians, code / prose): 41.7 / 41.1 with v0.2.29, 40.6 / 42.3 with v0.2.35 slim and the same switches,
40.3 / 37.2 with demote + adapt always on, 43.1 / 43.3 with the configuration in service.

RAM tier modes, two answers per length, tokens/s:

| | 33K | 66K | 103K |
| --- | --- | --- | --- |
| no following | 41.4 / 38.5 | 33.8 / 33.1 | 30.0 / 30.8 |
| always following | 38.7 / 38.4 | 36.5 / 37.3 | 33.0 / 37.9 |
| from 65,536 cells | 41.7 / 39.1 | 34.8 / 36.0 | 34.0 / 36.4 |
| always, at most 6 moves | 42.3 / 42.7 | 37.2 / 45.5 | 36.7 / 43.9 |

The last row did not repeat: with the threshold at 32,768 cells, caps of 3, 6 and 12 all gave about 40 tokens/s at 33K and
33-39 at 100K. The gain is from following long conversations, not from the cap. At 33K it brings nothing.

Small messages added to a ~42K conversation, seconds to read them (12 of 12 hidden codes found in both modes):

| tokens read | without `LM_FORCE` | with |
| ---: | ---: | ---: |
| 41 | 0.95 | 0.92-0.96 |
| 173-452 | 2.2-3.2 | 2.5-3.1 |
| 1,035 | 4.8 | 3.3 |
| 1,632 | 7.8 | 4.0 |
| 2,904 | 13.7 | 5.7 |

Keeping 1,300 MiB free instead of 1,500, or a smaller n-gram row cache, made no measurable difference.

The configuration in service, checked before the switch and just after it:

- [x] the build (gfx1013, ROCm 7.2.4)
- [x] `exact-check.sh` (IQ3_XXS, short prompts): all three outputs match v0.2.29's references. It covers neither the hybrid
      RAM tier nor `LM_FORCE`
- [x] a 265,544-token prompt: both hidden facts found, read at 683 tokens/s, then answers at 19-28 tokens/s
- [x] thinking, a tool call and its result, streaming, a picture, through the API
- [x] lowest `MemAvailable` in the runs before the switch: 1,207 MiB
- [x] `tests/soak.py` on the live server: 62 steps in 62 minutes, 0 failed, the engine never restarted, lowest `MemAvailable`
      1,035 MiB, longest gap inside an answer 0.3 s; it includes a 249,508-token needle and 12 steps with a picture
- [x] a bit-for-bit comparison of long answers with and without the hybrid RAM tier: [no difference](#hybrid-ram-tier)
- [ ] `tests/validate.sh` as a whole
- [ ] the server with the default IQ3_XXS model and its configuration

After a picture, answers run at 30-35 tokens/s until the reader stops (120 s without a picture) and its RAM returns to the
experts. The reader's settings are the ones used with v0.2.29.

### Prompts with a picture

Without `STRATA_PS5_LM_IMAGE=1` a conversation that holds a picture is read chunk by chunk, about three times slower:

| read | without | with |
| --- | ---: | ---: |
| 12,592 tokens, a picture first | 57 s | 19 s |
| 12,775 tokens, the follow-up (read again in full) | 58 s | 19 s |
| 12,990 tokens, no picture | 19 s | 19 s |
| 99,930 tokens, a picture first | not measured | 142 s |

All answers were right in both modes (8 of 8 without, 9 of 9 with: the number in the picture, a hidden word). The switch is not
bit-identical: over 690 forced positions the first choice was the same at 97.2%, the mean change of the token's log-probability
0.029. Each mode repeats itself exactly.

### The same prompt after other prompts

A new 36-token prompt gets slightly different logits depending on what the engine read before it: the log-probability of its
first token was between -0.007 and -0.052 in seven tries, the answer the same. The cause is the engine's own exchange of experts
between the GPU cache and the RAM (the CPU and GPU kernels round differently), which upstream documents in `generate.cpp`: with
`--adapt-every 100000 --adapt-swaps 0` all seven tries of a second series were bit-equal. The hybrid RAM tier,
`STRATA_VERIFY_DEVICE_PLAN` and `STRATA_PLE_FENCE` changed nothing in it. The same series of requests repeats itself exactly.

## Building and testing it beside the running setup

Nothing below replaces the v0.2.29 source, build or config.

1. Source (the console has no internet): on a PC, `git clone --depth 1 --branch v0.2.35 https://github.com/Niko1221/Strata.git`,
   then `git -C Strata archive HEAD | ssh ps5@CONSOLE 'mkdir -p /data/build/q4/Strata-v0235 && tar -x -C /data/build/q4/Strata-v0235'`;
   on the console `cd /data/build/q4/Strata-v0235 && git init -q && git add -A && git commit -qm v0.2.35` (so the script can
   check and apply the patch).
2. Stop the server (the build needs the RAM): `sudo systemctl stop qwen4` (and the watchdog timer, if installed).
3. `STRATA_VERSION=0.2.35 JOBS=10 ~/strata-ps5/qwen4/scripts/build-engine.sh` → `/data/build/q4/build-engine-v0235-gfx1013/strata` (about 8 minutes).
4. A copy of the config with `"exe"` pointing at the new binary, started with the new tree's server:
   `Q4_SRC=/data/build/q4/Strata-v0235 q4serve.sh start <the copy> --lan-open` (`--lan-open`: reachable from the LAN, as the service).
5. Tests ([docs/08-tests.md](../../docs/08-tests.md)): `tests/validate.sh`, `tests/exact/exact-check.sh` (the exact
   references are v0.2.29's: upstream changes can move bits, so a difference is a finding to explain, not a failure by
   itself), the 250K needle, `bench.py` against the v0.2.29 numbers, `tests/soak.py`.
6. Back: `q4serve.sh stop`, `sudo systemctl start qwen4` (the v0.2.29 setup, unchanged).
