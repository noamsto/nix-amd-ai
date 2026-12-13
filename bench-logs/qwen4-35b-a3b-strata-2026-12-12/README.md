# Qwen4-35B-A3B on Strata v0.2.29 against llama.cpp Vulkan on halo (#390), with the `.strata` pack path (#392)

Four arms on one host: #390's GGUF arm on Strata's Qwen4 engine (A1), llama.cpp Vulkan (A2), the cited Flash-Next column
(A3), and — added by #392 — the `.strata` pack build on Strata's own `strata-q4-lite` program (A4), plus five A2-depth rows
that answer what context size a Qwen4 entry should use on this card.

Every number is from **halo (Ryzen AI MAX+ 395, Radeon 8060S / gfx1151, 40 CU integrated, 123 GiB RAM, 104 GiB GTT limit,
kernel 7.3.8)**, measured **2026-12-12** (except the cited A3 column, which is the 2026-11-16 run on kernel 7.3.4) with the
#249 harness (`run.sh` memory gate, `probe.py`) and the corpus
of the [2026-10-06 Strata run](../qwen38-flash-next-strata-2026-10-06/README.md) (rev `4166bc4`; every row records the same
corpus intake, `corpus_sha256` a2a36e7f… for the A1–A4 rows; the A2-depth rows build a deeper cache from the same rev, see
their section). Nothing here transfers to gfx1150. lemond's resident model (Qwen3.8-Flash-Next) was unloaded for each
session and restored after it; each row went through `run.sh`'s fit check, load gate and signal file. One run per row: no row
was repeated, so a difference of a few percent is not claimed.

Model, the GGUF arms (A1, A2): **unsloth `Qwen4-35B-A3B-GGUF`**, snapshot `3260a77d6f04ad2a5b227b1915b6a1d148140fad`, quant
**`UD-Q4_K_XL`** (shard 1 24.7 GB + shard 2 11.5 GB, of which the PLE/ngram table ~11.5 GB is mapped separately). The snapshot
also carries `mmproj-F16.gguf`; no vision row was run.

Model, the `.strata` arm (A4): **`strata-engine/Qwen4-35B-A3B-Strata`** (public Hugging Face, `resolve/main`), pack
**`Qwen4-35B-A3B-Ultra.strata`** (28,078,309,376 B, sha256 `63c6473c…2bb2205438`), its lookup table
`Qwen4-35B-A3B-PLE-Q4.gguf` (11,520,226,288 B, sha256 `2d98fe1c…1cda2c60`) and the drafter
`Qwen4-35B-A3B-MTP-ptq-e45bb9529f2e.strata` (375,226,368 B, sha256 `33251c4b…5f6e9114a4632248`) — the three files
`strata_control/qwen4_family.FILES` pins, downloaded and checked against those bytes and hashes before the session. **Ultra is
not the same quantization as `UD-Q4_K_XL`**: the pack's own model card puts it at 6.21 average bits per expert weight (16 in
the BF16 original) and says the packs were made with quantization-aware training, so A4 against A2 compares two serving
paths on two different-quality packs, which is what the serving decision needs, not an engine-only comparison.

## Verdict

**llama.cpp b13171 Vulkan is the fastest of the engines measured for Qwen4-35B-A3B on gfx1151 — Halogen and Gufo are
desk-checked only and publish higher figures (see the end of this page) — and Strata should not become its serving path on this
card.** Strata's `.strata` pack path (A4, the path upstream's Strix Halo gains were measured on) is the faster of the
two Strata arms and closes about 40 % / 44 % of the absolute prefill gap to llama.cpp at 4K / 32K (the ratio gap closes
58 %) — 761.6 / 738.2 t/s against the GGUF arm's 522.2 / 478.4, +46 % / +54 % — and it takes decode from 45.8 to 54.4 t/s at
32K depth (+19 %). It still trails llama.cpp Vulkan by
1.5× / 1.4× on prefill and 1.36× on 32K decode (54.4 against 74.2), and its agent replay is 315.0 s normalized against 73.7 s:
4.3×, and worse than the GGUF arm's 128.8 s, because this engine reused no prompt prefix on the replay (see below). Memory is
comparable (30.8 GiB of GTT after load against 27.9) and MemAvailable is lower (75.4 against 89.7 GiB). Greedy correctness
passes on all three measured Qwen4 arms (A4 sanity 10/10, 9/20 exact against llama.cpp with the median divergence at token 12),
so the gap is speed, not answers. The package therefore stays the opt-in engine program, now with both engine programs
(`strata` for the GGUF build, `strata-q4-lite` for the `.strata` packs); llama.cpp stays the Qwen4 serving path. Upstream's
`docs/QWEN4_35B.md` §15 reports +9–11 % prompt, +15–16 % decode and +19–21 % MTP for `.strata` builds against its 0.1.75.1
engine; the section does not state that run's `STRATA_HALO_Q4`/`_EXACT` environment, so the switch's own share is not
established here, and nothing here re-measures the comparison (A1 ran the switch too, and the A1 → A4
step also changes the container, the quantization and the program), and no row here contradicts §15.

