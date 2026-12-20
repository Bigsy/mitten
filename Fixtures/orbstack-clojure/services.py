"""Orders origin and authenticated relay for the proof fixture.

The origin logs marker headers and the length and digest of fixed-length request bodies. The
stock proof relay checks the marker and authority for plaintext GETs. For
CONNECT it checks the destination and forwards an opaque byte stream. The
stock proof addon enforces marked GETs inside the decrypted stream.
"""

import argparse
import base64
import hashlib
import hmac
import http.client
import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import select
import socket
import ssl
from threading import Lock, Thread, Timer
import time

from project_client import BINARY_RECEIPT, BINARY_REPLY, BINARY_TYPE


def record(event, **fields):
    print(json.dumps({"event": event, **fields}), flush=True)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def reply(self, status, body=b"", headers=()):
        self.send_response(status)
        for name, value in headers:
            self.send_header(name, value)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True
        if self.command != "HEAD":
            self.wfile.write(body)


class Origin(Handler):
    def observe_request(self):
        marker = self.headers.get("X-Request-Marker")
        tls = isinstance(self.connection, ssl.SSLSocket)
        host = self.headers.get("Host")
        sni = getattr(self.connection, "proof_sni", None)
        proxy_auth = "Proxy-Authorization" in self.headers
        record("origin", peer=self.client_address[0], peer_port=self.client_address[1],
               local=self.connection.getsockname()[:2], host=host, sni=sni, marker=marker,
               path=self.path, method=self.command, content_type=self.headers.get("Content-Type"),
               http_version=self.request_version, content_lengths=self.headers.get_all("Content-Length", []),
               content_types=self.headers.get_all("Content-Type", []),
               content_encoding=self.headers.get_all("Content-Encoding", []),
               transfer_encoding=self.headers.get_all("Transfer-Encoding", []),
               proxy_authorization=proxy_auth, tls=tls, origin=self.server.identity)
        return marker

    def reply_to_marker(self, marker, *, form=False, binary=False):
        if self.server.barrier and marker and marker.isascii() and marker.replace("-", "").isalnum():
            release = self.server.barrier / marker
            # Keep the origin held past the app driver's Stop or Quit wait.
            deadline = time.monotonic() + 30
            while not release.exists() and time.monotonic() < deadline:
                time.sleep(0.025)
            if not release.exists():
                self.reply(504)
                return
        if binary:
            self.reply(200, BINARY_REPLY, (("Content-Type", "application/json"), ("X-Receipt", BINARY_RECEIPT)))
        elif form:
            self.reply(200, json.dumps({"result": f"{self.server.identity} {marker}"}).encode(),
                       (("Content-Type", "application/json"), ("X-Receipt", "form-received")))
        else:
            self.reply(200, f"{self.server.identity} {marker}".encode())

    def do_GET(self):
        self.reply_to_marker(self.observe_request())

    do_HEAD = do_GET

    def do_DELETE(self):
        marker = self.observe_request()
        if not self.server.delete_enabled or not marker or self.path != f"/proof/records/{marker}?source=fixture":
            self.reply(404)
            return
        if self.headers.get_all("Content-Length", []) not in ([], ["0"]) or "Transfer-Encoding" in self.headers:
            self.reply(400)
            return
        with self.server.delete_lock:
            mode = self.server.delete_records.pop(marker, None)
            record("delete-state", marker=marker, deleted=mode is not None, present=marker in self.server.delete_records)
        if mode == "close":
            self.close_connection = True
        elif mode is None:
            self.reply(404)
        else:
            self.reply(200, f"{self.server.identity} deleted {marker}".encode(), (("Content-Type", "text/plain"),))

    def do_POST(self):
        marker = self.observe_request()
        length = int(self.headers.get("Content-Length", "0"))
        if not 0 < length <= 65_536:
            self.reply(400)
            return
        self.connection.settimeout(4)
        body = self.rfile.read(length)
        if len(body) != length:
            self.reply(400)
            return
        record("origin-body", marker=marker, bytes=len(body), sha256=hashlib.sha256(body).hexdigest())
        form = self.headers.get_content_type() == "application/x-www-form-urlencoded"
        if form:
            record("form-headers", marker=marker, headers=list(self.headers.items()))
        self.reply_to_marker(marker, form=form, binary=self.headers.get_content_type() == BINARY_TYPE)

    do_PUT = do_POST
    do_PATCH = do_POST


