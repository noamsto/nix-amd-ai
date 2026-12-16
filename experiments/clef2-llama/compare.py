"""Winner agreement and probability deltas against the BF16 reference.

    python compare.py --label q8_0
    python compare.py --label strata-check --answers ../clef2-strata/results/bridge-balanced.json   # expect 52/55
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path

import common


def compare(answers_path: Path, label: str) -> dict:
    reference = json.loads((common.STRATA / "results/reference.json").read_text())["records"]
    got_all = json.loads(answers_path.read_text())["records"]
    questions = []
    for record_id, ref in reference.items():
        for question_id, want in ref["answers"].items():
            have = got_all[record_id]["answers"][question_id]
            if have["options"] != want["options"]:
                raise SystemExit(f"{record_id}/{question_id}: option order differs")
            deltas = [abs(a - b) for a, b in zip(have["probs"], want["probs"], strict=True)]
            kind = "noul" if want["options"] == ["true", "false"] else "score" if want["options"][0] == "0" else "choice"
            questions.append(
                {
                    "record": record_id,
                    "question": question_id,
                    "type": kind,
                    "reference_winner": want["winner"],
                    "winner": have["winner"],
                    "agree": have["winner"] == want["winner"],
                    "max_abs_dp": round(max(deltas), 6),
                    "reference_top_p": max(want["probs"]),
                }
            )
    total = len(questions)
    agree = sum(q["agree"] for q in questions)
    by_type = {
        kind: f"{sum(q['agree'] for q in questions if q['type'] == kind)}/{sum(q['type'] == kind for q in questions)}"
        for kind in ("choice", "noul", "score")
    }
    return {
        "label": label,
        "questions": total,
        "agree": agree,
        "agreement": round(agree / total, 4),
        "by_type": by_type,
        "max_abs_dp": max(q["max_abs_dp"] for q in questions),
        "mean_max_abs_dp": round(sum(q["max_abs_dp"] for q in questions) / total, 6),
        "disagreements": [q for q in questions if not q["agree"]],
        "per_question": questions,
    }


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--label", required=True)
    parser.add_argument("--answers", type=Path)
    args = parser.parse_args()
    path = args.answers or common.RESULTS / f"answers-{args.label}.json"
    result = compare(path, args.label)
    (common.RESULTS / f"agreement-{args.label}.json").write_text(json.dumps(result, indent=1) + "\n")
    print(json.dumps({k: v for k, v in result.items() if k != "per_question"}, indent=1))


if __name__ == "__main__":
    main()
