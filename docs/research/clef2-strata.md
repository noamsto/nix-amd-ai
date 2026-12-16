# Clef 2 decisions on Strix Halo through Strata (spike, #401)

Question: can halo serve Cloudflare's Clef 2 decisions with Strata running the quantized backbone and Cloudflare's
BF16 `JointSchemaHead` on top, with answers that match the reference and an acceptable latency?

Host for every measured number: halo, AMD Ryzen AI MAX+ 395 (Strix Halo, Radeon 8060S, gfx1151), 128 GB, shared
with lemonade serving `Qwen4-35B-A3B-MTP` (llama.cpp, Vulkan) on the same iGPU. **[halo]** marks a number
measured here. **[published]** marks one taken from a model card. Scripts, records and raw outputs are in
[`experiments/clef2-strata/`](../../experiments/clef2-strata/README.md).

## Verdict: GO (Balanced tier), no kill criterion fired

| Kill criterion (pre-registered) | Result | Fired? |
|---|---|---|
| K1: hidden states need more than ~½ day of engine work | 48-line patch; hidden states match BF16 at median cosine 0.960–0.967 on Balanced **[halo]** | no |
| K2: winner agreement below 45 of ~50 on the best tier that fits | Balanced **52/55 (94.5 %)**; 55/55 with 256-token prefill chunks **[halo]** | no |
| K3: warm p50 above 2 s per request | Balanced **p50 1,415 ms** on a quiet host; 1,443 and 1,555 ms under load (~2K tokens, 5 questions) **[halo]** | no |

The best tier that fits is **Balanced**, not Compact. **Compact misses on its own**: 49/55 (89.1 %) agreement,
which is under the 90 % line, and median hidden-state cosine 0.88 **[halo]**. A GO needs Balanced (22.6 GB).

The cost is the iGPU. While the bridge answered back-to-back requests, the resident model's decode fell by about
half: 54.6 to 27.3 tok/s on a quiet host, 43.3 to 26.0 and 52.5 to 22.3 tok/s under load **[halo]**. Plan for occasional triage calls, not a
continuous stream, beside the agent lane.

## How the pieces fit