class Relay(Handler):
    def authorized(self):
        values = self.headers.get_all("Proxy-Authorization", [])
        if len(values) != 1 or not hmac.compare_digest(values[0].encode(), self.server.credential):
            self.reply(407)
            return False
        return True

    def resolve(self, port, marker=None):
        _, _, _, _, address = socket.getaddrinfo(self.server.dns_name, port, socket.AF_INET, socket.SOCK_STREAM)[0]
        record("relay-dial", host=self.server.dns_name, ip=address[0], port=port,
               marker=marker, peer=self.client_address[0])
        return address

    def do_GET(self):
        if not self.authorized():
            return
        marker = self.headers.get("X-Request-Marker", "")
        prefix = "http://orders:8080"
        if (not marker or not marker.isascii() or not marker.replace("-", "").isalnum()
                or self.path != f"{prefix}/proof/{marker}" or self.headers.get_all("Host") != ["orders:8080"]
                or "Content-Length" in self.headers or "Transfer-Encoding" in self.headers):
            self.reply(403)
            return
        dial, port = self.resolve(8080, marker)
        upstream = http.client.HTTPConnection(dial, port, timeout=4)
        try:
            upstream.request("GET", self.path[len(prefix):], headers={
                "Host": "orders:8080", "X-Request-Marker": marker,
            })
            response = upstream.getresponse()
            self.reply(response.status, response.read())
        finally:
            upstream.close()

    def do_CONNECT(self):
        if not self.authorized():
            return
        if self.path != "orders:8443" or self.headers.get_all("Host") != ["orders:8443"]:
            self.reply(403)
            return
        with socket.create_connection(self.resolve(8443), timeout=4) as upstream:
            self.send_response_only(200, "Connection established")
            self.end_headers()
            self.close_connection = True
            peers = {upstream: self.connection, self.connection: upstream}
            while True:
                ready, _, _ = select.select(peers, [], [], 8)
                if not ready:
                    return
                for peer in ready:
                    chunk = peer.recv(65536)
                    if not chunk:
                        return
                    peers[peer].sendall(chunk)


def serve_origin(args):
    records = json.loads(args.delete_seed.read_text()) if args.delete_seed else {}
    lock = Lock()
    with ThreadingHTTPServer((args.bind, args.http_port), Origin) as plain, \
            ThreadingHTTPServer((args.bind, args.https_port), Origin) as tls:
        for server in (plain, tls):
            server.identity = args.identity
            server.barrier = args.barrier
            server.delete_enabled = args.delete_seed is not None
            server.delete_records = records
            server.delete_lock = lock
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(args.certs / "origin.crt", args.certs / "origin.key")
        context.sni_callback = lambda connection, name, _context: setattr(connection, "proof_sni", name)
        tls.socket = context.wrap_socket(tls.socket, server_side=True)
        Thread(target=tls.serve_forever, daemon=True).start()
        record("origin-ready", origin=args.identity, http_port=plain.server_port, https_port=tls.server_port,
               delete_records=sorted(records))
        plain.serve_forever()


def serve_relay(args):
    credential = b"Basic " + base64.b64encode(b"relay:" + args.secret.read_bytes())
    with ThreadingHTTPServer((args.bind, args.port), Relay) as server:
        server.credential = credential
        server.dns_name = args.dns_name
        expiry = Timer(args.lease, server.shutdown)
        expiry.daemon = True
        expiry.start()
        record("relay-ready", port=server.server_port)
        server.serve_forever()
        record("relay-expired")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    subparsers = parser.add_subparsers(required=True)
    origin = subparsers.add_parser("origin")
    origin.add_argument("--bind", required=True)
    origin.add_argument("--identity", required=True)
    origin.add_argument("--certs", type=Path, required=True)
    origin.add_argument("--http-port", type=int, default=8080)
    origin.add_argument("--https-port", type=int, default=8443)
    origin.add_argument("--barrier", type=Path)
    origin.add_argument("--delete-seed", type=Path, help="Disposable synthetic record IDs and their response modes")
    origin.set_defaults(run=serve_origin)
    relay = subparsers.add_parser("relay")
    relay.add_argument("--bind", required=True)
    relay.add_argument("--port", type=int, default=8877)
    relay.add_argument("--secret", type=Path, required=True)
    relay.add_argument("--dns-name", default="orders")
    relay.add_argument("--lease", type=int, required=True)
    relay.set_defaults(run=serve_relay)
    options = parser.parse_args()
    options.run(options)
