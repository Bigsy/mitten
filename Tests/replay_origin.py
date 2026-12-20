"""Controlled loopback endpoints for ReplayTransport regression tests."""
import http.server
import gzip
import hashlib
from pathlib import Path
import sys
import threading

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Fixtures"))
from traffic import Origin


class ReplayOrigin(Origin):
    counts = {}
    slow_release = threading.Event()
    requests = []
    uploads = []

    def end_headers(self):
        if self.headers.get("X-Mitten-Test") == "compare-replay":
            self.send_header("X-Parcel-Stage", "one")
            self.send_header("X-Parcel-Stage", "two")
        super().end_headers()

    def do_POST(self):
        if self.path.startswith("/upload"):
            return self.upload()
        self.requests.append({"method": "POST", "path": self.path,
                              "marker": self.headers.get("X-Mitten-Test", "")})
        if self.path.startswith("/v1/orders"):
            self.counts[self.path] = self.counts.get(self.path, 0) + 1
            return super().do_POST()
        self.rfile.read(int(self.headers.get("Content-Length", 0)))
        self.do_GET()

    def upload(self):
        length = int(self.headers.get("Content-Length", 0))
        received = {"path": self.path, "method": self.command, "contentType": self.headers.get("Content-Type"),
                    "length": length, "coding": self.headers.get("Content-Encoding"),
                    "framing": self.headers.get("Transfer-Encoding"), "bytes": 0, "sha256": None}
        self.uploads.append(received)
        digest = hashlib.sha256()
        path = self.path.split("?", 1)[0]
        if path == "/upload-drop-early":
            received["sha256"] = digest.hexdigest()
            self.close_connection = True
            return
        try:
            while received["bytes"] < length:
                chunk = self.rfile.read(min(65536, length - received["bytes"]))
                if not chunk:
                    break
                received["bytes"] += len(chunk)
                digest.update(chunk)
                if received["bytes"] == len(chunk):
                    if path == "/upload-drop":
                        break
                    if path == "/upload-held":
                        self.slow_release.wait(timeout=10)
        except ConnectionError:
            pass
        received["sha256"] = digest.hexdigest()
        self.close_connection = True
        if received["bytes"] != length:
            return
        self.send_response({"/upload-redirect": 307, "/upload-auth": 401}.get(path, 200))
        if path == "/upload-redirect":
            self.send_header("Location", "/followed")
        if path == "/upload-auth":
            self.send_header("WWW-Authenticate", 'Basic realm="upload"')
        self.send_header("Content-Length", "0")
        self.send_header("Connection", "close")
        self.end_headers()

    def body_response(self, path):
        delivered = b"Parcel complete replay response\n" * 4096
        raw = gzip.compress(delivered, mtime=0) if path == "/gzip-response" else delivered
        self.send_response(200)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        if path == "/gzip-response":
            self.send_header("Content-Encoding", "gzip")
        self.send_header("Content-Length", str(len(raw) + (123 if path == "/cut-response" else 0)))
        self.send_header("X-Origin-SHA256", hashlib.sha256(raw).hexdigest())
        self.send_header("X-Received-Accept-Encoding", self.headers.get("Accept-Encoding", ""))
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True
        try:
            if path == "/held-response":
                self.wfile.write(raw[:8192])
                self.slow_release.wait(timeout=10)
                self.wfile.write(raw[8192:])
            elif path == "/cut-response":
                self.wfile.write(raw)
                self.slow_release.wait(timeout=10)
            else:
                self.wfile.write(raw)
        except ConnectionError:
            pass

    def do_GET(self):
        if self.path == "/uploads":
            return self.reply(200, self.uploads)
        path = self.path.split("?", 1)[0]
        if path in ("/gzip-response", "/cut-response", "/held-response", "/large-response"):
            return self.body_response(path)
        if self.path == "/requests":
            return self.reply(200, self.requests)
        if self.path == "/counts":
            return self.reply(200, self.counts)
        self.counts[self.path] = self.counts.get(self.path, 0) + 1
        if self.path == "/release":
            self.slow_release.set()
        if self.path == "/gated":
            self.slow_release.wait(timeout=10)
        if self.path == "/slow":
            return super().do_GET()
        raw = b"response"
        self.send_response(303 if self.path == "/redirect" else 401 if self.path == "/auth" else 200)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        if self.path == "/redirect":
            self.send_header("Location", "/followed")
        if self.path == "/auth":
            self.send_header("WWW-Authenticate", 'Basic realm="test"')
        if self.path == "/headers":
            for index in range(150):
                self.send_header("X-Large-%s" % index, "x" * 500)
        if self.path == "/utf8":
            raw = ("a" * 65535 + "🙂").encode()
        self.send_header("Content-Length", str(len(raw)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(raw)
        self.close_connection = True


with http.server.ThreadingHTTPServer(("127.0.0.1", 0), ReplayOrigin) as server:
    print(server.server_port, flush=True)
    server.serve_forever()
