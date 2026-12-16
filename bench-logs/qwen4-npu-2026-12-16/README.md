# Qwen4-35B-A3B on the Strix Halo NPU (FastFlowLM 1.0.16) against the iGPU (#417)

Every number is from **halo (Ryzen AI MAX+ 395, XDNA2 NPU, 8 columns, NPU FW 1.1.2.65, amdxdna 0.10, kernel 7.3.8)**, measured
**2026-12-16**, FastFlowLM `flm` v1.0.16 (`pkgs/fastflowlm`), `--pmode` left at its default (`performance`). Nothing here transfers to
other hosts. **The host was not idle**: lemond kept serving live local-lane workers on the iGPU (resident Qwen4-35B-A3B, llama.cpp
Vulkan) the whole time, loadavg 4–25 (recorded per row as `loadavg1`). lemond and clef2 were not touched. One run per row, no
repeats, so differences of a few percent are not claimed.

Models: `qwen4:35b-a3b` (`model.q4nx` 22.2 GB plus the ~21.8 GB `engram` Q8_0 table, 42 GB on disk) and `qwen4-dflash2:35b-a3b`
(speculative; a 406 MB drafter on top of `qwen4:35b-a3b`). `qwen4-lowmem` was not measured. Weights were pulled with `flm pull`
into FLM's default store (`~/.config/flm`); no lemonade/oflm pull was run.

## Verdict

