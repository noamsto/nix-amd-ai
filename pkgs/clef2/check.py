"""Health check for the Clef 2 service: /health answers, then a sample decision comes back well-formed.

    clef2-check [--url http://127.0.0.1:13320] [--request FILE] [--health-only]

Exits non-zero, with the reason on stderr, if either step fails.
"""

from __future__ import annotations

import argparse
import json
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

SAMPLE = Path(__file__).with_name("sample-request.json")


def fetch(url: str, body: bytes | None = None, timeout: float = 120) -> dict:
    request = urllib.request.Request(url, body, {"Content-Type": "application/json"} if body else {})
    with urllib.request.urlopen(request, timeout=timeout) as response:
        return json.load(response)


def check_answers(request: dict, response: dict) -> list[str]:
    problems = []
    for question_id, question in request["questions"].items():
        answer = response.get("answers", {}).get(question_id)
        if answer is None or answer.get("type") != question["type"]:
            problems.append(f"{question_id}: missing or wrong type in {answer!r}")
        elif question["type"] == "choice" and answer["choice"] not in question["criteria"]:
            problems.append(f"{question_id}: {answer['choice']!r} is not an option")
        elif question["type"] == "noul" and not 0 <= answer["noul"] <= 1:
            problems.append(f"{question_id}: noul {answer['noul']} outside [0, 1]")
        elif question["type"] == "score" and not 0 <= answer["score"] <= len(question["criteria"]) - 1:
            problems.append(f"{question_id}: score {answer['score']} outside the scale")
    return problems


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--url", default="http://127.0.0.1:13320")
    parser.add_argument("--request", type=Path, default=SAMPLE)
    parser.add_argument("--health-only", action="store_true")
    parser.add_argument("--wait", type=float, default=0, help="seconds to keep retrying /health while the server starts")
    args = parser.parse_args()
    deadline = time.monotonic() + args.wait
    while True:
        try:
            health = fetch(f"{args.url}/health", timeout=5)
            break
        except (urllib.error.URLError, ConnectionError) as error:
            if time.monotonic() >= deadline:
                print(f"clef2-check: /health: {error}", file=sys.stderr)
                return 1
            time.sleep(1)
    if health.get("status") != "ok":
        print(f"clef2-check: /health says {health}", file=sys.stderr)
        return 1
    if args.health_only:
        return 0
    request = json.loads(args.request.read_text())
    started = time.perf_counter()
    try:
        response = fetch(f"{args.url}/v1/systemone", json.dumps(request).encode(), timeout=300)
    except urllib.error.HTTPError as error:
        print(f"clef2-check: /v1/systemone: {error.code} {error.read().decode(errors='replace')}", file=sys.stderr)
        return 1
    problems = check_answers(request, response)
    if problems:
        print("clef2-check: " + "; ".join(problems), file=sys.stderr)
        return 1
    print(json.dumps({"wall_ms": round((time.perf_counter() - started) * 1e3), **response}, indent=1))
    return 0


if __name__ == "__main__":
    sys.exit(main())
