"""K3: warm latency, peak memory and lemonade interference of the Strata + JointSchemaHead bridge.

    python bench.py --tier compact [--n 30] [--lemonade http://localhost:13305]

One request = one ~2K-token state + 5 questions. The run holds $XDG_RUNTIME_DIR/halo-gpu-bench.active and waits
for the 1-minute loadavg to drop below 4 (up to 15 min) so other crews on the host defer heavy work.
"""

from __future__ import annotations

import argparse
import contextlib
import json
import os
import socket
import statistics
import threading
import time
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import Any

import psutil
import torch

import clefio
from bridge import Bridge

LOAD_GATE = 4.0
QUESTIONS = ("kind", "priority", "severity", "has_repro", "needs_info")


def latency_record(tokenizer_target: int = 2000) -> dict:
    """An issue thread padded with log lines to ~2K tokens, with five questions from the record set."""
    records = {record["id"]: record for record in clefio.load_records()}
    questions = {**records["issue-security"]["questions"], **records["issue-vague"]["questions"]}
    comments = []
    index = 0
    while True:
        state = {
            "title": "Model load hangs after upgrade, then lemond exits",
            "body": "After the upgrade the first request after boot hangs for about a minute and then lemond exits. Full log below.",
            "comments": comments,
        }
        record = {"id": "latency", "model": "clef-2", "state": state, "questions": {q: questions[q] for q in QUESTIONS}}
        if len(clefio.encode(record).input_ids) >= tokenizer_target:
            return record
        index += 1
        comments.append(
            f"[{index:04d}] 2026-12-1{index % 7} 0{index % 10}:{index % 60:02d}:13 lemond[{4000 + index}]: "
            f"loading shard {index % 3 + 1} of 3, {index * 37 % 1000} MiB mapped, waiting on device queue {index % 4}"
        )


def gpu_counters() -> dict[str, int]:
    out = {}
    for card in Path("/sys/class/drm").glob("card[0-9]"):
        for name in ("mem_info_gtt_used", "mem_info_vram_used"):
            path = card / "device" / name
            if path.exists():
                out[f"{card.name}.{name}"] = int(path.read_text())
    return out


def gib(value: float) -> float:
    return round(value / 2**30, 2)


@contextlib.contextmanager
def gpu_row(label: str):
    waited = 0
    while os.getloadavg()[0] >= LOAD_GATE and waited < 900:
        time.sleep(15)
        waited += 15
    signal = Path(os.environ["XDG_RUNTIME_DIR"]) / "halo-gpu-bench.active"
    signal.write_text(f"{os.getpid()}\n{label}\n")
    info = {"label": label, "load_start": os.getloadavg()[0], "gate_waited_s": waited, "gate_met": os.getloadavg()[0] < LOAD_GATE}
    try:
        yield info
    finally:
        info["load_end"] = os.getloadavg()[0]
        signal.unlink(missing_ok=True)


def lemonade_sample(base: str, model: str) -> dict:
    body = {
        "model": model,
        "messages": [{"role": "user", "content": "Write a 150-word paragraph about tide pools."}],
        "max_tokens": 192,
        "temperature": 0,
        "stream": False,
    }
    request = urllib.request.Request(
        f"{base}/api/v1/chat/completions", json.dumps(body).encode(), {"Content-Type": "application/json"}
    )
    start = time.perf_counter()
    with urllib.request.urlopen(request, timeout=300) as response:
        reply = json.load(response)
    wall = time.perf_counter() - start
    timings = reply.get("timings") or {}
    tokens = reply["usage"]["completion_tokens"]
    return {
        "completion_tokens": tokens,
        "wall_s": round(wall, 2),
        "decode_tok_s": round(timings["predicted_per_second"], 1) if "predicted_per_second" in timings else None,
        "wall_tok_s": round(tokens / wall, 1),
    }


def resident_model(base: str) -> str:
    with urllib.request.urlopen(f"{base}/api/v1/health", timeout=10) as response:
        health = json.load(response)
    return health["model_loaded"]


def percentile(values: list[float], fraction: float) -> float:
    ordered = sorted(values)
    return ordered[min(len(ordered) - 1, round(fraction * (len(ordered) - 1)))]


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--tier", default="compact")
    parser.add_argument("--n", type=int, default=30)
    parser.add_argument("--warmup", type=int, default=3)
    parser.add_argument("--threads", type=int, default=8)
    parser.add_argument("--lemonade", default="http://localhost:13305")
    args = parser.parse_args()
    torch.set_num_threads(args.threads)

    record = latency_record()
    tokens = len(clefio.encode(record).input_ids)
    result: dict[str, Any] = {
        "host": socket.gethostname(),
        "tier": args.tier,
        "request": {"tokens": tokens, "questions": len(record["questions"])},
    }

    model = resident_model(args.lemonade)

    with gpu_row(f"clef2-strata latency {args.tier}") as row:
        result["lemonade"] = {"model": model, "before": lemonade_sample(args.lemonade, model)}
        before_gpu, before_avail = gpu_counters(), psutil.virtual_memory().available
        start = time.perf_counter()
        bridge = Bridge(args.tier)
        try:
            _, _, first = bridge.decide(record)
            result["engine_start_to_first_answer_s"] = round(time.perf_counter() - start, 1)
            for _ in range(args.warmup - 1):
                bridge.decide(record)
            timings = [bridge.decide(record)[2] for _ in range(args.n)]

            stop = threading.Event()
            looped = []

            def loop() -> None:
                while not stop.is_set():
                    looped.append(bridge.decide(record)[2]["total_ms"])

            with ThreadPoolExecutor(1) as pool:
                worker = pool.submit(loop)
                try:
                    time.sleep(2)
                    result["lemonade"]["during"] = lemonade_sample(args.lemonade, model)
                finally:
                    stop.set()
                worker.result()  # re-raises a bridge failure instead of reporting an idle bridge as loaded
            result["lemonade"]["bridge_requests_during"] = len(looped)

            engine = psutil.Process(bridge.engine.proc.pid)
            status = dict(line.split(":", 1) for line in Path(f"/proc/{engine.pid}/status").read_text().splitlines())
            own = dict(line.split(":", 1) for line in Path("/proc/self/status").read_text().splitlines())
            after_gpu = gpu_counters()
            result["memory"] = {
                "engine_vmhwm_gib": gib(int(status["VmHWM"].split()[0]) * 1024),
                "python_vmhwm_gib": gib(int(own["VmHWM"].split()[0]) * 1024),
                "gpu_delta_gib": {key: gib(after_gpu[key] - before_gpu.get(key, 0)) for key in after_gpu},
                "memavailable_drop_gib": gib(before_avail - psutil.virtual_memory().available),
            }
        finally:
            bridge.close()
    result["gpu_row"] = row
    result["backbone"] = bridge.engine.describe()
    result["first_request_ms"] = round(first["total_ms"], 1)
    for key in ("total_ms", "engine_ms", "engine_roundtrip_ms", "head_ms", "encode_ms"):
        values = [t[key] for t in timings]
        result[key] = {
            "p50": round(statistics.median(values), 1),
            "p95": round(percentile(values, 0.95), 1),
            "min": round(min(values), 1),
            "max": round(max(values), 1),
        }
    result["n"] = args.n
    result["k3_fires"] = result["total_ms"]["p50"] > 2000
    (clefio.RESULTS / f"latency-{args.tier}.json").write_text(json.dumps(result, indent=1) + "\n")
    print(json.dumps(result, indent=1))


if __name__ == "__main__":
    main()
