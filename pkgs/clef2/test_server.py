"""server.py's HTTP, validation and scheduling layers against a fake backend: plain python3, no GPU, no torch.

    python3 test_server.py
"""

from __future__ import annotations

import json
import socket
import sys
import threading
import unittest
import urllib.error
import urllib.request
from http.server import ThreadingHTTPServer
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parent))
import server  # noqa: E402

SAMPLE = json.loads((Path(__file__).resolve().parent / "sample-request.json").read_text())


class FakeClock:
    def __init__(self) -> None:
        self.now = 1000.0
        self.slept: list[float] = []

    def __call__(self) -> float:
        return self.now

    def sleep(self, seconds: float) -> None:
        self.slept.append(seconds)
        self.now += seconds


class FakeBackend:
    def __init__(self, clock: FakeClock, busy: float = 1.0) -> None:
        self.clock = clock
        self.busy = busy
        self.engine = False
        self.calls = 0
        self.unloads = 0
        self.fail_next = False
        self.gate: threading.Event | None = None
        self.entered = threading.Event()

    @property
    def loaded(self) -> bool:
        return self.engine

    def decide(self, request: dict[str, Any]) -> tuple[dict[str, Any], float]:
        self.entered.set()
        if self.gate is not None:
            self.gate.wait(10)
        self.calls += 1
        if self.fail_next:
            self.fail_next = False
            self.engine = False
            raise RuntimeError("strata-q4-lite exited with -11")
        self.engine = True
        self.clock.now += self.busy
        answers = {}
        for question_id, question in request["questions"].items():
            if question["type"] == "noul":
                answers[question_id] = {"type": "noul", "noul": 0.5}
            elif question["type"] == "choice":
                answers[question_id] = {"type": "choice", "choice": sorted(question["criteria"])[0], "confidence": 0.5}
            else:
                answers[question_id] = {"type": "score", "score": 0.0, "confidence": 0.5}
        return {"model": request["model"], "answers": answers, "usage": {"input_tokens": 1, "output_tokens": 0}}, self.busy

    def unload(self) -> None:
        self.engine = False
        self.unloads += 1


def make(duty: float = 0.25, max_queue: int = 4, queue_timeout: float = 5.0, idle_unload: float = 300.0):
    clock = FakeClock()
    backend = FakeBackend(clock)
    scheduler = server.Scheduler(duty, max_queue, queue_timeout, clock=clock, sleep=clock.sleep)
    return clock, backend, scheduler, server.Service(backend, scheduler, idle_unload, {"pack": "test"})


class Validation(unittest.TestCase):
    def rejects(self, request: Any, fragment: str) -> None:
        with self.assertRaises(server.RequestError) as caught:
            server.validate(request)
        self.assertEqual(caught.exception.status, 400)
        self.assertIn(fragment, str(caught.exception))

    def test_sample_is_valid(self) -> None:
        server.validate(SAMPLE)

    def test_rejects(self) -> None:
        self.rejects([], "JSON object")
        self.rejects({"state": {}}, "model and state")
        self.rejects({"model": "clef-2"}, "model and state")
        self.rejects({"model": "clef-2", "state": {}, "questions": {}}, "at least one question")
        self.rejects({"model": "clef-2", "state": {}, "questions": {"q": {"type": "maybe"}}}, "type must be")
        self.rejects({"model": "clef-2", "state": {}, "questions": {"q": {"type": "choice", "criteria": {}}}}, "choice criteria")
        self.rejects({"model": "clef-2", "state": {}, "questions": {"q": {"type": "score", "criteria": {"a": 1}}}}, "score criteria")
        self.rejects({**SAMPLE, "images": ["data:image/png;base64,AA=="]}, "no vision path")
        self.rejects({"model": "clef-2", "state": {}, "questions": {"q": {"type": "choice", "criteria": {"a": 1}}}}, "must be strings")
        self.rejects({"model": "clef-2", "state": {}, "questions": {"q": {"type": "score", "criteria": [None]}}}, "must be strings")
        self.rejects({"model": "clef-2", "state": {}, "questions": {"q": {"type": "noul", "criteria": ["yes"]}}}, "noul criteria")
        self.rejects({"model": "clef-2", "state": {}, "questions": {"q": {"type": "noul", "instructions": 3}}}, "instructions")


