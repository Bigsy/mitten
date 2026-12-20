"""Wire plumbing for checks of the engine's Local Project listener: the engine started as Mitten
starts it, loopback origins that record what reaches them, and raw HTTP/1.1 on a socket.
Tests/local_project_wire.py drives them.
"""
from collections import Counter
from contextlib import ExitStack
import http.client
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import secrets
import socket
import ssl
import subprocess
import sys
import threading
from time import monotonic

from body_origin import App, LIMITS
from origin_helpers import event_listener, serve, server_context, spawn_engine

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "Fixtures/orbstack-clojure"))
from project_client import BINARY_TYPE, FORM_TYPE  # noqa: E402
from harness import safe_output  # noqa: E402

HOST = "127.0.0.1"
BIG = b"local project body\n" * 8192
FORM_REPLY = b'{"result":"wire form received"}'
BINARY_REPLY = b'{"result":"wire binary received"}'


class Origin(ThreadingHTTPServer):
    def __init__(self, port=0, tls=None):
        self.requests = []
        self.peers = []
        self.form_receipts = []
        self.binary_receipts = []
        self.upload_headers = threading.Event()
        self.tls = tls
        super().__init__((HOST, port), Handler)

    def get_request(self):
        connection, peer = super().get_request()
        self.peers.append(peer)
        if self.tls:
            connection.settimeout(5)
            try:
                connection = self.tls.wrap_socket(connection, server_side=True)
            except OSError:
                connection.close()
                raise
        return connection, peer


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def do_GET(self):
        self.server.requests.append((self.path, self.client_address, "Proxy-Authorization" in self.headers, self.command))
        if self.path == "/upgrade":
            self.send_response(101)
            self.send_header("Connection", "upgrade")
            self.send_header("Upgrade", "websocket")
            self.end_headers()
            return
        body = BIG if self.path == "/big" else self.path.encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    do_HEAD = do_GET
    do_DELETE = do_GET  # Use a response body to distinguish forwarding from HEAD.

    def do_POST(self):
        self.server.requests.append((self.path, self.client_address, "Proxy-Authorization" in self.headers, self.command,
                                     self.headers.get("Content-Type")))
        self.server.upload_headers.set()
        length = int(self.headers["Content-Length"])
        body = self.rfile.read(length)
        mime = self.headers.get_content_type()
        form = mime == FORM_TYPE
        binary = mime == BINARY_TYPE
        if form:
            self.server.form_receipts.append((self.path, self.headers.as_string(), self.headers.get("Authorization"), body))
        if binary:
            self.server.binary_receipts.append((self.path, list(self.headers.items()), body))
        reply = FORM_REPLY if form else BINARY_REPLY if binary else body
        self.send_response(200)
        if form or binary:
            self.send_header("Content-Type", "application/json")
            self.send_header("X-Receipt", "wire-form" if form else "wire-binary")
        self.send_header("Content-Length", str(len(reply)))
        self.end_headers()
        self.wfile.write(reply)

    do_PUT = do_POST
    do_PATCH = do_POST


def run_origin(resources, port=0, tls=None):
    return serve(resources, Origin(port, tls))


def tls_origin(directory, name):
    return server_context(directory / f"{name}.crt", directory / f"{name}.key")


def send(connection, method, target, host, *fields, body=b"", version="HTTP/1.1"):
    lines = [f"{method} {target} {version}", f"Host: {host}", *fields, "", ""]
    connection.sendall("\r\n".join(lines).encode() + body)


def response(connection, method="GET"):
    with http.client.HTTPResponse(connection, method=method) as reply:
        reply.begin()
        return reply.status, b"" if method == "CONNECT" else reply.read()


def close_promptly(connection):
    data = b""
    try:
        while part := connection.recv(4096):
            data += part
            assert len(data) < 16000
    except ConnectionResetError:
        pass
    assert b"100 Continue" not in data and b"101 Switching" not in data, data
    return data