| (halo, MTP on, one run each) | **A1** Strata q4_lite GGUF, 131072 ctx | **A2** llama.cpp b13171 Vulkan, 131072 ctx | **A3** Flash-Next on Strata v0.2.15, 131072 ctx (cited) | **A4** Strata `.strata` Ultra, 131072 ctx |
| --- | ---: | ---: | ---: | ---: |
| Prefill 4K (t/s) | 522.2 | 1131.1 | 665.6 | 761.6 |
| Prefill 32K (t/s) | 478.4 | 1065.4 | 705.7 | 738.2 |
| Prefill 128K (t/s) | not measured | 794.8 (A2-depth, 262144 ctx) | 660.5 | not measured |
| Decode 512 (t/s, T=0.7) | 47.9 | 59.3 | 40.5 | 52.3 |
| Decode 32K (t/s, T=0.7) | 45.8 | 74.2 | 39.6 | 54.4 |
| Decode 128K (t/s, T=0.7) | not measured | 62.9 (A2-depth, 262144 ctx) | 36.6 | not measured |
| Decode 200K (t/s, T=0.7) | not measured | 62.6 (A2-depth, 262144 ctx) | not measured | not measured |
| MTP/draft acceptance at 512 / 32K | 0.73 / 0.68 | 0.43 / 0.75 | 0.539 / 0.599 | 0.577 / 0.645 |
| Agent replay, normalized (s, lower is better) | 128.8 | 73.7 | 115.2 | 315.0 |
| Replay, wall / time to first token summed (s) | 101.6 / 96.7 | 51.1 / 46.4 | 78.2 / 70.9 | 283.0 / 276.7 |
| GTT after load / peak (GiB) | 29.5 / 29.7 | 27.9 / 28.9 | 61.1 / 61.6 (its footprint row) | 30.8 / 31.1 |
| MemAvailable after load (GiB) | 83.8 | 89.7 | 20.7 (its footprint row, lowest) | 75.4 |
| Load time (s) | 28.1 | 12.0 | 82.1 | 16.0 |
| Greedy correctness vs A2 (20 prompts) | 8/20 exact, sanity 10/10 → **pass** | reference, sanity 9/10 | not measured | 9/20 exact, sanity 10/10 → **pass** |

- The columns are **not four measurements of one thing**: A1 and A2 are the same Qwen4 `UD-Q4_K_XL` file on two engines; A4 is
  the `.strata` Ultra pack on Strata's own pack engine — a different quantization (see the model paragraph above), so A4 against
  A2 compares two complete serving paths, and A1 → A4 changes the container, the quantization and the program together; A3 is the production Qwen3.8-Flash-Next
  `UD-IQ4_XS-v31` on the Flash-Next engine and is **cited, not re-measured**. It is here as the reference point for what halo's
  serving path does today, not as a further Qwen4 arm.
- The A1/A2 numbers are means of the probe's own iterations inside the row: 3 prefill runs at 4K (522.2 ± 17.4 Strata,
  1131.1 ± 119.4 Vulkan), 3 decode runs at 512 and 32K. Replay, load time and the footprint cells are one run each.
  **Decode 512 is the noisiest cell**: Strata's 512 decode runs were 45.2 / 42.1 / 56.3 t/s (± 7.5) and Vulkan's 47.1 / 83.3 /
  47.5 (± 20.8), so the 512-depth ratio is not claimed; the 32K cells are steadier (41.0–51.3 and 66.3–78.6).
- **The replay is the number an agent feels**, and it is prefill-dominated: 96.7 of the 101.6 s wall is time to first token on
  the Strata arm (46.4 of 51.1 on Vulkan). Normalized, Strata takes 128.8 s against 73.7 s, a 1.75× gap.

- **A4's replay is slower than A1's, and the reason is in the row: no prefix reuse.** The standalone engine reuses the resident
  KV / GDN state when a prompt extends it (`RESUME n` on the protocol), and A1's server did exactly that (its turns report
  `cached_tokens` of 8419 / 11474 / 15532 / 20625 / 26682 / 33751 / 41809); A4's row reports `cached_tokens: 0` on all eight
  turns and a time to first token equal to the full prompt over its own prefill rate (11.2 s for 8424 tokens, 62.1 s for
  44369). So 276.7 of its 283.0 s wall is prefill that the other two arms skipped. The replay numbers are what the serving
  path does today; a prefix-reuse investigation on this engine is a follow-up, not a correction to the row.
- **A4's footprint is not a saving either**: 30.8 GiB of GTT after load and 31.1 at peak against A2's 27.9 / 28.9, with
  MemAvailable at 75.4 against 89.7 GiB. The pack is 28.1 GB on disk plus the 11.5 GB PLE table, both mapped on this host, so
  the larger number is expected; the engine process itself peaks at 11.7 GiB of `VmHWM` (the Python server adds 0.2 GiB), while
  A2's weights stay file-backed in the page cache.
- **A4's numbers are means of the probe's iterations**: 3 prefill runs at 4K (761.6 ± 1.5), 4 prefill readings at 32K inside the
  decode rows (738.2 ± 0.7), 3 decode runs each at 512 (52.3 ± 1.4) and 32K (54.4 ± 1.4). Load time, replay and footprint are
  one run each. The cells are steadier than A1's were, because the engine's own tiers and expert placement are fixed by the
  pack rather than by an expert-cache count.
- **A4 at 8192 context (`q4lite-smoke`)** is the same engine at one sixteenth of the KV: load 10.0 s, prefill 4K 763.1, decode
  512 50.4 t/s, GTT 29.3 GiB after load — i.e. the 131072-context row costs about 1.6 GiB of KV over the small-context start.
