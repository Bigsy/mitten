#!/usr/bin/env python3
"""Measure isolated fixed-length ingress, retention and response streaming."""

import argparse
import base64
import ctypes
from concurrent.futures import ThreadPoolExecutor
from collections import Counter
from contextlib import ExitStack
import hashlib
from http.client import HTTPResponse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import secrets
import select
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time

from stage import ROOT, stage

sys.path.insert(0, str(ROOT / "Tests"))
from body_origin import App

HOST = "127.0.0.1"
MIB = 1 << 20
CHUNK = hashlib.shake_256(b"mitten local project upload feasibility").digest(65536)
SPOOL_LIMITS = f"body={64*MIB},ceiling={1280*MIB},floor={2048*MIB},queue={32*MIB}"
EARLY_ACK_TIMEOUT = 4
EARLY_DRAIN_TIMEOUT = 2
LIBC = ctypes.CDLL("/usr/lib/libSystem.B.dylib")


def pieces(size):
    while size:
        chunk = CHUNK[:min(len(CHUNK), size)]
        yield chunk
        size -= len(chunk)


def digest(size):
    value = hashlib.sha256()
    for chunk in pieces(size):
        value.update(chunk)
    return value.hexdigest()


def drain_early_close(connection, reader, remaining, value):
    """Hash every byte read; negative remaining counts out-of-frame bytes."""
    deadline = time.monotonic() + EARLY_DRAIN_TIMEOUT
    try:
        while True:
            budget = deadline - time.monotonic()
            if budget <= 0:
                return remaining, "drain-timeout"
            connection.settimeout(budget)
            data = reader.read1(min(65536, remaining + 1))
            if not data:
                return remaining, "eof"
            remaining -= len(data)
            value.update(data)
            if remaining < 0:
                return remaining, "excess-body"
    except TimeoutError:
        return remaining, "drain-timeout"
    except ConnectionError:
        return remaining, "reset"


class Origin(ThreadingHTTPServer):
    request_queue_size = 64

    def __init__(self, restrict_receive=False):
        super().__init__((HOST, 0), Handler, bind_and_activate=False)
        if restrict_receive:
            self.socket.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
        self.server_bind()
        self.server_activate()
        self.headers = {}
        self.arrivals = Counter()
        self.receipts = {}
        self.early_close = {}
        self.prefix = threading.Event()
        self.prefix_bytes = 0
        self.held = {}
        self.release = threading.Event()


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def do_HEAD(self):
        self.send_response(204)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def do_POST(self):
        length, = self.headers.get_all("Content-Length")
        assert not any(name in self.headers for name in ("Proxy-Authorization", "Transfer-Encoding", "Content-Encoding"))
        assert self.headers.get_all("Content-Type") == ["application/octet-stream"]
        self.server.headers[self.path] = (int(length), self.client_address[1])
        self.server.arrivals[self.path] += 1
        value = hashlib.sha256()
        remaining = int(length)
        self.connection.settimeout(4)
        try:
            while remaining and (data := self.rfile.read1(min(65536, remaining))):
                remaining -= len(data)
                value.update(data)
                held_path = self.path.startswith("/paused-writer")
                if (held_path or self.path in ("/early-413", "/abortive-reset")) and self.path not in self.server.held:
                    self.server.held[self.path] = len(data)
                    self.server.prefix_bytes = len(data)
                    self.server.prefix.set()
                    if self.path == "/abortive-reset":
                        # No final response: a deliberate abortive origin is a
                        # separate transport failure, never an early-413 pass.
                        self.connection.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
                        self.close_connection = True
                        break
                    if self.path == "/early-413":
                        self.send_response(413)
                        self.send_header("Content-Length", "0")
                        self.send_header("Connection", "close")
                        self.end_headers()
                        self.wfile.flush()
                        self.connection.shutdown(socket.SHUT_WR)
                        # Preserve backpressure until the driver has read the
                        # exact final status AND observed writer release. An
                        # immediate full close with unread bytes can send RST
                        # and supersede the response. Keep the read half open,
                        # then count/hash queued bytes through peer EOF.
                        if self.server.release.wait(EARLY_ACK_TIMEOUT):
                            remaining, outcome = drain_early_close(self.connection, self.rfile, remaining, value)
                        else:
                            outcome = "ack-timeout"
                        self.server.early_close[self.path] = outcome
                        self.close_connection = True
                        break
                    self.server.release.wait(20)
        except (ConnectionError, TimeoutError):
            self.close_connection = True
        self.server.receipts[self.path] = (remaining, value.hexdigest())
        if not remaining and self.path != "/early-413":
            self.do_HEAD()

    def do_GET(self):
        framing, width = self.path[1:].split("/")
        size = int(width)
        chunked = framing == "chunked"
        self.send_response(200)
        self.send_header("Transfer-Encoding" if chunked else "Content-Length", "chunked" if chunked else str(size))
        self.send_header("Content-Type", "application/octet-stream")
        self.end_headers()

        def send(chunk):
            self.wfile.write(f"{len(chunk):x}\r\n".encode() + chunk + b"\r\n" if chunked else chunk)

        # A fixed response is known to exceed the threshold even after one
        # body byte. A chunked response must exceed it before the hold.
        prefix = 65537 if chunked else 1
        for data in pieces(prefix):
            send(data)
        self.server.prefix.set()
        assert self.server.release.wait(5)
        for data in pieces(size - prefix):
            send(data)
        if chunked:
            self.wfile.write(b"0\r\n\r\n")


