"""Keep complete bodies through the pinned engine on loopback, over HTTP/1.1 and HTTPS with HTTP/2.

Run with the branch-built mitmdump path. The test plays the app: it creates the private spool
directory, owns the event socket and reads `stored` events. A reverse proxy mounts the addon's HTTP
hooks in front of a loopback origin. Every body must arrive unchanged at the client or the origin,
and the spool must hold the same bytes, or a marked prefix when a limit applies. The test hands the
engine its spool key on standard input, as the app does, and reads every body file with the addon's own
verifying reader in the pinned runtime (Tests/spool_reader.py): no file may hold cleartext.
"""
import argparse
import contextlib
from email import policy
from email.errors import CloseBoundaryNotFoundDefect
from email.parser import BytesParser
import gzip
import hashlib
import http.client
import http.server
import json
import os
from pathlib import Path
import secrets
import socket
import ssl
import subprocess
import sys
import threading
import time

from h2_client import H2
from origin_helpers import (ENGINE_HOOKS, EventReader, assert_clean_log, event_listener, fixture_root, http_client, lease_port,
                            limits, log_tail, self_signed, serve, server_context, spawn_engine)
from spool_reader import SpoolError, SpoolReader, disk_size, plaintext_limit

MiB = 1024 * 1024
BODY_CAP = 4 * MiB
LIMITS = limits(body=BODY_CAP, ceiling=512 * MiB)
PIN_MESSAGE = ("The pinned HTTP layer no longer switches a chunked body past 64 KiB to streaming by assigning "
               "stream = True (HttpStream.check_body_size in mitmproxy 12.3.2), so the addon's SpooledStream "
               "class swap in Engine/mitten_events.py no longer sees those bodies. Review it before changing the runtime.")


def sha(data):
    return hashlib.sha256(data).hexdigest()


class OriginServer(http.server.ThreadingHTTPServer):
    # Join handlers before checking their failures, including during fixture teardown.
    daemon_threads = False

    def __init__(self, *args, **kwargs):
        self.errors = []
        super().__init__(*args, **kwargs)

    def handle_error(self, request, client_address):
        error = sys.exc_info()[1]
        self.errors.append(f"{type(error).__name__}: {error}")
        super().handle_error(request, client_address)

    def server_close(self):
        super().server_close()
        assert not self.errors, f"Origin handler failures: {self.errors}"


class Bodies:
    def __init__(self):
        self.random = {size: os.urandom(size) for size in (200 * 1024, 2 * MiB, 3 * MiB, 6 * MiB)}
        document = json.dumps([{"id": index, "name": f"parcel {index}", "note": "x" * 40} for index in range(80_000)])
        self.json = document.encode()
        self.gzip = gzip.compress(self.json)
        # Held open after its first chunks, so the early preview can be seen before the response ends.
        self.held = json.dumps([{"id": index, "name": f"held {index}"} for index in range(20_000)]).encode()


