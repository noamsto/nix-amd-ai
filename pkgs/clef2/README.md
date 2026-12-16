# clef2-service

Cloudflare's [Clef 2](https://huggingface.co/Cloudflare/clef-2) answers closed questions about a piece of text:
choice, score (a graded scale) and yes/no. Each answer comes with calibrated probabilities. This package serves
those answers on a Strix Halo iGPU (gfx1151). Strata runs the quantized backbone, and Cloudflare's BF16 decision
head runs on the CPU. The [spike](../../docs/research/clef2-strata.md) found this setup matches the full BF16 model.

```
client ──HTTP──▶ clef2-server (Python, CPU)                 strata-q4-lite --hidden - (iGPU)
                  validate ─▶ scheduler ─▶ tokenize ─ ids ─▶ prefill, final hidden states [P, 2048] f32
                                          ◀──────────── file in --scratch
                  JointSchemaHead (BF16, CPU) + lm_head rows (mmap) ─▶ SystemOne answers
```

| Program | What it does |
|---|---|
| `clef2-server` | The HTTP service (below) |
| `clef2-check` | Checks `/health`, then sends a sample CI-triage request and checks the answers' shape; `--health-only`, `--wait N` |

The engine is the flake's `strata-q4lite` with [`strata-hidden.patch`](strata-hidden.patch), available as
`clef2-service.engine`. It is gfx1151-only and built against the TheRock SDK, so CI does not build this package.

## Weights

The weights are not in the store. Fetch them once (about 48 GB):

```fish
hf download Xylolabs/clef-2-Strata \
    --revision de14b9a636680a3e8466562c7bd8ef4c5e6d4deb \
    clef-2-Balanced.strata clef-2-PLE-Q8_0.gguf \
    joint_head.safetensors joint_head_config.json \
    joint_schema_model.py 'tokenizer/*'
hf download Cloudflare/clef-2 \
    --revision 0fe0dd34811ce7402715d7f37ea48ae3147394df \
    model-00032-of-00033.safetensors
```

- `--strata-dir`: the Xylolabs snapshot. Balanced is the smallest tier that matched the BF16 model; Compact did
  not. Its `joint_head*` and `joint_schema_model.py` are sha256-identical to Cloudflare's, and the server logs the
  head's sha256 when it loads.
- `--lm-head`: Cloudflare's shard holding the BF16 `lm_head.weight` rows that the head builds its option vectors
  from. The server memory-maps it.

```fish
clef2-server --strata-dir $snapshot --lm-head $shard     # 127.0.0.1:13320
clef2-check
```

The tokenizer is imported from the read-only snapshot as a package, not through `trust_remote_code`, which
writes a modules cache first. So the server runs under `ProtectHome=read-only` and `ProtectSystem=strict` with no
writable `HOME`. Give it a tmpfs for `--scratch` (the default is `$RUNTIME_DIRECTORY`, else the temp dir) and
`render`/`video` group access to the GPU.

## API

`GET /health` never touches the GPU:

```json
{"status": "ok", "engine": "loaded", "served": 41, "waiting": 0, "idle_s": 1.6, "idle_unload_s": 300.0,
 "duty_cycle": 0.25, "pack": "clef-2-Balanced.strata", "max_ctx": 8192}
```

`POST /v1/systemone` takes Cloudflare's SystemOne request body, the shape `joint_schema_model.systemone()`
takes:

```json
{
  "model": "clef-2",
  "state": {"job": "build-slice (main)", "log_tail": "…"},
  "questions": {
    "failure": {"type": "choice", "instructions": "What kind of CI failure is this?",
                "criteria": {"flaky": "…", "test_failure": "…", "build_error": "…", "infra": "…"}},
    "rerun": {"type": "noul", "instructions": "Would simply re-running the job likely make it pass?"}
  }
}
```

`state` can be any JSON value: a string passes through as is, and anything else is rendered as compact JSON.
Question types:

- `noul`: yes/no. Optional `criteria` override the `true`/`false` descriptions.
- `choice`: `criteria` maps each option to its description.
- `score`: `criteria` is an ordered list of level descriptions.

Each answer is upstream's `systemone_answer`. The response adds usage and timing:

```json
{
  "model": "clef-2",
  "answers": {
    "failure": {"type": "choice", "choice": "flaky", "confidence": 0.9743,
                "probabilities": {"flaky": 0.9743, "test_failure": 0.0015, "build_error": 0.0107, "infra": 0.0135}},
    "rerun": {"type": "noul", "noul": 0.9279}
  },
  "usage": {"input_tokens": 668, "output_tokens": 0, "truncated": false},
  "timing_ms": {"engine": 1078.6, "prefill": 1045.9, "head": 43.5}
}
```

A `score` answer is `{"score": <expected level>, "confidence", "legend", "probabilities"}`. Errors are JSON
`{"error": …}`:

| Status | When |
|---|---|
| 400 | Invalid body, or images/videos (there is no vision path) |
| 413 | Body over 1 MiB, or a schema that alone exceeds `--max-ctx` (8192 tokens). A longer `state` is cut and `usage.truncated` is set |
| 503 + `Retry-After` | Queue full, or the wait passes `--queue-timeout` |
| 500 | The engine failed, or ran past `--engine-timeout` (300 s) and was killed; it is restarted on the next request |

## Sharing the iGPU

| Flag | Default | What it does |
|---|---|---|
| (start) | first request | The engine loads its 23 GiB pack only when used: ~30 s cold from disk, ~10 s from page cache |
| `--idle-unload` | 300 s | Stops the engine after this long without a request, which frees the GTT |
| `--max-queue`, `--queue-timeout` | 4, 60 s | One decision at a time; others wait in a short queue |
| `--duty-cycle` | 0.25 | After a decision that kept the GPU busy t s, the next one starts ≥ t·(1/duty − 1) s later |

The duty cycle protects a model that shares the iGPU. Measured on a Strix Halo (Ryzen AI MAX+ 395, Radeon 8060S,
128 GB) beside lemonade serving `Qwen4-35B-A3B` (UD-Q4_K_XL, Vulkan). Each sample is one 192-token greedy decode;
each Clef request is 2,083 tokens with 5 questions; the host was otherwise quiet.

| Clef load | Decode tok/s, mean (min) |
|---|---|
| engine unloaded | 54.4 (51.3) |
| one decision every 30 s | 53.5 (43.2) |
| back to back, `--duty-cycle 0.25` | 53.6 (47.5) |
| back to back, `--duty-cycle 1` | 30.0 (28.4) |

On that host, prefill took a median of 0.9–1.3 s for 700–1,100-token requests and 1.3–2.0 s for 2K tokens. Run
through this server, the spike's 20 records give the same 55 winners as the spike's bridge, with a maximum
probability difference of 0.0000.
