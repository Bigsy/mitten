"""Record the exact wire request; use Parcel's real order response handler."""
import base64
import contextlib
import http.server
import io
import json
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Fixtures"))
from traffic import Origin


class CurlOrigin(Origin):
    def handle_request(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        with open(sys.argv[1], "a") as log:
            log.write(json.dumps({"method": self.command, "path": self.path,
                                  "headers": dict(self.headers),
                                  "body": base64.b64encode(body).decode()}) + "\n")
        if self.command == "POST" and self.path.startswith("/v1/orders"):
            self.rfile = io.BytesIO(body)
            with contextlib.redirect_stdout(io.StringIO()):
                return super().do_POST()
        status = 302 if self.path == "/redirect" else 200
        if self.path == "/requires-length" and self.headers.get("Content-Length") != "0":
            status = 411
        self.send_response(status)
        if status == 302:
            self.send_header("Location", "/followed")
        # HEAD describes a nonempty resource but sends no body. This detects a
        # command using only --request HEAD, which makes curl expect these bytes.
        self.send_header("Content-Length", "7" if self.command == "HEAD" else "0")
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True

    def __getattr__(self, name):
        if name.startswith("do_"):
            return self.handle_request
        raise AttributeError(name)

    do_GET = do_POST = handle_request


with http.server.ThreadingHTTPServer(("127.0.0.1", 0), CurlOrigin) as server:
    print(server.server_port, flush=True)
    server.serve_forever()