def origin_handler(bodies, received, holds=None):
    holds = {} if holds is None else holds

    class Origin(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def chunked(self, data, step=50_000, pause=0):
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            for start in range(0, len(data), step):
                part = data[start:start + step]
                self.wfile.write(b"%x\r\n" % len(part) + part + b"\r\n")
                self.wfile.flush()
                if pause and start >= 300 * 1024:
                    time.sleep(pause)
            self.wfile.write(b"0\r\n\r\n")

        def fixed(self, data, **headers):
            self.send_header("Content-Length", str(len(data)))
            for name, value in headers.items():
                self.send_header(name.replace("_", "-"), value)
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):
            name = self.path.split("?")[0].strip("/")
            self.send_response(200)
            if name == "small":
                self.send_header("Content-Type", "application/json")
                self.fixed(b'{"ok":true}')
            elif name == "length":
                self.fixed(bodies.random[3 * MiB])
            elif name == "over-cap":
                self.fixed(bodies.random[6 * MiB])
            elif name == "chunked":
                self.chunked(bodies.random[3 * MiB])
            elif name == "gzip":
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Encoding", "gzip")
                self.chunked(bodies.gzip, step=30_000)
            elif name in ("br", "zstd"):
                # Wire bytes are kept as they are; the engine never decodes them.
                self.fixed(bodies.random[200 * 1024], Content_Encoding=name)
            elif name in ("hold-length", "hold-chunked"):
                # Send the first chunks, then wait for the test to release the rest.
                release = holds.setdefault(self.path, threading.Event())
                first = 20 * 1024 if name == "hold-length" else 100 * 1024
                self.send_header("Content-Type", "application/json")
                if name == "hold-length":
                    self.send_header("Content-Length", str(len(bodies.held)))
                else:
                    self.send_header("Transfer-Encoding", "chunked")
                self.end_headers()
                for start, end in ((0, first), (first, len(bodies.held))):
                    part = bodies.held[start:end]
                    self.wfile.write(part if name == "hold-length" else b"%x\r\n" % len(part) + part + b"\r\n")
                    self.wfile.flush()
                    if start == 0:
                        release.wait(15)
                if name == "hold-chunked":
                    self.wfile.write(b"0\r\n\r\n")
            elif name == "exit-held":
                # A known length: the client has the whole body before the engine's response hook runs.
                self.send_header("Content-Type", "application/json")
                self.fixed(bodies.held)
            elif name == "drip":
                # This response is deliberately abandoned. Do not read another request on the
                # disposable upstream socket after the expected streaming write failure.
                self.close_connection = True
                self.send_header("Connection", "close")
                try:
                    self.chunked(bodies.random[3 * MiB], pause=1.5)
                except (BrokenPipeError, ConnectionResetError, ssl.SSLEOFError):
                    pass
            elif name == "slow":
                # Longer than several of the engine's polls for flows that have ended.
                self.send_header("Transfer-Encoding", "chunked")
                self.end_headers()
                data = bodies.random[2 * MiB][:MiB]
                for start in range(0, len(data), 128 * 1024):
                    part = data[start:start + 128 * 1024]
                    self.wfile.write(b"%x\r\n" % len(part) + part + b"\r\n")
                    self.wfile.flush()
                    time.sleep(0.3)
                self.wfile.write(b"0\r\n\r\n")
            else:
                self.fixed(b"")

        def do_POST(self):
            if self.path.startswith("/early"):
                # Refuse the upload after its first bytes, before the client has sent the rest.
                self.rfile.read(8192)
                self.close_connection = True
                self.send_response(413)
                self.send_header("Content-Length", "0")
                self.send_header("Connection", "close")
                self.end_headers()
                self.wfile.flush()
                # Close gracefully: closing with unread input would reset the connection and lose the 413.
                self.connection.shutdown(socket.SHUT_WR)
                self.connection.settimeout(1.0)
                try:
                    while self.rfile.read1(65536):
                        pass
                except OSError:
                    pass
                return
            if self.headers.get("Transfer-Encoding", "").lower() == "chunked":
                data = bytearray()
                while size := int(self.rfile.readline().strip(), 16):
                    data += self.rfile.read(size)
                    self.rfile.readline()
                self.rfile.readline()
            elif "Content-Length" in self.headers:
                data = self.rfile.read(int(self.headers["Content-Length"]))
            else:
                # The pinned engine forwards an HTTP/2 upload of unknown length to an HTTP/1.1 origin
                # without Content-Length or chunked framing. Read until the client side goes quiet.
                data = bytearray()
                self.connection.settimeout(1.0)
                try:
                    while chunk := self.rfile.read1(65536):
                        data += chunk
                except (TimeoutError, socket.timeout):
                    pass
                self.close_connection = True
            received[self.path] = sha(bytes(data))
            if self.path.startswith("/parcel-multipart-review-"):
                received[(self.path, "multipart")] = (self.headers["Content-Type"], bytes(data))
            self.send_response(200)
            self.fixed(sha(bytes(data)).encode())

        do_PUT = do_POST

        def log_message(self, *_):
            pass

    return Origin


