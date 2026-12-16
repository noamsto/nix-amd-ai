"""Post every record in ../clef2-strata/records.jsonl to a running llama-server and keep the answers.

    python run.py --label q8_0
"""

from __future__ import annotations

import argparse
import json
import statistics

import common


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--label", required=True, help="lowercase quant name, e.g. q8_0")
    args = parser.parse_args()
    records = {}
    for record in common.load_records():
        reply, wall = common.systemone(record)
        answers = {
            qid: common.to_reference_shape(question, reply["answers"][qid])
            for qid, question in record["questions"].items()
        }
        records[record["id"]] = {
            "tokens": reply["usage"]["input_tokens"],
            "seconds": round(wall, 3),
            "answers": answers,
            "raw": reply["answers"],
        }
    out = {"label": args.label, "records": records}
    (common.RESULTS / f"answers-{args.label}.json").write_text(json.dumps(out, indent=1) + "\n")
    print(f"{len(records)} records, median {statistics.median(r['seconds'] for r in records.values()):.2f} s")


if __name__ == "__main__":
    main()