- **The footprint difference is not a difference in kind**: 29.7 against 28.9 GiB of GTT at peak, 0.8 GiB apart at peak
  (1.7 GiB after load), on a host where
  the resident Flash-Next model runs an expert cache of 10000 (44 GiB of GTT in use at this session's start, read from the
  host's GTT counter, not a bench row; the 61.6 GiB figure elsewhere is the 20000-cache footprint row). GiB figures are
  `gtt_delta_bytes / 2^30` (delta over an empty GPU, before load) and `mem_available_kb / 2^20`.
- **This repo's pinned llama.cpp `b12927` cannot load the Qwen4 file at all**: it answers `unknown pre-tokenizer type: 'qwen4'`
  (the pin has `src/models/qwen4exp.cpp` but no Qwen4 tokenizer). A2 is therefore a **bench-only b13171 build**, not the pin the
  flake ships or the build lemond serves; serving Qwen4 through the pinned llama.cpp is a follow-up that needs a pin bump of its
  own.
- **Upstream's `STRATA_HALO_Q4` claims are not separated by any cell here.** A1 is a GGUF build that already ran
  `STRATA_HALO_Q4=1` with `_EXACT=1`, so the switch-off engine was never measured and A1's cells cannot isolate what the switch
  did. A4 runs the `.strata` path the upstream figures describe (`docs/QWEN4_35B.md` §15), but on the Ultra pack and the
  standalone program, so the A1 → A4 step changes the container, the quantization and the program at once: it is the pack
  path's end-to-end gain, not §15's switch gain.
- **One shape probe**: `--prefill 16384` instead of `--prefill auto` changes nothing material — prefill 4K 532.8, decode 512 45.6
  (against 522.2 / 47.9), at a higher peak GTT (31.4 GiB against 29.7).
- **Two discarded A2 attempts, and they are not load timeouts.** The A2 speed row appears three times in this session's
  `rows.jsonl`: the first two wrote `error: "server not ready"` rows and are discarded; the reported row is the third, complete
  one. Their own `server_tail` says why: both were launched with the repo's pinned llama.cpp **b12927**, which refuses the file —
  `unknown pre-tokenizer type: 'qwen4'`, then `failed to load model` — so the server exited at once instead of timing out. The
  re-run on the bench-only b13171 build loaded (A2's correctness row loaded on its first attempt as well). No other row was
  retried.

## Context size for Qwen4 on this card (A2-depth rows, #392)

Five llama.cpp Vulkan rows answer one question: what context should halo's Qwen4 entry ask for. They are the A2 engine, the
same `UD-Q4_K_XL` file and MTP sidecar, one `--quick` run each (one temperature-0.7 run plus the greedy one), from a cache built
on the same corpus revision (`4166bc4`) at 200,000 tokens so the 128K and 200K slices exist
(`$WORK/cache-depth.json`, `corpus_sha256` f3169188…). Its 130,000-token slice is the same text as the A1–A4 cache's.

| (halo, llama.cpp b13171 Vulkan, MTP on) | depth | `-c` | prefill (t/s) | decode (t/s, T=0.7) | MTP acceptance | GTT after load / peak (GiB) | MemAvailable (GiB) | load (s) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `q4-A2D-d32k-c131k` | 32,800 | 131072 | 1051.1 | 71.0 | 0.765 | 27.9 / 28.8 | 89.4 | 12.0 |
| `q4-A2D-d32k-c262k` | 32,802 | 262144 | 1076.5 | 69.1 | 0.711 | 31.9 / 32.9 | 85.4 | 6.0 |
| `q4-A2D-prefill128k-c262k` | 130,035 | 262144 | 794.8 (one run) | — | — | 31.9 / 33.1 | 83.8 | 6.0 |
| `q4-A2D-d128k-c262k` | 130,036 | 262144 | 828.0 | 62.9 | 0.772 | 31.9 / 33.2 | 84.7 | 12.0 |
| `q4-A2D-d200k-c262k` | 200,033 | 262144 | 730.5 | 62.6 | 0.803 | 31.9 / 34.2 | 85.1 | 8.0 |

- **Asking for 262144 costs 4.1 GiB of GTT, and buys nothing at 32K depth.** The only resolved cost is memory: 31.9 GiB after
  load against 27.9 (peak 32.9 against 28.8), while prefill is unchanged (1076.5 against 1051.1). The KV cache is q8_0 on both
  (`-ctk q8_0 -ctv q8_0` in the probe's fixed argv), so the difference is the allocation. The decode cells at 32K depth came out
  71.0 against 69.1 t/s, but **that difference is not claimed**: these are single `--quick` rows (one temperature-0.7 run plus
  the greedy one), which is also why 71.0 sits 4 % below the verdict table's 74.2 — that cell is a mean of three runs. Read the
  window's decode cost as "not resolved at one run each".
- **Where the larger context pays**: at 128K and 200K depth decode still runs 62.9 and 62.6 t/s (prefill 828.0 / 730.5), so a
  262144 entry serves a 200K-token request rather than refusing it. On a 104 GiB GTT card the peak (34.2 GiB) is affordable.
- **Recommendation for the Qwen4 entry on halo**: **262144**, the same window the deployed Flash-Next entry serves
  (its live config sets a context of 262144). Its measured cost is memory: 4.1 GiB more KV, no prefill change, and the ~3 % decode
  difference at 32K depth is not resolved at one run each. A deployment that only ever serves short prompts can set 131072 and
  save that ~4 GiB; for anything that touches a long document, 262144 is the one that answers. Decode at depth is flat
  (62.6 → 62.9 t/s from 200K to 128K), so the bigger window costs memory, not speed.

## Arms

Four arms, one row set each through the same harness, plus the five A2-depth rows above. "A1", "A2" and "A4" are the labels
this session's rows carry; the third column is a citation.

| arm | engine | model input | drafter | flags |
| --- | --- | --- | --- | --- |
| **A1** rows `q4-A1-A`, `q4-A1-C`, `q4-A1-prefill16k`, smoke `q4-smoke` | this branch's `pkgs/strata/qwen4.nix` = `strata-qwen4-0.2.29`, engine `0.1.77`, upstream `3f72fa282604d2405e00a73c928c5076bc0c0df0`, built `-DSTRATA_GEOMETRY=q4_lite -DSTRATA_HALO_Q4_BUILD=ON`, HIP on the pinned TheRock ROCm 7.14.1 | `--pack` (40-block trunk view from `qwen4_split_gguf.py`, packed with `iq_pack.py --compat-bf16`), `--native`/`--native-dense-gguf` the trunk view, `--ple-gguf` the published shard 2, `--expert-profile` from `make_profile.py --no-base --n-layer 40 --n-expert 256` | `qwen4_mtp_rt.py --experts native` from the file's in-tensor `blk.40` + `terminal/data/draft_vocab.bin` | `--max-context 131072 --prefill auto --spec 2 --spec-min-p 0.5 --kv int8 --mmap-experts --expert-cache 10240 --vram-reserve-mib 700`; env `STRATA_HALO_Q4=1 STRATA_HALO_Q4_EXACT=1` + the gfx1151 hipBLASLt table; `--vision` not set |
| A1 smoke (`q4-smoke`) | same | same | same | same at **8192** context and `--expert-cache 2048`: load 10.0 s, prefill 4K 515.9, decode 512 41.8, GTT 12.5 GiB |
| **A2** rows `q4-A2-A`, `q4-A2-C` | `ggml-org/llama.cpp` tag **`b13171`** (build 13171, commit `1715275`), Vulkan on the same card, **bench-only build**, see Reproduce | shard 1 (`…-00001-of-00002.gguf` as published) directly, no pack | the published MTP sidecar `MTP/mtp-Qwen4-35B-A3B-Q8_0.gguf`, sha256 `09ee7bbed8eb6e8108c4d5eadbfb34f24e899a74ebae65a6675e7b0d660d7cf6` | `-c 131072 --lazy-mode on -ub 2048 -b 2048`, plus the probe's fixed llama-server argv: `-fa on -ctk q8_0 -ctv q8_0 --jinja --metrics --parallel 1` and `--model-draft … --spec-type draft-mtp --spec-draft-n-max 3` |
| **A4** rows `q4-A4-A`, `q4-A4-C`, smoke `q4lite-smoke` | this branch's `pkgs/strata/q4lite.nix` = `strata-q4lite-0.2.29`, program `strata-q4-lite` `0.1.77`, upstream `3f72fa282604d2405e00a73c928c5076bc0c0df0`, standalone CMake project `engine/src/q4lite` built `-DQ4LITE_HIP=ON -DQ4LITE_HIP_ARCH=gfx1151 -DSTRATA_ENABLE_HIP=ON -DSTRATA_GEOMETRY=q4_lite -DSTRATA_HALO_Q4_BUILD=ON`, HIP on the pinned TheRock ROCm 7.14.1 | `--model` the downloaded `Qwen4-35B-A3B-Ultra.strata`, `--ple-gguf` `Qwen4-35B-A3B-PLE-Q4.gguf`, both from `strata-engine/Qwen4-35B-A3B-Strata` (bytes + sha256 checked, see Reproduce); tokenizer = `strata_tokenizer.extract_hf` of that repo's four HF tokenizer files | `--mtp` the downloaded `Qwen4-35B-A3B-MTP-ptq-e45bb9529f2e.strata` | `--max-context 131072 --kv int8 --spec 2 --vram-reserve 1000 --chunk 2048`; env `STRATA_HALO_Q4=1 STRATA_HALO_Q4_EXACT=1`; the engine raised its own reserve to 2159 MiB for the drafter at this chunk and context (its stderr note `VRAM reserve 1000 -> 2159 MiB`), settled the PLE table in RAM (10.7 GiB) and put 10240 experts (23.27 GiB) in the card's memory, all from its own start log |
| A4 smoke (`q4lite-smoke`) | same | same | same | same at **8192** context: load 10.0 s, prefill 4K 763.1, decode 512 50.4, GTT 29.3 GiB |
| **A2-depth** rows `q4-A2D-*` | A2's engine and build | A2's shard 1 | A2's MTP sidecar | A2's flags, `--quick`, `LLAMA_CTX` 131072 for `q4-A2D-d32k-c131k` and 262144 for the rest, from the 200,000-token cache |
| **A3** (cited) | Strata **v0.2.15** (`c775728`) — the engine halo serves | `UD-IQ4_XS-v31`, same file and pack as the [v0.2.15 bench](../qwen38-flash-next-strata-v0.2.15-2026-11-16/README.md) | that run's MTP runtime, `--spec 4` | `--prefill auto --spec 4 --spec-min-p 0.5 --kv int8 --mmap-experts --expert-cache 20000`, `-c 131072` |

A1 is a GGUF build of the `q4_lite` engine and A2 is plain llama.cpp; the two do not share a kernel set, a quant layout
(A1 reads a dense trunk view plus a separately mapped PLE table) or a KV cache type (int8 on A1, q8_0 on A2). A4 is the same
family of kernels as A1 in a different program and on a different pack (the `.strata` container, Ultra quantization). Compare the
arms as end-to-end serving paths, not knob by knob.

## Footprint

One `A` row per engine at 131072 context, delta over the GPU's state before load (`gtt_delta_bytes`), plus the engine's own
resident set where it is meaningful.

| (halo, 131072 context, after load / peak) | A1 Strata GGUF | A2 llama.cpp Vulkan | A4 Strata `.strata` Ultra |
| --- | ---: | ---: | ---: |
| GTT (GiB) | 29.5 / 29.7 | 27.9 / 28.9 | 30.8 / 31.1 |
| MemAvailable (GiB) | 83.8 | 89.7 | 75.4 |
| Load time (s) | 28.1 | 12.0 | 16.0 |

The Strata arm's `strata` engine process peaks at 25.3 GiB of its own `VmHWM` (the rest of its process group — the Python
`strata-server` — sums to 0.2 GiB) against `llama-server`'s 7.1 GiB: A1's expert cache and its mlocked expert mappings count
against the engine's resident set, while A2's weights stay file-backed in the page cache. The two engines therefore put the same
order of magnitude into GTT by different routes; the two are 0.8 GiB apart at peak (1.7 GiB after load), which on halo is not a
decision input.

A4's engine process peaks at 11.7 GiB of `VmHWM` (the Python server adds 0.2 GiB) on a 28.1 GB pack plus its 11.5 GB PLE table,
which the engine locks in RAM host-side (10.7 GiB, its own log line) and keeps the experts in the card's memory (23.27 GiB,
`10240 in VRAM`, log line), so its GTT is the larger one at load and its MemAvailable the smaller one. The 1.6 GiB of KV the
131072-context start adds over the 8192-context smoke (29.3 → 30.8 GiB) is the difference between the two A4 rows.

## Correctness

`probe.py analyze` over the three correctness rows (`q4-A1-C` and `q4-A4-C` against `q4-A2-C`, 20 greedy prompts: 8 code,
6 math, 6 prose), with the Qwen4 GGUF as tokenizer vocabulary (the b13171 `llama-tokenize`, shard 1):

- **A1: 8/20 greedy-exact** against llama.cpp; median first divergence at **token 3**.
- **A4: 9/20 greedy-exact** against llama.cpp; median first divergence at **token 12** (and 8/20 against A1).
- Sanity set **10/10** on both Strata arms against **9/10** on llama.cpp (Vulkan lost a one-line Python answer to a "Thinking
  Process" preamble — the prompt asked for the output only).
- No degenerate output on any arm (no replacement characters, no looping); every prompt finished on `stop`.
- Harness verdict: **pass** for both Strata rows.

A1's divergence is confined to the 12 math and prose prompts, all of which differ within their first few tokens, and it is
rounding rather than drift: all 8 code prompts are byte-identical and every sanity answer is the same integer. A4's divergence
runs one token later (median 12) and one prompt fewer, which is what a different quantization on a different kernel set
predicts; the code prompts split 7/8 identical rather than 8/8. This is
**divergence from llama.cpp** — HIP vs Vulkan rounding and a different kernel set — not a correctness failure on either side, and
there is no third engine here to say which one is closer to the reference. No KL or perplexity was measured for any arm.

## Not measured

Named plainly, so a later bench does not read absence as a result:

- **Vision.** `mmproj-F16.gguf` is in the snapshot; the A1 build ships no `strata-vision` and no vision row was run (`--vision`
  unset on every row).
- **A1 without MTP** (a no-drafter row), and the A1 drafter's own acceptance as a speed lever (`--spec` / `--spec-min-p` were
  fixed at 2 / 0.5).
- **The lossy FAST form** — `STRATA_HALO_Q4=1` without `STRATA_HALO_Q4_EXACT=1`. Every A1 row ran the answer-preserving form; the
  bit-changing form was not run; upstream's Control sets the pair for those pack builds, so its figures presumably ran with
  `_EXACT`; `docs/QWEN4_35B.md` §15 does not state the environment of that run.
- **The `.strata` path's Balanced and Compact tiers** — only Ultra was run (A4); the two smaller packs are unpriced here.
- **A4's 128K and 200K depth** (prefill and decode): the A2-depth rows measured A2 at those depths; A4 at any depth beyond 32K is
  not measured, and A4's prefix reuse was never exercised (its replay row reports `cached_tokens: 0` on every turn).
- **The `.strata` FAST form** (`STRATA_HALO_Q4=1` without `_EXACT`) and A4 without MTP.
- **Halogen and Gufo**: desk-checked only, no image pulled and no run (see the section below).
- **Concurrency** (2/4 users), a soak, and tool-call round-trip beyond the probe's single tool-call row (which passed on all four
  measured Qwen4 rows).
