# Clef 2 decisions through Strata (throwaway spike, #401)

Can the Strata engine run Clef 2's quantized backbone, with Cloudflare's BF16 `JointSchemaHead` on top, and still
match the reference? This directory holds the scripts, the record set and the raw results behind
[`docs/research/clef2-strata.md`](../../docs/research/clef2-strata.md). Nothing here is a flake output, and
`pkgs/strata` is untouched. The engine patch has since moved to [`pkgs/clef2/`](../../pkgs/clef2/), whose
`clef2-service` package serves these decisions ([`pkgs/clef2/README.md`](../../pkgs/clef2/README.md)).

| File | What it is |
|---|---|
| [`strata-hidden.patch`](../../pkgs/clef2/strata-hidden.patch) (in `pkgs/clef2/`) | Against `Niko1221/Strata@3f72fa28` (v0.2.29, the flake's `strata-q4lite`): `Q4Engine::last_hidden()` and a `--hidden FILE\|-` mode that writes the final hidden state of every position (the LM head's input) as f32 |
| `engine.nix` | The flake's `strata-q4lite` with that patch (`clef2-service.engine`) |
| `shell.nix` | CPU Python: torch 2.15, transformers 5.27.1 (first with `qwen4_moe`), tiktoken, xgrammar |
| `records.jsonl` | 20 SystemOne request bodies, 55 questions (25 choice, 8 score, 22 noul), written before any model ran |
| `clefio.py` | Snapshots, tokenizer check, zero-copy BF16 loader, head loader, scoring |
| `engine.py` | A warm `strata-q4-lite --hidden -` process: ids in, `[P, 2048]` hidden states out |
| `reference.py` | Reference: BF16 `Cloudflare/clef-2` on the CPU through Cloudflare's unmodified `ClefModel.forward` |
| `bridge.py` | Strata hidden states into the BF16 head; `sanity` compares hidden states against the reference; `chunks` compares one-chunk and multi-chunk prefill |
| `compare.py` | Winner agreement and probability deltas, bridge against reference |
| `bench.py` | K3: warm latency, peak memory, lemonade decode speed before and during |

## Repeat

Weights go to the ambient Hugging Face cache: `Cloudflare/clef-2@0fe0dd34` (~112 GB) and, from
`Xylolabs/clef-2-Strata@de14b9a6`, `clef-2-Balanced.strata`, `clef-2-Compact.strata`, `clef-2-PLE-Q8_0.gguf`, `joint_head*`,
`joint_schema_model.py`, `config.json` and `tokenizer/`. `shell.nix` sets `HF_HUB_OFFLINE=1` so that no script
fetches 112 GB by accident. The download step turns it off inside `--run`; mkShell re-exports it, so setting it
outside the shell has no effect.

```fish
cd experiments/clef2-strata
nix-shell shell.nix --run 'HF_HUB_OFFLINE=0 hf download Cloudflare/clef-2 \
    --revision 0fe0dd34811ce7402715d7f37ea48ae3147394df'
nix-shell shell.nix --run 'HF_HUB_OFFLINE=0 hf download Xylolabs/clef-2-Strata \
    --revision de14b9a636680a3e8466562c7bd8ef4c5e6d4deb \
    clef-2-Balanced.strata clef-2-Compact.strata clef-2-PLE-Q8_0.gguf \
    joint_head.safetensors joint_head_config.json joint_schema_model.py \
    config.json tokenizer/tiktoken.model tokenizer/tokenization_qwen4.py \
    tokenizer/encoding_qwen4.py tokenizer/tokenizer_config.json \
    tokenizer/processing_qwen4.py tokenizer/processor_config.json \
    tokenizer/preprocessor_config.json tokenizer/generation_config.json \
    tokenizer/video_preprocessor_config.json'
cd ../..
nix-build experiments/clef2-strata/engine.nix \
    --max-jobs 2 --cores 12 -o strata-hidden
set -x STRATA_HIDDEN_BIN (realpath strata-hidden)/bin/strata-q4-lite
cd experiments/clef2-strata
# The reference memory-maps 112 GB; the scope caps its page cache.
systemd-run --user --scope -p MemoryMax=40G \
    nix-shell shell.nix --run 'python reference.py check-ngram'
systemd-run --user --scope -p MemoryMax=40G \
    nix-shell shell.nix \
    --run 'python reference.py run --hidden-dir $TMPDIR/clef2-ref-hidden'
for tier in compact balanced
    nix-shell shell.nix --run "python bridge.py sanity --tier $tier \
        --hidden-dir \$TMPDIR/clef2-ref-hidden"
    nix-shell shell.nix --run "python bridge.py run --tier $tier"
    nix-shell shell.nix --run "python compare.py --tier $tier"
end
# Multi-chunk prefill: 256-token chunks, then one against many on ~2K tokens.
nix-shell shell.nix \
    --run 'python bridge.py run --tier balanced --max-tokens 256'
nix-shell shell.nix --run 'python compare.py --tier balanced-mt256'
nix-shell shell.nix --run 'python bridge.py chunks --tier balanced'
nix-shell shell.nix --run 'python bench.py --tier balanced'
```

The reference and the bridge never run at the same time (memory budget ~45 GB). The engine runs with
`STRATA_HALO_Q4=1` and `--kv fp16 --max-ctx 8192 --max-tokens 2048`, with `--ple-io ram` for Compact and
`--ple-io mmap` for Balanced (`engine.py`). Balanced plus a RAM-locked Q8_0 PLE would come to ~44 GB.

## The one deviation from upstream loading

Cloudflare's `load_release_model` copies every weight into RAM. Here each parameter is bound to a read-only
memory map of its bytes in the safetensors shard. The PLE n-gram table is stored as 128 tensors
(`...ngram_embedding.shard_{0..127}.weight`) but modelled as one `nn.Embedding`. transformers joins the shards
in RAM (~41 GB), so `clefio.ShardedEmbedding` gathers rows from the mapped shards instead.
`reference.py check-ngram` checks rows at the shard boundaries against a direct safetensors read. Everything
else, from `encode_record` through `ClefModel.forward` to the head, is Cloudflare's code, imported unchanged.