class Scheduling(unittest.TestCase):
    def test_duty_cycle_gap(self) -> None:
        clock, backend, scheduler, service = make(duty=0.25)
        service.decide(SAMPLE)
        self.assertEqual(clock.slept, [])
        service.decide(SAMPLE)
        # 1 s busy at a 25 % duty cycle -> the next call starts 3 s later.
        self.assertEqual(clock.slept, [3.0])

    def test_no_gap_when_already_idle_long_enough(self) -> None:
        clock, backend, scheduler, service = make(duty=0.25)
        service.decide(SAMPLE)
        clock.now += 10
        service.decide(SAMPLE)
        self.assertEqual(clock.slept, [])

    def test_duty_one_never_waits(self) -> None:
        clock, backend, scheduler, service = make(duty=1.0)
        for _ in range(3):
            service.decide(SAMPLE)
        self.assertEqual(clock.slept, [])

    def test_queue_full(self) -> None:
        clock, backend, scheduler, service = make(max_queue=1, queue_timeout=5)
        backend.gate = threading.Event()
        running = threading.Thread(target=service.decide, args=(SAMPLE,))
        running.start()
        backend.entered.wait(5)
        waiter = threading.Thread(target=lambda: service.decide(SAMPLE))
        waiter.start()
        for _ in range(200):
            if scheduler.waiting == 1:
                break
            threading.Event().wait(0.01)
        with self.assertRaises(server.RequestError) as caught:
            service.decide(SAMPLE)
        self.assertEqual((caught.exception.status, caught.exception.retry_after), (503, 5))
        backend.gate.set()
        running.join(5)
        waiter.join(5)
        self.assertEqual(backend.calls, 2)

    def test_queue_timeout(self) -> None:
        clock, backend, scheduler, service = make(queue_timeout=0.05)
        backend.gate = threading.Event()
        running = threading.Thread(target=service.decide, args=(SAMPLE,))
        running.start()
        backend.entered.wait(5)
        with self.assertRaises(server.RequestError) as caught:
            service.decide(SAMPLE)
        self.assertIn("timed out", str(caught.exception))
        backend.gate.set()
        running.join(5)

    def test_idle_unload(self) -> None:
        clock, backend, scheduler, service = make(idle_unload=300)
        self.assertFalse(service.reap())  # nothing loaded
        service.decide(SAMPLE)
        clock.now += 299
        self.assertFalse(service.reap())
        clock.now += 2
        self.assertTrue(service.reap())
        self.assertEqual((backend.loaded, backend.unloads), (False, 1))
        self.assertFalse(service.reap())

    def test_reap_never_waits_for_a_running_decision(self) -> None:
        clock, backend, scheduler, service = make(idle_unload=1)
        service.decide(SAMPLE)
        clock.now += 10
        scheduler.lock.acquire()
        try:
            self.assertFalse(service.reap())
        finally:
            scheduler.lock.release()
        self.assertTrue(service.reap())

    def test_failure_releases_the_lock(self) -> None:
        clock, backend, scheduler, service = make()
        backend.fail_next = True
        with self.assertRaises(RuntimeError):
            service.decide(SAMPLE)
        self.assertFalse(scheduler.lock.locked())
        self.assertEqual(service.decide(SAMPLE)["model"], "clef-2")