- **KL divergence / perplexity** for any arm, against any reference.
- **A3's correctness**, and A3 at any expert cache other than 20000: it is cited, and its own README runs no correctness row.
- **The pinned llama.cpp `b12927` as a Qwen4 arm** — impossible, see the `unknown pre-tokenizer type: 'qwen4'` line above.
- Any repeat of any row.

## Reproduce

The harness preset is `strata-qwen4` in
[`bench-logs/qwen38-flash-next-engine-bakeoff-2026-10-05/run.sh`](../qwen38-flash-next-engine-bakeoff-2026-10-05/run.sh) (A1); A2
uses that file's `vulkan-q4kxl` preset with a bench-only server build, A4 its `strata-q4lite` preset (its own section below),
and the A2-depth rows `vulkan-q4kxl` with a `LLAMA_CTX` of 131072 or 262144. `$WORK` is outside the repo (this session:
`/home/noams/strata-qwen4`), and `$WORK/arm.env` carries the variables below — a session sources it and does not invent paths.
Rows: one JSONL, `$WORK/rows/rows.jsonl`. That row file is the session's work-dir artifact and is **not committed**, per this
repo's bench convention (a README with the decisive numbers plus the scripts, never raw per-request logs) — the numbers above
are what it carries.

`$WORK` layout:

