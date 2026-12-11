# Qwen4-35B-A3B on Strata v0.2.29 against llama.cpp Vulkan on halo (#390)

Every number is from **halo (Ryzen AI MAX+ 395, Radeon 8060S / gfx1151, 40 CU integrated, 123 GiB RAM, 104 GiB GTT limit,
kernel 7.3.8)**, measured **2026-12-12** (except the cited A3 column, which is the 2026-11-16 run on kernel 7.3.4) in one
session with the #249 harness (`run.sh` memory gate, `probe.py`) and the corpus
of the [2026-10-06 Strata run](../qwen38-flash-next-strata-2026-10-06/README.md) (rev `4166bc4`; every row records the same
corpus intake, `corpus_sha256` a2a36e7f…). Nothing here transfers to gfx1150. lemond's resident model (Qwen3.8-Flash-Next) was
unloaded for the session and restored after it; each row went through `run.sh`'s fit check, load gate and signal file.
One run per row: no row was repeated, so a difference of a few percent is not claimed.

Model, both measured arms: **unsloth `Qwen4-35B-A3B-GGUF`**, snapshot `3260a77d6f04ad2a5b227b1915b6a1d148140fad`, quant
**`UD-Q4_K_XL`** (shard 1 24.7 GB + shard 2 11.5 GB, of which the PLE/ngram table ~11.5 GB is mapped separately). The snapshot
also carries `mmproj-F16.gguf`; no vision row was run.

## Verdict

**Strata's `q4_lite` GGUF path is about 2× slower on prefill and 1.6× slower on decode at 32K depth than llama.cpp b13171
Vulkan on this card, with the replay at 128.8 s against 73.7 s, and memory in the same band. Qwen4 on Strata v0.2.29 is therefore not the
faster engine on gfx1151 today, and the decision that follows is that the package ships as the opt-in engine program while the
serving path stays llama.cpp until the `.strata` pack path is measured.** Prefill 522.2 against 1131.1 t/s at 4K and 478.4
against 1065.4 at 32K (2.2× on these rows), decode 47.9 against 59.3 t/s at 512 depth — inside the 512-depth cell's own run
spread — and 45.8 against 74.2 at 32K (1.6×). GTT after load is 29.5 GiB against 27.9 GiB and MemAvailable 83.8 against 89.7 GiB, so nothing is bought by the slower
engine. Greedy correctness passes the harness's own thresholds (sanity 10/10, no degenerate output) and is 8/20 exact against
llama.cpp with the divergence starting at a median of token 3 — rounding, not a failure.

| (halo, 131072 context, MTP on, one run each) | **A1** Strata q4_lite GGUF | **A2** llama.cpp b13171 Vulkan | **A3** Flash-Next on Strata v0.2.15 (cited) |
| --- | ---: | ---: | ---: |
| Prefill 4K (t/s) | 522.2 | 1131.1 | 665.6 |
| Prefill 32K (t/s) | 478.4 | 1065.4 | 705.7 |
| Prefill 128K (t/s) | not measured | not measured | 660.5 |
| Decode 512 (t/s, T=0.7) | 47.9 | 59.3 | 40.5 |
| Decode 32K (t/s, T=0.7) | 45.8 | 74.2 | 39.6 |
| Decode 128K (t/s, T=0.7) | not measured | not measured | 36.6 |
| MTP/draft acceptance at 512 / 32K | 0.73 / 0.68 | 0.43 / 0.75 | 0.539 / 0.599 |
| Agent replay, normalized (s, lower is better) | 128.8 | 73.7 | 115.2 |
| Replay, wall / time to first token summed (s) | 101.6 / 96.7 | 51.1 / 46.4 | 78.2 / 70.9 |
| GTT after load / peak (GiB) | 29.5 / 29.7 | 27.9 / 28.9 | 61.1 / 61.6 (its footprint row) |
| MemAvailable after load (GiB) | 83.8 | 89.7 | 20.7 (its footprint row, lowest) |
| Load time (s) | 28.1 | 12.0 | 82.1 |
| Greedy correctness vs A2 (20 prompts) | 8/20 exact, sanity 10/10 → **pass** | reference, sanity 9/10 | not measured |

- The columns are **not three measurements of one thing**: A1 and A2 are the same Qwen4 `UD-Q4_K_XL` file on two engines, A3 is
  the production Qwen3.8-Flash-Next `UD-IQ4_XS-v31` on the Flash-Next engine and is **cited, not re-measured**. It is here as
  the reference point for what halo's serving path does today, not as a third Qwen4 arm.
