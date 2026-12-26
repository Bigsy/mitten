"""Controlled HTTP/TLS origin for the wire fixtures and the guest checks."""
import argparse
import contextlib
import http.server
import json
import math
from pathlib import Path
import re
import socket
import socketserver
import ssl
import subprocess
import sys
import tempfile
import threading
import time
from urllib.parse import parse_qs, urlsplit

HEADER = "X-Mitten-Test"
RUN_HEADER = "X-Mitten-Run"
MAX_ORDER_DELAY_MS = 10000
MAX_ORDER_BYTES = 16 * 1024 * 1024
STDOUT_LOCK = threading.Lock()


def log_record(record):
    line = json.dumps(record) + "\n"
    # All listener threads share stdout, including when a large write blocks.
    with STDOUT_LOCK:
        sys.stdout.write(line)
        sys.stdout.flush()


def finite_number(value):
    number = float(value)
    if not math.isfinite(number):
        raise ValueError("non-finite JSON number")
    return number


class Origin(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    mock_cases = {}
    mock_directory = None

    def do_GET(self):
        path = urlsplit(self.path).path
        if path == "/slow":
            time.sleep(1.5)
        self.reply(204 if path == "/empty" else 200, {"ok": True})

    def do_POST(self):
        path = urlsplit(self.path).path
        lengths = self.headers.get_all("Content-Length", [])
        if len(lengths) != 1 or not re.fullmatch(r"[0-9]{1,18}", lengths[0]) or "Transfer-Encoding" in self.headers:
            self.reply(400, {"error": "invalid Content-Length"})
            return
        length = int(lengths[0])
        if path in ("/v1/orders/early", "/v1/orders/early-headers"):
            self.reject_upload(length, finish_upload=path.endswith("-headers"))
            return
        if length > MAX_ORDER_BYTES:
            self.reply(413, {"error": "order body too large"})
            return
        raw = self.rfile.read(length)
        if len(raw) != length:
            self.reply(400, {"error": "incomplete order body"})
            return
        try:
            payload = json.loads(raw, parse_float=finite_number, parse_constant=finite_number)
        except (ValueError, RecursionError):
            self.reply(400, {"error": "invalid JSON body"})
            return
        quantity = payload.get("quantity") if isinstance(payload, dict) else None
        receipt = {"method": "POST", "path": self.path, "payload": payload,
                   "marker": self.headers.get(HEADER, "")}
        case = self.mock_cases.get(path.removeprefix("/v1/mock/"))
        if case is not None:
            self.record_order(receipt)
            self.reply_mock_fixture(case)
            return
        if isinstance(quantity, (int, float)) and not isinstance(quantity, bool) and quantity > 0:
            self.record_order(receipt, 201)
            self.reply(201, {"ok": True, "received": payload})
        else:
            self.record_order(receipt, 422)
            self.reply(422, {"error": "quantity must be positive"})

    def record_order(self, receipt, status=None):
        log_record(receipt)

    def reject_upload(self, length, *, finish_upload):
        first = self.rfile.read(min(length, 8192))
        log_record({"method": "POST", "path": self.path,
                    "marker": self.headers.get(HEADER, "")})
        remaining = length - len(first) if finish_upload else 0
        self.reply(413, {"error": "upload rejected"}, finish_upload=remaining)
        if not finish_upload:
            # Drain briefly to avoid resetting the client-facing response when the origin closes.
            self.connection.shutdown(socket.SHUT_WR)
            self.connection.settimeout(1)
            with contextlib.suppress(OSError):
                while self.rfile.read1(65536):
                    pass

    def reply(self, status, payload, *, finish_upload=0):
        marker = self.headers.get(HEADER, "")
        raw = b"" if status == 204 else json.dumps(payload, separators=(",", ":")).encode()
        self.send_response(status, "Unprocessable Content" if status == 422 else None)
        self.send_header("Content-Type", "application/json")
        if status != 204:
            self.send_header("Content-Length", str(len(raw)))
        self.send_header(HEADER, marker)
        self.send_header("Connection", "close")
        self.end_headers()
        if finish_upload:
            self.rfile.read(finish_upload)
        self.wfile.write(raw)
        self.close_connection = True

    def reply_mock_fixture(self, case):
        raw = self.mock_directory / case["file"]
        self.send_response(200)
        self.send_header("Content-Type", case["contentType"])
        if case["contentEncoding"]:
            self.send_header("Content-Encoding", case["contentEncoding"])
        self.send_header("Content-Length", str(case["wire"]["bytes"]))
        self.send_header(HEADER, self.headers.get(HEADER, ""))
        self.send_header("Connection", "close")
        self.end_headers()
        with raw.open("rb") as content:
            while block := content.read(65536):
                self.wfile.write(block)
        self.close_connection = True

    def log_message(self, *_):
        pass


class MarkedRunOrigin(Origin):
    def do_GET(self):
        probes = self.headers.get_all("X-Mitten-Probe", [])
        if self.path == "/" and len(probes) == 1 and re.fullmatch(
                r"[0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}", probes[0]):
            log_record(dict(method="GET", path="/", probe=probes[0], status=200,
                            authorization="Authorization" in self.headers,
                            proxyAuthorization="Proxy-Authorization" in self.headers,
                            relayMarker="X-Mitten-Client-Run" in self.headers))
        super().do_GET()

    def record_order(self, receipt, status=None):
        url = urlsplit(self.path)
        if url.path != "/v1/orders" or status is None:
            return super().record_order(receipt, status)
        delay = parse_qs(url.query).get("delayMs", ["0"])[0]
        delay_ms = min(int(delay), MAX_ORDER_DELAY_MS) if re.fullmatch(r"[0-9]{1,5}", delay) else 0
        receipt.update(runMarkers=self.headers.get_all(RUN_HEADER, []),
                       authorization="Authorization" in self.headers,
                       proxyAuthorization="Proxy-Authorization" in self.headers,
                       status=status, receivedAt=time.monotonic(), delayMs=delay_ms)
        super().record_order(receipt, status)
        time.sleep(delay_ms / 1000)


class LoopbackServer(http.server.ThreadingHTTPServer):
    def server_bind(self):
        # HTTPServer resolves a name for each bind. Parcel only needs the
        # numeric endpoints, and readiness must not wait on four DNS lookups.
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[:2]


class IPv6Server(LoopbackServer):
    address_family = socket.AF_INET6

    def server_bind(self):
        self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
        super().server_bind()


def origins(stack, directory, handler=Origin, ports=None):
    cert, key = directory / "origin.pem", directory / "origin-key.pem"
    subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                    "-subj", "/CN=localhost", "-addext", "subjectAltName=DNS:localhost,IP:127.0.0.1,IP:::1",
                    "-addext", "extendedKeyUsage=serverAuth",
                    "-keyout", str(key), "-out", str(cert)], check=True, capture_output=True)
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(cert, key)
    # A caller can fix a port it has leased; 0 lets the system choose.
    requested, ports = ports or {}, {}
    for scheme in ("http", "https"):
        v4 = stack.enter_context(LoopbackServer(("127.0.0.1", requested.get(scheme, 0)), handler))
        v6 = stack.enter_context(IPv6Server(("::1", v4.server_port), handler))
        ports[scheme] = v4.server_port
        for server in (v4, v6):
            if scheme == "https":
                server.socket = tls.wrap_socket(server.socket, server_side=True)
            threading.Thread(target=server.serve_forever, daemon=True).start()
            stack.callback(server.shutdown)
    return cert, ports


