# Strata backend: provisioning and runtime detail

The README ([Opt-in Strata backend](../README.md#opt-in-strata-backend-strix-halo)) has the setup and options. This page holds the longer provisioning, sampling, memory and limits notes. Measurements and the build are in [`bench-logs/qwen38-flash-next-strata-2026-10-06`](../bench-logs/qwen38-flash-next-strata-2026-10-06/README.md), quality in [`bench-logs/qwen38-flash-next-strata-quality-2026-10-07`](../bench-logs/qwen38-flash-next-strata-quality-2026-10-07/README.md) the soak in [`bench-logs/qwen38-flash-next-strata-soak-2026-10-08`](../bench-logs/qwen38-flash-next-strata-soak-2026-10-08/README.md) the v0.2.15 bump in [`bench-logs/qwen38-flash-next-strata-v0.2.15-2026-11-16`](../bench-logs/qwen38-flash-next-strata-v0.2.15-2026-11-16/README.md) and the Qwen4 engine on v0.2.29 in [`bench-logs/qwen4-35b-a3b-strata-2026-12-12`](../bench-logs/qwen4-35b-a3b-strata-2026-12-12/README.md).

## Model and provisioning

`model` defaults to the Flash-Next GGUF pinned in `pkgs/strata/sources.nix` (`unsloth/Qwen3.8-Flash-Next-GGUF` for `UD-IQ4_XS-v31` and `UD-IQ4_XS`, `ISTA-DASLab/Qwen3.8-Flash-Next-GSQ-RCO-GGUF` for `GSQ-RCO-IQ3_S`; quant chosen by `strata.quant`; the default `UD-IQ4_XS-v31` is Unsloth's 2026-11-04 "Dynamic v3.1" IQ4_XS re-upload (four shards, Q5_0 experts in 33 layers); its speed and memory are measured on Strix Halo (61.6 GiB of GTT at 131072 context; v0.2.13 differed from 0.2.11 by 2 % or less on single runs, see the [v0.2.13 bench](../bench-logs/qwen38-flash-next-strata-v0.2.13-2026-11-12/README.md); v0.2.15 prefills about 35-50 % faster than v0.2.13 with unchanged decode and memory, see the [v0.2.15 bench](../bench-logs/qwen38-flash-next-strata-v0.2.15-2026-11-16/README.md)) and its KL against the Q8_0 reference is 0.0745 mean KLD, +0.0004 against v0.2.13 on the same positions; `UD-IQ4_XS`, the September file at an older revision, was measured in the earlier quality run; `GSQ-RCO-IQ3_S`, ISTA-DASLab's IQ3_S and upstream's recommended size since 0.1.44, needing 64 GB RAM, is also offered but not yet benched on Strix Halo), read from lemond's Hugging Face cache under `lemonade.cacheDir`. For the same repository and snapshot it is the checkpoint a llamacpp `customModels` entry pulls (the v31 default matches a `:UD-IQ4_XS` entry pulled after 2026-11-04; the September `UD-IQ4_XS` does not), so the shards are shared rather than downloaded twice. The default is pinned to one snapshot, though, and `lemonade pull` fetches the repository's current one; if the pinned snapshot is missing, `strata-prepare` fails and prints the `hf download --revision …` command that fills it in. Without `cacheDir`, or for a GGUF kept elsewhere, set `model` to the first shard's path.

With only `enable` and a model, the module provisions the rest. `strata.prepare` renders a oneshot `strata-prepare` unit that builds `pack` and the MTP runtime in `/var/lib/strata` with the pinned Strata's own tools, and `vision.mmproj` defaults to a pinned `mmproj-Qwen3.8-Flash-Next-BF16.gguf` fixed-output fetch. Each derived output has a stamp recording the pinned Strata package (its tools and gguf-py) and its Strata/ggml revisions, the model path and the sibling shard sizes: an unchanged run is a no-op, a changed model path rebuilds the pack, and a Strata/ggml revision bump or a different `strata.package` rebuilds both. The pack tool is CPU-only and reads the shards in place. The shim refuses a load until both stamps exist, and the unit removes a stamp before rebuilding, so a load that races a rebuild gets a clear message instead of an engine that cannot open its pack.

Setting `pack`, `mtp` and `vision.mmproj` explicitly keeps your own artifacts; the module then renders no unit and passes those paths through as before. `strata.prepare.enable` is `null` (the default: run the unit only when `pack` and `mtp` are at their defaults), `true` (force it on; then `pack`/`mtp` must stay at defaults) or `false` (disable it; then set both paths explicitly). `strata.prepare.user` defaults to `lemonade.user`, so the engine can read the outputs.

**Drafter.** Strata 0.2.10 made DFlash2 the default drafter. This module still provisions only the MTP layer, so the rendered config pins `"drafting": "mtp"`; a DFlash2 drafter pack would need a separate download and was not wired or tested (no GPU run). Strata 0.2.13 ships a tuned DFlash2 drafter (fine-tuned on UD-Q4_K_XL and UD-IQ4_XS-v31 outputs); it was not tried here either.

**Upgrading from the `UD-IQ4_XS` default.** The default quant changed to `UD-IQ4_XS-v31` (about 94 GB, not in the cache yet), so `strata-prepare` fails on the missing model and the old pack stamps stay in place until it succeeds. Before switching, fetch the snapshot with the `hf download` command that `strata-prepare` prints (repository `unsloth/Qwen3.8-Flash-Next-GGUF`, revision `d96201194f103c906994f283f504209dc8d2a10c`, folder `UD-IQ4_XS`), or set `strata.quant = "UD-IQ4_XS"` to keep the September file.

## Sampling defaults

`sampling` sets the decoding defaults for requests that send none: strata-server decodes greedily otherwise. The default is Qwen's recommended thinking set (`temperature` 0.6, `top_p` 0.95, `top_k` 20), because strata-server takes one set rather than one per thinking mode and lemond serves the model with thinking on. A request's own fields win, so `temperature: 0` stays greedy. For a non-thinking deployment set `temperature = 0.7; top_p = 0.8; top_k = 20; presence_penalty = 1.5;`; setting every key to `null` restores greedy. Keys merge individually, so `sampling.top_k = 40;` keeps the other defaults.

## First-run cost

The `strata-prepare` pack step is CPU-only. Measured on a Strix Halo (gfx1151) host on 2026-10-08 over the September `UD-IQ4_XS` shards (three; the v31 default has four and was not timed): `iq_pack.py --compat-bf16` took 8 s wall and about 1.2 GiB peak RSS for a 1.4 GiB pack, reading the three GGUF shards in place. The MTP step is the slow part of the first run: 4.9 GiB of tensors downloaded (SHA-256-checked against the pinned checkpoint revision while upstream still serves it; a fallback to the repository's current files is not hash-checked), then a 0.8 GiB runtime directory. The raw tensors are removed after packing, so any MTP rebuild — a Strata/ggml revision bump or a different `strata.package` — re-downloads them; a model change rebuilds only the pack.

## Memory and behind-lemond limits

**Memory.** About 67 GiB of GTT at 131072 context on a Strix Halo host with the September `UD-IQ4_XS` file (see the Strata bench README). The v31 default measured 61.6 GiB at peak (61.1-61.6 GiB loaded) with a 20000-expert cache on v0.2.13 and v0.2.15 ([v0.2.15 bench](../bench-logs/qwen38-flash-next-strata-v0.2.15-2026-11-16/README.md)). lemond counts loaded models per slot, not memory, so it will load Strata next to another large model if a slot is free: keep one LLM slot (`lemonade.settings.max_loaded_models`) or unload the resident model first. If a load fails, lemond evicts every loaded model, pinned ones included, and retries once.

**Limits behind lemond.** Images must be sent as `data:` URLs; file paths, `file://` URLs and http(s) URLs are refused (a request using one fails with a 400), since lemond forwards client requests as-is. Engine arguments set per model through lemond are limited to tuning flags (`--prefill`, `--spec`, `--spec-min-p`, `--mtp-q4`, `--kv`, `--lookup-chain`, `--vram-reserve-mib`).

**Telling a client what this host serves.** A client's own model list carries capabilities it cannot see from the endpoint: pi's `models.json`, for one, takes `input = ["text", "image"]` per model and defaults it to text-only, so a client that names the model but not its vision support drops every attached image before the request is sent. The flake exposes the module's own answer as data:

```nix
inputs.nix-amd-ai.lib.modelCatalog {strata = config.hardware.amd-npu.strata;}
# { "Qwen3.8-Flash-Next-Strata" = {
#     contextWindow = 131072;
#     labels = ["chat" "reasoning" "tool-calling" "vision"];
#     inputs = ["text" "image"]; }; }
```

Settings the module defaults (`modelName`, `contextSize`, `vision.enable`) may be omitted; the module renders `lemonade.customModels.*.labels` and `recipe_options.ctx_size` from the same function (`lib/model-catalog.nix`), so a client given the same settings cannot claim a capability the server lacks, or miss one it has. The flake's `model-catalog` check holds the two sides together. `GET /api/v1/models` carries the same labels at runtime, plus `max_context_window` for models from Lemonade's registry.

**Timeout.** The `strata-nix` backend carries its own fixed 1 h readiness timeout, so enabling Strata leaves lemond's `global_timeout` at 0 (no request cutoff) and `global_timeout` no longer changes the strata startup wait. vLLM still raises `global_timeout` to 3600 for its own startup wait.

Unloading the model or stopping lemond ends the engine's whole process group within lemond's stop window.

## Second engine: `strata-qwen4` and `strata-q4lite` (Qwen4-35B-A3B, `q4_lite`)

Qwen4-35B-A3B arrives in two container forms and Strata serves each with its own program: a GGUF build on the `strata` engine
(`strata-qwen4`) and its published `.strata` packs on `strata-q4-lite` (`.#strata-q4lite`).

`strata-qwen4` is the flake attribute for the same upstream engine built for Qwen4-35B-A3B: [Niko1221/Strata](https://github.com/Niko1221/Strata) v0.2.29 (`3f72fa2`), HIP, `gfx1151`, against the same pinned TheRock ROCm 7.14.1 as `strata`, compiled at the `q4_lite` shape (`-DSTRATA_GEOMETRY=q4_lite`) with the Strix Halo speed paths built in (`-DSTRATA_HALO_Q4_BUILD=ON`). `strata --geometry` prints `q4_lite`; the program reports itself as the 0.1.77 engine. It installs `bin/strata` — no `strata-vision`, no `strata-server`, no `share/strata` — because it is an engine program for benches and opt-in use, not a module backend: `hardware.amd-npu.strata` gained no option for it, and serving Qwen4 behind lemond is a follow-up. The gfx1151 hipBLASLt tuning table does travel with it, at `bin/tuning/gfx1151-hipblaslt-100401.txt` — where the engine looks for `<arch>-hipblaslt-<hipBLASLt version>.txt` beside its own binary — so a start needs no `STRATA_HIPBLASLT_TUNING`, while the bench preset in `run.sh` sets that variable explicitly. `-DSTRATA_HALO_Q4_BUILD` is a build flag, not a runtime one: it compiles the Halo paths in, and they stay dormant until an operator sets `STRATA_HALO_Q4=1` on a `gfx1151` card, with `STRATA_HALO_Q4_EXACT=1` narrowing them to the forms whose greedy output is bitwise identical to the switch-off engine. Upstream's Control sets that pair on its own only for `.strata` pack builds, so a GGUF start must set it.

Preparing a Qwen4 model takes four steps, run from the pinned source tree (`nix build .#strata-qwen4.src` gives it; the package ships no tools): `terminal/tools/qwen4_split_gguf.py` turns the published 41-block Unsloth GGUF into a 40-block trunk view, then `terminal/tools/iq_pack.py --compat-bf16`, then `terminal/tools/make_profile.py --no-base --n-layer 40 --n-expert 256`, then `terminal/tools/qwen4_mtp_rt.py --experts native` builds the drafter from the in-file `blk.40` with `terminal/data/draft_vocab.bin` copied beside it. The engine then starts with `--pack <pack> --native <trunk> --native-dense-gguf <trunk> --ple-gguf <original shard 2> --expert-profile <profile> --mtp <drafter>`, and with `STRATA_HALO_Q4=1` on a Strix Halo (add `STRATA_HALO_Q4_EXACT=1` for the answer-preserving form).

**The `.strata` pack builds run on `strata-q4-lite` (`.#strata-q4lite`).** The Compact, Balanced and Ultra packs are
downloaded, not prepared: `terminal/data/qwen4-sources.json` (`"released": true`) names
`https://huggingface.co/strata-engine/Qwen4-35B-A3B-Strata/resolve/main`, and `strata_control/qwen4_family.py` pins the bytes
and sha256 of each pack, of the PLE table (`Qwen4-35B-A3B-PLE-Q4.gguf`, 11.5 GB) and of the drafter
(`Qwen4-35B-A3B-MTP.strata`, published as `Qwen4-35B-A3B-MTP-ptq-e45bb9529f2e.strata`). `pkgs/strata/q4lite.nix` builds the
standalone CMake project `engine/src/q4lite` of the same v0.2.29 tree (`-DQ4LITE_HIP=ON`, `-DQ4LITE_HIP_ARCH=gfx1151`,
`-DSTRATA_ENABLE_HIP=ON -DSTRATA_GEOMETRY=q4_lite -DSTRATA_HALO_Q4_BUILD=ON`) and installs one program, `bin/strata-q4-lite`
(engine `0.1.77`); the HTTP server and the tokenizer stay in Python (`terminal/serve/server.py`, which recognizes the program by
its name and starts it with `--serve`). A start needs `--model <Qwen4-35B-A3B-Ultra.strata> --ple-gguf <PLE-Q4.gguf> --mtp
<MTP.strata>`, a tokenizer directory in the **serve** form — the publish form's four HF files converted once with
`strata_tokenizer.extract_hf(<hf>/tokenizer, <pack>, pre="qwen35")` (upstream's `setup.py` step), because the server refuses a
start without `<pack>/tokenizer/vocab.json` and has no Qwen4 fallback — and `STRATA_HALO_Q4=1 STRATA_HALO_Q4_EXACT=1` on this
card. The engine program has no tokenizer and no HTTP, and — unlike `strata` — it reads no hipBLASLt tuning table, so the
package ships none.

**Verdict: not the faster engine on Qwen4 in GGUF form on `gfx1151`.** Measured 2026-12-12 on one Strix Halo host (gfx1151, kernel 7.3.8, the `UD-Q4_K_XL` file, 131072 context): prefill 522 / 478 t/s at 4K / 32K and decode 47.9 / 45.8 t/s at 512 / 32K depth, agent replay 128.8 s; the same file on a bench-only llama.cpp b13171 Vulkan build gave prefill 1131 / 1065 t/s, decode 59.3 / 74.2 t/s and replay 73.7 s, in the same memory band (29.5 vs 27.9 GiB of GTT). The [Qwen4 bench](../bench-logs/qwen4-35b-a3b-strata-2026-12-12/README.md) has the arms, flags and footprint.

**The `.strata` path is faster than the GGUF path but still behind llama.cpp, so the serving path stays llama.cpp.** Measured
2026-12-12 on the same host (Ultra pack, `strata-q4-lite`, MTP on, 131072 context): prefill 761.6 / 738.2 t/s at 4K / 32K
(+46 % / +54 % over the GGUF arm), decode 52.3 / 54.4 t/s at 512 / 32K depth (+19 % at 32K), footprint 30.8 GiB of GTT after
load and 75.4 GiB of MemAvailable; llama.cpp b13171 Vulkan on the same card measured 1131.1 / 1065.4 t/s prefill and 59.3 /
74.2 decode, so the pack path still trails it 1.5× on prefill and 1.36× on 32K decode, and its agent replay is 315.0 s
normalized against 73.7 s because the engine reused no prompt prefix on that row. Greedy correctness passes (9/20 exact against
llama.cpp, sanity 10/10). The Ultra pack is a different quantization from the GGUF arms' `UD-Q4_K_XL` (6.21 average bits per
expert weight against 16 in the BF16 original, per its model card), so these percentages are a whole-path comparison of two
serving paths, not an engine-only one. Upstream's `docs/QWEN4_35B.md` §15 reports those percentages for `.strata` builds against its
0.1.75.1 engine; the section does not state that run's `STRATA_HALO_Q4`/`_EXACT` environment, so the switch's own share is not
established, and none of it is a claim against llama.cpp.

**The Flash-Next pin stays on v0.2.15.** `strata` continues to build v0.2.15 (`c775728`), the engine halo serves, because the v0.2.29 tree moved its build (CMake project under `engine/`), vendored ggml and dropped the MMQ switches, so bumping it needs its own regression bench on the Flash-Next GGUF path — that row is the follow-up that would let the two trees collapse into one. Two related gaps: vision and server for Qwen4, and the repo's pinned llama.cpp (b12927 when this was measured), which refuses the Qwen4 file (`unknown pre-tokenizer type: 'qwen4'`) — the reason the bench's llama.cpp arm is a bench-only b13171 build; the pin is now b13363, not yet checked against the Qwen4 file.
