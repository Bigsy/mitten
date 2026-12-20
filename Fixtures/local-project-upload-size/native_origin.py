"""Incremental reader for the existing disposable native acceptance origin."""

import argparse
import hashlib
from pathlib import Path
import socket
import time

import services
from project_client import BINARY_TYPE


class Origin(services.Origin):
    def reply(self, status, body=b"", headers=()):
        # Keep the origin connection available for a second admitted upload.
        self.send_response(status)
        for name, value in headers:
            self.send_header(name, value)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def do_HEAD(self):
        super().observe_request()
        self.reply(204)

    def do_POST(self):
        marker = self.observe_request()
        lengths = self.headers.get_all("Content-Length", [])
        if len(lengths) != 1 or not 0 < int(lengths[0]) <= 1048577:
            self.reply(400)
            return
        self.connection.settimeout(6)
        length = int(lengths[0])
        count = 0
        digest = hashlib.sha256()
        try:
            while count < length:
                data = self.rfile.read1(min(65536, length - count))
                if not data:
                    break
                count += len(data)
                digest.update(data)
                if "held-forward" in self.path and count == len(data):
                    self.connection.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
                    services.record("origin-read-held", marker=marker, bytes=count)
                    gate = self.server.barrier / marker
                    until = time.monotonic() + 20
                    while not gate.exists() and time.monotonic() < until:
                        time.sleep(0.01)
        except (ConnectionError, TimeoutError):
            self.close_connection = True
        services.record("origin-body", marker=marker, bytes=count, sha256=digest.hexdigest())
        if count != length:
            self.close_connection = True
            return
        self.reply_to_marker(marker, binary=self.headers.get_content_type() == BINARY_TYPE)

    do_PUT = do_POST
    do_PATCH = do_POST


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bind", required=True)
    parser.add_argument("--http-port", type=int, default=8080)
    parser.add_argument("--https-port", type=int, default=8443)
    parser.add_argument("--certs", type=Path, required=True)
    parser.add_argument("--identity", required=True)
    parser.add_argument("--barrier", type=Path, required=True)
    parser.set_defaults(delete_seed=None)
    services.Origin = Origin
    services.serve_origin(parser.parse_args())