```
$WORK/src/                # nix build .#strata-qwen4.src  -> STRATA_REPO = $WORK/src/terminal
$WORK/pack/               # iq_pack.py --compat-bf16   -> STRATA_PACK (holds tokenizer/)
$WORK/trunk.gguf          # qwen4_split_gguf.py, 40-block trunk view -> --native / --native-dense-gguf
$WORK/expert-profile.bin  # make_profile.py --no-base --n-layer 40 --n-expert 256
$WORK/mtp-rt/             # qwen4_mtp_rt.py --experts native, + draft_vocab.bin beside it
$WORK/mtp-sidecar.gguf    # A2 MTP sidecar after the sha256 check
$WORK/rows/rows.jsonl     # OUT
```

Prep, from the pinned tree, all on the package's `passthru.python` (the package ships no tools):

```sh
nix build .#strata-qwen4.src -o $WORK/result-qwen4-src
nix build .#strata-qwen4.python -o $WORK/result-qwen4-py
SRC=$WORK/result-qwen4-src; T=$SRC/terminal/tools; PY=$WORK/result-qwen4-py/bin/python3
SHARD1=$HF/UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf   # $HF = the unsloth snapshot above
SHARD2=$HF/UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00002-of-00002.gguf
$PY $T/qwen4_intake.py "$SHARD1" "$SHARD2" --out $WORK/qwen4_intake.json   # must report "runs now" before any GPU time
$PY $T/qwen4_split_gguf.py --gguf "$SHARD1" --out $WORK/trunk.gguf   # one shard in, 41 blocks -> 40
$PY $T/iq_pack.py --gguf "$WORK/trunk.gguf" --out $WORK/pack --compat-bf16
$PY $T/make_profile.py --no-base --n-layer 40 --n-expert 256 --out $WORK/expert-profile.bin
$PY $T/qwen4_mtp_rt.py --gguf "$SHARD1" --experts native --out $WORK/mtp-rt   # shard 1 carries blk.40; the trunk view does not
cp $SRC/terminal/data/draft_vocab.bin $WORK/mtp-rt/
```

