"""Winner agreement and probability deltas, bridge vs BF16 reference: python compare.py --tier compact"""

from __future__ import annotations

import argparse
import json

import clefio

K2_MIN_FRACTION = 45 / 50  # K2: below 45 of ~50 questions on the best tier that fits


def compare(tier: str) -> dict:
    reference = json.loads((clefio.RESULTS / "reference.json").read_text())["records"]
    bridge = json.loads((clefio.RESULTS / f"bridge-{tier}.json").read_text())["records"]
    questions = []
    for record_id, ref in reference.items():
        got = bridge[record_id]["answers"]
        for question_id, want in ref["answers"].items():
            have = got[question_id]
            if have["options"] != want["options"]:
                raise SystemExit(f"{record_id}/{question_id}: option order differs")
            deltas = [abs(a - b) for a, b in zip(have["probs"], want["probs"], strict=True)]
            questions.append(
                {
                    "record": record_id,
                    "question": question_id,
                    "reference_winner": want["winner"],
                    "bridge_winner": have["winner"],
                    "agree": have["winner"] == want["winner"],
                    "max_abs_dp": round(max(deltas), 6),
                    "reference_top_p": max(want["probs"]),
                }
            )
    agree = sum(q["agree"] for q in questions)
    total = len(questions)
    return {
        "tier": tier,
        "records": len(reference),
        "questions": total,
        "agree": agree,
        "agreement": round(agree / total, 4),
        "k2_fires": agree < K2_MIN_FRACTION * total,
        "max_abs_dp": max(q["max_abs_dp"] for q in questions),
        "mean_max_abs_dp": round(sum(q["max_abs_dp"] for q in questions) / total, 6),
        "disagreements": [q for q in questions if not q["agree"]],
        "per_question": questions,
    }


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--tier", default="compact")
    args = parser.parse_args()
    result = compare(args.tier)
    (clefio.RESULTS / f"agreement-{args.tier}.json").write_text(json.dumps(result, indent=1) + "\n")
    summary = {key: value for key, value in result.items() if key != "per_question"}
    print(json.dumps(summary, indent=1))


if __name__ == "__main__":
    main()
