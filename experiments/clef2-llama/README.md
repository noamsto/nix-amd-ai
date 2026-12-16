# Clef 2 on upstream llama.cpp (throwaway, #414)

Serves Cloudflare's Clef 2 through `llama-server`'s `/v1/systemone` (llama.cpp b13363, the flake's pin) and compares it
with the Strata spike on the same records and the same BF16 reference. Write-up:
[`docs/research/clef2-llama.md`](../../docs/research/clef2-llama.md). Nothing here is a flake output; it needs only
`python3` (stdlib), `curl` and the flake's `llama-cpp-vulkan` / `llama-cpp-rocm`.

| File | What it is |
|---|---|
| `common.py` | Record loader, `/v1/systemone` client, mapping of llama.cpp answers onto the reference's `{options, probs, winner}` |
| `run.py` | Posts all 20 records from `../clef2-strata/records.jsonl` verbatim; writes `results/answers-<label>.json` |
| `compare.py` | Winner agreement and \|Δp\| against `../clef2-strata/results/reference.json` -> `results/agreement-<label>.json` |
| `bench.py` | ~2K-token request, 3 warm-ups + n = 30: p50/p95, server RSS, lemonade decode before and during |
| `measure.sh` | One configuration end to end (start server, answers, agreement, bench, stop) |

`agreement-q8_0.json` is the Q8_0 Vulkan run (the first one, labelled before the backend was in the label); every
other file is `<quant>-<backend>`. `agreement-strata-check.json` runs `compare.py` on the committed Strata Balanced
answers: it must give 52/55, which shows the option-order and noul P(true) conventions match the reference's.
Latency runs are `latency-<quant>-<backend>.json`.

## Repeat

```fish
set rev 0f829642292033e265c970c513f618e83ae95078
uvx --from huggingface_hub hf download ggml-org/Clef-2-GGUF \
    --revision $rev Clef-2-Q8_0.gguf Clef-2-Q4_K_M.gguf
set vk (nix build .#llama-cpp-vulkan --no-link --print-out-paths)
set rocm (nix build .#llama-cpp-rocm --no-link --print-out-paths)
cd experiments/clef2-llama
./measure.sh $vk vulkan Clef-2-Q8_0.gguf q8_0
./measure.sh $rocm rocm Clef-2-Q8_0.gguf q8_0
./measure.sh $vk vulkan Clef-2-Q4_K_M.gguf q4_k_m
./measure.sh $rocm rocm Clef-2-Q4_K_M.gguf q4_k_m
python3 compare.py --label strata-check \
    --answers ../clef2-strata/results/bridge-balanced.json
```

The server command `measure.sh` runs (text only, no `--mmproj`):

```fish
llama-server -m Clef-2-Q8_0.gguf --host 127.0.0.1 --port 13330 \
    -ngl 99 -c 4096 -b 4096 -ub 4096
```

A decision model evaluates the whole prompt in one batch, so `-ub` must exceed the longest prompt (2,028 tokens
here). `bench.py` holds `$XDG_RUNTIME_DIR/halo-gpu-bench.active`, waits while a live pid holds it, exits 3 on a
marker whose holder is dead (it never deletes one), waits for loadavg < 4, and takes lemonade decode samples only
after lemonade has reported no busy model for 30 s. It expects lemonade on `localhost:13305`.
