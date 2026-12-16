"""Clef 2 decision service: Strata's quantized backbone (strata-q4-lite --hidden) under Cloudflare's BF16 JointSchemaHead.

    GET  /health         liveness and load state; never touches the GPU
    POST /v1/systemone   a SystemOne request body (model, state, questions) -> a SystemOne response body

One decision runs at a time. The engine starts on the first request and stops after --idle-unload seconds without one,
which hands its ~23 GiB of GTT back to other GPU work. After each decision the next one waits so that the engine's
share of wall time stays at or under --duty-cycle. README.md beside this file has the reasoning and the numbers.

torch, transformers and the weights' own code are imported only when the backend first loads, so the HTTP, scheduling
and validation layers run (and are tested) with plain python3.
"""

from __future__ import annotations

import argparse
import hashlib
import importlib
import importlib.util
import json
import logging
import mmap
import os
import struct
import subprocess
import sys
import tempfile
import threading
import time
import types
import warnings
from collections.abc import Callable
from dataclasses import dataclass
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Protocol

log = logging.getLogger("clef2")

QUESTION_TYPES = ("noul", "choice", "score")
HIDDEN_SIZE = 2048
MAX_BODY_BYTES = 1 << 20


class RequestError(Exception):
    def __init__(self, status: HTTPStatus, message: str, retry_after: int | None = None) -> None:
        super().__init__(message)
        self.status = status
        self.retry_after = retry_after


def validate(request: Any) -> None:
    """The checks upstream's systemone() makes before encoding, plus this service's own limits."""
    if not isinstance(request, dict):
        raise RequestError(HTTPStatus.BAD_REQUEST, "body must be a JSON object")
    if not isinstance(request.get("model"), str) or "state" not in request:
        raise RequestError(HTTPStatus.BAD_REQUEST, "model and state are required")
    if request.get("images") or request.get("videos"):
        raise RequestError(HTTPStatus.BAD_REQUEST, "images and videos are not served: this service has no vision path")
    questions = request.get("questions")
    if not isinstance(questions, dict) or not questions:
        raise RequestError(HTTPStatus.BAD_REQUEST, "at least one question is required")
    for question_id, question in questions.items():
        if not isinstance(question, dict) or question.get("type") not in QUESTION_TYPES:
            raise RequestError(HTTPStatus.BAD_REQUEST, f"{question_id}: type must be noul, choice, or score")
        if not isinstance(question.get("instructions", ""), str):
            raise RequestError(HTTPStatus.BAD_REQUEST, f"{question_id}: instructions must be a string")
        criteria = question.get("criteria")
        if question["type"] == "choice" and not (isinstance(criteria, dict) and criteria):
            raise RequestError(HTTPStatus.BAD_REQUEST, f"{question_id}: choice criteria must be a non-empty object")
        if question["type"] == "score" and not (isinstance(criteria, list) and criteria):
            raise RequestError(HTTPStatus.BAD_REQUEST, f"{question_id}: score criteria must be a non-empty list")
        if question["type"] == "noul" and criteria is not None and not isinstance(criteria, dict):
            raise RequestError(HTTPStatus.BAD_REQUEST, f"{question_id}: noul criteria must be an object")
        texts = criteria.values() if isinstance(criteria, dict) else criteria or []
        if not all(isinstance(text, str) for text in texts):
            raise RequestError(HTTPStatus.BAD_REQUEST, f"{question_id}: criteria descriptions must be strings")


class Backend(Protocol):
    @property
    def loaded(self) -> bool: ...

    def decide(self, request: dict[str, Any]) -> tuple[dict[str, Any], float]:
        """The response body, and the seconds the GPU was busy computing it (engine start-up excluded)."""
        ...

    def unload(self) -> None: ...


