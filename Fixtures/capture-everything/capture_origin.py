#!/usr/bin/env python3
"""Controlled TLS origin for capture everything's native checks.

Use a host-only address for guest traffic or the loopback defaults for local runs.
It listens on one or more ports: 8443 is a routed web port for tunnel and interception cases and 18443 is the
bypassed sentinel that must stay direct. Two names share the address and one certificate
(origin.mitten.test and second.mitten.test) for the domain-scope checks.

It writes JSON lines: an "open" and a "close" record per connection (connection ID, client address and
source port, SNI, ALPN, times, bytes received and sent) and a "request" record per request, which names
its connection ID and marker. Attribution is a join on the source port (Fixtures/capture-everything/capture_attribution.py).

  python3 capture_origin.py certs --dir DIR [--address IP]
  python3 capture_origin.py serve --dir DIR [--bind IP] --port 8443 --port 18443 [--close notify|abrupt]

GET /bytes?n=N&marker=M     N bytes of a fixed pattern; the request record carries its SHA-256
GET /small?marker=M         about 1 KiB of JSON
GET /reset?n=N&marker=M     half the body, then a reset (SO_LINGER 0): the client must see an error
GET /stream?n=N&marker=M    N bytes with no Content-Length, delimited by the connection's close
GET /reset?n=N&delimit=close&marker=M   the same reset in a close-delimited body, which no length check can catch
POST or PUT /any?marker=M   reads the body and answers 200; logged when its headers arrive
Every request is logged twice: "headers" as soon as its headers arrive, "request" when answered.
Add close=1 to close the connection after the response. --close notify sends a TLS close_notify and FIN
before closing (graceful); abrupt closes the socket without close_notify.
"""
import argparse
import hashlib
import http.server
import itertools
import json
import os
import socket
import ssl
import struct
import subprocess
import threading
import time
import urllib.parse

from origin_address import LOOPBACK, origin_ip

NAMES = ("origin.mitten.test", "second.mitten.test")
PATTERN = bytes(range(256)) * 4096
LOG_LOCK = threading.Lock()
CONNECTIONS = itertools.count(1)


def certs(directory, address):
    os.makedirs(directory, exist_ok=True)

    def openssl(*args):
        subprocess.run(["openssl", *args], check=True, capture_output=True)

    ca_key, ca = os.path.join(directory, "origin-ca.key"), os.path.join(directory, "origin-ca.pem")
    key, csr, leaf = (os.path.join(directory, name) for name in ("origin.key", "origin.csr", "origin.pem"))
    ext = os.path.join(directory, "origin.ext")
    openssl("req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256", "-nodes", "-days", "30",
            "-subj", "/CN=Mitten capture-everything origin CA", "-keyout", ca_key, "-out", ca,
            "-addext", "basicConstraints=critical,CA:TRUE", "-addext", "keyUsage=critical,keyCertSign,cRLSign")
    openssl("req", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256", "-nodes",
            "-subj", "/CN=" + NAMES[0], "-keyout", key, "-out", csr)
    with open(ext, "w") as handle:
        names = ",".join("DNS:" + name for name in NAMES)
        handle.write(f"subjectAltName={names},IP:{address}\nextendedKeyUsage=serverAuth\n"
                     "basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\n")
    openssl("x509", "-req", "-in", csr, "-CA", ca, "-CAkey", ca_key, "-CAcreateserial", "-days", "30",
            "-extfile", ext, "-out", leaf)
    print(subprocess.run(["openssl", "x509", "-in", leaf, "-noout", "-fingerprint", "-sha256"],
                         check=True, capture_output=True, text=True).stdout.strip())


def pattern(size):
    while size > 0:
        block = PATTERN[:min(size, len(PATTERN))]
        yield block
        size -= len(block)