class Http(unittest.TestCase):
    def setUp(self) -> None:
        self.clock, self.backend, self.scheduler, self.service = make()
        self.httpd = ThreadingHTTPServer(("127.0.0.1", 0), server.handler_for(self.service))
        self.url = f"http://127.0.0.1:{self.httpd.server_address[1]}"
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)
        self.thread.start()

    def tearDown(self) -> None:
        self.httpd.shutdown()
        self.httpd.server_close()

    def call(self, path: str, body: bytes | None = None) -> tuple[int, dict[str, Any], Any]:
        request = urllib.request.Request(self.url + path, body, {"Content-Type": "application/json"} if body else {})
        try:
            with urllib.request.urlopen(request, timeout=10) as response:
                return response.status, json.load(response), response.headers
        except urllib.error.HTTPError as error:
            with error:
                return error.code, json.load(error), error.headers

    def test_health(self) -> None:
        status, body, _ = self.call("/health")
        self.assertEqual(status, 200)
        self.assertEqual((body["status"], body["engine"], body["pack"], body["served"]), ("ok", "unloaded", "test", 0))

    def test_decision(self) -> None:
        status, body, _ = self.call("/v1/systemone", json.dumps(SAMPLE).encode())
        self.assertEqual(status, 200)
        self.assertEqual(set(body["answers"]), set(SAMPLE["questions"]))
        status, health, _ = self.call("/health")
        self.assertEqual((health["engine"], health["served"]), ("loaded", 1))

    def test_errors(self) -> None:
        self.assertEqual(self.call("/v1/systemone", b"{not json")[0], 400)
        self.assertEqual(self.call("/v1/systemone", b'{"model": "clef-2"}')[0], 400)
        self.assertEqual(self.call("/nope")[0], 404)
        self.backend.fail_next = True
        status, body, _ = self.call("/v1/systemone", json.dumps(SAMPLE).encode())
        self.assertEqual(status, 500)
        self.assertEqual(body["error"], "internal error (RuntimeError)")
        self.assertEqual(self.call("/v1/systemone", json.dumps(SAMPLE).encode())[0], 200)

    def raw(self, head: bytes) -> bytes:
        with socket.create_connection(self.httpd.server_address, timeout=10) as conn:
            conn.sendall(head)
            return conn.recv(65536)

    def test_bad_content_length(self) -> None:
        for length in (b"-1", b"abc"):
            reply = self.raw(b"POST /v1/systemone HTTP/1.1\r\nHost: x\r\nContent-Length: " + length + b"\r\n\r\n")
            self.assertTrue(reply.startswith(b"HTTP/1.1 400"), reply)

    def test_oversize_body_closes_connection(self) -> None:
        # The unread body must not be served as a second request on the same connection.
        smuggled = b"GET /health HTTP/1.1\r\nHost: x\r\n\r\n"
        head = b"POST /v1/systemone HTTP/1.1\r\nHost: x\r\nContent-Length: %d\r\n\r\n" % (server.MAX_BODY_BYTES + 1)
        with socket.create_connection(self.httpd.server_address, timeout=10) as conn:
            conn.sendall(head + smuggled)
            replies = b""
            while chunk := conn.recv(65536):
                replies += chunk
        self.assertTrue(replies.startswith(b"HTTP/1.1 413"), replies)
        self.assertEqual(replies.count(b"HTTP/1.1 "), 1, replies)

    def test_queue_full_sets_retry_after(self) -> None:
        self.scheduler.max_queue = 0
        status, _, headers = self.call("/v1/systemone", json.dumps(SAMPLE).encode())
        self.assertEqual((status, headers["Retry-After"]), (503, "5"))


class Check(unittest.TestCase):
    def test_check_answers(self) -> None:
        sys.path.insert(0, str(Path(__file__).resolve().parent))
        import check

        good = {"answers": {"failure": {"type": "choice", "choice": "flaky"}, "rerun": {"type": "noul", "noul": 0.9}}}
        self.assertEqual(check.check_answers(SAMPLE, good), [])
        bad = {"answers": {"failure": {"type": "choice", "choice": "nope"}}}
        self.assertEqual(len(check.check_answers(SAMPLE, bad)), 2)


if __name__ == "__main__":
    unittest.main()
