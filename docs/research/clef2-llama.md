# Clef 2 on upstream llama.cpp vs Strata (#414)

Question: should the Clef service run on llama.cpp's `/v1/systemone` (b13363, the flake's pin) instead of the patched
Strata bridge ([clef2-strata.md](clef2-strata.md))?

Host for every **[halo]** number: halo, Ryzen AI MAX+ 395 (gfx1151), 128 GB, with lemonade serving
`Qwen4-35B-A3B-MTP` on the same iGPU. **[published]** marks a number from a model card. Weights:
`ggml-org/Clef-2-GGUF@0f829642292033e265c970c513f618e83ae95078`, `Clef-2-Q8_0.gguf` (49.1 GB) and
`Clef-2-Q4_K_M.gguf` (33.0 GB). Scripts and raw results: [`experiments/clef2-llama/`](../../experiments/clef2-llama/README.md).

**Recommendation:** run Clef on llama.cpp with Q4_K_M. It matched the BF16 reference on 55/55 questions with p50 1.50 s
and the same decode hit as Strata, and it removes the Strata patch, the Python bridge, and the BF16 head shard and tokenizer
downloads (Q4_K_M is one 33 GB file). One run per row, so treat 55/55 against 54/55 as a tie.

## Request mapping

`/v1/systemone` takes the SystemOne body, so every `records.jsonl` body posts as it is. Differences:

| Field | Mapping |
|---|---|
| `model` | Sent; a one-model server ignores it |
| `state` (string or object) | An object is given to the model as JSON text. The reference rendered it through `encode_record`, so the prompt text may differ; token counts were not compared per record |
| `noul` without `criteria` | Optional in the spec, 1:1 |
| `choice` answer | `choice` + `probabilities` by option name; compared in the reference's option order (sorted) |
| `noul` answer | Only P(true) (`noul`); P(false) = 1 - P(true), winner = P(true) >= 0.5 |
| `score` answer | `probabilities` keyed by level index; winner = highest level probability, as in the reference |

A prompt must fit one ubatch, so the server runs with `-c 4096 -b 4096 -ub 4096`.

## Agreement **[halo]**

20 records, 55 questions, against the BF16 reference. Strata row recomputed with the same `compare.py`: 52/55.

| Build | Agree | choice / noul / score | max \|Δp\| | mean per-question max \|Δp\| |
|---|---|---|---|---|
| Q8_0 Vulkan | 54/55 | 25/25, 22/22, 7/8 | 0.102 | 0.0145 |
| Q8_0 ROCm | 53/55 | 24/25, 22/22, 7/8 | 0.133 | 0.0143 |
| Q4_K_M Vulkan | **55/55** | 25/25, 22/22, 8/8 | 0.159 | 0.0157 |
| Q4_K_M ROCm | **55/55** | 25/25, 22/22, 8/8 | 0.121 | 0.0145 |
| Strata Balanced (spike) | 52/55 | 24/25, 21/22, 7/8 | 0.151 | 0.0178 |

The misses (`doc-constraints/clarity`, `pane-perm/pane_state`) are questions where the reference's top probability
is 0.46 and 0.63. Q4_K_M beating Q8_0 is noise on 55 questions, not a quality ordering. Published for Clef 2 itself:
49/49 and probability MAE 0.00291 on an H200 with Strata Balanced [published].

## Latency, memory, decode **[halo]**

One 2,028-token request with 5 questions, 3 warm-ups, n = 30 sequential, lemonade idle before and after the
timed loop (health reported no busy model); loadavg 2.5-3.6 at the start. Lemonade decode is one 192-token request
before and while Clef requests ran back to back.

| Build | p50 / p95 | GTT after load | server RSS peak | lemonade decode, quiet -> during |
|---|---|---|---|---|
| Q8_0 Vulkan | **1,602** / 1,635 ms | +35.2 GiB | 11.0 GiB | 52.7 -> 24.3 tok/s |
| Q8_0 ROCm | 1,855 / 2,214 ms | +35.8 GiB | 12.1 GiB | 55.3 -> 22.5 tok/s |
| Q4_K_M Vulkan | 1,853 / 1,936 ms | +20.8 GiB | 12.0 GiB | 56.0 -> 26.0 tok/s |
| Q4_K_M ROCm | **1,503** / 1,534 ms | +19.9 GiB | 11.0 GiB | 56.0 -> 28.6 tok/s |
| Strata Balanced (spike) | 1,415 / 1,492 ms | +23.1 GiB | 0.6 + 1.0 GiB | 54.6 -> 27.3 tok/s |

The best build per quant is Q8_0 Vulkan and Q4_K_M ROCm; neither backend wins both quants, and the rows are single
runs. Loadavg rose to 4.3 by the end of the Q4_K_M Vulkan row, which may explain its slower p50. Lemonade here was
`Qwen4-35B-A3B-MTP`, the spike's resident model, and the host was quiet for every number above. An earlier
Q8_0 Vulkan attempt ran while another agent was using lemonade; its numbers were discarded.

## Side by side with Strata Balanced

| | Strata Balanced | llama.cpp Q4_K_M (ROCm) | llama.cpp Q8_0 (Vulkan) |
|---|---|---|---|
| Agreement | 52/55 | 55/55 | 54/55 |
| p50 per 2K-token request | 1,415 ms | 1,503 ms | 1,602 ms |
| Lemonade decode | 54.6 -> 27.3 | 56.0 -> 28.6 | 52.7 -> 24.3 |
| Weights | 22.6 GB pack + PLE sidecar + BF16 head and lm_head shard | 33 GB | 49 GB |
| Code carried | Strata patch + Python bridge | none | none |

Decode still roughly halves while Clef runs on either engine: the contention is the iGPU, not the engine.

## Not measured

- The service layer: `pkgs/clef2` has idle unload and a scheduler; llama-server's router/sleep behaviour was not tried.
- Chunking and longer prompts: a prompt above `-ub` is not served as one batch.
- Images (the mmproj files), other quants, repeat runs, calibration against labels.