class Scheduler:
    """Single flight, a bounded queue, a queue timeout, and a duty-cycle gap between GPU calls."""

    def __init__(
        self,
        duty_cycle: float,
        max_queue: int,
        queue_timeout: float,
        clock: Callable[[], float] = time.monotonic,
        sleep: Callable[[float], None] = time.sleep,
    ) -> None:
        if not 0 < duty_cycle <= 1:
            raise ValueError("duty cycle must be in (0, 1]")
        self.duty_cycle = duty_cycle
        self.max_queue = max_queue
        self.queue_timeout = queue_timeout
        self.clock = clock
        self.sleep = sleep
        self.lock = threading.Lock()
        self.state = threading.Lock()
        self.waiting = 0
        self.next_start = 0.0
        self.last_done = clock()

    def run(self, call: Callable[[], tuple[Any, float]]) -> Any:
        with self.state:
            if self.waiting >= self.max_queue:
                raise RequestError(HTTPStatus.SERVICE_UNAVAILABLE, "queue full", retry_after=5)
            self.waiting += 1
        try:
            if not self.lock.acquire(timeout=self.queue_timeout):
                raise RequestError(HTTPStatus.SERVICE_UNAVAILABLE, "timed out waiting for the engine", retry_after=5)
        finally:
            with self.state:
                self.waiting -= 1
        try:
            gap = self.next_start - self.clock()
            if gap > 0:
                self.sleep(gap)
            result, busy = call()
            self.next_start = self.clock() + busy * (1 / self.duty_cycle - 1)
            return result
        finally:
            self.last_done = self.clock()
            self.lock.release()

    def idle_for(self) -> float:
        return self.clock() - self.last_done


class Service:
    def __init__(self, backend: Backend, scheduler: Scheduler, idle_unload: float, info: dict[str, Any]) -> None:
        self.backend = backend
        self.scheduler = scheduler
        self.idle_unload = idle_unload
        self.info = info
        self.served = 0

    def decide(self, request: Any) -> dict[str, Any]:
        validate(request)
        response = self.scheduler.run(lambda: self.backend.decide(request))
        self.served += 1
        return response

    def reap(self) -> bool:
        """Stop the engine if it has been idle too long; True if it did. Never waits for a running decision."""
        if not self.backend.loaded or self.scheduler.idle_for() < self.idle_unload:
            return False
        if not self.scheduler.lock.acquire(blocking=False):
            return False
        try:
            if not self.backend.loaded or self.scheduler.idle_for() < self.idle_unload:
                return False
            log.info("idle for %.0f s: stopping the engine", self.scheduler.idle_for())
            self.backend.unload()
            return True
        finally:
            self.scheduler.lock.release()

    def health(self) -> dict[str, Any]:
        return {
            "status": "ok",
            "engine": "loaded" if self.backend.loaded else "unloaded",
            "served": self.served,
            "waiting": self.scheduler.waiting,
            "idle_s": round(self.scheduler.idle_for(), 1),
            "idle_unload_s": self.idle_unload,
            "duty_cycle": self.scheduler.duty_cycle,
            **self.info,
        }


def handler_for(service: Service) -> type[BaseHTTPRequestHandler]:
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, format: str, *args: Any) -> None:  # noqa: A002 - BaseHTTPRequestHandler's signature
            log.debug("%s " + format, self.address_string(), *args)

        def reply(self, status: HTTPStatus, body: dict[str, Any], retry_after: int | None = None) -> None:
            data = json.dumps(body).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            if retry_after is not None:
                self.send_header("Retry-After", str(retry_after))
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self) -> None:
            if self.path == "/health":
                self.reply(HTTPStatus.OK, service.health())
            else:
                self.reply(HTTPStatus.NOT_FOUND, {"error": "not found"})

        def do_POST(self) -> None:
            if self.path != "/v1/systemone":
                self.reply(HTTPStatus.NOT_FOUND, {"error": "not found"})
                return
            try:
                try:
                    length = int(self.headers.get("Content-Length") or 0)
                except ValueError:
                    raise RequestError(HTTPStatus.BAD_REQUEST, "bad Content-Length") from None
                if length < 0:
                    raise RequestError(HTTPStatus.BAD_REQUEST, "bad Content-Length")
                if length > MAX_BODY_BYTES:
                    raise RequestError(HTTPStatus.REQUEST_ENTITY_TOO_LARGE, f"body over {MAX_BODY_BYTES} bytes")
                try:
                    request = json.loads(self.rfile.read(length))
                except (json.JSONDecodeError, UnicodeDecodeError) as error:
                    raise RequestError(HTTPStatus.BAD_REQUEST, f"invalid JSON: {error}") from error
                self.reply(HTTPStatus.OK, service.decide(request))
            except RequestError as error:
                # An error raised before the body is read leaves it on a keep-alive socket, where it would be
                # parsed as the next request.
                self.close_connection = True
                self.reply(error.status, {"error": str(error)}, error.retry_after)
            except Exception as error:
                log.exception("decision failed")
                self.reply(HTTPStatus.INTERNAL_SERVER_ERROR, {"error": f"internal error ({type(error).__name__})"})

    return Handler


