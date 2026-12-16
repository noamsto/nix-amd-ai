"""Strata backbone -> Cloudflare's BF16 JointSchemaHead on the CPU.

    python bridge.py run --tier compact                       # every record -> results/bridge-<tier>.json
    python bridge.py sanity --tier compact --hidden-dir DIR   # K1b: hidden states vs the BF16 reference's

Needs STRATA_HIDDEN_BIN (engine.nix). The lexical option vectors use the upstream BF16 lm_head rows.
"""

from __future__ import annotations

import argparse
import json
import time
from pathlib import Path
from typing import Any

import numpy as np
import torch

import clefio
from engine import Engine, default_flags


class Bridge:
    def __init__(self, tier: str, max_tokens: int = 2048) -> None:
        self.head = clefio.load_head(torch.bfloat16)
        self.lm_head = clefio.upstream_checkpoint().tensor("lm_head.weight")
        self.engine = Engine(tier, default_flags(tier, max_tokens))

    def decide(self, record: dict[str, Any]) -> tuple[Any, list[torch.Tensor], dict[str, float]]:
        start = time.perf_counter()
        encoded = clefio.encode(record)
        encoded_at = time.perf_counter()
        hidden, engine_ms = self.engine.hidden(encoded.input_ids)
        hidden_at = time.perf_counter()
        ids = torch.tensor([encoded.input_ids])
        with torch.inference_mode():
            logits = self.head(
                torch.from_numpy(hidden).to(torch.bfloat16).unsqueeze(0),
                ids,
                torch.ones_like(ids),
                [encoded],
                self.lm_head,
            )[0]
        done = time.perf_counter()
        timing = {
            "total_ms": (done - start) * 1e3,
            "encode_ms": (encoded_at - start) * 1e3,
            "engine_ms": engine_ms,
            "engine_roundtrip_ms": (hidden_at - encoded_at) * 1e3,
            "head_ms": (done - hidden_at) * 1e3,
        }
        return encoded, logits, timing

    def close(self) -> None:
        self.engine.close()


def run(tier: str, max_tokens: int) -> None:
    """--max-tokens below a record's length splits it into prefill chunks (results/bridge-<tier>-mt<N>.json)."""
    bridge = Bridge(tier, max_tokens)
    out: dict[str, Any] = {
        "meta": {"backbone": bridge.engine.describe(), "head": "JointSchemaHead BF16 on CPU, upstream lm_head rows"},
        "records": {},
    }
    try:
        for record in clefio.load_records():
            encoded, logits, timing = bridge.decide(record)
            out["records"][record["id"]] = {
                "tokens": len(encoded.input_ids),
                "timing_ms": {key: round(value, 1) for key, value in timing.items()},
                "answers": clefio.answers(encoded, logits),
            }
            print(f"{record['id']}: {len(encoded.input_ids)} tokens, {timing['total_ms']:.0f} ms", flush=True)
    finally:
        bridge.close()
    label = tier if max_tokens == 2048 else f"{tier}-mt{max_tokens}"
    (clefio.RESULTS / f"bridge-{label}.json").write_text(json.dumps(out, indent=1) + "\n")


def sanity(tier: str, hidden_dir: Path) -> None:
    """Per-position cosine, relative L2 and per-channel RMS ratio of Strata's hidden states vs the BF16 reference's."""
    records = {record["id"]: record for record in clefio.load_records()}
    rows: dict[str, Any] = {}
    with Engine(tier) as engine:
        backbone = engine.describe()
        for path in sorted(hidden_dir.glob("*.npy")):
            want = np.load(path).astype(np.float64)
            got, _ = engine.hidden(clefio.encode(records[path.stem]).input_ids)
            got = got.astype(np.float64)
            if got.shape != want.shape:
                raise SystemExit(f"{path.stem}: {got.shape} vs {want.shape}")
            cosine = (got * want).sum(1) / (np.linalg.norm(got, axis=1) * np.linalg.norm(want, axis=1))
            rel_l2 = np.linalg.norm(got - want, axis=1) / np.linalg.norm(want, axis=1)
            ratio = np.sqrt((got**2).mean(0)) / np.sqrt((want**2).mean(0))
            outside = float(((ratio < 0.8) | (ratio > 1.25)).mean())
            rows[path.stem] = {
                "positions": int(got.shape[0]),
                "cosine": {
                    "median": float(np.median(cosine)),
                    "p05": float(np.percentile(cosine, 5)),
                    "min": float(cosine.min()),
                    "last": float(cosine[-1]),
                },
                "rel_l2": {"median": float(np.median(rel_l2)), "p95": float(np.percentile(rel_l2, 95))},
                "channel_rms_ratio": {
                    "median": float(np.median(ratio)),
                    "p05": float(np.percentile(ratio, 5)),
                    "p95": float(np.percentile(ratio, 95)),
                },
                "channels_outside_0.8_1.25": outside,
            }
    verdict = all(row["cosine"]["median"] >= 0.9 and row["channels_outside_0.8_1.25"] <= 0.25 for row in rows.values())
    out = {
        "criterion": "K1b fires if median per-position cosine < 0.9 or > 25 % of channels have an RMS ratio outside [0.8, 1.25]",
        "backbone": backbone,
        "k1b_pass": verdict,
        "records": rows,
    }
    (clefio.RESULTS / f"hidden-sanity-{tier}.json").write_text(json.dumps(out, indent=1) + "\n")
    print(json.dumps(out, indent=1))


def chunks(tier: str) -> None:
    """Hidden states of the ~2K-token latency request in one chunk vs several, and vs a split 1-token tail."""
    from bench import latency_record

    ids = clefio.encode(latency_record()).input_ids
    outputs = {}
    for max_tokens in (2048, 256, len(ids) - 1):
        with Engine(tier, default_flags(tier, max_tokens)) as engine:
            outputs[max_tokens] = engine.hidden(ids)[0].astype(np.float64)
    whole = outputs[2048]
    rows = {}
    for max_tokens, got in outputs.items():
        cosine = (got * whole).sum(1) / (np.linalg.norm(got, axis=1) * np.linalg.norm(whole, axis=1))
        rows[str(max_tokens)] = {
            "bit_identical": bool(np.array_equal(got, whole)),
            "min_cosine": float(cosine.min()),
            "max_abs_diff": float(np.abs(got - whole).max()),
        }
    out = {"tier": tier, "tokens": len(ids), "against": "--max-tokens 2048 (one chunk)", "by_max_tokens": rows}
    (clefio.RESULTS / f"chunking-{tier}.json").write_text(json.dumps(out, indent=1) + "\n")
    print(json.dumps(out, indent=1))


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("command", choices=["run", "sanity", "chunks"])
    parser.add_argument("--tier", default="compact")
    parser.add_argument("--hidden-dir", type=Path)
    parser.add_argument("--threads", type=int, default=8)
    parser.add_argument("--max-tokens", type=int, default=2048, help="prefill chunk size (run only)")
    args = parser.parse_args()
    torch.set_num_threads(args.threads)
    clefio.RESULTS.mkdir(exist_ok=True)
    if args.command == "run":
        run(args.tier, args.max_tokens)
    elif args.command == "chunks":
        chunks(args.tier)
    else:
        sanity(args.tier, args.hidden_dir)


if __name__ == "__main__":
    main()