def serve(args):
    handler = MarkedRunOrigin if args.marked_runs else Origin
    if args.mock_fixtures:
        class FixtureOrigin(handler):
            mock_directory = args.mock_fixtures
            mock_cases = json.loads((mock_directory / "manifest.json").read_text())["cases"]
        handler = FixtureOrigin
    with contextlib.ExitStack() as stack:
        if args.bind:
            server = stack.enter_context(http.server.ThreadingHTTPServer((args.bind, args.port), handler))
            print(f"HTTP http://{args.bind}:{server.server_port}", flush=True)
            server.serve_forever()
        else:
            directory = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="mitten-fixture-", dir=args.scratch)))
            cert, ports = origins(stack, directory, handler, {"http": args.http_port, "https": args.https_port})
            log_record({"certificate": str(cert), "ports": ports})
            threading.Event().wait()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    origin = sub.add_parser("serve")
    origin.add_argument("--bind")
    origin.add_argument("--port", type=int, default=0)
    origin.add_argument("--scratch")
    origin.add_argument("--http-port", type=int, default=0, help="HTTP port of the scratch origins (default: any)")
    origin.add_argument("--https-port", type=int, default=0, help="HTTPS port of the scratch origins (default: any)")
    origin.add_argument("--mock-fixtures", type=Path)
    origin.add_argument("--marked-runs", action="store_true", help="record probe and run markers and allow delayed order replies")
    args = parser.parse_args()
    serve(args)


if __name__ == "__main__":
    main()
