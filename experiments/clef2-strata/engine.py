"""A warm strata-q4-lite --hidden process (strata-hidden.patch): token ids in, final hidden states out."""

from __future__ import annotations

import json
import os
import subprocess
import tempfile
from pathlib import Path
from typing import Self

import numpy as np

import clefio

HIDDEN_SIZE = 2048
TIERS = {"compact": "clef-2-Compact.strata", "balanced": "clef-2-Balanced.strata", "ultra": "clef-2-Ultra.strata"}
PLE = "clef-2-PLE-Q8_0.gguf"
# Fixed for every run (K1, K2 and K3 alike) and written into every result file.
ENV = {"STRATA_HALO_Q4": "1"}
# The Q8_0 PLE table is 21.8 GB: locked in RAM beside Compact, memory-mapped beside the larger tiers (45 GB budget).
PLE_IO = {"compact": "ram", "balanced": "mmap", "ultra": "mmap"}


def default_flags(tier: str, max_tokens: int = 2048) -> list[str]:
    return ["--kv", "fp16", "--max-ctx", "8192", "--max-tokens", str(max_tokens), "--ple-io", PLE_IO[tier]]


def binary() -> str:
    path = os.environ.get("STRATA_HIDDEN_BIN")
    if not path:
        raise SystemExit("set STRATA_HIDDEN_BIN to the strata-q4-lite built from engine.nix")
    return path


class Engine:
    def __init__(self, tier: str = "compact", flags: list[str] | None = None) -> None:
        root = clefio.snapshot(clefio.STRATA, [TIERS[tier], PLE])
        self.flags = default_flags(tier) if flags is None else list(flags)
        self.argv = [binary(), "--model", str(root / TIERS[tier]), "--ple-gguf", str(root / PLE), *self.flags, "--hidden", "-"]
        self.tier = tier
        self.scratch = Path(tempfile.mkdtemp(prefix="clef2-hidden-"))
        self.proc = subprocess.Popen(
            self.argv,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            text=True,
            bufsize=1,
            env={**os.environ, **ENV},
        )
        self._count = 0

    def describe(self) -> dict:
        return {"tier": self.tier, "env": ENV, "flags": self.flags, "ple": PLE, "revision": clefio.STRATA[1]}

    def hidden(self, ids: list[int] | tuple[int, ...]) -> tuple[np.ndarray, float]:
        """Hidden states [P, 2048] f32 and the engine's own wall time in ms."""
        assert self.proc.stdin is not None and self.proc.stdout is not None
        self._count += 1
        out = self.scratch / f"{self._count}.f32"
        self.proc.stdin.write(json.dumps({"id": str(self._count), "ids": list(ids), "out": str(out)}) + "\n")
        self.proc.stdin.flush()
        while True:
            line = self.proc.stdout.readline()
            if not line:
                raise RuntimeError(f"strata-q4-lite exited with {self.proc.wait()}")
            if line.startswith("done "):
                break
        _, rid, count, ms = line.split()
        if rid != str(self._count) or int(count) != len(ids):
            raise RuntimeError(f"engine answered {line.strip()!r} for request {self._count} of {len(ids)} ids")
        values = np.fromfile(out, dtype=np.float32)
        out.unlink()
        return values.reshape(len(ids), HIDDEN_SIZE), float(ms)

    def close(self) -> None:
        if self.proc.stdin:
            self.proc.stdin.close()
        self.proc.wait(timeout=120)
        self.scratch.rmdir()

    def __enter__(self) -> Self:
        return self

    def __exit__(self, *_: object) -> None:
        if self.proc.poll() is None:
            self.close()