A1 rows (`run.sh` builds the engine's argv from the preset; the
[2026-10-06 run](../qwen38-flash-next-strata-2026-10-06/README.md) documents the gate):

```sh
nix build .#strata-qwen4 -o $WORK/result-qwen4
export WORK=$WORK CACHE=<corpus cache.json, rev 4166bc4> CORPUS_REV=4166bc4 LEMOND_MODEL=Qwen3.8-Flash-Next-Strata
export STRATA_ENGINE=$WORK/result-qwen4/bin/strata STRATA_PY=$WORK/result-qwen4-py/bin/python3
export STRATA_REPO=$WORK/src/terminal STRATA_PACK=$WORK/pack Q4TRUNK=$WORK/trunk.gguf Q4PLE=$SHARD2
export STRATA_PROFILE=$WORK/expert-profile.bin STRATA_MTP_RT=$WORK/mtp-rt STRATA_EXPERT_CACHE=10240 STRATA_CTX=131072
D=bench-logs/qwen38-flash-next-engine-bakeoff-2026-10-05
STRATA_EXPERT_CACHE=2048 STRATA_CTX=8192 $D/run.sh strata-qwen4 --label q4-smoke --do prefill4k,decode512,toolcall
$D/run.sh strata-qwen4 --label q4-A1-A --do prefill4k,decode512,decode32k,replay,toolcall
$D/run.sh strata-qwen4 --label q4-A1-C --do correctness
EXTRA_ARGS="--prefill 16384" $D/run.sh strata-qwen4 --label q4-A1-prefill16k --do prefill4k,decode512
```

A2 rows. `vulkan-q4kxl` takes `Q4KXL` (the shard-1 file) and `VULKAN_BIN`; the probe adds the MTP sidecar argv when
`DRAFT_GGML` is set. The server is a bench-only build, not `.#llama-cpp-vulkan` (that is the b12927 pin, which refuses the file):

```nix
# bench-only, not a flake attribute: the llama-cpp-vulkan shape (NoWebUi, own Vulkan driver) with tag b13171 on top.
# `--version` then reports b13171 / 1715275, as the row's "build" field does. The src hash is the tag's own, from prefetch.
(pkgs.llama-cpp.overrideAttrs (old: {
  version = "13171";
  __intentionallyOverridingVersion = true;
  src = fetchFromGitHub { owner = "ggml-org"; repo = "llama.cpp"; tag = "b13171"; hash = "<prefetched sha256>"; };
  cmakeFlags = builtins.map (f:
    if pkgs.lib.hasPrefix "-DLLAMA_BUILD_NUMBER:STRING=" f then "-DLLAMA_BUILD_NUMBER:STRING=13171"
    else if pkgs.lib.hasPrefix "-DLLAMA_BUILD_COMMIT:STRING=" f then "-DLLAMA_BUILD_COMMIT:STRING=1715275"
    else f) old.cmakeFlags ++ ["-DLLAMA_BUILD_UI=OFF"];
})).override { vulkanSupport = true; }
```

```sh
nix build --impure --expr '<the expression above>' -o $WORK/result-vulkan-b13171
export VULKAN_BIN=$WORK/result-vulkan-b13171/bin/llama-server Q4KXL=$SHARD1 DRAFT_GGML=$WORK/mtp-sidecar.gguf LLAMA_CTX=131072
$D/run.sh vulkan-q4kxl --label q4-A2-A --do prefill4k,decode512,decode32k,replay,toolcall
$D/run.sh vulkan-q4kxl --label q4-A2-C --do correctness
python bench-logs/qwen38-flash-next-engine-bakeoff-2026-10-05/probe.py analyze --rows $WORK/rows/rows.jsonl \
  --ref q4-A2-C --ref2 q4-A1-C --tokenizer-bin $WORK/result-vulkan-b13171/bin/llama-tokenize --vocab "$SHARD1"
```

The tokenizer binary has to come from the b13171 build too: b12927's `llama-tokenize` refuses the same pre-tokenizer the server
does.

### A4: the `.strata` pack path (#392)

Its own work dir, `$WORK` = `/home/noams/strata-q4lite`, with `$WORK/arm.env` carrying the variables a session sources. The
pack is **downloaded, not prepared**: `terminal/data/qwen4-sources.json` (`"released": true`) points at
`https://huggingface.co/strata-engine/Qwen4-35B-A3B-Strata/resolve/main`, and `strata_control/qwen4_family.FILES` pins every
file's bytes and sha256. The publish form is not what the server reads, so the tokenizer is converted once (see below).

```
$WORK/Qwen4-35B-A3B-Ultra.strata                    # 28,078,309,376 B  sha256 63c6473c…2bb2205438
$WORK/Qwen4-35B-A3B-PLE-Q4.gguf                     # 11,520,226,288 B  sha256 2d98fe1c…1cda2c60
$WORK/Qwen4-35B-A3B-MTP-ptq-e45bb9529f2e.strata     #    375,226,368 B  sha256 33251c4b…5f6e9114a4632248  (the FILES name is Qwen4-35B-A3B-MTP.strata; REMOTE_NAMES maps it)
$WORK/tokenizer-hf/                                 # the repo's tokenizer/tokenizer.json, tokenizer_config.json, chat_template.jinja, generation_config.json
$WORK/pack/tokenizer/                               # strata_tokenizer.extract_hf output: vocab.json, merges.txt, tokenizer.json, chat_template.jinja, token_type.json
$WORK/rows/rows.jsonl                               # OUT (A1/A2 lines appended for the analyze step)
$WORK/rows/depth.jsonl                              # OUT of the A2-depth rows
$WORK/cache-depth.json                              # the 200,000-token corpus cache
$WORK/q4-A4-A-engine.log, q4-A4-C-engine.log, q4lite-smoke-engine.log   # the engine's stderr, copied by --engine-log
```