- **Backbone:** `strata-q4-lite` from Niko1221/Strata **v0.2.29** (`3f72fa282604d2405e00a73c928c5076bc0c0df0`, the
  tree the flake's `strata-q4lite` already pins), plus
  [`strata-hidden.patch`](../../pkgs/clef2/strata-hidden.patch). The engine already computes the
  final hidden state of every position: `f_final` runs the last hyper-connection mixer into `I.x` for all rows,
  and only the head is limited to the last row. Nothing wrote that state out, and the `--capture-dir` test
  hook copies every intermediate of every layer. The patch adds `Q4Engine::last_hidden()` (a D2H copy of `I.x`)
  and a `--hidden FILE|-` mode: one `{"id","ids","out"}` JSON line in, `[P][2048]` f32 out, `done <id> <P> <ms>`
  on stdout. A Python process keeps one engine warm over a pipe. In transformers 5.27.1, `Qwen4MoeTextModel`
  also ends with `hyper_connection_mixer`, so the two tap points are the same tensor. Built by
  `experiments/clef2-strata/engine.nix` (`pkgs/strata` unchanged); the patch now lives in `pkgs/clef2/` and the
  engine is the flake's `clef2-service.engine`.
- **Weights:** `Xylolabs/clef-2-Strata@de14b9a6`: `clef-2-Balanced.strata` (and `clef-2-Compact.strata`), PLE
  sidecar `clef-2-PLE-Q8_0.gguf`, tokenizer (checked byte-identical to upstream's).
- **Engine flags:** env `STRATA_HALO_Q4=1`; `--kv fp16 --max-ctx 8192 --max-tokens 2048`, `--ple-io mmap`
  (Balanced) or `--ple-io ram` (Compact). Chunks never end in a 1-token tail, which would take the decode-graph
  path.
- **Head:** Cloudflare's `joint_schema_model.py` from `Cloudflare/clef-2@0fe0dd34`, imported unmodified.
  `JointSchemaHead(**joint_head_config.json)`, `load_state_dict(load_file("joint_head.safetensors"),
  strict=True)`, BF16, CPU. Its lexical option vectors use upstream's BF16 `lm_head.weight` rows, memory-mapped.
  Input: Strata's f32 hidden states cast to BF16, the same as the reference feeds its head.
  Code: `clefio.load_head` and `bridge.Bridge.decide`.
- **Reference:** BF16 `Cloudflare/clef-2` on the CPU (16 threads, torch 2.15, transformers 5.27.1) through
  `ClefModel.forward` unmodified. It runs in a `systemd-run --user --scope -p MemoryMax=40G` scope with weights
  memory-mapped rather than copied. The one deviation: the 128-shard PLE n-gram table (~41 GB) is gathered row
  by row from its mapped shards instead of being concatenated in RAM. A boundary-row check against a direct
  safetensors read passed **[halo]**. It took ~1,289 s for all 20 records (42–103 s each) **[halo]**.

## Agreement (K2)

Twenty SystemOne records, 55 questions (25 choice, 8 score, 22 noul): GitHub issue triage, agent-pane state, CI
log triage, review and prose. They were written and committed before any model ran. Xylolabs did not publish
their 20 records, so this set is different. K2's "45 of ~50" is applied as 90 % (≥ 49.5 of 55).

| Tier | Agree **[halo]** | choice / noul / score | max \|Δp\| | mean per-question max \|Δp\| | Xylolabs **[published]** (H200, 49 q) |
|---|---|---|---|---|---|
| Balanced | **52/55** | 24/25, 21/22, 7/8 | 0.151 | 0.018 | 49/49, prob MAE 0.00291 |
| Compact | 49/55 | 25/25, 19/22, 5/8 | 0.398 | 0.056 | 48/49, prob MAE 0.01166 |
| Balanced, `--max-tokens 256` | **55/55** | 25/25, 22/22, 8/8 | 0.124 | 0.013 | — |

Every Balanced miss is a question the reference itself was unsure of. The reference's top probability on those
three is 0.46–0.63. Raw per-question probabilities: `results/reference.json` and `results/bridge-<tier>.json`;
agreement: `results/agreement-<tier>.json`.

Xylolabs' agreement is not this measurement. Their BENCHMARKS.md decoded each `.strata` file back to BF16
weights and ran PyTorch, so it never ran the Strata engine. The numbers here are the first through the engine
itself, with its kernels and the Strix Halo paths.

Chunked prefill **[halo]**: a request longer than `--max-tokens` is prefilled in several chunks. The 55/55 row
above forces that path (records of 340–680 tokens in 256-token chunks), so multi-chunk answers match BF16 as
well as single-chunk ones do. The engine's numerics depend on the chunking, though. On the 2,028-token latency
record, two runs with one chunk were bit-identical, but 256-token chunks against one chunk gave median cosine
~0.976 and minimum 0.54, spread evenly over every block including the first. Turning the Halo Q4 kernels off
(`STRATA_HALO_Q4=0`), still in one chunk, moves the states by the same median 0.976. Read this as quantized
kernels that round differently per launch shape, not a chunk-boundary bug; `bridge.py chunks` reproduces it
(`results/chunking-balanced.json`). Chunking also costs time: the median K2 request spent 409 ms in the engine
in one chunk and 502 ms in 256-token chunks.

Hidden-state check (K1b, three records, against the reference's `last_hidden_state`) **[halo]**:

| Tier | median cosine | p05 cosine | last position | median rel. L2 | channel RMS ratio |
|---|---|---|---|---|---|
| Balanced | 0.960–0.967 | 0.83–0.86 | 0.97–0.99 | 0.26–0.28 | 0.997–1.007 |
| Compact | 0.875–0.888 | 0.60–0.67 | 0.93–0.94 | 0.47–0.51 | 0.972–0.987 |

The pre-registered K1b line was median cosine ≥ 0.9. Compact misses it, but the errors are spread across all
positions, norms match (ratio 0.998), and Balanced passes. That pattern points to Compact's quantization, not
the tap. Compact's published mean KL is 0.52 against Balanced's 0.066 **[published]**.

## Latency, memory, interference (K3)

One request: a 2,028-token issue thread and 5 questions; 3 warm-ups, then n = 30 sequential requests.
Balanced, `results/latency-balanced-run{1,2,3}.json` **[halo]**:

| | run 1 | run 2 | run 3 |
|---|---|---|---|
| end-to-end p50 / p95 | **1,443 / 1,648 ms** | **1,555 / 1,789 ms** | **1,415 / 1,492 ms** |
| engine (prefill + D2H + file) p50 | 1,361 ms | 1,466 ms | 1,339 ms |
| head on CPU p50 | 77 ms | 78 ms | 69 ms |
| tokenize p50 | 5 ms | 5 ms | 5 ms |
| engine start to first answer | 9.7 s | 9.0 s | 9.3 s |
| loadavg start → end | 3.9 → 8.7 | 3.5 → 11.1 | 3.6 → 3.7 |

Every row waited for the halo load gate (1-minute loadavg < 4) before it started. Runs 1 and 2 ended well above
it because other work on the host started mid-row; run 3 stayed quiet throughout and is the cleanest figure.
Run 3 is also the first with the "before" decode sample taken inside the gate (runs 1 and 2 took it a few
seconds earlier, outside). On the K2 records
(340–680 tokens), Balanced's median request took 437 ms **[halo]**.

Memory **[halo]**: GTT +23.1 GiB (Balanced pack on the iGPU); engine RSS 0.6 GiB; Python 1.0 GiB; MemAvailable
fell 23.3–28.5 GiB, which includes the memory-mapped PLE pages. That is within the ~45 GB budget. Compact's
latency and memory were not benched, because it already fails K2.

Interference **[halo]**: one 192-token decode on the resident `Qwen4-35B-A3B-MTP`, through lemonade, before and
while the bridge looped requests: 43.3 → 26.0 tok/s (run 1), 52.5 → 22.3 tok/s (run 2) and 54.6 → 27.3 tok/s
(run 3). Prefill-heavy
decisions and the agent lane's decode compete for the same iGPU.

## Not measured

- Ultra (28.1 GB) with the PLE in RAM would break the budget. It was not tried, and the spike stopped at the
  first passing tier.
- The PLE-Q4 sidecar, `--kv int8`, `STRATA_HALO_Q4_EXACT=1`, a newer Strata tag (upstream is at v0.2.32), and
  images (Clef's vision path).
- Agreement on states longer than ~2K tokens. The multi-chunk path is checked only on short records split into
  256-token chunks. Latency is prefill-bound, so it should grow roughly linearly with length.
- Calibration (ECE) against labels. This spike compares to BF16 Clef, not to ground truth.

## Next steps (owner's call)

Done since: the `clef2-service` package serves these decisions behind `/v1/systemone`
([`pkgs/clef2/README.md`](../../pkgs/clef2/README.md), #405).

1. Decide whether ~1.4 s per 2K-token decision and the decode slowdown under load are acceptable for the
   triage and pane-classification jobs. If they are, the smallest serving shape is this patch plus a
   `/v1/systemone` endpoint in front of the warm engine and head. Rough size: 1–2 days, unmeasured.
   Niko1221/Strata#3643 proposed that endpoint upstream and was closed stale. Carrying it is ongoing work per
   Strata bump.
2. If the iGPU contention is the blocker, measure Clef-flash or the upstream llama.cpp `/v1/systemone` path
   (not done here, by scope) before building anything.
3. Do not use Compact for decisions. It fails both the hidden-state and agreement lines.
