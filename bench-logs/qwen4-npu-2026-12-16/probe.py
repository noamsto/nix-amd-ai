#!/usr/bin/env python3
"""Streaming probe for an OpenAI-compatible `flm serve`: TTFT, prefill t/s, decode t/s,
package power (RAPL) and memory per request. One JSON line per request on stdout.

usage: probe.py PORT MODEL LABEL TARGET_TOKENS [--max-tokens N] [--text FILE]
Prompt tokens are taken from the server's usage field, never guessed.
"""
import argparse, glob, json, os, sys, threading, time, urllib.request


def rapl_path():
    # the package zone is the one named "package-0"; energy_uj may be root-only
    for z in sorted(glob.glob("/sys/class/powercap/*/name")):
        if open(z).read().strip().startswith("package"):
            p = os.path.join(os.path.dirname(z), "energy_uj")
            if os.access(p, os.R_OK):
                return p
    return None


def mem_avail_kb():
    for l in open("/proc/meminfo"):
        if l.startswith("MemAvailable:"):
            return int(l.split()[1])


def flm_rss_kb():
    tot = 0
    for p in glob.glob("/proc/[0-9]*/comm"):
        try:
            if open(p).read().strip() in ("flm", "flm-server"):
                for l in open(os.path.dirname(p) + "/status"):
                    if l.startswith("VmRSS:"):
                        tot += int(l.split()[1])
        except OSError:
            pass
    return tot


class Sampler(threading.Thread):
    """Samples package power and memory every 0.5 s until stopped."""
    def __init__(self):
        super().__init__(daemon=True)
        self.rapl = rapl_path()
        self.stop_ev = threading.Event()
        self.watts, self.min_avail, self.max_rss = [], mem_avail_kb(), 0

    def run(self):
        last = (time.time(), int(open(self.rapl).read())) if self.rapl else None
        while not self.stop_ev.wait(0.5):
            self.min_avail = min(self.min_avail, mem_avail_kb())
            self.max_rss = max(self.max_rss, flm_rss_kb())
            if self.rapl:
                now = (time.time(), int(open(self.rapl).read()))
                if now[1] >= last[1]:
                    self.watts.append((now[1] - last[1]) / 1e6 / (now[0] - last[0]))
                last = now


def build_prompt(text, target_tokens):
    # ~4 chars/token; numbered paragraphs keep repeated text from being one cacheable run
    chars, out, i = target_tokens * 4, [], 0
    while sum(map(len, out)) < chars:
        out.append(f"[{i}] " + text[(i * 997) % max(1, len(text) - 1200):][:1200] + "\n")
        i += 1
    return "".join(out)[:chars]


def run(a):
    text = open(a.text).read()
    body = {"model": a.model, "stream": True, "max_tokens": a.max_tokens, "temperature": 0.7,
            "stream_options": {"include_usage": True},
            "messages": [{"role": "user", "content": f"Run id {os.urandom(8).hex()}.\n" + build_prompt(text, a.target) +
                          "\n\nSummarise the text above in one paragraph."}]}
    s = Sampler(); s.start()
    t0 = time.time(); first = None; usage = None; ncontent = 0
    req = urllib.request.Request(f"http://127.0.0.1:{a.port}/v1/chat/completions",
                                 json.dumps(body).encode(), {"Content-Type": "application/json"})
    err = None
    try:
        with urllib.request.urlopen(req, timeout=3600) as r:
            for line in r:
                line = line.decode().strip()
                if not line.startswith("data:") or line.endswith("[DONE]"):
                    continue
                j = json.loads(line[5:])
                if j.get("usage"):
                    usage = j["usage"]
                for c in j.get("choices", []):
                    d = c.get("delta", {})
                    if d.get("content") or d.get("reasoning_content") or d.get("reasoning"):
                        if first is None:
                            first = time.time()
                        ncontent += 1
    except Exception as e:  # report, don't hide
        err = repr(e)
    t1 = time.time(); s.stop_ev.set(); s.join()
    row = {"label": a.label, "model": a.model, "target_tokens": a.target, "error": err,
           "loadavg1": os.getloadavg()[0], "rapl": bool(s.rapl),
           "ttft_s": None if first is None else round(first - t0, 2),
           "usage": usage, "stream_chunks": ncontent,
           "min_mem_available_gib": round(s.min_avail / 1048576, 1),
           "max_flm_rss_gib": round(s.max_rss / 1048576, 2),
           "pkg_watts_mean": round(sum(s.watts) / len(s.watts), 1) if s.watts else None,
           "pkg_watts_max": round(max(s.watts), 1) if s.watts else None}
    if usage and first:
        pt, ct = usage.get("prompt_tokens"), usage.get("completion_tokens")
        row["prefill_tps"] = round(pt / (first - t0), 1) if pt else None
        row["decode_tps"] = round((ct - 1) / (t1 - first), 2) if ct and ct > 1 and t1 > first else None
    print(json.dumps(row), flush=True)


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("port"); p.add_argument("model"); p.add_argument("label")
    p.add_argument("target", type=int)
    p.add_argument("--max-tokens", type=int, default=128)
    p.add_argument("--text", default=os.path.join(os.path.dirname(os.path.abspath(__file__)), "../../README.md"))
    run(p.parse_args())