```sh
nix build .#strata-q4lite -o $WORK/result-q4lite            # the engine program (pkgs/strata/q4lite.nix)
nix build .#strata-qwen4.src -o $WORK/strata-src           # the pinned tree (server + tokenizer tool)
nix build .#strata-qwen4.python -o $WORK/result-qwen4-py   # the server's Python
BASE=https://huggingface.co/strata-engine/Qwen4-35B-A3B-Strata/resolve/main
curl -fL -o $WORK/Qwen4-35B-A3B-Ultra.strata              "$BASE/Qwen4-35B-A3B-Ultra.strata"
curl -fL -o $WORK/Qwen4-35B-A3B-PLE-Q4.gguf               "$BASE/Qwen4-35B-A3B-PLE-Q4.gguf"
curl -fL -o $WORK/Qwen4-35B-A3B-MTP-ptq-e45bb9529f2e.strata "$BASE/Qwen4-35B-A3B-MTP-ptq-e45bb9529f2e.strata"
for f in tokenizer.json tokenizer_config.json chat_template.jinja generation_config.json; do
  curl -fL -o "$WORK/tokenizer-hf/$f" "$BASE/tokenizer/$f"
done
# bytes + sha256 against qwen4_family.FILES (streamed: the pack is 28 GB, reading it into one bytes object costs that much RAM)
export WORK=/home/noams/strata-q4lite
$WORK/result-qwen4-py/bin/python3 - "$WORK" <<'EOF'
import sys, hashlib, os
sys.path.insert(0, sys.argv[1] + '/strata-src/terminal')
from strata_control.qwen4_family import FILES
W = sys.argv[1]
for pin, local in (('Qwen4-35B-A3B-Ultra.strata', 'Qwen4-35B-A3B-Ultra.strata'),
                   ('Qwen4-35B-A3B-PLE-Q4.gguf', 'Qwen4-35B-A3B-PLE-Q4.gguf'),
                   ('Qwen4-35B-A3B-MTP.strata', 'Qwen4-35B-A3B-MTP-ptq-e45bb9529f2e.strata')):
    n, sha = FILES[pin]
    p = os.path.join(W, local)
    with open(p, 'rb') as f:
        h = hashlib.file_digest(f, 'sha256').hexdigest()
    print(local, os.path.getsize(p) == n, h == sha, h)
EOF
# the publish form of the tokenizer is not the serve form: <pack>/tokenizer needs vocab.json
$WORK/result-qwen4-py/bin/python3 -c "import sys; sys.path.insert(0,'$WORK/strata-src/terminal/tools'); \
  import strata_tokenizer; strata_tokenizer.extract_hf('$WORK/tokenizer-hf','$WORK/pack',pre='qwen35')"
```

`serve/server.py` refuses a start without `<pack>/tokenizer/vocab.json` (`server.py`, `the model's tokenizer is missing`) and
its on-the-fly tokenizer covers Hy4-Flash / Inkling / Ling only, never Qwen4 — the conversion above is what upstream's setup
does (`setup.py`, `qwen4_tokenizer_dir`), and skipping it leaves every row at `server exited before becoming ready`.

Rows (one row per call; `set -a; . $WORK/arm.env; set +a` first, which sets `LEMOND_MODEL=Qwen3.8-Flash-Next-Strata`, `OUT`,
`CACHE`, `CORPUS_REV`, `STRATA_CTX`, `NEED_GIB`, `STRATA_Q4LITE_BIN`, `STRATA_MODEL`, `STRATA_PLE`, `STRATA_MTP`,
`STRATA_PACK`, `STRATA_REPO`, `STRATA_PY`; the `analyze` call also needs `SHARD1` from the A1 block above, and the depth rows
below spell their files out):

```sh
D=bench-logs/qwen38-flash-next-engine-bakeoff-2026-10-05
STRATA_CTX=8192 NEED_GIB=40 STRATA_ENGINE_LOG=$WORK/q4lite-smoke-engine.log $D/run.sh strata-q4lite \
  --label q4lite-smoke --do prefill4k,decode512 --quick
KEEP_OFFLINE=1 STRATA_ENGINE_LOG=$WORK/q4-A4-A-engine.log $D/run.sh strata-q4lite --label q4-A4-A \
  --do prefill4k,decode512,decode32k,replay,toolcall
STRATA_ENGINE_LOG=$WORK/q4-A4-C-engine.log $D/run.sh strata-q4lite --label q4-A4-C --do correctness
cat /home/noams/strata-qwen4/rows/rows.jsonl >> $WORK/rows/rows.jsonl   # the A1/A2 rows analyze needs as refs
python3 $D/probe.py analyze --rows $WORK/rows/rows.jsonl --ref q4-A2-C --ref2 q4-A1-C \
  --tokenizer-bin /home/noams/strata-qwen4/result-llama-b13171/bin/llama-tokenize --vocab "$SHARD1"
```

