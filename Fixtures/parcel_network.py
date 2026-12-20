"""Loopback Parcel transfer for manual network simulation checks.

Run next to traffic.py. POST a fixed-length body to /v1/orders. X-Parcel-Reply
sets the download length in bytes. Each X-Mitten-Test marker gets an admission
record and, on complete uploads, a body receipt with monotonic timings.
"""
import argparse
import base64
import getpass
import hashlib
import http.client
import http.server
import json
import re
import time

if __package__:
    from .traffic import HEADER, MAX_ORDER_BYTES, Origin
else:
    from traffic import HEADER, MAX_ORDER_BYTES, Origin


class TransferOrigin(Origin):
    def do_POST(self):
        marker = self.headers.get(HEADER, "")
        length = self.headers.get("Content-Length", "")
        reply = self.headers.get("X-Parcel-Reply", "0")
        if (self.path not in ("/v1/orders", "/v1/control")
                or not re.fullmatch(r"[a-zA-Z0-9_-]{1,80}", marker)
                or self.headers.get_all("Content-Length") != [length]
                or "Transfer-Encoding" in self.headers
                or any(not re.fullmatch(r"[0-9]{1,8}", n) or int(n) > MAX_ORDER_BYTES
                       for n in (length, reply))):
            self.reply(400, {"error": "invalid transfer"})
            return
        start = time.monotonic()
        print(json.dumps(dict(marker=marker, path=self.path, admitted=start)), flush=True)
        remaining = int(length)
        digest = hashlib.sha256()
        progress = []
        while remaining:
            block = self.rfile.read(min(65536, remaining))
            if not block:
                return
            digest.update(block)
            remaining -= len(block)
            if remaining % (256 * 1024) == 0:
                progress.append(round(time.monotonic() - start, 6))
        remaining = int(reply)
        print(json.dumps(dict(marker=marker, upload=int(length), download=remaining,
                              sha256=digest.hexdigest(), elapsed=time.monotonic() - start,
                              progress=progress)), flush=True)
        self.send_response(201)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Length", str(remaining))
        self.send_header(HEADER, marker)
        self.send_header("Connection", "close")
        self.end_headers()
        while remaining:
            count = min(remaining, 65536)
            self.wfile.write(b"P" * count)
            remaining -= count
        self.close_connection = True


def probe(port, marker, upload, download, proxy=None, password=None, control=False):
    """Time first response and body separately. Measure upload at the server, after socket buffers."""
    path = "/v1/control" if control else "/v1/orders"
    headers = {HEADER: marker, "X-Parcel-Reply": str(download), "Connection": "close"}
    if proxy is not None:
        path = f"http://127.0.0.1:{port}{path}"
        if password:
            token = base64.b64encode(("mitten:" + password).encode()).decode()
            headers["Proxy-Authorization"] = "Basic " + token
    client = http.client.HTTPConnection("127.0.0.1", proxy if proxy is not None else port, timeout=60)
    payload = b"U" * upload
    result = dict(marker=marker, upload=upload, expected=download, progress=[])
    start = time.monotonic()
    try:
        client.request("POST", path, payload, headers)
        response = client.getresponse()
        first = time.monotonic()
        result.update(status=response.status, ttfb=first - start)
        received = 0
        digest = hashlib.sha256()
        while block := response.read(256 * 1024):
            received += len(block)
            digest.update(block)
            result["progress"].append(round(time.monotonic() - first, 6))
        result.update(bytes=received, body=time.monotonic() - first)
        result["valid"] = (received == download and response.getheader(HEADER) == marker
                           and digest.digest() == hashlib.sha256(b"P" * download).digest())
    except (OSError, http.client.HTTPException) as error:
        result["error"] = type(error).__name__
    finally:
        client.close()
    result.update(total=time.monotonic() - start)
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, default=18080)
    parser.add_argument("--probe", metavar="MARKER", help="send a marked POST instead of serving")
    parser.add_argument("--proxy", type=int, help="Mitten listener port (prompts for its password)")
    parser.add_argument("--upload", type=int, default=1024, help="request bytes")
    parser.add_argument("--download", type=int, default=1024, help="response bytes")
    parser.add_argument("--control", action="store_true", help="send to /v1/control")
    args = parser.parse_args()
    if args.probe is not None:
        if not re.fullmatch(r"[a-zA-Z0-9_-]{1,80}", args.probe):
            parser.error("use 1–80 letters, digits, underscores or hyphens for the marker")
        if not all(0 <= n <= MAX_ORDER_BYTES for n in (args.upload, args.download)):
            parser.error("transfer lengths must be between 0 and 16 MiB")
        password = getpass.getpass("Listener password: ") if args.proxy is not None else None
        print(json.dumps(probe(args.port, args.probe, args.upload, args.download,
                               args.proxy, password, args.control)))
    else:
        with http.server.ThreadingHTTPServer(("127.0.0.1", args.port), TransferOrigin) as server:
            server.serve_forever()


if __name__ == "__main__":
    main()