# ---- the real backend


def load_module(name: str, path: Path) -> types.ModuleType:
    spec = importlib.util.spec_from_file_location(name, path)
    if spec is None or spec.loader is None:
        raise ImportError(path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module  # its dataclasses resolve annotations through sys.modules
    spec.loader.exec_module(module)
    return module


def load_tokenizer(directory: Path) -> Any:
    """The weights' Qwen4Tokenizer, imported as a package from the read-only snapshot.

    AutoTokenizer's trust_remote_code path would copy this code into a writable modules cache first.
    """
    package = types.ModuleType("clef2_tokenizer")
    package.__path__ = [str(directory)]
    sys.modules[package.__name__] = package
    tokenizer = importlib.import_module("clef2_tokenizer.tokenization_qwen4").Qwen4Tokenizer.from_pretrained(
        str(directory), local_files_only=True
    )
    if tokenizer.pad_token_id is None:
        tokenizer.pad_token = tokenizer.eos_token
    return tokenizer


def mapped_tensor(path: Path, key: str) -> Any:
    """One tensor of a safetensors file as a read-only memory map: the lm_head rows stay droppable page cache."""
    import torch

    dtypes = {"BF16": torch.bfloat16, "F16": torch.float16, "F32": torch.float32}
    with path.open("rb") as handle:
        (header_len,) = struct.unpack("<Q", handle.read(8))
        entry = json.loads(handle.read(header_len))[key]
        mapped = mmap.mmap(handle.fileno(), 0, access=mmap.ACCESS_READ)
    start, end = entry["data_offsets"]
    dtype = dtypes[entry["dtype"]]
    with warnings.catch_warnings():
        warnings.filterwarnings("ignore", message="The given buffer is not writable")
        flat = torch.frombuffer(mapped, dtype=dtype, count=(end - start) // dtype.itemsize, offset=8 + header_len + start)
    return flat.view(entry["shape"])


@dataclass
class EngineConfig:
    binary: str
    pack: Path
    ple: Path
    ple_io: str
    max_ctx: int
    max_tokens: int
    scratch: Path
    timeout: float


class Engine:
    """A warm `strata-q4-lite --hidden -`: token ids in over stdin, [P, 2048] f32 hidden states out through a file."""

    def __init__(self, config: EngineConfig) -> None:
        self.config = config
        self.scratch = Path(tempfile.mkdtemp(prefix="hidden-", dir=config.scratch))
        argv = [
            config.binary, "--model", str(config.pack), "--ple-gguf", str(config.ple), "--ple-io", config.ple_io,
            "--kv", "fp16", "--max-ctx", str(config.max_ctx), "--max-tokens", str(config.max_tokens), "--hidden", "-",
        ]  # fmt: skip
        log.info("starting %s", " ".join(argv))
        self.proc = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1)
        self.count = 0

    def hidden(self, ids: tuple[int, ...]) -> tuple[Any, float]:
        """Hidden states and the engine's own prefill time in seconds, which leaves out loading the pack."""
        import numpy as np

        assert self.proc.stdin is not None and self.proc.stdout is not None
        self.count += 1
        out = self.scratch / f"{self.count}.f32"
        self.proc.stdin.write(json.dumps({"id": str(self.count), "ids": list(ids), "out": str(out)}) + "\n")
        self.proc.stdin.flush()
        # A wedged GPU leaves the engine alive but silent; killing it ends the read with EOF, and the caller unloads.
        watchdog = threading.Timer(self.config.timeout, self.proc.kill)
        watchdog.start()
        try:
            while True:
                line = self.proc.stdout.readline()
                if not line:
                    raise RuntimeError(f"strata-q4-lite exited with {self.proc.wait()}")
                if line.startswith("done "):
                    break
        finally:
            watchdog.cancel()
        _, rid, count, ms = line.split()
        if rid != str(self.count) or int(count) != len(ids):
            raise RuntimeError(f"engine answered {line.strip()!r} for request {self.count} of {len(ids)} ids")
        try:
            return np.fromfile(out, dtype=np.float32).reshape(len(ids), HIDDEN_SIZE), float(ms) / 1e3
        finally:
            out.unlink()

    def close(self) -> None:
        if self.proc.poll() is None:
            assert self.proc.stdin is not None
            self.proc.stdin.close()
            try:
                self.proc.wait(timeout=60)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait()
        for leftover in self.scratch.iterdir():
            leftover.unlink()
        self.scratch.rmdir()


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for block in iter(lambda: handle.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


class ClefBackend:
    def __init__(self, strata_dir: Path, lm_head: Path, engine: EngineConfig, threads: int) -> None:
        self.strata_dir = strata_dir
        self.lm_head_path = lm_head
        self.engine_config = engine
        self.threads = threads
        self.engine: Engine | None = None
        self.parts: tuple[Any, Any, Any, Any] | None = None

    @property
    def loaded(self) -> bool:
        return self.engine is not None

    def _parts(self) -> tuple[Any, Any, Any, Any]:
        """Cloudflare's module, the tokenizer, the head and the lm_head rows; loaded once, kept on the CPU."""
        if self.parts is None:
            import torch
            from safetensors.torch import load_file

            torch.set_num_threads(self.threads)
            clef = load_module("joint_schema_model", self.strata_dir / "joint_schema_model.py")
            tokenizer = load_tokenizer(self.strata_dir / "tokenizer")
            head_file = self.strata_dir / "joint_head.safetensors"
            log.info("joint_head.safetensors sha256 %s", sha256(head_file))
            head = clef.JointSchemaHead(**json.loads((self.strata_dir / "joint_head_config.json").read_text()))
            head.load_state_dict(load_file(head_file), strict=True)
            head = head.to(dtype=torch.bfloat16).eval().requires_grad_(False)
            self.parts = (clef, tokenizer, head, mapped_tensor(self.lm_head_path, "lm_head.weight"))
        return self.parts

    def decide(self, request: dict[str, Any]) -> tuple[dict[str, Any], float]:
        import torch

        clef, tokenizer, head, lm_head = self._parts()
        try:
            encoded = clef.encode_record(tokenizer, request, max_length=self.engine_config.max_ctx)
        except ValueError as error:
            raise RequestError(HTTPStatus.REQUEST_ENTITY_TOO_LARGE, str(error)) from error
        if self.engine is None:
            self.engine = Engine(self.engine_config)
        started = time.perf_counter()
        try:
            hidden, busy = self.engine.hidden(encoded.input_ids)
        except Exception:
            self.unload()
            raise
        engine_s = time.perf_counter() - started
        ids = torch.tensor([encoded.input_ids])
        with torch.inference_mode():
            logits = head(torch.from_numpy(hidden).to(torch.bfloat16).unsqueeze(0), ids, torch.ones_like(ids), [encoded], lm_head)[0]
        head_s = time.perf_counter() - started - engine_s
        answers = {
            question.question_id: clef.systemone_answer(
                request["questions"][question.question_id],
                dict(zip(question.option_ids, question_logits.float().softmax(-1).tolist(), strict=True)),
            )
            for question, question_logits in zip(encoded.questions, logits, strict=True)
        }
        response = {
            "model": request["model"],
            "answers": answers,
            "usage": {
                "input_tokens": len(encoded.input_ids),
                "output_tokens": 0,
                "truncated": len(encoded.input_ids) >= self.engine_config.max_ctx,
            },
            "timing_ms": {"engine": round(engine_s * 1e3, 1), "prefill": round(busy * 1e3, 1), "head": round(head_s * 1e3, 1)},
        }
        return response, busy

    def unload(self) -> None:
        if self.engine is not None:
            engine, self.engine = self.engine, None
            engine.close()


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--strata-dir", type=Path, required=True, help="Xylolabs/clef-2-Strata snapshot directory")
    parser.add_argument("--lm-head", type=Path, required=True, help="safetensors file that holds lm_head.weight")
    parser.add_argument("--pack", default="clef-2-Balanced.strata")
    parser.add_argument("--ple", default="clef-2-PLE-Q8_0.gguf")
    parser.add_argument("--ple-io", choices=["mmap", "ram"], default="mmap")
    parser.add_argument("--engine", default=os.environ.get("CLEF2_ENGINE"), help="strata-q4-lite with strata-hidden.patch")
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=13320)
    parser.add_argument("--max-ctx", type=int, default=8192)
    parser.add_argument("--max-tokens", type=int, default=2048, help="prefill chunk size")
    parser.add_argument("--idle-unload", type=float, default=300.0, help="seconds without a request before the engine stops")
    parser.add_argument("--duty-cycle", type=float, default=0.25, help="largest share of wall time the engine may hold")
    parser.add_argument("--max-queue", type=int, default=4)
    parser.add_argument("--queue-timeout", type=float, default=60.0)
    parser.add_argument(
        "--engine-timeout", type=float, default=300.0, help="seconds one decision may take, the cold start included"
    )
    parser.add_argument("--threads", type=int, default=8, help="CPU threads for the head")
    parser.add_argument("--scratch", type=Path, default=Path(os.environ.get("RUNTIME_DIRECTORY") or tempfile.gettempdir()))
    parser.add_argument("--log-level", default="INFO")
    args = parser.parse_args()
    logging.basicConfig(level=args.log_level, format="%(levelname)s %(name)s: %(message)s")
    if not args.engine:
        parser.error("--engine or CLEF2_ENGINE is required")
    for path in (args.strata_dir / args.pack, args.strata_dir / args.ple, args.lm_head):
        if not path.exists():
            parser.error(f"{path} does not exist")

    sys.dont_write_bytecode = True  # the weights' code lives in a read-only snapshot
    engine = EngineConfig(
        binary=args.engine, pack=args.strata_dir / args.pack, ple=args.strata_dir / args.ple, ple_io=args.ple_io,
        max_ctx=args.max_ctx, max_tokens=args.max_tokens, scratch=args.scratch,
        timeout=args.engine_timeout,
    )  # fmt: skip
    backend = ClefBackend(args.strata_dir, args.lm_head, engine, args.threads)
    scheduler = Scheduler(args.duty_cycle, args.max_queue, args.queue_timeout)
    service = Service(backend, scheduler, args.idle_unload, {"pack": args.pack, "max_ctx": args.max_ctx})

    def reaper() -> None:
        while True:
            time.sleep(5)
            try:
                service.reap()
            except Exception:
                log.exception("idle unload failed")

    threading.Thread(target=reaper, daemon=True).start()
    server = ThreadingHTTPServer((args.host, args.port), handler_for(service))
    log.info("listening on %s:%d", args.host, args.port)
    try:
        server.serve_forever()
    finally:
        backend.unload()


if __name__ == "__main__":
    main()