- The A1/A2 numbers are means of the probe's own iterations inside the row: 3 prefill runs at 4K (522.2 ± 17.4 Strata,
  1131.1 ± 119.4 Vulkan), 3 decode runs at 512 and 32K. Replay, load time and the footprint cells are one run each.
  **Decode 512 is the noisiest cell**: Strata's 512 decode runs were 45.2 / 42.1 / 56.3 t/s (± 7.5) and Vulkan's 47.1 / 83.3 /
  47.5 (± 20.8), so the 512-depth ratio is not claimed; the 32K cells are steadier (41.0–51.3 and 66.3–78.6).
- **The replay is the number an agent feels**, and it is prefill-dominated: 96.7 of the 101.6 s wall is time to first token on
  the Strata arm (46.4 of 51.1 on Vulkan). Normalized, Strata takes 128.8 s against 73.7 s, a 1.75× gap.
- **The footprint difference is not a difference in kind**: 29.7 against 28.9 GiB of GTT at peak, 0.8 GiB apart at peak
  (1.7 GiB after load), on a host where
  the resident Flash-Next model runs an expert cache of 10000 (44 GiB of GTT in use at this session's start, read from the
  host's GTT counter, not a bench row; the 61.6 GiB figure elsewhere is the 20000-cache footprint row). GiB figures are
  `gtt_delta_bytes / 2^30` (delta over an empty GPU, before load) and `mem_available_kb / 2^20`.
- **This repo's pinned llama.cpp `b12927` cannot load the Qwen4 file at all**: it answers `unknown pre-tokenizer type: 'qwen4'`
  (the pin has `src/models/qwen4exp.cpp` but no Qwen4 tokenizer). A2 is therefore a **bench-only b13171 build**, not the pin the
  flake ships or the build lemond serves; serving Qwen4 through the pinned llama.cpp is a follow-up that needs a pin bump of its
  own.
- **Upstream's `STRATA_HALO_Q4` claims are for `.strata` pack builds and were not tested here.** Upstream reports +15–16 %
  decode, +19–21 % MTP and +9–11 % prompt from those paths, measured on **`.strata` pack builds** (`docs/QWEN4_35B.md` §15). A1 is a GGUF build (trunk view
  + PLE table + compat pack); the bench did not run the `.strata` (strata-q4-lite) path at all, so no cell here reproduces or
  contradicts those figures. What the switches did on this arm is inside the A1 row and cannot be separated from it — the
  switch-off engine was not run.
- **One shape probe**: `--prefill 16384` instead of `--prefill auto` changes nothing material — prefill 4K 532.8, decode 512 45.6
  (against 522.2 / 47.9), at a higher peak GTT (31.4 GiB against 29.7).
- **Two discarded A2 attempts, and they are not load timeouts.** The A2 speed row appears three times in this session's
  `rows.jsonl`: the first two wrote `error: "server not ready"` rows and are discarded; the reported row is the third, complete
  one. Their own `server_tail` says why: both were launched with the repo's pinned llama.cpp **b12927**, which refuses the file —
  `unknown pre-tokenizer type: 'qwen4'`, then `failed to load model` — so the server exited at once instead of timing out. The
  re-run on the bench-only b13171 build loaded (A2's correctness row loaded on its first attempt as well). No other row was
  retried.

## Arms

Three arms, one row set each through the same harness. "A1" and "A2" are the labels this session's rows carry; the third column
is a citation.

| arm | engine | model input | drafter | flags |
| --- | --- | --- | --- | --- |
| **A1** rows `q4-A1-A`, `q4-A1-C`, `q4-A1-prefill16k`, smoke `q4-smoke` | this branch's `pkgs/strata/qwen4.nix` = `strata-qwen4-0.2.29`, engine `0.1.77`, upstream `3f72fa282604d2405e00a73c928c5076bc0c0df0`, built `-DSTRATA_GEOMETRY=q4_lite -DSTRATA_HALO_Q4_BUILD=ON`, HIP on the pinned TheRock ROCm 7.14.1 | `--pack` (40-block trunk view from `qwen4_split_gguf.py`, packed with `iq_pack.py --compat-bf16`), `--native`/`--native-dense-gguf` the trunk view, `--ple-gguf` the published shard 2, `--expert-profile` from `make_profile.py --no-base --n-layer 40 --n-expert 256` | `qwen4_mtp_rt.py --experts native` from the file's in-tensor `blk.40` + `terminal/data/draft_vocab.bin` | `--max-context 131072 --prefill auto --spec 2 --spec-min-p 0.5 --kv int8 --mmap-experts --expert-cache 10240 --vram-reserve-mib 700`; env `STRATA_HALO_Q4=1 STRATA_HALO_Q4_EXACT=1` + the gfx1151 hipBLASLt table; `--vision` not set |
| A1 smoke (`q4-smoke`) | same | same | same | same at **8192** context and `--expert-cache 2048`: load 10.0 s, prefill 4K 515.9, decode 512 41.8, GTT 12.5 GiB |
| **A2** rows `q4-A2-A`, `q4-A2-C` | `ggml-org/llama.cpp` tag **`b13171`** (build 13171, commit `1715275`), Vulkan on the same card, **bench-only build**, see Reproduce | shard 1 (`…-00001-of-00002.gguf` as published) directly, no pack | the published MTP sidecar `MTP/mtp-Qwen4-35B-A3B-Q8_0.gguf`, sha256 `09ee7bbed8eb6e8108c4d5eadbfb34f24e899a74ebae65a6675e7b0d660d7cf6` | `-c 131072 --lazy-mode on -ub 2048 -b 2048`, plus the probe's fixed llama-server argv: `-fa on -ctk q8_0 -ctv q8_0 --jinja --metrics --parallel 1` and `--model-draft … --spec-type draft-mtp --spec-draft-n-max 3` |
| **A3** (cited) | Strata **v0.2.15** (`c775728`) — the engine halo serves | `UD-IQ4_XS-v31`, same file and pack as the [v0.2.15 bench](../qwen38-flash-next-strata-v0.2.15-2026-11-16/README.md) | that run's MTP runtime, `--spec 4` | `--prefill auto --spec 4 --spec-min-p 0.5 --kv int8 --mmap-experts --expert-cache 20000`, `-c 131072` |

A1 is a GGUF build of the `q4_lite` engine and A2 is plain llama.cpp; the two do not share a kernel set, a quant layout
(A1 reads a dense trunk view plus a separately mapped PLE table) or a KV cache type (int8 on A1, q8_0 on A2). Compare the arms
as end-to-end serving paths, not knob by knob.

## Footprint

One `A` row per engine at 131072 context, delta over the GPU's state before load (`gtt_delta_bytes`), plus the engine's own
resident set where it is meaningful.

| (halo, 131072 context, after load / peak) | A1 Strata | A2 llama.cpp Vulkan |
| --- | ---: | ---: |
| GTT (GiB) | 29.5 / 29.7 | 27.9 / 28.9 |
| MemAvailable (GiB) | 83.8 | 89.7 |
| Load time (s) | 28.1 | 12.0 |

The Strata arm's `strata` engine process peaks at 25.3 GiB of its own `VmHWM` (the rest of its process group — the Python
`strata-server` — sums to 0.2 GiB) against `llama-server`'s 7.1 GiB: A1's expert cache and its mlocked expert mappings count
against the engine's resident set, while A2's weights stay file-backed in the page cache. The two engines therefore put the same
order of magnitude into GTT by different routes; the two are 0.8 GiB apart at peak (1.7 GiB after load), which on halo is not a
decision input.

## Correctness

`probe.py analyze` over the two correctness rows (`q4-A1-C` against `q4-A2-C`, 20 greedy prompts: 8 code, 6 math, 6 prose), with
the Qwen4 GGUF as tokenizer vocabulary:

- **8/20 greedy-exact** against llama.cpp; median first divergence at **token 3**.
- Sanity set **10/10** on Strata against **9/10** on llama.cpp (Vulkan lost a one-line Python answer to a "Thinking Process"
  preamble — the prompt asked for the output only).
- No degenerate output on either arm (no replacement characters, no looping); every prompt finished on `stop`.
- Harness verdict: **pass**.

The divergence is confined to the 12 math and prose prompts, all of which differ within their first few tokens, and it is
rounding rather than drift: all 8 code prompts are byte-identical and every sanity answer is the same integer. This is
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
- **The `.strata` (strata-q4-lite) pack path** — this bench is the GGUF path only.
- **128K depth** on both Qwen4 arms (prefill and decode), and any depth beyond 32K.
- **Concurrency** (2/4 users), a soak, and tool-call round-trip beyond the probe's single tool-call row (which passed on all three
  measured Qwen4 rows).
- **KL divergence / perplexity** for any arm, against any reference.
- **A3's correctness**, and A3 at any expert cache other than 20000: it is cited, and its own README runs no correctness row.
- **The pinned llama.cpp `b12927` as a Qwen4 arm** — impossible, see the `unknown pre-tokenizer type: 'qwen4'` line above.
- Any repeat of any row.

## Reproduce

The harness preset is `strata-qwen4` in
[`bench-logs/qwen38-flash-next-engine-bakeoff-2026-10-05/run.sh`](../qwen38-flash-next-engine-bakeoff-2026-10-05/run.sh) (A1); A2
uses that file's `vulkan-q4kxl` preset with a bench-only server build. `$WORK` is outside the repo (this session:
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

A3 is a citation, not a row in this session: its numbers are the v0.2.15 column of
[`qwen38-flash-next-strata-v0.2.15-2026-11-16`](../qwen38-flash-next-strata-v0.2.15-2026-11-16/README.md), measured on the same
host, model and flags stated in that README, with that run's own `rows.sh`. It has **no correctness row**.