class ProxyEngine:
    """The pinned engine in Local Project mode, started as Mitten starts it: a private configuration,
    the body spool with its key on standard input, and the app's end of the event socket."""

    def __init__(self, executable, scratch, ports, password, trusted_ca):
        self.executable, self.scratch, self.ports = executable, scratch, ports
        self.password, self.trusted_ca = password, trusted_ca

    def __enter__(self):
        with ExitStack() as resources:
            self.start(resources)
            self.resources = resources.pop_all()
        return self

    def __exit__(self, *details):
        return self.resources.__exit__(*details)

    def start(self, resources):
        scratch = self.scratch
        config = scratch / "engine.json"
        config.write_text(json.dumps({"version": 1, "ports": self.ports, "password": self.password, "audit": True}))
        config.chmod(0o600)
        self.spool = scratch / "spool"
        self.spool.mkdir(mode=0o700)
        self.key = secrets.token_bytes(32)
        socket_path = scratch / "app.sock"
        listener = event_listener(resources, socket_path, timeout=15)
        self.log_path = scratch / "engine.log"
        self.process = spawn_engine(resources, [
            self.executable, "-q", "--mode", "regular", "--listen-host", HOST, "--listen-port", "0",
            "--set", "flow_detail=0", "--set", "connection_strategy=lazy", "--set", "upstream_cert=false",
            "--set", "ssl_insecure=false", "--set", "http2=false", "--set", "rawtcp=false", "--set", "websocket=false",
            "--set", "stream_large_bodies=64k", "--set", "store_streamed_bodies=false", "--set", f"confdir={scratch / 'conf'}",
            "--set", f"ssl_verify_upstream_trusted_ca={self.trusted_ca}", "-s", ROOT / "Engine/mitten_events.py",
        ], self.log_path, stdin=subprocess.PIPE, env={
            "MITTEN_PROJECT_CONFIG": str(config), "MITTEN_PARENT_PID": str(os.getpid()), "MITTEN_SESSION_ID": "wire-project",
            "MITTEN_EVENT_SOCKET": str(socket_path), "MITTEN_BODY_SPOOL": str(self.spool), "MITTEN_BODY_LIMITS": LIMITS,
        })
        self.process.stdin.write(self.key)
        self.process.stdin.close()
        self.parent = resources.enter_context(listener.accept()[0])
        self.app = App(self.parent)
        try:
            ready = self.app.wait(lambda event: event["type"] == "ready" or event.get("category") == "projectSetupFailed")
        except AssertionError as error:
            output = safe_output(self.log_path.read_text(), [("mitten", self.password)])
            raise AssertionError(f"{error}; child={self.process.poll()}; log={output}") from error
        assert ready.get("mode") == "localProject" and ready.get("spool") == 2, ready
        self.endpoint = HOST, ready["listenerPort"]
        self.ca = scratch / "conf/mitmproxy-ca-cert.pem"

    def connect(self):
        return socket.create_connection(self.endpoint, timeout=3)

    def encrypted(self, connection, cafile=None, sni=HOST):
        """TLS inside a CONNECT tunnel, trusting the capture CA unless told otherwise."""
        return ssl.create_default_context(cafile=cafile or self.ca).wrap_socket(connection, server_hostname=sni)

    def command(self, ident, kind, expected=True):
        self.parent.sendall(json.dumps({"v": 1, "id": ident, "type": kind}).encode() + b"\n")
        assert self.app.wait(lambda event: event.get("id") == ident)["ok"] is expected

    def stored_upload(self, flow_id, side):
        """Wait for a paced upload record with bounded diagnostics if the wire check fails."""
        started = monotonic()
        try:
            return self.app.stored(flow_id, side)
        except AssertionError:
            with self.app.condition:
                diagnostics = self.app.diagnostics()
                events = self.app.seen()
            kinds = ("request", "preview", "response", "error")
            flow_events = Counter(event["type"] for event in events
                                  if event["type"] in kinds and event.get("flowID") == flow_id)
            stored = Counter(body["side"] for event in events if event["type"] == "stored"
                             for body in event["bodies"] if body["flowID"] == flow_id)
            files = [name for name in ("request", "response") if (self.spool / f"{flow_id}.{name}").is_file()]
            child = self.process.poll()
            with self.log_path.open("rb") as log:
                log.seek(max(0, os.fstat(log.fileno()).st_size - 4096))
                tail = log.read(4096)
            raise AssertionError(
                f"Paced upload: missing stored {side} after HTTP 200 ({monotonic() - started:.3f}s); "
                f"event reader={diagnostics}, child exit={child}, "
                f"flow events={ {kind: flow_events[kind] for kind in kinds} }, "
                f"stored request/response={stored['request']}/{stored['response']}, spool files={files}, "
                f"engine exception in log tail={b'Traceback' in tail or b'Addon error' in tail}"
            ) from None
