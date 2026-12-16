"""BF16 reference: Cloudflare/clef-2 + JointSchemaHead on the CPU, through Cloudflare's own ClefModel.forward.

    python reference.py check-ngram                 # shard-boundary rows vs a direct safetensors read
    python reference.py run [--limit N] [--hidden-dir DIR --hidden-records K]

Run it inside a memory-capped scope (see README): the weights are memory-mapped, never copied.
"""

from __future__ import annotations

import argparse
import json
import platform
import socket
import time
from pathlib import Path

import numpy as np
import torch
from safetensors import safe_open

import clefio


def check_ngram(checkpoint: clefio.Checkpoint) -> None:
    text = clefio.load_text_model(checkpoint)
    for name, module in text.named_modules():
        if not isinstance(module, clefio.ShardedEmbedding):
            continue
        layer = int(name.split(".")[1])
        keys = clefio.ngram_shard_keys(checkpoint, layer)
        per = module.rows_per_shard
        ids = [0, per - 1, per, 2 * per - 1, 2 * per, len(keys) * per - 1, 12345678 % (len(keys) * per)]
        got = module(torch.tensor(ids))
        for row, id_ in zip(got, ids, strict=True):
            key = keys[id_ // per]
            with safe_open(checkpoint.root / checkpoint.weight_map[key], framework="pt") as handle:
                want = handle.get_slice(key)[id_ % per]
            if not torch.equal(row, want):
                raise SystemExit(f"{name}: row {id_} differs from {key}")
        print(f"{name}: {len(keys)} shards x {per} rows, {len(ids)} boundary rows match")


def host() -> dict:
    cpu = next(
        (
            line.split(":", 1)[1].strip()
            for line in Path("/proc/cpuinfo").read_text().splitlines()
            if line.startswith("model name")
        ),
        platform.processor(),
    )
    return {"host": socket.gethostname(), "cpu": cpu, "torch_threads": torch.get_num_threads(), "torch": torch.__version__}


def run(args: argparse.Namespace, checkpoint: clefio.Checkpoint) -> None:
    clef = clefio.clef_module()
    text = clefio.load_text_model(checkpoint)
    lm = clefio.TextLM(text, checkpoint.tensor("lm_head.weight"))
    model = clef.ClefModel(lm, clefio.load_head(torch.bfloat16)).eval()
    tok = clefio.tokenizer()

    out_path = clefio.RESULTS / "reference.json"
    done = json.loads(out_path.read_text()) if out_path.exists() else {"records": {}}
    done["meta"] = {
        "model": f"{clefio.UPSTREAM[0]}@{clefio.UPSTREAM[1]}",
        "dtype": "bfloat16",
        "device": "cpu",
        "code": "joint_schema_model.py ClefModel.forward, unmodified; weights memory-mapped (see clefio.py)",
        **host(),
    }
    captured: list[torch.Tensor] = []
    text.register_forward_hook(lambda _m, _i, out: captured.append(out.last_hidden_state))

    records = clefio.load_records()[: args.limit]
    for index, record in enumerate(records):
        if record["id"] in done["records"]:
            continue
        encoded = clefio.encode(record)
        batch = clef.collate_records([encoded], tok.pad_token_id, torch.device("cpu"))
        captured.clear()
        start = time.perf_counter()
        with torch.inference_mode():
            logits = model(batch)[0]
        seconds = time.perf_counter() - start
        done["records"][record["id"]] = {
            "tokens": len(encoded.input_ids),
            "seconds": round(seconds, 1),
            "answers": clefio.answers(encoded, logits),
        }
        if args.hidden_dir and index < args.hidden_records:
            np.save(Path(args.hidden_dir) / f"{record['id']}.npy", captured[0][0].float().numpy())
        out_path.write_text(json.dumps(done, indent=1) + "\n")
        print(f"{record['id']}: {len(encoded.input_ids)} tokens, {seconds:.1f} s", flush=True)


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("command", choices=["check-ngram", "run"])
    parser.add_argument("--limit", type=int, default=None)
    parser.add_argument("--hidden-dir", default=None, help="save the backbone's last hidden states here (not committed)")
    parser.add_argument("--hidden-records", type=int, default=3)
    parser.add_argument("--threads", type=int, default=16)
    args = parser.parse_args()
    torch.set_num_threads(args.threads)
    checkpoint = clefio.upstream_checkpoint()
    if args.command == "check-ngram":
        check_ngram(checkpoint)
    else:
        clefio.RESULTS.mkdir(exist_ok=True)
        run(args, checkpoint)


if __name__ == "__main__":
    main()