def collect_rusage(pid, spool, phase, samples, finished):
    while not finished.is_set():
        usage = (ctypes.c_uint64 * 48)()
        if LIBC.proc_pid_rusage(pid, 4, ctypes.byref(usage)):
            return
        sizes = []
        try:
            for path in spool.iterdir():
                sizes.append(path.stat())
        except FileNotFoundError:
            pass
        samples.append({"t": time.monotonic(), "uptime": time.clock_gettime(time.CLOCK_UPTIME_RAW),
                        "phase": phase[0], "cpu_ns": usage[2] + usage[3],
                        "rss": usage[8], "footprint": usage[9], "footprint_high": usage[30],
                        "spool_bytes": sum(info.st_size for info in sizes),
                        "spool_allocated": sum(info.st_blocks * 512 for info in sizes)})
        finished.wait(0.015)


class Trial:
    def __init__(self, engine, out, label, limit, stack):
        self.out, self.label, self.limit = out, label, limit
        self.root = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="mitten-project.", dir="/private/tmp")))
        self.origin = stack.enter_context(Origin(restrict_receive=label.startswith(("forward-cancel", "early-413", "abortive-reset"))))
        threading.Thread(target=self.origin.serve_forever, daemon=True).start()
        stack.callback(self.origin.shutdown)
        stack.callback(self.origin.release.set)
        token = secrets.token_hex(32)
        self.auth = base64.b64encode(f"mitten:{token}".encode()).decode()
        self.host = f"{HOST}:{self.origin.server_port}"
        config = self.root / "engine.json"
        config.write_text(json.dumps({"version": 1, "ports": {"http": self.origin.server_port},
                                      "password": token, "audit": True}))
        config.chmod(0o600)
        self.spool = self.root / "spool"
        self.spool.mkdir(mode=0o700)
        self.trace = out / f"{label}.claims.jsonl"
        addon = self.root / "mitten_events.py"
        stage(ROOT / "Engine" / "mitten_events.py", addon)
        path = self.root / "events.sock"
        listener = stack.enter_context(socket.socket(socket.AF_UNIX))
        listener.bind(str(path))
        listener.listen(1)
        listener.settimeout(8)
        env = {"MITTEN_PROJECT_CONFIG": str(config), "MITTEN_FIXTURE_UPLOAD_LIMIT": str(limit),
               "MITTEN_FIXTURE_UPLOAD_TRACE": str(self.trace), "MITTEN_PARENT_PID": str(os.getpid()),
               "MITTEN_SESSION_ID": label, "MITTEN_EVENT_SOCKET": str(path), "MITTEN_BODY_SPOOL": str(self.spool),
               "MITTEN_BODY_LIMITS": SPOOL_LIMITS, "PYTHONDONTWRITEBYTECODE": "1"}
        if label.startswith(("forward-cancel", "early-413", "abortive-reset")):
            env["MITTEN_FIXTURE_SMALL_SEND_BUFFER"] = "1"
        if label.startswith("queue-pressure"):
            env["MITTEN_BODY_LIMITS"] = SPOOL_LIMITS.replace("queue=33554432", "queue=524288")
        if label.startswith("floor-pressure"):
            env["MITTEN_FIXTURE_FREE_BYTES"] = "0"
        if label.startswith("ceiling-pressure"):
            env["MITTEN_FIXTURE_CEILING_BYTES"] = "4096"
        log = stack.enter_context((out / f"{label}.engine.log").open("wb"))
        self.engine = subprocess.Popen(
            [str(engine), "-q", "--mode", "regular", "--listen-host", HOST, "--listen-port", "0",
             "--set", f"confdir={self.root / 'conf'}", "--set", "flow_detail=0", "--set", "connection_strategy=lazy",
             "--set", "upstream_cert=false", "--set", "ssl_insecure=false", "--set", "http2=false",
             "--set", "rawtcp=false", "--set", "websocket=false", "--set", "store_streamed_bodies=false",
             "--set", "stream_large_bodies=64k", "-s", str(addon)],
            stdin=subprocess.PIPE, stdout=log, stderr=log, cwd=self.root, env=env)
        stack.callback(self.cleanup_engine)
        self.key = secrets.token_bytes(32)
        self.engine.stdin.write(self.key)
        self.engine.stdin.close()
        self.control = stack.enter_context(listener.accept()[0])
        self.app = App(self.control)
        ready = self.app.wait(lambda event: event["type"] == "ready")
        assert ready["spool"] == 2
        self.endpoint = (HOST, ready["listenerPort"])
        self.phase, self.samples, self.pings = ["warm"], [], []
        self.finished = threading.Event()
        self.workers = [
            threading.Thread(target=self.ping, daemon=True),
            threading.Thread(target=collect_rusage,
                             args=(self.engine.pid, self.spool, self.phase, self.samples, self.finished), daemon=True),
        ]
        for thread in self.workers:
            thread.start()
        stack.callback(self.finish_sampling)
        with self.connect() as probe:
            self.headers(probe, "HEAD", "/warm")
            self.read(probe, "HEAD", 204)
        time.sleep(0.25)

    def verify_spool(self, paths):
        script = self.root / "verify-spool.py"
        script.write_text(
            "import hashlib, json, os, runpy, sys\n"
            f"body_chunks = runpy.run_path({str(ROOT / 'Engine/mitten_events.py')!r})['body_chunks']\n"
            "def load(ignored):\n"
            "    key, directory, names = json.load(sys.stdin)\n"
            "    directory_fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY)\n"
            "    try:\n"
            "        results = []\n"
            "        for name in names:\n"
            "            digest, count = hashlib.sha256(), 0\n"
            "            for chunk in body_chunks(directory_fd, name, bytes.fromhex(key), 64 * 1024 * 1024):\n"
            "                digest.update(chunk)\n"
            "                count += len(chunk)\n"
            "            results.append([count, digest.hexdigest()])\n"
            "        print(json.dumps(results), flush=True)\n"
            "    finally:\n"
            "        os.close(directory_fd)\n"
            "    os._exit(0)\n"
            "addons = [type('Reader', (), {'load': staticmethod(load)})()]\n")
        result = subprocess.run(
            [self.engine.args[0], "-q", "--listen-host", HOST, "--listen-port", "0", "--set",
             f"confdir={self.root / 'verify'}", "-s", str(script)],
            input=json.dumps([self.key.hex(), str(self.spool), paths]), capture_output=True, text=True, timeout=10)
        assert result.returncode == 0 and json.loads(result.stdout) == [[self.limit, digest(self.limit)]] * len(paths)

    def cleanup_engine(self):
        try:
            self.engine.wait(timeout=3)
        except subprocess.TimeoutExpired:
            self.engine.terminate()
            try:
                self.engine.wait(timeout=2)
            except subprocess.TimeoutExpired:
                self.engine.kill()
                self.engine.wait(timeout=2)

    def connect(self):
        return socket.create_connection(self.endpoint, timeout=5)

    def headers(self, conn, method, path, size=None, *, bad_auth=False):
        body = f"Content-Length: {size}\r\nContent-Type: application/octet-stream\r\n" if size is not None else ""
        auth = "Zm9vOmJhcg==" if bad_auth else self.auth
        conn.sendall((f"{method} http://{self.host}{path} HTTP/1.1\r\nHost: {self.host}\r\n"
                      f"Proxy-Authorization: Basic {auth}\r\nX-Request-Marker: {path[1:]}\r\n{body}\r\n").encode())

    @staticmethod
    def read(conn, method, status):
        with HTTPResponse(conn, method=method) as reply:
            reply.begin()
            assert reply.status == status, (reply.status, status)
            value = hashlib.sha256()
            size = 0
            while data := reply.read(65536):
                size += len(data)
                value.update(data)
            return size, value.hexdigest()

    def claims(self):
        return [json.loads(line) for line in self.trace.read_text().splitlines()]

    def claim(self, phase, marker, timeout=4):
        until = time.monotonic() + timeout
        while time.monotonic() < until:
            if result := next((row for row in self.claims() if row["phase"] == phase and row.get("marker") == marker), None):
                return result
            time.sleep(0.01)
        raise AssertionError((phase, marker, self.claims()))

    def ping(self):
        counter = 0
        while not self.finished.is_set():
            counter += 1
            ident = f"p{counter}"
            began, stage = time.monotonic(), self.phase[0]
            try:
                self.control.sendall((json.dumps({"v": 1, "id": ident, "type": "ping"}) + "\n").encode())
                self.app.wait(lambda event: event.get("id") == ident, timeout=1)
                self.pings.append([stage, (time.monotonic() - began) * 1000])
            except (OSError, AssertionError):
                self.pings.append([stage, None])
                return
            self.finished.wait(0.02)

    def finish_sampling(self):
        self.finished.set()
        for thread in self.workers:
            thread.join(1.2)

    def control_request(self):
        began = time.monotonic()
        with self.connect() as conn:
            self.headers(conn, "HEAD", "/canary")
            self.read(conn, "HEAD", 204)
        return (time.monotonic() - began) * 1000

    def wave(self, offered, accepted, *, denied=False, abort=False, stop=False):
        self.phase[0] = "headers"
        canary = []
        with ExitStack() as clients, ThreadPoolExecutor(max_workers=offered) as tasks:
            sockets = [clients.enter_context(self.connect()) for _ in range(offered)]
            markers = [f"wave-{index}" for index in range(offered)]
            for index, (conn, marker) in enumerate(zip(sockets, markers)):
                self.headers(conn, "POST", "/" + marker, self.limit, bad_auth=denied)
                self.claim("reserve" if index < accepted else "saturated", marker)
                if index >= accepted:
                    try:
                        assert conn.recv(1) == b"", marker
                    except ConnectionResetError:
                        pass
            self.phase[0] = "fill"

            def fill(conn):
                for data in pieces(self.limit - 1):
                    conn.sendall(data)

            list(tasks.map(fill, sockets[:accepted]))
            self.phase[0] = "held"
            canary.append(self.control_request())
            time.sleep(0.36)
            assert not self.origin.receipts and not self.origin.headers
            assert not any(event.get("url", "").endswith(tuple("/" + marker for marker in markers))
                           for event in self.app.events)
            assert not list(self.spool.iterdir())
            if stop:
                self.phase[0] = "stop"
                self.finish_sampling()
                began = time.monotonic()
                self.control.shutdown(socket.SHUT_RDWR)
                self.engine.wait(timeout=5)
                for conn in sockets[:accepted]:
                    try:
                        assert conn.recv(1) == b""
                    except ConnectionResetError:
                        pass
                try:
                    self.connect().close()
                    raise AssertionError("listener accepted a connection after engine exit")
                except ConnectionRefusedError:
                    pass
                assert not self.origin.headers
                return {"engine_exit_and_closure_ms": (time.monotonic() - began) * 1000, "canary_ms": canary}
            if abort:
                for conn in sockets[:accepted]:
                    conn.close()
                completions, stored = [], []
            else:
                self.phase[0] = "completion"
                begun = time.monotonic()

                def finish(conn):
                    conn.sendall(CHUNK[(self.limit - 1) % len(CHUNK):][:1])
                    self.read(conn, "POST", 407 if denied else 204)
                    return (time.monotonic() - begun) * 1000

                completions = list(tasks.map(finish, sockets[:accepted]))
                stored = []
                if not denied:
                    assert self.origin.receipts == {"/" + marker: (0, digest(self.limit)) for marker in markers[:accepted]}
                    names = []
                    for marker in markers[:accepted]:
                        flow = self.app.flow("/" + marker)
                        entry = self.app.stored(flow, "request")
                        assert (entry["bytes"], entry["complete"]) == (self.limit, True), entry
                        stored.append(entry["bytes"])
                        names.append(f"{flow}.request")
                    self.phase[0] = "verify-storage"
                    self.verify_spool(names)
                else:
                    assert not self.origin.receipts and not self.origin.headers and not list(self.spool.iterdir())
                    assert not any(event.get("url", "").endswith(tuple("/" + marker for marker in markers))
                                   for event in self.app.events)
                refused = {"/" + marker for marker in markers[accepted:]}
                assert not refused.intersection(self.origin.arrivals)
                assert not any(event.get("url", "").endswith(tuple(refused)) for event in self.app.events)
            self.phase[0] = "settled"
            for marker in markers[:accepted]:
                self.claim("release", marker)
            canary.append(self.control_request())
        return {"complete_ms": completions, "retained": stored, "canary_ms": canary}

    def download(self, framing, size):
        self.phase[0] = "download"
        with self.connect() as conn:
            self.headers(conn, "GET", f"/{framing}/{size}")
            assert self.origin.prefix.wait(3)
            before = time.monotonic()
            conn.settimeout(0.5)
            early_headers = bool(select.select([conn], [], [], 0.15)[0])
            assert early_headers == (framing == "chunked" or size > 65536)
            if not early_headers:
                self.origin.release.set()
            assert conn.recv(1, socket.MSG_PEEK) == b"H"
            with HTTPResponse(conn, method="GET") as reply:
                reply.begin()
                assert reply.status == 200 and reply.read(1) == CHUNK[:1], "first byte buffered past the origin hold"
                early = (time.monotonic() - before) * 1000
                # Read a digest incrementally. The origin starts new fixture
                # pattern sequences on the two sides of the release gate.
                self.origin.release.set()
                checksum = hashlib.sha256(CHUNK[:1])
                count = 1
                while data := reply.read(65536):
                    count += len(data)
                    checksum.update(data)
        expected = hashlib.sha256()
        prefix = 65537 if framing == "chunked" else 1
        for amount in (prefix, size - prefix):
            for data in pieces(amount):
                expected.update(data)
        assert count == size and checksum.hexdigest() == expected.hexdigest()
        return {"early_headers": early_headers, "early_ms": early if early_headers else None, "sha256": checksum.hexdigest()}

    def idle(self, trickle=False):
        self.phase[0] = "elapsed-timeout" if trickle else "idle-timeout"
        with self.connect() as stalled:
            self.headers(stalled, "POST", "/stalled", self.limit)
            self.claim("reserve", "stalled")
            stalled.sendall(CHUNK[:1])
            if trickle:
                for _ in range(7):
                    time.sleep(4)
                    stalled.sendall(CHUNK[:1])
            timeout = self.claim("timeout", "stalled", timeout=12)
            released = self.claim("release", "stalled")
            try:
                assert stalled.recv(1) == b""
            except ConnectionResetError:
                pass
        assert not self.origin.headers
        recovery = self.wave(8, 8, abort=True)
        assert abs(timeout["elapsed"] - (30 if trickle else 10)) < 1, timeout
        return {"elapsed": timeout["elapsed"], "release_ms": (released["t"] - timeout["t"]) * 1000,
                "recovery_canary_ms": recovery["canary_ms"]}

    def pressure(self):
        assert self.limit == MIB
        self.phase[0] = "pressure"
        marker = "/pressure"
        with self.connect() as conn:
            self.headers(conn, "POST", marker, self.limit)
            for data in pieces(self.limit):
                conn.sendall(data)
            self.read(conn, "POST", 204)
        assert self.origin.receipts == {marker: (0, digest(self.limit))}
        record = self.app.stored(self.app.flow(marker), "request")
        expected = {"queue": "backlog", "floor": "diskLow", "ceiling": "sessionLimit"}[self.label.split("-")[0]]
        assert not record["complete"] and record["bytes"] == 0 and record.get("reason") == expected, record
        self.claim("release", marker[1:])
        return {"kept": record["bytes"], "reason": record.get("reason"), "sha256": digest(self.limit)}

    def forward(self, *, early=False, stall=False, abortive=False):
        marker = "abortive-reset" if abortive else "early-413" if early else "paused-writer"
        self.phase[0] = marker
        with self.connect() as conn:
            self.headers(conn, "POST", "/" + marker, self.limit)
            for data in pieces(self.limit):
                conn.sendall(data)
            assert self.origin.prefix.wait(5)
            assert 0 < self.origin.prefix_bytes < self.limit
            handoff = self.claim("request-generator-returned", marker)
            assert handoff["writer_bytes"] > 0, handoff
            if early or abortive:
                self.read(conn, "POST", 502 if abortive else 413)
                began = time.monotonic()
                self.claim("release", marker, timeout=12)
            else:
                # Check after the read gate is already active and before the
                # cancellation. A held reply by itself cannot prove this.
                time.sleep(0.25)
                assert handoff["writer_bytes"] > 0 and not any(
                    row["phase"] == "release" and row.get("marker") == marker for row in self.claims()), handoff
                assert not self.origin.release.is_set()
                canary = self.control_request()
                began = time.monotonic()
                if stall:
                    timeout = self.claim("timeout", marker, timeout=12)
                    assert timeout["reason"] == "forward" and 9.5 < timeout["elapsed"] < 11, timeout
                    try:
                        assert conn.recv(1) == b""
                    except ConnectionResetError:
                        pass
                else:
                    conn.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
                    conn.close()
                self.claim("release", marker, timeout=12)
            release_ms = (time.monotonic() - began) * 1000
            self.origin.release.set()
        deadline = time.monotonic() + 6
        while "/" + marker not in self.origin.receipts and time.monotonic() < deadline:
            time.sleep(0.01)
        remaining, observed = self.origin.receipts["/" + marker]
        count = self.limit - remaining
        assert 0 < count <= self.limit and observed == digest(count)
        if early:
            assert count < self.limit, count
            assert self.origin.early_close["/" + marker] == "eof", self.origin.early_close
        assert self.origin.arrivals["/" + marker] == 1
        with self.connect() as replacement:
            self.headers(replacement, "POST", "/replacement", self.limit)
            for data in pieces(self.limit):
                replacement.sendall(data)
            self.read(replacement, "POST", 204)
        self.claim("release", "replacement", timeout=5)
        assert self.origin.receipts["/replacement"] == (0, digest(self.limit))
        result = {"origin_prefix": self.origin.prefix_bytes, "origin_final_bytes": count,
                  "writer_bytes_at_handoff": handoff["writer_bytes"], "release_ms": release_ms,
                  "termination_cause": ("origin-reset" if abortive else "early-final-response" if early else
                                        "forward-deadline" if stall else "client-reset"),
                  "canary_ms": [] if early or abortive else [canary]}
        if early:
            result["origin_close"] = self.origin.early_close["/" + marker]
        return result

    def forward_wave(self, reset=True):
        self.phase[0] = "forward-held"
        markers = [f"paused-writer-{index}" for index in range(8)]
        with ExitStack() as clients, ThreadPoolExecutor(max_workers=8) as tasks:
            sockets = [clients.enter_context(self.connect()) for _ in markers]

            def send(pair):
                conn, marker = pair
                self.headers(conn, "POST", "/" + marker, self.limit)
                for block in pieces(self.limit):
                    conn.sendall(block)

            list(tasks.map(send, zip(sockets, markers)))
            deadline = time.monotonic() + 5
            while len(self.origin.held) < 8 and time.monotonic() < deadline:
                time.sleep(0.01)
            assert set(self.origin.held) == {"/" + marker for marker in markers}
            handed = [self.claim("request-generator-returned", marker)["writer_bytes"] for marker in markers]
            assert all(amount > 0 for amount in handed)
            canary = self.control_request()
            with self.connect() as extra:
                self.headers(extra, "POST", "/before-cancel", self.limit)
                self.claim("saturated", "before-cancel")
            assert not any(row["phase"] == "release" and row.get("marker") in markers for row in self.claims())
            began = time.monotonic()
            for conn in sockets:
                if reset:
                    conn.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
                conn.close()
            for marker in markers:
                self.claim("release", marker, timeout=12)
            release_ms = (time.monotonic() - began) * 1000
            self.origin.release.set()
            sentinel = "replacement"
            with self.connect() as replacement:
                self.headers(replacement, "POST", "/" + sentinel, self.limit)
                for block in pieces(self.limit):
                    replacement.sendall(block)
                self.read(replacement, "POST", 204)
            self.claim("release", sentinel, timeout=5)
            deadline = time.monotonic() + 6
            while not {"/" + marker for marker in markers} <= self.origin.receipts.keys() and time.monotonic() < deadline:
                time.sleep(0.01)
        prefix_receipts = []
        for marker in markers:
            remaining, observed = self.origin.receipts["/" + marker]
            count = self.limit - remaining
            assert self.origin.held["/" + marker] <= count < self.limit and observed == digest(count)
            assert self.origin.arrivals["/" + marker] == 1
            prefix_receipts.append(count)
        assert self.origin.receipts["/" + sentinel] == (0, digest(self.limit))
        assert "/before-cancel" not in self.origin.arrivals
        return {"release_ms": release_ms, "writer_bytes_at_handoff": handed,
                "origin_final_bytes": prefix_receipts, "canary_ms": [canary]}

    def record(self, result):
        self.finish_sampling()
        claims = self.claims()
        values = [value for _, value in self.pings if value is not None]
        result.update({"label": self.label, "limit": self.limit,
                       "max_slots": max((row["slots"] for row in claims), default=0),
                       "max_reserved": max((row["reserved"] for row in claims), default=0),
                       "missing_pings": len(self.pings) - len(values), "max_ping_ms": max(values)})
        (self.out / f"{self.label}.samples.json").write_text(json.dumps({"rusage": self.samples, "ping": self.pings}))
        print(json.dumps(result), flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("engine", type=Path)
    parser.add_argument("out", type=Path)
    parser.add_argument("--limits", type=int, nargs="+", default=[65536, 262144, MIB])
    parser.add_argument("--repeat", type=int, default=3)
    parser.add_argument("--suite", choices=["quick", "load", "response", "idle", "trickle", "forward",
                                           "forward-abort", "forward-load", "forward-timeout", "pressure"], default="quick")
    args = parser.parse_args()
    os.umask(0o077)
    args.out.mkdir()
    suites = {
        "quick": [("send8", lambda trial: trial.wave(8, 8))],
        "load": [("send1", lambda trial: trial.wave(1, 1)),
                 ("send8", lambda trial: trial.wave(8, 8)),
                 ("abort8", lambda trial: trial.wave(8, 8, abort=True)),
                 ("offered16", lambda trial: trial.wave(16, 8)),
                 ("offered32", lambda trial: trial.wave(32, 8)),
                 ("denied32", lambda trial: trial.wave(32, 8, denied=True)),
                 ("stop8", lambda trial: trial.wave(8, 8, stop=True))],
        "response": [(f"fixed-{size}", lambda trial, n=size: trial.download("fixed", n))
                     for size in (65535, 65536, 65537, 262144, MIB)] +
                    [("chunked", lambda trial: trial.download("chunked", 262144))],
        "idle": [("idle", lambda trial: trial.idle())],
        "trickle": [("trickle", lambda trial: trial.idle(trickle=True))],
        "forward": [("forward-cancel", lambda trial: trial.forward()),
                    ("early-413", lambda trial: trial.forward(early=True))],
        "forward-abort": [("abortive-reset", lambda trial: trial.forward(abortive=True))],
        "forward-load": [("forward-cancel-rst8", lambda trial: trial.forward_wave()),
                         ("forward-cancel-fin8", lambda trial: trial.forward_wave(reset=False))],
        "forward-timeout": [("forward-cancel-timeout", lambda trial: trial.forward(stall=True))],
        "pressure": [(f"{kind}-pressure", lambda trial: trial.pressure()) for kind in ("queue", "floor", "ceiling")],
    }
    for repeat in range(args.repeat):
        for scenario, check in suites[args.suite]:
            for limit in args.limits:
                with ExitStack() as stack:
                    trial = Trial(args.engine.resolve(strict=True), args.out.resolve(), f"{scenario}-{limit}-{repeat}", limit, stack)
                    trial.record(check(trial))


if __name__ == "__main__":
    main()
