"""Shared pieces of the Clef 2 on llama.cpp measurement (#414): record set, /v1/systemone client, answer mapping."""

from __future__ import annotations

import json
import urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
RESULTS = HERE / "results"
STRATA = HERE.parent / "clef2-strata"
URL = "http://127.0.0.1:13330"


def load_records() -> list[dict]:
    return [json.loads(line) for line in (STRATA / "records.jsonl").read_text().splitlines() if line.strip()]


def systemone(record: dict, url: str = URL) -> tuple[dict, float]:
    """POST one record body verbatim; returns (response, wall seconds)."""
    import time

    body = {key: record[key] for key in ("model", "state", "questions")}
    request = urllib.request.Request(f"{url}/v1/systemone", json.dumps(body).encode(), {"Content-Type": "application/json"})
    start = time.perf_counter()
    with urllib.request.urlopen(request, timeout=600) as response:
        reply = json.load(response)
    return reply, time.perf_counter() - start


def to_reference_shape(question: dict, answer: dict) -> dict:
    """Map a llama.cpp answer onto the reference's {options, probs, winner}.

    choice: options in the request's criteria order. noul: [true, false] with P(true) from `noul`.
    score: level indexes as strings; the winner is the highest-probability level, as in the reference.
    """
    kind = question["type"]
    if kind == "choice":
        options = sorted(question["criteria"])  # reference orders options alphabetically
        probs = [answer["probabilities"][name] for name in options]
        return {"options": options, "probs": probs, "winner": answer["choice"]}
    if kind == "noul":
        p_true = answer["noul"]
        return {"options": ["true", "false"], "probs": [p_true, 1 - p_true], "winner": "true" if p_true >= 0.5 else "false"}
    levels = [str(i) for i in range(len(question["criteria"]))]
    probs = [answer["probabilities"][level] for level in levels]
    return {"options": levels, "probs": probs, "winner": levels[max(range(len(probs)), key=probs.__getitem__)]}