**The NPU runs Qwen4-35B-A3B at about 14 t/s decode (10 t/s at ~40K context) and 640–690 t/s prefill, against ~50–59 t/s decode and
~760–1130 t/s prefill on the iGPU (cited from [`qwen4-35b-a3b-strata-2026-12-12`](../qwen4-35b-a3b-strata-2026-12-12/README.md): 761.6 is Strata's `.strata` pack, 1131.1 llama.cpp Vulkan, not re-measured here), so it is not a replacement for the iGPU engine. It is a usable second local slot**: it
loaded in 26 s, held 14 t/s at short context, and ran beside the live iGPU resident. The iGPU measured 50.1 t/s during that run against 57–61 when quiet, a possible ~12–18 % cost that this run cannot separate from lemond's own worker load (the 49.6–51.5 runs before it were queued behind other work). In one single-run comparison on a shared host, package power was about 16 W above the idle-loaded baseline (not an NPU-only figure). Good fits:
a background / low-priority agent lane or a long-prompt batch job that should not queue behind lemond; poor fits: anything
latency-sensitive at context above ~16K (TTFT 29 s at ~20K tokens, 78 s at ~40K). `qwen4-dflash2` raised short-context decode to
19.6 t/s (+35 %) but the gain shrinks with depth (13.1 vs 14.1 at 5.5K, 10.8 vs 12.5 at 20K, i.e. below the plain model on these
prompts). Not wired into lemond or the dispatcher (out of scope).

## Results (`flm serve`, port 52700/52701, `--ctx-len 40960`, 128 output tokens unless noted)

Prompts are repository text with a unique first line (no prefix-cache hit: `cached_tokens` 0 on every row). Prompt tokens come from the
server's `usage`, not an estimate (the 4000/8000/16000/32000 *targets* became 5.5K/10.2K/19.9K/39.6K tokens). Prefill t/s is
prompt tokens divided by time to first streamed token. Decode t/s is (completion tokens − 1) over the post-first-token time.

| `qwen4:35b-a3b` | prompt tokens | TTFT (s) | prefill (t/s) | decode (t/s) | package W mean | loadavg1 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| first request after load ("cold") | 282 | 1.92 | 146.9 | 10.4 | 96.2 | 25.3 |
| warm, short | 301 | 1.33 / 1.13 | 226.5 / 265.9 | 14.0 / 14.5 | 92.6 / 82.6 | 6.9 / 7.1 |
| ~5K | 5,482 | 8.55 | 640.8 | 14.1 | 74.3 | 9.1 |
| ~10K | 10,196 | 14.87 | 685.9 | 14.0 | 70.9 | 9.3 |
| ~20K | 19,895 | 29.45 | 675.6 | 12.5 | 91.8 | 12.9 |
| ~40K | 39,643 | 78.5 | 505.0 | 10.1 | 110.1 | 15.3 |

| `qwen4-dflash2:35b-a3b` | prompt tokens | TTFT (s) | prefill (t/s) | decode (t/s) |
| --- | ---: | ---: | ---: | ---: |
| first request after load | 302 | 2.06 | 146.3 | 12.2 |
| warm, short | 302 | 1.24 | 244.3 | 19.6 |
| ~5K | 5,482 | 8.92 | 614.7 | 13.1 |
| ~20K | 19,894 | 30.88 | 644.2 | 10.8 |

- **Cold compile.** The 26.0 s (plain) / 13.1 s (dflash2) is the model load at `flm serve` start; the first request then took 1.9 s
  TTFT against 1.1–1.3 s warm. No separate NPU compile-to-cache stall appeared (the kernels were already cached on this host
  from earlier FLM runs), so a fresh machine may see more.
- **Memory.** FLM's RSS peaked at 41 GiB during load and settled at 26.3–27.5 GiB for the plain model (28 GiB with the drafter);
  the weights are 42 GiB on disk. `MemAvailable` never fell below 37 GiB for the plain model with the iGPU resident also loaded; the dflash2 runs dropped to 9.8 GiB available (22.7 / 12.7 / 9.8 / 10.5), little room for a build beside it. Load times (26.0 s, 13.1 s) come from the server's start-up log, which is not committed.
- **Context ceiling.** The server was started at `--ctx-len 40960` (40,960-token KV) and the ~40K row filled 39.8K of it; larger
  contexts were not tried. Prefill throughput drops 25 % between 20K and 40K tokens.
- **Power (RAPL package, `intel-rapl:0` `package-0`).** Package power includes the CPU and the live iGPU load, so it is not an
  NPU-only figure. Idle with the model loaded and no request: **41.2 W** (30 s, loadavg 4.5–4.9, `results/power_npu_idle.txt`).
  The same host decoding 244 tokens on the NPU alone: **57.5 W mean, 77.1 W max** (+16 W). The 96.2 W in the cold row is that request's mean power at loadavg 25.3 (the iGPU workers were busy), not an idle baseline. A true idle (nothing resident) was not
  measurable on this host because lemond is always serving.

## Concurrency row: NPU decode while the iGPU serves

The iGPU side is a 300-token request to lemond's resident `Qwen4-35B-A3B-MTP` (llama.cpp Vulkan, `igpu_decode.py`), concurrent with a
512-token NPU request (`qwen4:35b-a3b`; both stopped early at 244 and 267 tokens).

| | NPU decode (t/s) | iGPU decode (t/s) | package W mean |
| --- | ---: | ---: | ---: |
| NPU alone (iGPU quiet apart from live traffic) | 14.5 | — | 57.5 |
| iGPU alone, quiet (4 runs, 3 after the test) | — | 57.2–61.4 | — |
| iGPU alone, under live worker load (2 runs, before) | — | 49.6–51.5 | — |
| **both at once** | **13.5** (−7 %) | **50.1** | **79.9** (max 125.6) |

The NPU lost about 7 %. The iGPU's 50.1 t/s is 12–18 % under the quiet runs (57.2–61.4) and level with the earlier runs that were queued behind other work, so an iGPU cost from the NPU is possible and not separable here (single runs, lemond serving other callers); the earlier Strix Halo finding
(1B NPU beside a 7B ROCm iGPU: no iGPU cost) is consistent with it, not confirmed for this model.

## Reproduce

Needs a readable `energy_uj` (the user must be able to read `/sys/class/powercap/*/energy_uj`) and `python3`. The ~42 GB pull takes
~25 min.

```sh
flm pull qwen4:35b-a3b                 # ~42 GB into FLM's default store
flm pull qwen4-dflash2:35b-a3b         # ~0.4 GB
bench-logs/qwen4-npu-2026-12-16/idle_power.sh 30          # idle package W (model loaded, no request)
flm serve qwen4:35b-a3b --port 52700 --ctx-len 40960 &    # then, per row:
python3 -I bench-logs/qwen4-npu-2026-12-16/probe.py 52700 qwen4:35b-a3b ctx4000 4000
python3 -I bench-logs/qwen4-npu-2026-12-16/probe.py 52700 qwen4:35b-a3b ctx32000 32000
flm serve qwen4-dflash2:35b-a3b --port 52701 --ctx-len 40960 &
python3 -I bench-logs/qwen4-npu-2026-12-16/probe.py 52701 qwen4-dflash2:35b-a3b d2-ctx200 200 --max-tokens 256
# concurrency: run probe.py on the NPU and igpu_decode.py <lemond port> <model> 300 at the same time
```

The files beside this README: `probe.py` (streaming probe: TTFT, prefill, decode, RAPL watts, memory; one JSON line per request),
`igpu_decode.py`, `idle_power.sh`, and `results/` (the per-row JSON lines, the iGPU runs, idle power and loadavg snapshots). Raw server
logs and transcripts are not committed (they carry prompts and one line per chunk); the JSON lines keep every number quoted above.