`--ref`/`--ref2` must be the rows to compare **against** — `probe.py analyze` skips the labels it is given as refs, so A4 is
the row printed. The tokenizer binary has to be the bench-only **b13171** build, and this session used exactly one such
artifact: `/home/noams/strata-qwen4/result-llama-b13171/bin/llama-tokenize` (the same link supplies the depth rows' `VULKAN_BIN`).
If that link is not on the machine, rebuild the b13171 expression with the A2 block above and point `--tokenizer-bin` and
`VULKAN_BIN` at the result — in this session's dir the older `result-vulkan-b13171` link (the name the A2 block builds into) had
been re-pointed at the repo's **b12927** pin, which refuses the same pre-tokenizer the server does, so do not assume that name is
b13171. `KEEP_OFFLINE=1` keeps the session offline between rows; the last row of a session must not set it, because `run.sh`'s
exit path is what reloads the resident model.

The A2-depth rows (llama.cpp Vulkan, one `--quick` run each, from the 200,000-token cache kept in the A4 work dir):

```sh
set -a; . /home/noams/strata-qwen4/arm.env; set +a                 # the A1/A2 session's corpus cache and sidecar
SHARD1=/var/lib/models/hf/hub/models--unsloth--Qwen4-35B-A3B-GGUF/snapshots/3260a77d6f04ad2a5b227b1915b6a1d148140fad/UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf
export VULKAN_BIN=/home/noams/strata-qwen4/result-llama-b13171/bin/llama-server
export Q4KXL=$SHARD1 DRAFT_GGML=/home/noams/strata-qwen4/mtp-sidecar.gguf
export OUT=/home/noams/strata-q4lite/rows/depth.jsonl CACHE=/home/noams/strata-q4lite/cache-depth.json
$D/run.sh corpus --corpus-depth 200000        # builds every slice up to 200,000 tokens from the same rev
LLAMA_CTX=131072 KEEP_OFFLINE=1 $D/run.sh vulkan-q4kxl --label q4-A2D-d32k-c131k --do decode32k --quick
LLAMA_CTX=262144 KEEP_OFFLINE=1 $D/run.sh vulkan-q4kxl --label q4-A2D-d32k-c262k --do decode32k --quick
LLAMA_CTX=262144 KEEP_OFFLINE=1 $D/run.sh vulkan-q4kxl --label q4-A2D-d200k-c262k --do decode200k --quick
LLAMA_CTX=262144 KEEP_OFFLINE=1 $D/run.sh vulkan-q4kxl --label q4-A2D-prefill128k-c262k --do prefill128k --quick
LLAMA_CTX=262144 $D/run.sh vulkan-q4kxl --label q4-A2D-d128k-c262k --do decode128k --quick   # last: restores lemond
```

`--corpus-depth` defaults to 130000 (the A1–A4 cache depth) and is set to 200000 for these rows; a corpus that yields fewer
tokens than the requested depth fails the build with `corpus yields only N tokens < depth D`, and a row whose slice is absent
fails as a row (not as one cell), so ask for the depth the groups need.

## Other engines: Halogen and Gufo (desk check, no run, #392)

Both were checked from their current upstream release notes and docs only — no image pulled, no run — to record whether either
supports Qwen4-35B-A3B on gfx1151 and what it publishes. The prior state is
[`qwen38-flash-next-halogen-2026-10-07`](../qwen38-flash-next-halogen-2026-10-07/README.md) (Halogen was Flash-Next only) and
[`docs/strix-halo-engine-survey.md`](../../docs/strix-halo-engine-survey.md).

- **Halogen (`peonist-ai/halogen-flash-server`, closed image, current `0.23.2` of 2026-12-12) supports it since 0.22.0**,
  through its own checkpoint `qwen4-35b-a3b-ht4.hgn` (18.4 GB) with a lookup table and draft head from
  `peonist-ai/halogen-qwen4-35b-a3b-ht4`, and reads images since 0.22.2 (`qwen4-35b-a3b-vision.hgn`). Published figures
  (`docs/performance.md`, 0.22.0, two Ryzen AI Max+ 395 machines, 128 GB): **decode 161–163 t/s greedy at one stream
  (134–137 sampled), prefill 3,417–3,856 t/s at 8,192 and 3,353–3,601 at 32,768** on 3,840-token streams with its draft head;
  0.22.4's drafter-v2 ≈ +4 % decode at one session; 0.23.2 ≈ +18 % tokens/s at 16 sessions with 64-slot drafting. Its pack is
  not this repo's (18.4 GB `.hgn`, not the GGUF or the `.strata`), so none of those figures transfer to A1–A4.
- **Gufo (`gufo-org/gufo`, MIT, current `v0.42.0` of 2026-12-12) supports it** — `docs/models/qwen4-35b-a3b.md`, text and
  images, reading **the same `unsloth/Qwen4-35B-A3B-GGUF` `UD-Q4_K_XL` files as A2/A1** plus a Q8 build, with the built-in MTP
  or a DFlash2 drafter. Published in its `docs/models/qwen4-35b-a3b.md` (“As of December 7, 2026”, short answers) for Strix Halo
  (Ryzen AI MAX+ 395 / Radeon 8060S gfx1151; its doc names no particular host): **decode 125 t/s
  (built-in MTP) / 135 (DFlash2) at one user, 220 / 242 aggregate at 8 users, prefill ≈ 3,300 t/s (Q4)**; the v0.42.0
  release notes claim ≈ +18 % decode on the Q8KXL quant, with or without the drafter.
  This engine was skipped here after its `UD-Q4_K_XL` load wedged halo's GPU on 2026-10-05, so its numbers are its own, not
  re-measured. On the same file A2 measured 59.3 / 74.2 t/s, so a Gufo arm is the one follow-up most likely to move the verdict.

Follow-up arms, if the owner wants them: **Halogen 0.23.2** and **Gufo 0.42.0** on Qwen4-35B-A3B (both publish figures above
A2's measured ones on this card), and A4 on the Balanced tier.

A3 is a citation, not a row in this session: its numbers are the v0.2.15 column of
[`qwen38-flash-next-strata-v0.2.15-2026-11-16`](../qwen38-flash-next-strata-v0.2.15-2026-11-16/README.md), measured on the same
host, model and flags stated in that README, with that run's own `rows.sh`. It has **no correctness row**.
