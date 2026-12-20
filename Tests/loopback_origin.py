"""Drive the addon's loopback fallback through the pinned engine against single-family origins.

Run with the branch-built mitmdump path. Local capture needs the Network Extension, so this
mounts LoopbackFallback (allowed in reverse mode here) in reverse-proxy modes whose fixed
upstream is a loopback address. Reverse mode dials the way local capture does: eagerly before
the client's request, or lazily with connection reuse when connection_strategy is lazy, and the
flow keeps the address it was given. The local-mode limit is covered by Tests/test_loopback.py;
native capture acceptance runs in the guest.

The same harness records the request events the bridge builds from those flows, and a reverse
mode that hosts the whole bridge with a spool checks how a capture ends when its target exits.
"""
import argparse
import contextlib
import http.client
import http.server
import json
import os
import secrets
import socket
import ssl
import time

from spool_reader import SpoolReader
from origin_helpers import (DEFAULT_LIMITS, ENGINE_HOOKS, LISTENER_PORTS_HOOK, EventReader, assert_clean_log, event_listener,
                            fixture_root, lease_port, log_tail, poll_until, self_signed, serve as start_server, server_context,
                            spawn_engine, wait_for)


def handler(close_after_reply=False):
    class Origin(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def setup(self):
            super().setup()
            self.server.accepted += 1

        def do_GET(self):
            if self.path.startswith("/slow"):
                # Still working when the client goes away. Nobody reads the late reply.
                time.sleep(4)
                self.close_connection = True
                with contextlib.suppress(OSError):
                    self.reply()
                return
            self.reply()
            # Close the upstream connection without telling the client to close its own.
            self.close_connection = close_after_reply

        def do_POST(self):
            # An upload the origin answers early, after part of its body, or once it has all of it.
            early = self.path.startswith("/upload-early")
            self.rfile.read(len(UPLOAD) if early else int(self.headers["Content-Length"]))
            self.send_response(413 if early else 200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", str(len(STREAMED)))
            if early:
                self.send_header("Connection", "close")
                self.close_connection = True
            self.end_headers()
            self.wfile.write(STREAMED)

        def reply(self):
            local = self.connection.getsockname()
            raw = json.dumps({"family": "v6" if ":" in local[0] else "v4", "path": self.path}).encode()
            kind = "application/json"
            if self.path.startswith("/gated"):
                raw, kind = STREAMED, "application/octet-stream"
            self.send_response(200)
            self.send_header("Content-Type", kind)
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def log_message(self, *_):
            pass

    return Origin


class V4(http.server.ThreadingHTTPServer):
    daemon_threads = True
    accepted = 0


class V6(V4):
    address_family = socket.AF_INET6

    def server_bind(self):
        self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
        super().server_bind()


def serve(resources, families, tls=None, port=None, close_after_reply=False):
    port = lease_port(resources) if port is None else port
    servers = []
    for family in families:
        server_type, host = (V4, "127.0.0.1") if family == "v4" else (V6, "::1")
        server = server_type((host, port), handler(close_after_reply))
        if tls:
            server.socket = tls.wrap_socket(server.socket, server_side=True)
        servers.append(start_server(resources, server))
    return port, servers


def certificate(root, name, san):
    cert, key = self_signed(root, name, san)
    return cert, server_context(cert, key)


def downstream(port, tls):
    """A client connection to the proxy. HTTPS sends no SNI, so the engine verifies the upstream
    against the flow's own address, as it does for a local-capture client that sends none."""
    if not tls:
        return http.client.HTTPConnection("127.0.0.1", port, timeout=4)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    context.check_hostname = False
    context.verify_mode = ssl.CERT_NONE
    connection = http.client.HTTPSConnection("127.0.0.1", port, timeout=4, context=context)
    connection.sock = context.wrap_socket(socket.create_connection(("127.0.0.1", port), timeout=4), server_hostname=None)
    return connection


def get(connection, marker):
    connection.request("GET", f"/loopback?marker={marker}")
    response = connection.getresponse()
    return response.status, response.read()


def raw_request(port, request):
    started = time.monotonic()
    with socket.create_connection(("127.0.0.1", port), timeout=4) as sock:
        try:
            sock.sendall(request)
        except OSError:
            pass
        chunks = []
        while True:
            try:
                chunk = sock.recv(65536)
            except ConnectionResetError:
                break
            if not chunk:
                break
            chunks.append(chunk)
    return b"".join(chunks), time.monotonic() - started


class Engine:
    """The pinned engine with LoopbackFallback, one reverse mode per named upstream on a port it picks."""

    def __init__(self, resources, root, engine, upstreams, options, label):
        self.ready = root / f"{label}.ready"
        self.events = root / f"{label}.events"
        self.closed = root / f"{label}.closed"
        self.errors = root / f"{label}.errors"
        self.log_path = root / f"{label}.log"
        harness = root / f"{label}-hooks.py"
        harness.write_text(
            "import json, runpy\nfrom pathlib import Path\nfrom types import SimpleNamespace\n"
            + LISTENER_PORTS_HOOK +
            "addon, bridge = engine_hooks['make_bridge']()\n"
            "fallback = addon['LoopbackFallback'](modes=('reverse',))\n"
            "class Intercepted:\n"
            "    # A reverse proxy intercepts nothing: its fixed upstream plays the intercepted destination.\n"
            "    def __init__(self, client):\n        self.client = client\n"
            "    def __getattr__(self, name):\n        return getattr(self.client, name)\n"
            "    @property\n    def sockname(self):\n        return self.client.proxy_mode.address\n"
            "def load(loader):\n    assert fallback.install(), 'LoopbackFallback could not wrap the pinned engine'\n"
            "def server_connect(data):\n"
            "    fallback.server_connect(SimpleNamespace(client=Intercepted(data.client), server=data.server))\n"
            "done = fallback.done\n"
            "# The bridge builds request events from the flow; record the ones it would send.\n"
            "def record(kind, **fields):\n"
            f"    with open({str(self.events)!r}, 'a') as log:\n"
            "        print(json.dumps(dict(fields, type=kind)), file=log, flush=True)\n"
            "bridge.send = record\n"
            "def server_connect_error(data):\n"
            "    fallback.server_connect_error(data)\n"
            f"    with open({str(self.errors)!r}, 'a') as log:\n"
            "        print(json.dumps([list(data.server.address), data.server.error]), file=log, flush=True)\n"
            "def request(flow):\n"
            "    if flow.request.path.startswith('/proxied'):\n"
            "        # Route this flow through an upstream proxy at the very address it was sent to.\n"
            "        flow.server_conn.via = ('http', tuple(flow.server_conn.address))\n"
            "def server_disconnected(data):\n"
            f"    with open({str(self.closed)!r}, 'a') as log:\n"
            "        print(json.dumps(list(data.server.address)), file=log, flush=True)\n"
            "response = bridge.response\n"
            "def running():\n"
            f"    ready = Path({str(self.ready)!r})\n"
            "    pending = ready.with_suffix('.ports')\n"
            "    pending.write_text(json.dumps(listener_ports()))\n"
            "    pending.replace(ready)\n")
        modes = {name: f"reverse:{upstream}@127.0.0.1:{lease_port(resources)}" for name, upstream in upstreams.items()}
        arguments = [engine, "--set", f"confdir={root / 'conf'}", "-s", str(harness)] + options
        for mode in modes.values():
            arguments += ["--mode", mode]
        self.process = spawn_engine(resources, arguments, self.log_path)
        with log_tail(self.log_path, f"Engine {label} did not start. Log tail", size=3000):
            wait_for(lambda: self.ready.exists() and self.ready.read_text(), self.process, attempts=200)
        listening = json.loads(self.ready.read_text())
        self.port = {name: listening[mode] for name, mode in modes.items()}

    def sent(self, kind):
        """The events the bridge sent for these flows, as the app receives them."""
        lines = self.events.read_text().splitlines() if self.events.exists() else []
        return [event for event in map(json.loads, lines) if event["type"] == kind]

    def headerless(self, port, reply):
        """A request without Host to an IPv6 origin: the event carries the bracketed URL, and the request
        still reaches the origin, which listens on IPv4 only."""
        assert reply.split(b"\r\n", 1)[0].endswith(b" 200 OK"), reply[:300]
        answer = json.loads(reply.split(b"\r\n\r\n", 1)[1])
        assert answer == {"family": "v4", "path": "/headerless"}, answer
        expected = f"http://[::1]:{port}/headerless"
        urls = [event["url"] for event in self.sent("response") if event["url"].endswith("/headerless")]
        assert urls == [expected], urls
        return expected

    def connect_errors(self):
        return [(tuple(address), error) for address, error in
                (json.loads(line) for line in self.errors.read_text().splitlines())] if self.errors.exists() else []

    def disconnects(self):
        return [tuple(json.loads(line)) for line in self.closed.read_text().splitlines()] if self.closed.exists() else []

    def tail(self):
        return self.log_path.read_text()[-3000:] if self.log_path.exists() else ""


def flow_for(events, marker):
    return next(event["flowID"] for event in events if event["type"] == "request" and marker in event.get("url", ""))


STREAMED = bytes(range(256)) * 512  # 128 KiB, past stream_large_bodies: the engine streams it
UPLOAD = bytes(range(255, -1, -1)) * 384  # 96 KiB, also streamed


def read_reply(sock):
    """Status and body of one HTTP/1.1 response with a Content-Length, read from a raw socket."""
    data = b""
    while b"\r\n\r\n" not in data:
        chunk = sock.recv(65536)
        assert chunk, data[:300]
        data += chunk
    head, body = data.split(b"\r\n\r\n", 1)
    lines = head.decode("latin-1").split("\r\n")
    length = next(int(line.split(":", 1)[1]) for line in lines[1:] if line.lower().startswith("content-length:"))
    while len(body) < length:
        chunk = sock.recv(65536)
        assert chunk, len(body)
        body += chunk
    return int(lines[0].split()[1]), body


def exit_flush(engine, root, resources):
    """Target exit with the real engine and its encrypted spool. The target gets a buffered response, then
    a streamed one whose response hook runs only after the client has all of it and has gone, while a
    slow request is cut off. The app then asks the engine to deliver what it has before it ends."""
    origin = serve(resources, ["v4"])[0]
    # A short path: a Unix socket's path is limited to 104 bytes.
    events_path = fixture_root(resources, "mitten-exit-") / "events"
    spool, key = root / "exit-spool", os.urandom(32)
    listener = event_listener(resources, events_path, timeout=15)
    harness = root / "exit-hooks.py"
    harness.write_text(
        "import asyncio, os, runpy, threading\nfrom mitmproxy import ctx\n" + ENGINE_HOOKS +
        f"module, bridge = engine_hooks['make_bridge']('exit', {str(root / 'exit')!r})\n"
        "# Hold coalesced records far longer than this test runs, so the last bodies' records are\n"
        "# certainly still queued in the engine when the target exits.\n"
        "module['Bridge'].schedule_stored.__globals__['STORED_INTERVAL'] = 60\n"
        "globals().update(engine_hooks['hooks'](bridge, 'requestheaders', 'request', 'responseheaders', 'error',\n"
        "                                       'client_disconnected', 'done'))\n"
        "async def response(flow):\n"
        "    if flow.request.path.startswith(('/gated', '/upload')):\n"
        "        # The client has the whole streamed body before this hook runs. Hold it past the client's exit.\n"
        "        await asyncio.sleep(0.5)\n"
        "    bridge.response(flow)\n"
        "def running():\n"
        f"    engine_hooks['serve_events'](bridge, {str(events_path)!r})\n"
        f"    os.mkdir({str(spool)!r}, 0o700)\n"
        f"    bridge.open_spool({str(spool)!r}, {DEFAULT_LIMITS!r}, bytes.fromhex({key.hex()!r}))\n"
        "    assert bridge.spool is not None\n"
        "    threading.Thread(target=bridge.watch_parent, daemon=True).start()\n"
        "    # The engine chose its own port, so nothing else can take it first.\n"
        "    server = next(iter(ctx.master.addons.get('proxyserver').servers))\n"
        "    bridge.send('ready', spool=2, listen=server.listen_addrs[0][1])\n")
    process = spawn_engine(resources, [
        engine, "--mode", f"reverse:http://127.0.0.1:{origin}@127.0.0.1:0", "--set", "stream_large_bodies=64k",
        "--set", f"confdir={root / 'conf'}", "-s", harness], root / "exit-engine.log")
    with log_tail(root / "exit-engine.log", "Exit engine log tail", size=3000):
        exercise_exit(engine, process, listener, spool, key)
    assert_clean_log(root / "exit-engine.log")


def exercise_exit(engine, process, listener, spool, key):
    connection = listener.accept()[0]
    app = EventReader(connection)
    port = app.wait(lambda event: event["type"] == "ready", timeout=15)["listen"]

    # The target starts a slow request, gets a buffered and then a streamed response, sends a whole
    # upload and part of another that the origin answers early, reads every reply, and exits.
    cut_marker, last_marker, streamed_marker = secrets.token_hex(6), secrets.token_hex(6), secrets.token_hex(6)
    upload_marker, early_marker = secrets.token_hex(6), secrets.token_hex(6)
    cut = socket.create_connection(("127.0.0.1", port), timeout=4)
    cut.sendall(f"GET /slow?marker={cut_marker} HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n".encode())
    app.wait(lambda event: event["type"] == "request" and cut_marker in event.get("url", ""), timeout=6)
    with contextlib.closing(http.client.HTTPConnection("127.0.0.1", port, timeout=4)) as client:
        status, body = get(client, last_marker)
    # Each exchange whose hook is held has a connection of its own: a held hook holds its connection.
    with contextlib.closing(http.client.HTTPConnection("127.0.0.1", port, timeout=4)) as client:
        client.request("GET", f"/gated?marker={streamed_marker}")
        reply = client.getresponse()
        streamed = reply.read()
    with contextlib.closing(http.client.HTTPConnection("127.0.0.1", port, timeout=4)) as client:
        client.request("POST", f"/upload?marker={upload_marker}", body=UPLOAD)
        uploaded = client.getresponse()
        uploaded_reply = uploaded.read()
    with contextlib.closing(socket.create_connection(("127.0.0.1", port), timeout=4)) as early:
        early.sendall(f"POST /upload-early?marker={early_marker} HTTP/1.1\r\nHost: 127.0.0.1\r\n"
                      f"Content-Length: {2 * 1024 * 1024}\r\n\r\n".encode() + UPLOAD)
        early_status, early_reply = read_reply(early)
    cut.close()
    assert status == 200, (status, body[:300])
    assert reply.status == 200 and streamed == STREAMED, (reply.status, len(streamed))
    assert uploaded.status == 200 and uploaded_reply == STREAMED, (uploaded.status, len(uploaded_reply))
    assert early_status == 413 and early_reply == STREAMED, (early_status, len(early_reply))
    events = app.seen()
    last, gated, cut_flow, upload, early_flow = (flow_for(events, marker) for marker in
                                                 (last_marker, streamed_marker, cut_marker, upload_marker, early_marker))
    assert not [event for event in events if event["type"] == "stored"], ("A record arrived before the exit", events)
    assert not [event for event in events if event["type"] == "response" and event["flowID"] in (gated, upload, early_flow)], \
        "A streamed response's hook ran before the client left"

    # The app asks the engine to deliver what it has before it ends the capture.
    asked = time.monotonic()
    connection.sendall(b'{"v":1,"id":"exit","type":"flush"}\n')
    answer = app.wait(lambda event: event["type"] == "answer" and event["id"] == "exit", timeout=4)
    elapsed = time.monotonic() - asked
    events = app.seen()
    before = events[:events.index(answer)]
    assert answer["ok"], answer
    assert elapsed < 1.0, f"The flush took {elapsed:.2f} s"
    with SpoolReader(engine) as reader:
        def kept_once(flow, side, expected, complete=True):
            # Every record for the body, before or after the answer: one, before the answer, as expected.
            records = [(event in before, record) for event in app.seen() if event["type"] == "stored"
                       for record in event["bodies"] if record["flowID"] == flow and record["side"] == side]
            assert len(records) == 1 and records[0][0], (side, records)
            record = records[0][1]
            assert record["complete"] == complete and record["bytes"] == len(expected), record
            assert complete or record["reason"] == "interrupted", record
            kept = spool / f"{flow}.{side}"
            assert kept.stat().st_size == record["diskBytes"], (kept.stat().st_size, record)
            assert reader.read(kept, key) == expected, f"The kept {side} body of {flow} differs from what passed"

        for flow, status_code, expected in ((last, 200, body), (gated, 200, STREAMED), (upload, 200, STREAMED),
                                            (early_flow, 413, STREAMED)):
            responses = [event for event in before if event["type"] == "response" and event["flowID"] == flow]
            assert len(responses) == 1 and responses[0]["status"] == status_code, responses
            kept_once(flow, "response", expected)
        # A whole upload keeps its complete record and gets no interrupted one; the one the exit cut
        # short keeps the prefix that passed, recorded interrupted, before the same answer.
        kept_once(upload, "request", UPLOAD)
        kept_once(early_flow, "request", UPLOAD, complete=False)
    preview = [event for event in before if event["type"] == "response" and event["flowID"] == last][0]["response"]["body"]
    assert preview["text"] == body.decode(), preview
    print(f"PASS target exit: a buffered response (marker={last_marker}) and a streamed one whose hook ran after the "
          f"client had gone (marker={streamed_marker}) kept 200 and their bodies, {len(body)} and {len(STREAMED)} bytes "
          f"read back whole; every record arrived before the flush answer after {elapsed * 1000:.0f} ms", flush=True)
    print(f"PASS target exit with uploads: a whole {len(UPLOAD)}-byte upload (marker={upload_marker}) kept one complete "
          f"record; one answered early with a streamed 413 (marker={early_marker}) kept its {len(UPLOAD)}-byte prefix "
          f"recorded interrupted and its complete response, all before the same answer", flush=True)

    # The cut-off request never got a response: the engine reports the client's disconnection instead.
    failed = app.wait(lambda event: event["type"] == "error" and event["flowID"] == cut_flow, timeout=4)
    assert not [event for event in app.seen() if event["type"] == "response" and event["flowID"] == cut_flow]
    when = "before" if failed in before else "after"
    print(f"PASS cut off at exit (marker={cut_marker}): no response, the engine reported {failed['reason']!r} "
          f"{when} the flush answer", flush=True)

    # The app closes its end; the engine stops within its bounded grace.
    closed = time.monotonic()
    connection.shutdown(socket.SHUT_RDWR)
    connection.close()
    process.wait(5)
    stopped = time.monotonic() - closed
    assert stopped < 3, stopped
    print(f"PASS teardown after the exit: the engine stopped {stopped * 1000:.0f} ms after the app closed its socket", flush=True)


def spec(scheme, host, port):
    return f"{scheme}://[{host}]:{port}" if ":" in host else f"{scheme}://{host}:{port}"


def run(engine):
    with contextlib.ExitStack() as resources:
        root = fixture_root(resources, "mitten-loopback-")
        both_cert, both_tls = certificate(root, "both", "DNS:localhost,IP:127.0.0.1,IP:::1")
        v6_cert, v6_tls = certificate(root, "v6-identity", "IP:::1")
        v4_cert, v4_tls = certificate(root, "v4-identity", "IP:127.0.0.1")
        trust = root / "trust.pem"
        trust.write_text("".join(path.read_text() for path in (both_cert, v6_cert, v4_cert)))
        current = None
        try:
            # Eager: the engine dials before reading the client's request, as local capture does.
            cases = {
                "v4-only http": (False, "::1", serve(resources, ["v4"])[0], "v4"),
                "v4-only https": (True, "::1", serve(resources, ["v4"], both_tls)[0], "v4"),
                "v6-only http": (False, "127.0.0.1", serve(resources, ["v6"])[0], "v6"),
                "v6-only https": (True, "127.0.0.1", serve(resources, ["v6"], both_tls)[0], "v6"),
                "dual-stack http": (False, "::1", serve(resources, ["v4", "v6"])[0], "v6"),
                "dual-stack https": (True, "127.0.0.1", serve(resources, ["v4", "v6"], both_tls)[0], "v4"),
            }
            identity_ok = serve(resources, ["v4"], v6_tls)[0]
            identity_wrong = serve(resources, ["v4"], v4_tls)[0]
            reconnect = serve(resources, ["v4"], close_after_reply=True)[0]
            headerless = serve(resources, ["v4"])[0]
            closed = lease_port(resources)
            upstreams = {name: spec("https" if tls else "http", host, port) for name, (tls, host, port, _) in cases.items()}
            upstreams.update({"identity ok": f"https://[::1]:{identity_ok}", "identity wrong": f"https://[::1]:{identity_wrong}",
                              "reconnect": f"http://[::1]:{reconnect}", "closed": f"http://[::1]:{closed}",
                              "headerless": f"http://[::1]:{headerless}"})
            current = Engine(resources, root, engine, upstreams,
                             ["--set", f"ssl_verify_upstream_trusted_ca={trust}", "--set", "keep_host_header=true"], "eager")
            listen = current.port

            for name, (tls, host, port, expected) in cases.items():
                marker = secrets.token_hex(6)
                with contextlib.closing(downstream(listen[name], tls)) as connection:
                    status, body = get(connection, marker)
                assert status == 200, (name, status, body[:300])
                assert json.loads(body) == {"family": expected, "path": f"/loopback?marker={marker}"}, (name, body)
                # With a Host header the event's URL is the one the client wrote, unchanged.
                urls = [event["url"] for event in current.sent("response") if event["url"].endswith(marker)]
                assert urls == [f"{'https' if tls else 'http'}://127.0.0.1:{listen[name]}/loopback?marker={marker}"], urls
                print(f"PASS {name} marker={marker}: client asked for {host}, origin answered on {expected}", flush=True)

            marker = secrets.token_hex(6)
            with contextlib.closing(downstream(listen["identity ok"], True)) as connection:
                status, body = get(connection, marker)
            assert status == 200 and json.loads(body)["family"] == "v4", (status, body[:300])
            marker2 = secrets.token_hex(6)
            with contextlib.closing(downstream(listen["identity wrong"], True)) as connection:
                status2, body2 = get(connection, marker2)
            assert status2 == 502 and b"mismatch" in body2.lower(), (status2, body2[:300])
            print(f"PASS TLS without SNI verifies the address the client asked for: a ::1 certificate served on 127.0.0.1 accepted ({marker}), a 127.0.0.1 certificate refused for ::1 ({marker2})", flush=True)

            with contextlib.closing(downstream(listen["reconnect"], False)) as connection:
                first = json.loads(get(connection, "first")[1])["family"]
                socket_used = connection.sock
                assert socket_used is not None, "The client closed its connection after the first reply"
                # Wait until the engine has seen the origin close its upstream connection.
                assert poll_until(lambda: ("::1", reconnect) in current.disconnects(), 5, .02), \
                    "The engine never saw the upstream close"
                serve(resources, ["v6"], port=reconnect)
                second = json.loads(get(connection, "second")[1])["family"]
                assert connection.sock is socket_used, "The second request used a new client connection"
            assert (first, second) == ("v4", "v6"), (first, second)
            print("PASS a reconnect on the same client connection tries the address the client asked for again: v4, then v6 once ::1 listened", flush=True)

            reply, elapsed = raw_request(listen["closed"], b"GET /closed HTTP/1.1\r\nHost: localhost\r\n\r\n")
            assert reply == b"" and elapsed < 1.5, (reply[:300], elapsed)
            errors = poll_until(lambda: [error for address, error in current.connect_errors() if address == ("::1", closed)], 5, .02)
            assert errors, ("No connect error recorded", current.connect_errors())
            assert len(errors) == 1 and "Connect call failed ('::1'" in errors[0], errors
            print(f"PASS nothing listening on port {closed}: both families refused, the client's connection closed after {elapsed * 1000:.0f} ms with no reply ({errors[0]})", flush=True)

            reply, _ = raw_request(listen["headerless"], b"GET /headerless HTTP/1.0\r\n\r\n")
            url = current.headerless(headerless, reply)
            print(f"PASS a request without Host keeps the address the client asked for, recorded as {url}, and reached the v4 origin", flush=True)
            current.process.terminate()
            current.process.wait(5)
            assert_clean_log(current.log_path)

            # Lazy: the engine dials after the request and reuses upstream connections by address.
            pooled, pooled_servers = serve(resources, ["v4"])
            lazy_headerless = serve(resources, ["v4"])[0]
            # A "proxy" on 127.0.0.1 only, at the port the flow is sent to over ::1.
            proxy_port, proxy_servers = serve(resources, ["v4"])
            current = Engine(resources, root, engine,
                             {"pooled": f"http://[::1]:{pooled}", "lazy headerless": f"http://[::1]:{lazy_headerless}",
                              "proxied": f"http://[::1]:{proxy_port}"},
                             ["--set", "connection_strategy=lazy", "--set", "keep_host_header=true"], "lazy")
            listen = current.port
            with contextlib.closing(downstream(listen["pooled"], False)) as connection:
                for index in range(8):
                    status, body = get(connection, f"pooled{index}")
                    assert status == 200 and json.loads(body)["family"] == "v4", (index, status, body[:300])
            assert pooled_servers[0].accepted == 1, pooled_servers[0].accepted
            print("PASS lazy: 8 requests on one client connection reused 1 upstream connection to the v4 origin", flush=True)
            reply, _ = raw_request(listen["lazy headerless"], b"GET /headerless HTTP/1.0\r\n\r\n")
            url = current.headerless(lazy_headerless, reply)
            print(f"PASS lazy: a request without Host keeps the address the client asked for, recorded as {url}, and reached the v4 origin", flush=True)

            reply, _ = raw_request(listen["proxied"], b"GET /proxied HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
            assert reply.split(b"\r\n", 1)[0].endswith(b" 502 Bad Gateway"), reply[:300]
            assert proxy_servers[0].accepted == 0, "The upstream proxy's own connection was retried on the other family"
            print("PASS lazy: a flow routed through an upstream proxy at the address it was sent to dials that proxy once, with no fallback", flush=True)
            current.process.terminate()
            current.process.wait(5)
            assert_clean_log(current.log_path)
            current = None

            exit_flush(engine, root, resources)
        except BaseException:
            if current is not None:
                print("Engine log tail:\n" + current.tail(), flush=True)
            raise


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("engine")
    run(parser.parse_args().engine)