class App(EventReader):
    """The app's end of the event socket."""

    def flow(self, marker):
        return self.wait(lambda event: event["type"] == "request" and marker in event.get("url", ""))["flowID"]

    def stored(self, flow_id, side, timeout=10):
        def match(event):
            return event["type"] == "stored" and any(body["flowID"] == flow_id and body["side"] == side
                                                     for body in event["bodies"])
        event = self.wait(match, timeout)
        return next(body for body in event["bodies"] if body["flowID"] == flow_id and body["side"] == side)


def exercise(engine, scheme, root):
    bodies = Bodies()
    received = {}
    spool = root / "spool"
    spool.mkdir(mode=0o700)
    marker = secrets.token_hex(6)
    spool_key = secrets.token_bytes(32)
    holds = {}
    with contextlib.ExitStack() as resources:
        reader = resources.enter_context(SpoolReader(engine))
        cert, key = self_signed(root, "origin", "DNS:localhost,IP:127.0.0.1", "localhost")
        server = OriginServer(("127.0.0.1", 0), origin_handler(bodies, received, holds))
        if scheme == "https":
            server.socket = server_context(cert, key).wrap_socket(server.socket, server_side=True)
        serve(resources, server)
        # HTTP/2 from the client: mitmproxy mirrors an origin that offers no ALPN, so a second
        # reverse mode takes TLS and HTTP/2 from the client in front of a plain HTTP/1.1 origin.
        plain = serve(resources, OriginServer(("127.0.0.1", 0), origin_handler(bodies, received, holds)))

        listener = event_listener(resources, root / "events", timeout=15)
        port, h2_port = lease_port(resources), lease_port(resources)
        mode = f"reverse:{scheme}://127.0.0.1:{server.server_address[1]}@127.0.0.1:{port}"
        h2_mode = f"reverse:http://127.0.0.1:{plain.server_address[1]}@127.0.0.1:{h2_port}"
        harness = root / "hooks.py"
        harness.write_text(
            "import runpy, threading\n" + ENGINE_HOOKS +
            f"module, bridge = engine_hooks['make_bridge']('bodies-{marker}', {str(root)!r})\n"
            "def tune(flow):\n"
            "    # Test controls: limits the app would pass at launch, changed between cases.\n"
            "    spool = bridge.spool\n"
            "    ceiling = flow.request.headers.get('x-test-ceiling')\n"
            "    if ceiling: spool.ceiling = int(ceiling)\n"
            "    free = flow.request.headers.get('x-test-free')\n"
            "    if free: spool.free_space = (lambda: int(free))\n"
            "    if flow.request.path.startswith('/parcel-multipart-review-'):\n"
            "        limit = 160 * 1024 if 'retention-cap' in flow.request.path else spool.body_limit\n"
            "        spool.plaintext_limit = module['plaintext_limit'](limit)\n"
            "def requestheaders(flow):\n"
            "    tune(flow)\n"
            "    bridge.requestheaders(flow)\n"
            "    if flow.request.path.startswith('/open-bodies'):\n"
            "        spool = bridge.spool\n"
            "        bridge.send('open-bodies', bodies=len(spool.bodies), files=len(spool.files),\n"
            "                    descriptors=len(spool.open_files), followed=len(bridge.followed) - 1)\n"
            "globals().update(engine_hooks['hooks'](bridge, 'request', 'responseheaders', 'error', 'done', 'client_disconnected'))\n"
            "import asyncio\n"
            "async def response(flow):\n"
            "    if flow.request.path.startswith('/exit-held'):\n"
            "        # The client has the whole streamed body before this hook runs; hold it as a target exits.\n"
            "        await asyncio.sleep(0.5)\n"
            "    # Pin check: on the late path the layer must have assigned stream = True through the descriptor.\n"
            "    state = flow.response.__dict__\n"
            "    bridge.send('probe', flowID=flow.id, spooled=type(type(flow.response).__dict__.get('stream')).__name__,\n"
            "                assigned=state.get('_mitten_stream') is True, streamed=flow.response.raw_content is None)\n"
            "    bridge.response(flow)\n"
            "def running():\n"
            f"    engine_hooks['serve_events'](bridge, {str(root / 'events')!r})\n"
            "    # The app writes the key on standard input; load() reads it the same way.\n"
            f"    bridge.open_spool({str(spool)!r}, {LIMITS!r}, module['read_spool_key']())\n"
            "    # The app's commands, such as the flush a target's exit asks for.\n"
            "    threading.Thread(target=bridge.watch_parent, daemon=True).start()\n"
            "    bridge.send('ready', **({'spool': module['SPOOL_VERSION']} if bridge.spool else {}))\n")
        proxy = spawn_engine(resources, [
            engine, "--mode", mode, "--mode", h2_mode,
            "--set", "keep_host_header=true", "--set", f"ssl_verify_upstream_trusted_ca={cert}",
            "--set", "stream_large_bodies=64k", "--set", "store_streamed_bodies=false",
            "--set", f"confdir={root / 'conf'}", "-s", harness], root / "engine.log", stdin=subprocess.PIPE)
        proxy.stdin.write(spool_key)
        proxy.stdin.close()
        app = App(listener.accept()[0])
        ready = app.wait(lambda event: event["type"] == "ready", timeout=20)
        assert ready.get("spool") == 2, ready
        ca = root / "conf" / "mitmproxy-ca-cert.pem"

        def client():
            return http_client(port, ca if scheme == "https" else None, timeout=20)

        sequence = iter(range(1_000_000))

        def get(name, **headers):
            path = f"/{name}?marker={marker}-{name}-{next(sequence)}"
            connection = client()
            try:
                connection.request("GET", path, headers=headers)
                return connection.getresponse().read(), path
            finally:
                connection.close()

        def spooled(flow_id, side, record):
            path = spool / f"{flow_id}.{side}"
            data = reader.read(path, spool_key)
            assert record["diskBytes"] == disk_size(record["bytes"]) == path.stat().st_size, record
            return data

        def check_complete(name, expected, encoding=None):
            data, path = get(name)
            assert data == expected, f"{scheme} {name}: the client received altered bytes"
            flow_id = app.flow(path)
            record = app.stored(flow_id, "response")
            if record.get("reason") == "streamUnavailable":
                raise AssertionError(PIN_MESSAGE + f" Record: {record}")
            assert record["complete"] and record["bytes"] == len(expected), (name, record)
            assert record.get("encoding") == encoding, (name, record)
            assert sha(spooled(flow_id, "response", record)) == sha(expected), f"{scheme} {name}: spool differs"
            return flow_id

        if scheme == "http":
            fixture = bytes.fromhex("50415243454c00ff0d0a66696c650d0a")
            for name, upload_size in (
                ("buffered", 16), ("streamed", 81938), ("retention-cap", 204816), ("malformed", 0),
            ):
                path = f"/parcel-multipart-review-{name}"
                options = ["--form-string", "label=Parcel", "--form", "upload=@-;filename=parcel.bin;type=application/octet-stream"]
                sent = fixture + b"x" * max(0, upload_size - len(fixture))
                if name == "malformed":
                    options = ["--header", "Content-Type: multipart/form-data; boundary=Parcel", "--data-binary", "@-"]
                    sent = b'--Parcel\r\nContent-Disposition: form-data; name="label"\r\n\r\nOpen'
                # Curl chooses the boundary and can change the MIME envelope across versions. The origin
                # supplies the expected wire length, and the fixture supplies the exact part bytes.
                result = subprocess.run(["curl", "-q", "--noproxy", "*", "--max-time", "15", "--fail", "--silent", "--show-error",
                                         *options, f"http://127.0.0.1:{port}{path}"],
                                        input=sent, capture_output=True, check=True)
                content_type, wire = received.pop((path, "multipart"))
                assert result.stdout.decode() == sha(wire), path
                flow_id = app.flow(path)
                record = app.stored(flow_id, "request")
                retained = spooled(flow_id, "request", record)
                if name == "retention-cap":
                    assert (record["complete"], record["reason"], record["bytes"]) == (False, "bodyLimit", 163751), record
                    assert retained == wire[:163751], path
                else:
                    assert record["complete"] and record["bytes"] == len(wire) and retained == wire, record
                mime = BytesParser(policy=policy.default).parsebytes(
                    b"Content-Type: " + content_type.encode("ascii") + b"\r\n\r\n" + wire)
                if name == "malformed":
                    assert wire == sent and len(wire) == 62, path
                    assert any(isinstance(error, CloseBoundaryNotFoundDefect) for error in mime.defects), mime.defects
                else:
                    label, upload = list(mime.iter_parts())
                    assert label.get_param("name", header="content-disposition") == "label", path
                    assert label.get_payload(decode=True) == b"Parcel" and label["Content-Type"] is None, path
                    assert label.get_filename() is None, path
                    assert upload.get_param("name", header="content-disposition") == "upload", path
                    assert upload.get_filename() == "parcel.bin" and upload["Content-Type"] == "application/octet-stream", path
                    assert upload.get_payload(decode=True) == sent and not mime.defects, path
                print(f"{path[1:]}: origin {len(wire)} B, verified spool {len(retained)} B")

        small = check_complete("small", b'{"ok":true}')
        # At rest the file is ciphertext: no cleartext, and another key cannot read it.
        assert b'"ok"' not in (spool / f"{small}.response").read_bytes()
        try:
            reader.read(spool / f"{small}.response", secrets.token_bytes(32))
            raise AssertionError("a body file opened with the wrong key")
        except SpoolError as error:
            assert str(error) == "corrupt", error
        check_complete("length", bodies.random[3 * MiB])
        chunked = check_complete("chunked", bodies.random[3 * MiB])
        probe = app.wait(lambda event: event["type"] == "probe" and event["flowID"] == chunked)
        if not (probe["spooled"] == "SpooledStream" and probe["assigned"] and probe["streamed"]):
            raise AssertionError(PIN_MESSAGE + f" Probe: {probe}")
        check_complete("gzip", bodies.gzip, "gzip")
        check_complete("br", bodies.random[200 * 1024], "br")
        check_complete("zstd", bodies.random[200 * 1024], "zstd")

        # A streamed body is previewed from its first chunks while the origin still holds the rest: one
        # with a length, and one of unknown length (chunked) after it switches to streaming. The
        # preview is at most 64 KiB and never makes the body eligible for replay.
        for name in ("hold-length", "hold-chunked"):
            path = f"/{name}?marker={marker}-{name}"
            holds[path] = threading.Event()
            result = {}

            def fetch(path=path, result=result):
                connection = client()
                try:
                    connection.request("GET", path)
                    result["data"] = connection.getresponse().read()
                finally:
                    connection.close()

            fetcher = threading.Thread(target=fetch, daemon=True)
            fetcher.start()
            try:
                flow_id = app.flow(path)
                early = app.wait(lambda event: event["type"] == "preview" and event["flowID"] == flow_id)
                with app.condition:
                    ended = [event for event in app.events if event.get("flowID") == flow_id
                             and event["type"] in ("response", "error")]
                assert not ended, f"{scheme} {name}: no preview before the response ended"
                body = early["response"]["body"]
                assert body["kind"] == "text" and body["truncated"] and body.get("replayUTF8") is not True, body
                assert 0 < len(body["text"].encode()) <= 64 * 1024, len(body["text"])
                assert bodies.held.decode().startswith(body["text"]), f"{scheme} {name}: preview differs"
            finally:
                holds[path].set()
            fetcher.join(20)
            assert result.get("data") == bodies.held, f"{scheme} {name}: the client received altered bytes"
            final = app.wait(lambda event: event["type"] == "response" and event["flowID"] == flow_id)
            assert final["response"]["body"].get("replayUTF8") is not True, final["response"]["body"]
            with app.condition:
                assert app.events.index(early) < app.events.index(final)
            record = app.stored(flow_id, "response")
            assert record["complete"] and spooled(flow_id, "response", record) == bodies.held, record

        # A target exits right after a streamed response, before its response hook has run: the app asks
        # the engine to deliver what it has. The early preview, the response and its stored body all arrive
        # before the flush answer, and the row keeps the complete body.
        data, path = get("exit-held")
        assert data == bodies.held, f"{scheme} exit-held: the client received altered bytes"
        flow_id = app.flow(path)
        with app.condition:
            assert not [event for event in app.events if event.get("flowID") == flow_id and event["type"] == "response"], \
                f"{scheme} exit-held: the response hook ran before the flush, so the flush's wait went untested"
        ident = f"exit-{marker}"
        asked = time.monotonic()
        app.connection.sendall(json.dumps({"v": 1, "id": ident, "type": "flush"}).encode() + b"\n")
        answer = app.wait(lambda event: event["type"] == "answer" and event.get("id") == ident, timeout=5)
        elapsed = time.monotonic() - asked
        with app.condition:
            before = app.events[:app.events.index(answer)]
        assert answer["ok"] and elapsed < 2, (answer, elapsed)
        kinds = [event["type"] for event in before if event.get("flowID") == flow_id]
        assert "preview" in kinds and kinds.index("preview") < kinds.index("response"), kinds
        records = [body for event in before if event["type"] == "stored" for body in event["bodies"]
                   if body["flowID"] == flow_id and body["side"] == "response"]
        assert len(records) == 1 and records[0]["complete"], records
        assert spooled(flow_id, "response", records[0]) == bodies.held, f"{scheme} exit-held: spool differs"

        # Over the per-body cap: the client still gets every byte, the spool keeps the prefix.
        data, path = get("over-cap")
        assert data == bodies.random[6 * MiB]
        record = app.stored(app.flow(path), "response")
        # The cap counts the file on disk, so slightly less plaintext fits.
        kept = plaintext_limit(BODY_CAP)
        assert (record["bytes"], record["complete"], record["reason"]) == (kept, False, "bodyLimit"), record
        assert record["diskBytes"] <= BODY_CAP, record
        assert spooled(app.flow(path), "response", record) == bodies.random[6 * MiB][:kept]

        # Uploads with a length and chunked, checked at the origin and in the spool. Past 64 KiB the engine
        # forwards both while they arrive, the chunked one only once 64 KiB has arrived, and their completion
        # events say so; a small upload is buffered and its completion event does not.
        upload = bodies.random[2 * MiB]
        for framing, sent in (("length", upload), ("chunked", upload), ("small", b"label=Parcel")):
            path = f"/upload-{framing}?marker={marker}-upload-{framing}"
            connection = client()
            try:
                if framing != "chunked":
                    connection.request("POST", path, body=sent)
                else:
                    connection.putrequest("POST", path)
                    connection.putheader("Transfer-Encoding", "chunked")
                    connection.endheaders()
                    for start in range(0, len(sent), 40_000):
                        part = sent[start:start + 40_000]
                        connection.send(b"%x\r\n" % len(part) + part + b"\r\n")
                    connection.send(b"0\r\n\r\n")
                assert connection.getresponse().read() == sha(sent).encode(), f"{scheme} upload {framing} altered"
            finally:
                connection.close()
            flow_id = app.flow(path)
            completed = app.wait(lambda event: event["type"] == "request" and event["flowID"] == flow_id
                                 and "body" in (event.get("request") or {}))
            streamed = completed.get("requestStreamed")
            assert streamed is (None if framing == "small" else True), f"{scheme} upload {framing}: requestStreamed={streamed}"
            record = app.stored(flow_id, "request")
            assert record["complete"] and record["bytes"] == len(sent), record
            assert spooled(flow_id, "request", record) == sent

        if scheme == "https":
            # HTTP/2 from the client: a response without a length, and uploads with and without one.
            def curl(*args):
                return subprocess.run(["curl", "-sS", "--http2", "--cacert", str(ca), "--max-time", "20", *args],
                                      check=True, capture_output=True).stdout

            path = f"/chunked?marker={marker}-h2-download"
            version = curl("-o", str(root / "h2.bin"), "-w", "%{http_version}", f"https://127.0.0.1:{h2_port}{path}")
            assert version == b"2", version
            assert (root / "h2.bin").read_bytes() == bodies.random[3 * MiB]
            flow_id = app.flow(path)
            record = app.stored(flow_id, "response")
            assert record["complete"] and spooled(flow_id, "response", record) == bodies.random[3 * MiB], PIN_MESSAGE
            (root / "upload.bin").write_bytes(upload)
            for mode, args in (("length", ["--data-binary", f"@{root / 'upload.bin'}"]),
                               ("unknown", ["-T", "-"])):
                path = f"/h2-upload-{mode}?marker={marker}-h2-upload-{mode}"
                command = ["curl", "-sS", "--http2", "--cacert", str(ca), "--max-time", "20", *args,
                           f"https://127.0.0.1:{h2_port}{path}"]
                with (root / "upload.bin").open("rb") as source:
                    echoed = subprocess.run(command, stdin=source, check=True, capture_output=True).stdout
                assert echoed == sha(upload).encode(), (mode, echoed)
                flow_id = app.flow(path)
                record = app.stored(flow_id, "request")
                assert record["complete"] and spooled(flow_id, "request", record) == upload, (mode, record)

        # A client that leaves mid-download: the prefix that arrived is kept and marked interrupted.
        path = f"/drip?marker={marker}-drip"
        connection = client()
        connection.request("GET", path)
        # Connection: close transfers socket ownership to the response in http.client.
        downstream = connection.sock
        reply = connection.getresponse()
        assert len(reply.read(200 * 1024)) == 200 * 1024
        downstream.shutdown(socket.SHUT_RDWR)
        reply.close()
        connection.close()
        flow_id = app.flow(path)
        record = app.stored(flow_id, "response", timeout=15)
        assert (record["complete"], record["reason"]) == (False, "interrupted"), record
        kept = spooled(flow_id, "response", record)
        assert len(kept) == record["bytes"] and bodies.random[3 * MiB].startswith(kept), record

        # A slow download outlasts several polls for ended flows and is still kept complete.
        check_complete("slow", bodies.random[2 * MiB][:MiB])

        # The origin refuses an upload early and the client then closes. The pinned layer runs no
        # request or error hook, so the engine must notice the flow ending and close the body.
        path = f"/early?marker={marker}-early-h1"
        sent = 96 * 1024
        # Over HTTPS, a TLS origin's quick close reaches mitmproxy as a server error, which does run
        # the error hook. The plain upstream mode keeps client TLS and delivers the early 413.
        connection = http_client(h2_port, ca, timeout=20) if scheme == "https" else client()
        try:
            connection.putrequest("POST", path)
            connection.putheader("Content-Length", str(2 * MiB))
            connection.endheaders()
            connection.send(bodies.random[2 * MiB][:sent])
            assert connection.getresponse().status == 413
            # The origin asked to close; http.client may already have closed the socket.
            if connection.sock is not None:
                connection.sock.shutdown(socket.SHUT_RDWR)
        finally:
            connection.close()
        flow_id = app.flow(path)
        response = app.wait(lambda event: event["type"] == "response" and event["flowID"] == flow_id)
        assert response["status"] == 413 and "requestEnd" not in response["timing"], response
        record = app.stored(flow_id, "request", timeout=5)
        assert (record["complete"], record["reason"]) == (False, "interrupted"), record
        assert 64 * 1024 < record["bytes"] <= sent, record
        assert spooled(flow_id, "request", record) == bodies.random[2 * MiB][:record["bytes"]]

        if scheme == "https":
            # The same over HTTP/2, where the client resets the stream and keeps the connection.
            path = f"/early?marker={marker}-early-h2"
            h2 = H2(h2_port, str(ca))
            stream = 1
            h2.streams[stream] = dict(headers=False, data=bytearray(), ended=False, reset=None)
            fields = [(b":method", b"POST"), (b":scheme", b"https"), (b":path", path.encode()),
                      (b":authority", f"127.0.0.1:{h2_port}".encode()), (b"content-length", str(2 * MiB).encode())]
            h2.sock.sendall(h2.frame(0x1, 0x4, stream, h2.hpack(fields)) + h2.frame(0x0, 0x0, stream, b"h" * 16384)
                            + h2.frame(0x0, 0x0, stream, b"h" * 16384) + h2.frame(0x0, 0x0, stream, b"h" * 16384)
                            + h2.frame(0x0, 0x0, stream, b"h" * 16384) + h2.frame(0x0, 0x0, stream, b"h" * 16384))
            h2.pump(lambda: h2.streams[stream]["ended"])
            h2.reset(stream)
            flow_id = app.flow(path)
            response = app.wait(lambda event: event["type"] == "response" and event["flowID"] == flow_id)
            assert response["status"] == 413 and "requestEnd" not in response["timing"], response
            record = app.stored(flow_id, "request", timeout=5)
            assert (record["complete"], record["reason"]) == (False, "interrupted"), record
            h2.sock.close()

        # Nothing is left open in the engine once every client has finished.
        time.sleep(1.5)
        get("open-bodies")
        state = app.wait(lambda event: event["type"] == "open-bodies")
        app.events.remove(state)
        assert (state["bodies"], state["files"], state["descriptors"], state["followed"]) == (0, 0, 0, 0), state

        # The session ceiling: new bodies are not kept while the spool is full, and traffic is unaffected.
        usage = sum(entry.stat().st_size for entry in spool.iterdir())
        data, path = get("length", **{"x-test-ceiling": str(usage + MiB)})
        assert data == bodies.random[3 * MiB]
        record = app.stored(app.flow(path), "response")
        assert (record["complete"], record["reason"]) == (False, "sessionLimit") and record["bytes"] <= MiB, record
        # The app evicts bodies. A rescan sees the room and the next body is kept again.
        for entry in spool.iterdir():
            entry.unlink()
        time.sleep(0.6)
        check_complete("length", bodies.random[3 * MiB])
        get("small", **{"x-test-ceiling": str(512 * MiB)})

        # The free space floor.
        data, path = get("length", **{"x-test-free": "0"})
        assert data == bodies.random[3 * MiB]
        record = app.stored(app.flow(path), "response")
        assert (record["bytes"], record["reason"]) == (0, "diskLow"), record
        app.wait(lambda event: event["type"] == "diagnostic" and event.get("category") == "spoolDiskLow")
        get("small", **{"x-test-free": str(1 << 50)})
        check_complete("chunked", bodies.random[3 * MiB])

        modes = {stat_mode for stat_mode in (oct(entry.stat().st_mode & 0o777) for entry in spool.iterdir())}
        assert modes == {"0o600"}, modes
        print(f"PASS {scheme} marker={marker}: Content-Length, chunked{' and HTTP/2' if scheme == 'https' else ''} bodies "
              "kept byte for byte in both directions, encrypted at rest; gzip, br and zstd kept as wire bytes; streams held open "
              "previewed (at most 64 KiB, not replayable) before they ended, with and without a length; a streamed "
              "response, its preview and its stored body delivered before the flush a target's exit asks for; 6 MiB over a 4 MiB cap "
              "delivered whole with its prefix kept; client abort kept as interrupted; a slow download kept whole; "
              "uploads over 64 KiB, with a length and chunked, marked requestStreamed on completion and a small one not; "
              "uploads refused early and then closed or reset kept as interrupted, with nothing left open; "
              "ceiling and floor refused new bodies without affecting traffic, and a rescan recovered")


def run(engine, scheme):
    with contextlib.ExitStack() as resources:
        root = fixture_root(resources, "mitten-bodies-")
        with log_tail(root / "engine.log", f"engine log tail ({scheme})"):
            exercise(engine, scheme, root)
        assert_clean_log(root / "engine.log")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("engine", type=Path)
    executable = parser.parse_args().engine.resolve()
    for protocol in ("http", "https"):
        run(executable, protocol)
