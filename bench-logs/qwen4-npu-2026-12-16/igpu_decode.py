#!/usr/bin/env python3
"""igpu_decode.py PORT MODEL N -- N-token streamed decode against an OpenAI-compatible server
(the iGPU side of the concurrency row); prints one JSON line with decode t/s from the server's usage field."""
import json, sys, time, urllib.request
port, model, n = sys.argv[1], sys.argv[2], int(sys.argv[3])
body = {"model": model, "stream": True, "max_tokens": n, "temperature": 0.7, "stream_options": {"include_usage": True},
        "messages": [{"role": "user", "content": "Write a long story about a lighthouse keeper."}]}
req = urllib.request.Request(f"http://127.0.0.1:{port}/v1/chat/completions", json.dumps(body).encode(), {"Content-Type": "application/json"})
t0 = first = usage = None
t0 = time.time()
with urllib.request.urlopen(req, timeout=900) as r:
    for line in r:
        line = line.decode().strip()
        if not line.startswith("data:") or line.endswith("[DONE]"):
            continue
        j = json.loads(line[5:]); usage = j.get("usage") or usage
        for c in j.get("choices", []):
            d = c.get("delta", {})
            if first is None and (d.get("content") or d.get("reasoning_content") or d.get("reasoning")):
                first = time.time()
t1 = time.time(); ct = (usage or {}).get("completion_tokens")
print(json.dumps({"ttft_s": round(first - t0, 2) if first else None, "completion_tokens": ct,
                  "decode_tps": round((ct - 1) / (t1 - first), 2) if ct and first else None}))
