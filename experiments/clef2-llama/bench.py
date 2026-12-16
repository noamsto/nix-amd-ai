"""Warm latency, memory and lemonade decode impact of llama-server's /v1/systemone.

    python bench.py --label q8_0 --server-pid <pid> [--n 30]

Holds $XDG_RUNTIME_DIR/halo-gpu-bench.active (waits while a live pid holds it; a marker with a dead holder is
stale: exits 3 so the worker can post `blocked`, it is never deleted) and waits for 1-minute loadavg < 4.
Lemonade samples are taken only while lemonade reports no busy model.
"""

from __future__ import annotations

import argparse
import contextlib
import json
import os
import socket
import statistics
import sys
import threading
import time
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import common

LOAD_GATE = 4.0
LEMONADE = "http://localhost:13305"
STRATA_BENCH = common.STRATA / "bench.py"


def latency_record(target: int = 2000) -> dict:
    """The same ~2K-token padded issue thread and 5 questions as ../clef2-strata/bench.py."""
    records = {record["id"]: record for record in common.load_records()}
    questions = {**records["issue-security"]["questions"], **records["issue-vague"]["questions"]}
    names = ("kind", "priority", "severity", "has_repro", "needs_info")
    comments: list[str] = []
    index = 0
    while True:
        record = {
            "id": "latency",
            "model": "clef-2",
            "state": {
                "title": "Model load hangs after upgrade, then lemond exits",
                "body": "After the upgrade the first request after boot hangs for about a minute and then lemond exits. Full log below.",
                "comments": comments,
            },
            "questions": {name: questions[name] for name in names},
        }
        reply, _ = common.systemone(record)
        if reply["usage"]["input_tokens"] >= target:
            return record
        index += 1
        comments.extend(
            f"[{index + k:04d}] 2026-12-1{(index + k) % 7} 0{(index + k) % 10}:{(index + k) % 60:02d}:13 lemond[{4000 + index + k}]: "
            f"loading shard {(index + k) % 3 + 1} of 3, {(index + k) * 37 % 1000} MiB mapped, waiting on device queue {(index + k) % 4}"
            for k in range(8)
        )
        index += 8


def lemonade_busy() -> bool:
    with urllib.request.urlopen(f"{LEMONADE}/api/v1/health", timeout=10) as response:
        health = json.load(response)
    return any(m.get("is_busy") for m in health["all_models_loaded"])


def lemonade_model() -> str:
    with urllib.request.urlopen(f"{LEMONADE}/api/v1/health", timeout=10) as response:
        return json.load(response)["model_loaded"]


def lemonade_sample(model: str) -> dict:
    body = {
        "model": model,
        "messages": [{"role": "user", "content": "Write a 150-word paragraph about tide pools."}],
        "max_tokens": 192,
        "temperature": 0,
        "stream": False,
    }
    request = urllib.request.Request(f"{LEMONADE}/api/v1/chat/completions", json.dumps(body).encode(), {"Content-Type": "application/json"})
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


def wait_quiet(limit: int = 3600, settle: int = 6) -> bool:
    """True once lemonade has reported no busy model for `settle` consecutive 5 s polls."""
    waited = quiet = 0
    while quiet < settle:
        if waited >= limit:
            return False
        quiet = 0 if lemonade_busy() else quiet + 1
        time.sleep(5)
        waited += 5
    return True


def gpu_counters() -> dict[str, int]:
    out = {}
    for card in Path("/sys/class/drm").glob("card[0-9]"):
        for name in ("mem_info_gtt_used", "mem_info_vram_used"):
            path = card / "device" / name
            if path.exists():
                out[f"{card.name}.{name}"] = int(path.read_text())
    return out


def pid_alive(pid: int) -> bool:
    return Path(f"/proc/{pid}").exists()


@contextlib.contextmanager
def gpu_row(label: str):
    signal = Path(os.environ["XDG_RUNTIME_DIR"]) / "halo-gpu-bench.active"
    while signal.exists():
        holder = int(signal.read_text().split()[0])
        if not pid_alive(holder):
            sys.exit(f"STALE marker {signal} (holder pid {holder} is dead): not deleting it; post blocked")
        time.sleep(30)
    waited = 0
    while os.getloadavg()[0] >= LOAD_GATE and waited < 900:
        time.sleep(15)
        waited += 15
    signal.write_text(f"{os.getpid()}\n{label}\n")
    info = {"label": label, "load_start": os.getloadavg()[0], "gate_waited_s": waited, "gate_met": os.getloadavg()[0] < LOAD_GATE}
    try:
        yield info
    finally:
        info["load_end"] = os.getloadavg()[0]
        signal.unlink(missing_ok=True)


def percentile(values: list[float], fraction: float) -> float:
    ordered = sorted(values)
    return ordered[min(len(ordered) - 1, round(fraction * (len(ordered) - 1)))]


def status_kib(pid: int, key: str) -> int:
    for line in Path(f"/proc/{pid}/status").read_text().splitlines():
        if line.startswith(key):
            return int(line.split()[1])
    return 0


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--label", required=True)
    parser.add_argument("--server-pid", type=int, required=True)
    parser.add_argument("--n", type=int, default=30)
    parser.add_argument("--warmup", type=int, default=3)
    args = parser.parse_args()

    record = latency_record()
    result: dict = {"host": socket.gethostname(), "label": args.label}
    with gpu_row(f"clef2-llama latency {args.label}") as row:
        result["lemonade"] = {"quiet_before": wait_quiet()}
        model = lemonade_model()
        result["lemonade"]["model"] = model
        result["lemonade"]["before"] = lemonade_sample(model)
        before_gpu = gpu_counters()
        first, _ = common.systemone(record)
        result["request"] = {"tokens": first["usage"]["input_tokens"], "questions": len(record["questions"])}
        for _ in range(args.warmup - 1):
            common.systemone(record)
        result["lemonade"]["quiet_at_latency_start"] = not lemonade_busy()
        timings = [common.systemone(record)[1] * 1000 for _ in range(args.n)]
        result["lemonade"]["quiet_at_latency_end"] = not lemonade_busy()

        stop = threading.Event()
        looped: list[float] = []

        def loop() -> None:
            while not stop.is_set():
                looped.append(common.systemone(record)[1] * 1000)

        with ThreadPoolExecutor(1) as pool:
            worker = pool.submit(loop)
            try:
                time.sleep(2)
                result["lemonade"]["busy_before_during_sample"] = lemonade_busy()
                result["lemonade"]["during"] = lemonade_sample(model)
            finally:
                stop.set()
            worker.result()
        result["lemonade"]["clef_requests_during"] = len(looped)
        after_gpu = gpu_counters()
        result["memory"] = {
            "server_vmhwm_gib": round(status_kib(args.server_pid, "VmHWM") / 2**20, 2),
            "server_vmrss_gib": round(status_kib(args.server_pid, "VmRSS") / 2**20, 2),
            "gpu_delta_gib": {k: round((after_gpu[k] - before_gpu.get(k, 0)) / 2**30, 2) for k in after_gpu},
        }
    result["gpu_row"] = row
    result["total_ms"] = {
        "p50": round(statistics.median(timings), 1),
        "p95": round(percentile(timings, 0.95), 1),
        "min": round(min(timings), 1),
        "max": round(max(timings), 1),
    }
    result["n"] = args.n
    (common.RESULTS / f"latency-{args.label}.json").write_text(json.dumps(result, indent=1) + "\n")
    print(json.dumps(result, indent=1))


if __name__ == "__main__":
    main()