class Counted:
    """The TLS socket's byte counts at the TLS layer (plaintext), for the close record."""

    def __init__(self):
        self.received = 0
        self.sent = 0


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "MittenCaptureOrigin"

    def log_message(self, *_):
        pass

    def headers_arrived(self, marker):
        self.server.log(event="headers", conn=getattr(self.connection, "mitten_id", None), time=round(time.time(), 4),
                        method=self.command, marker=marker, path=self.path[:512], host=self.headers.get("Host"))

    def do_HEAD(self):
        self.headers_arrived("service-consent")
        if self.path == "/.well-known/mitten-https" and self.headers.get("Host", "").partition(":")[0] == NAMES[0]:
            self.send_response(204)
            self.send_header("X-Mitten-Allow-HTTPS", "1")
        else:
            self.send_response(404)
            self.send_header("Content-Length", "0")
        self.end_headers()

    def do_POST(self):
        url = urllib.parse.urlsplit(self.path)
        marker = urllib.parse.parse_qs(url.query).get("marker", [""])[0][:128]
        self.headers_arrived(marker)
        length = int(self.headers.get("Content-Length") or 0)
        upload = self.rfile.read(length) if length else b""
        status, body = 200, b"ok"
        if url.path == "/v1/orders":
            order = json.loads(upload)
            if order.get("quantity", 0) > 0:
                status, body = 201, json.dumps({"ok": True, "received": order}, separators=(",", ":")).encode()
            else:
                status, body = 422, b'{"error":"quantity must be positive"}'
        self.send_response(status)
        if url.path == "/v1/orders":
            self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
        self.server.log(event="request", conn=getattr(self.connection, "mitten_id", None), time=round(time.time(), 4),
                        method=self.command, marker=marker, path=url.path, host=self.headers.get("Host"), status=status,
                        received=len(upload), request_sha256=hashlib.sha256(upload).hexdigest(),
                        sha256=hashlib.sha256(body).hexdigest())

    do_PUT = do_POST

    def do_GET(self):
        started = time.time()
        url = urllib.parse.urlsplit(self.path)
        query = urllib.parse.parse_qs(url.query)
        marker = query.get("marker", [""])[0][:128]
        self.headers_arrived(marker)
        close = query.get("close", ["0"])[0] == "1"
        digest = hashlib.sha256()
        reset = url.path == "/reset"
        delimited = url.path == "/stream" or (reset and query.get("delimit", [""])[0] == "close")
        if url.path in ("/bytes", "/reset", "/stream"):
            size = int(query.get("n", ["0"])[0])
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            if delimited:
                # No length: only the connection's end says where the body ends.
                self.send_header("Connection", "close")
                self.close_connection = True
            else:
                self.send_header("Content-Length", str(size))
        elif url.path == "/small":
            body = json.dumps({"marker": marker, "padding": "x" * 960}).encode()
            size = len(body)
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(size))
        else:
            size = 0
            self.send_response(404)
            self.send_header("Content-Length", "0")
        if close:
            self.send_header("Connection", "close")
            self.close_connection = True
        self.end_headers()
        sent = 0
        error = None
        try:
            if url.path in ("/bytes", "/stream"):
                for block in pattern(size):
                    self.wfile.write(block)
                    digest.update(block)
                    sent += len(block)
            elif reset:
                for block in pattern(size // 2):
                    self.wfile.write(block)
                    sent += len(block)
                self.wfile.flush()
                # A reset in mid-body: SO_LINGER 0 makes close send RST, never a clean end.
                raw = self.connection
                raw.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
                raw.close()
                raw.mitten_closed = "abortive-close"
                self.close_connection = True
            elif url.path == "/small":
                self.wfile.write(body)
                digest.update(body)
                sent = size
            self.wfile.flush()
        except OSError as failure:
            error = str(failure)[:200]
        state = self.server.connection_state(self.connection)
        state.sent += sent
        self.server.log(event="request", conn=getattr(self.connection, "mitten_id", None), time=round(started, 4),
                        marker=marker, path=url.path, host=self.headers.get("Host"), bytes=sent, size=size,
                        sha256=digest.hexdigest() if url.path in ("/bytes", "/small", "/stream") else None,
                        seconds=round(time.time() - started, 4), close=close, error=error,
                        ua=self.headers.get("User-Agent", "")[:80])


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True
    request_queue_size = 1024

    def __init__(self, address, context, log, close_mode):
        self.address_family = socket.AF_INET6 if ":" in address[0] else socket.AF_INET
        super().__init__(address, Handler)
        self.context = context
        self.output = log
        self.close_mode = close_mode
        self.states = {}

    def log(self, **record):
        with LOG_LOCK:
            self.output.write(json.dumps(record) + "\n")
            self.output.flush()

    def connection_state(self, tls):
        return self.states.setdefault(id(tls), Counted())

    def finish_request(self, request, client_address):
        ident = next(CONNECTIONS)
        opened = time.time()
        port = self.server_address[1]
        try:
            tls = self.context.wrap_socket(request, server_side=True)
        except (ssl.SSLError, OSError) as error:
            self.log(event="handshakeError", conn=ident, port=port, time=round(opened, 4), peer=client_address[0],
                     sourcePort=client_address[1], error=str(error)[:200])
            return
        tls.mitten_id = ident
        self.log(event="open", conn=ident, port=port, time=round(opened, 4), peer=client_address[0],
                 sourcePort=client_address[1], sni=getattr(tls, "mitten_sni", None),
                 alpn=tls.selected_alpn_protocol(), tls=tls.version())
        error = None
        try:
            self.RequestHandlerClass(tls, client_address, self)
        except Exception as failure:
            error = str(failure)[:200]
        state = self.states.pop(id(tls), Counted())
        # What this side actually did: a reset from the handler, else the close it managed.
        outcome = getattr(tls, "mitten_closed", None) or (self.close(tls) if tls.fileno() >= 0 else "closed")
        self.log(event="close", conn=ident, port=port, time=round(time.time(), 4), sourcePort=client_address[1],
                 sent=state.sent, closeMode=self.close_mode, closed=outcome, error=error)

    def close(self, tls):
        """Close as configured; returns what happened: notify (close_notify sent), fin, or a failure."""
        if self.close_mode == "notify":
            # Graceful: close_notify, then FIN, then drain until the peer closes.
            outcome = "notify"
            try:
                tls.settimeout(5)
                raw = tls.unwrap()
            except (ssl.SSLError, OSError, ValueError) as failure:
                raw, outcome = None, "notify-failed: " + str(failure)[:120]
            sock = raw or tls
            try:
                sock.shutdown(socket.SHUT_WR)
                while sock.recv(65536):
                    pass
            except OSError as failure:
                outcome += " drain: " + str(failure)[:80]
            sock.close()
            return outcome
        # Half-close TCP without a TLS close_notify. Packet capture confirms the wire outcome.
        outcome = "fin-requested"
        try:
            with socket.socket(fileno=os.dup(tls.fileno())) as raw:
                raw.shutdown(socket.SHUT_WR)
        except OSError as failure:
            outcome = "fin-failed: " + str(failure)[:120]
        tls.close()
        return outcome


def serve(directory, bind, ports, log_path, close_mode):
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    context.load_cert_chain(os.path.join(directory, "origin.pem"), os.path.join(directory, "origin.key"))
    context.set_alpn_protocols(["http/1.1"])

    def remember(sock, name, _context):
        sock.mitten_sni = name

    context.sni_callback = remember
    with open(log_path, "a") as log:
        servers = [Server((bind, port), context, log, close_mode) for port in ports]
        for server in servers[1:]:
            threading.Thread(target=server.serve_forever, daemon=True).start()
        print(f"serving {', '.join(NAMES)} on {bind} ports {ports}, close={close_mode}, log {log_path}", flush=True)
        servers[0].serve_forever()


def cli(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    make = sub.add_parser("certs")
    make.add_argument("--dir", required=True)
    make.add_argument("--address", default=LOOPBACK, type=origin_ip, metavar="IP",
                      help="certificate IP literal (default: %(default)s)")
    run = sub.add_parser("serve")
    run.add_argument("--dir", required=True)
    run.add_argument("--bind", default=LOOPBACK, type=origin_ip, metavar="IP",
                     help="listener IP literal (default: %(default)s)")
    run.add_argument("--port", type=int, action="append")
    run.add_argument("--log", default=None)
    run.add_argument("--close", choices=("notify", "abrupt"), default="notify")
    args = parser.parse_args(argv)
    if args.command == "certs":
        certs(args.dir, args.address)
    else:
        serve(args.dir, args.bind, args.port or [8443, 18443], args.log or os.path.join(args.dir, "origin.log"), args.close)


if __name__ == "__main__":
    cli()
