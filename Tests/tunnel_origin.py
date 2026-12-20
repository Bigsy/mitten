"""Loopback acceptance for capture everything, slice (a), on the pinned engine without the extension.

Local capture needs the Network Extension, so the engine runs the whole bridge in reverse modes whose fixed
upstream is a TLS origin here, with the classifier owning the first decision as it does for a routed All Apps
connection. Checks:
- a tunnelled TLS download is byte-identical, with the client trusting only the origin's CA, and its tunnel
  row opens and closes with the relayed bytes;
- the engine's memory stays flat over 512 MiB of tunnelled downloads (counted, messages cleared);
- under a domain-only grant the client sees a certificate for that key alone, and a request for a second
  authority on the intercepted connection is refused: on HTTP/1 with Expect: 100-continue no 100 arrives
  and the connection closes, on HTTP/2 the streams are reset (HEADERS and DATA in one batch, and an upload
  over 64 KiB) while the granted authority carries on, and none of them reaches the origin or makes an event.
"""
import contextlib
from concurrent.futures import ThreadPoolExecutor
import hashlib
import http.server
import json
import os
from pathlib import Path
import secrets
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time

from origin_helpers import (LISTENER_PORTS_HOOK, EventReader, MiB, assert_clean_log, event_listener, issue_leaf, limits,
                            log_tail, make_ca, parcel_config, policy as base_policy, server_context, spawn_engine, stop, wait_for)

ROOT = Path(__file__).resolve().parents[1]
HOSTS = ("origin.mitten.test", "second.mitten.test")
CHUNK = 1024 * 1024


def certificates(root):
    """An origin CA and a leaf for both hosts and 127.0.0.1, as the native checks' shared-address origin."""
    authority = make_ca(root, "ca", "Tunnel Origin CA")
    issue_leaf(root, "leaf", authority, "DNS:origin.mitten.test,DNS:second.mitten.test,IP:127.0.0.1", HOSTS[0])


def pattern(size):
    block = bytes(range(256)) * (CHUNK // 256)
    while size > 0:
        yield block[:min(size, CHUNK)]
        size -= CHUNK


class Origin(http.server.ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, root, use_tls=True):
        super().__init__(("127.0.0.1", 0), Handler)
        self.context = None
        if use_tls:
            self.context = server_context(root / "leaf.pem", root / "leaf.key")
        self.lock = threading.Lock()
        self.records = []
        self.accepted = 0
        self.delays = {}

    def get_request(self):
        connection = super().get_request()
        with self.lock:
            self.accepted += 1
        return connection

    def finish_request(self, request, client_address):
        if self.context is None:
            return super().finish_request(request, client_address)
        try:
            with self.context.wrap_socket(request, server_side=True) as tls:
                self.RequestHandlerClass(tls, client_address, self)
        except (ConnectionError, ssl.SSLError):
            pass

    def log(self, **record):
        with self.lock:
            self.records.append(record)

    def markers(self):
        with self.lock:
            return [record.get("marker") for record in self.records if record["event"] == "request"]


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def marker(self):
        query = self.path.partition("?")[2]
        return dict(part.partition("=")[::2] for part in query.split("&") if part).get("marker")

    def do_GET(self):
        marker = self.marker()
        self.server.log(event="request", marker=marker, host=self.headers.get("Host"), path=self.path)
        if delay := self.server.delays.get(marker):
            assert delay.wait(5), "test did not release the slow origin"
        size = int(self.path.partition("bytes=")[2].partition("&")[0] or 2) if self.path.startswith("/bulk") else 2
        self.send_response(200)
        self.send_header("Content-Length", str(size))
        self.send_header("Content-Type", "application/octet-stream")
        self.end_headers()
        if self.path.startswith("/bulk"):
            for block in pattern(size):
                self.wfile.write(block)
        else:
            self.wfile.write(b"ok")

    def do_POST(self):
        self.server.log(event="request", marker=self.marker(), host=self.headers.get("Host"), path=self.path)
        self.rfile.read(int(self.headers.get("Content-Length") or 0))
        self.send_response(200)
        self.send_header("Content-Length", "2")
        self.end_headers()
        self.wfile.write(b"ok")

    def log_message(self, *_):
        pass


class Events(EventReader):
    def command(self, kind, **fields):
        ident = secrets.token_hex(8)
        self.send_command(ident, kind, **fields)
        return self.wait(lambda event: event["type"] == "answer" and event["id"] == ident)


HARNESS = '''import asyncio, json, os, runpy, socket, threading
from pathlib import Path
from mitmproxy import ctx
{listener_ports_hook}
module = runpy.run_path({engine!r})

class FixtureBridge(module["AllAppsBridge"]):
    def client_stream(self, client, handler):
        path = Path({executable_evidence!r})
        if not self.development_policy and not path.exists():
            return super().client_stream(client, handler)
        from types import SimpleNamespace
        evidence = dict(pid=42000, process_name="/Applications/Parcel Control.app/Contents/MacOS/Parcel",
                        remote_endpoint=("192.0.2.1", client.proxy_mode.address[1]))
        if {signed_client!r}:
            evidence.update(process_name={signed_client!r}, pid_version=7)
        if {inspection_client!r}:
            approved = {inspection_client!r}
            evidence.update(process_name=approved["executable"], granted_identity=approved["app"],
                            team_id=approved["binding"])
        if path.exists():
            name, version = json.loads(path.read_text())
            evidence.update(process_name=name, pid_version=version)
        return SimpleNamespace(get_extra_info=evidence.get)

    def client_code_hash(self, pid, version):
        replacement = Path({replacement!r})
        if not replacement.exists():
            return "a" * 40
        return ("c" if replacement.read_text() == "other-team" else "b") * 40

    def record(self, stage, flow, **fields):
        with open({audit!r}, "a") as output:
            output.write(json.dumps(dict(stage=stage, url=flow.request.pretty_url, **fields)) + "\\n")

    def follow_body(self, flow, side, message):
        if side == "request":
            self.record("headers", flow, streamed=bool(message.stream))
        elif flow.request.path.startswith("/v1/orders/early-headers?"):
            self.send("responseHeaders", flowID=flow.id)
        super().follow_body(flow, side, message)

class FixtureProvider:
    def __init__(self, gate):
        self.gate = Path(gate)

    def set_intercept(self, actions):
        (self.gate / "quiesce").write_text(actions)

    async def provider_message(self):
        while not (self.gate / "acknowledge").exists():
            await asyncio.sleep(.01)
        (self.gate / "acknowledge").unlink()
        return (0, True)

bridge = FixtureBridge()
bridge.mode = {mode!r}
bridge.policy = module["Policy"].parse({policy})
bridge.acknowledged_routing = bridge.policy.routing_part()
bridge.classifier = module["Classifier"](bridge, modes=("reverse",))
bridge.session = {session!r}
client_connected = bridge.client_connected
client_disconnected = bridge.client_disconnected
http_connect = bridge.http_connect
http_connect_error = bridge.http_connect_error
server_connect = bridge.server_connect
server_connected = bridge.server_connected
server_connect_error = bridge.server_connect_error
requestheaders = bridge.requestheaders
request = bridge.request
responseheaders = bridge.responseheaders
response = bridge.response
error = bridge.error
tcp_start = bridge.tcp_start
tcp_message = bridge.tcp_message
tcp_end = bridge.tcp_end
tcp_error = bridge.tcp_error
tls_start_client = bridge.tls_start_client
tls_failed_client = bridge.tls_failed_client
def done():
    bridge.done()
def running():
    # The event socket half of AllAppsBridge.load and the classifier, without local mode or the redirector.
    bridge.parent = os.getppid()
    bridge.connect_app({events!r})
    if not bridge.classifier.install():
        os._exit(1)
    if bridge.development_policy or {with_listener!r}:
        bridge.install_tls_policy()
    bridge.rules_path = {events!r} + ".rules"
    bridge.rules_socket = socket.socket(socket.AF_UNIX)
    if {provider!r}:
        provider = FixtureProvider({provider!r})
        bridge.redirector = lambda: provider
        bridge.provider_task = bridge.loop.create_task(bridge.read_provider(provider))
    if {spool!r}:
        bridge.open_spool({spool!r}, {limits!r}, bytes(32))
        if bridge.spool is None:
            os._exit(1)
    bridge.watch = bridge.open_watch()
    bridge.probe = bridge.open_watch()
    bridge.reading = bridge.open_reading()
    threading.Thread(target=bridge.watch_parent, daemon=True).start()
    bridge.send("ready", port=listener_ports()[{mode!r}])
'''


@contextlib.contextmanager
def engine(executable, root, name, origin_port, policy, lazy=False, instrument=False, provider=None, scheme="tcp",
           signed_client=None, inspection_client=None, upstream_ca=None, with_listener=False):
    events_path = root / f"{name}.events"
    harness = root / f"{name}-hooks.py"
    session = f"tunnel-{name}-{secrets.token_hex(4)}"
    spool = root / f"{name}.spool"
    if instrument:
        spool.mkdir(mode=0o700)
    mode = f"reverse:{scheme}://127.0.0.1:{origin_port}@127.0.0.1:0"
    harness.write_text(HARNESS.format(engine=str(ROOT / "Engine/mitten_events.py"), policy=repr(policy),
                                      with_listener=with_listener,
                                      listener_ports_hook=LISTENER_PORTS_HOOK, mode=mode,
                                      session=session, events=str(events_path), audit=str(root / f"{name}.audit"),
                                      spool=str(spool) if instrument else "",
                                      signed_client=signed_client, replacement=str(root / f"{name}.replacement"),
                                      executable_evidence=str(root / f"{name}.executable"),
                                      inspection_client=inspection_client,
                                      provider=str(provider) if provider is not None else "",
                                      limits=limits(body=MiB, ceiling=10 * MiB, floor=0, queue=MiB)))
    arguments = [executable, "--mode", mode,
                 "--set", f"confdir={root / 'conf'}", "--set", f"ssl_verify_upstream_trusted_ca={upstream_ca or root / 'ca.pem'}",
                 # Reverse mode would rewrite Host to its upstream before the hooks; local mode never does.
                 "--set", "keep_host_header=true", "--set", "stream_large_bodies=64k",
                 "--set", "store_streamed_bodies=false",
                 # As the app runs it. The dumper would index flow.messages, which tcp_message empties.
                 "--set", "flow_detail=0", "-s", str(harness)]
    if lazy:
        arguments += ["--set", "connection_strategy=lazy"]
    with contextlib.ExitStack() as resources:
        listener = event_listener(resources, events_path, timeout=20)
        process = spawn_engine(resources, arguments, root / f"{name}.log")
        with log_tail(root / f"{name}.log", f"{name} engine log"):
            events = Events(listener.accept()[0])
            ready = events.wait(lambda event: event["type"] == "ready", timeout=20)
            yield ready["port"], events, process
    assert_clean_log(root / f"{name}.log")


def tls_client(port, sni, cafile, alpn=("http/1.1",), timeout=20):
    context = ssl.create_default_context(cafile=str(cafile))
    context.set_alpn_protocols(list(alpn))
    raw = socket.create_connection(("127.0.0.1", port), timeout=timeout)
    return context.wrap_socket(raw, server_hostname=sni)


def download(port, sni, cafile, size, marker):
    with tls_client(port, sni, cafile) as client:
        client.sendall(f"GET /bulk?bytes={size}&marker={marker} HTTP/1.1\r\nHost: {sni}\r\nConnection: close\r\n\r\n".encode())
        received = b""
        while b"\r\n\r\n" not in received:
            received += client.recv(65536)
        head, _, body = received.partition(b"\r\n\r\n")
        assert head.startswith(b"HTTP/1.1 200"), head
        digest, count = hashlib.sha256(body), len(body)
        while count < size:
            chunk = client.recv(CHUNK)
            if not chunk:
                break
            digest.update(chunk)
            count += len(chunk)
        return count, digest.hexdigest()


def expected_digest(size):
    digest = hashlib.sha256()
    for block in pattern(size):
        digest.update(block)
    return digest.hexdigest()


def rss(pid):
    output = subprocess.run(["ps", "-o", "rss=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    return int(output) * 1024 if output else 0


def check_tunnels(executable, root, origin):
    policy = base_policy()
    with engine(executable, root, "tunnel", origin.server_address[1], policy) as (port, events, process):
        marker = secrets.token_hex(6)
        size = 64 * CHUNK
        count, digest = download(port, HOSTS[0], root / "ca.pem", size, marker)
        assert (count, digest) == (size, expected_digest(size)), (count, digest)
        assert marker in origin.markers()
        closed = events.wait_all(lambda event: event["type"] == "tunnel" and event["state"] == "closed")[-1]
        opened = [event for event in events.seen() if event["type"] == "tunnel" and event["state"] == "open"
                  and event["flowID"] == closed["flowID"]]
        assert opened and (closed["protocol"], closed["key"], closed["sni"]) == ("tls", HOSTS[0], HOSTS[0]), closed
        assert size < closed["received"] < size * 1.01 and closed["sent"] > 0, closed
        assert not [event for event in events.seen() if event["type"] in ("request", "response")]
        print(f"PASS tunnel marker={marker}: {size} bytes byte-identical through a counted tunnel trusting only "
              f"the origin's CA; row {closed['flowID']} {HOSTS[0]} opened and closed with {closed['received']} bytes received")

        # Memory: 512 MiB of tunnelled downloads, sampled every 0.2 s.
        baseline = rss(process.pid)
        peak = [baseline]
        stop = threading.Event()

        def sample():
            while not stop.wait(.2):
                peak[0] = max(peak[0], rss(process.pid))

        sampler = threading.Thread(target=sample)
        sampler.start()
        started = time.monotonic()
        try:
            for index in range(4):
                count, digest = download(port, HOSTS[0], root / "ca.pem", 128 * CHUNK, f"{marker}-memory-{index}")
                assert (count, digest) == (128 * CHUNK, expected_digest(128 * CHUNK))
        finally:
            stop.set()
            sampler.join()
        elapsed = time.monotonic() - started
        growth = (peak[0] - baseline) / CHUNK
        assert growth < 64, f"engine grew {growth:.0f} MiB over 512 MiB"
        print(f"PASS memory: 512 MiB tunnelled in {elapsed:.1f} s ({512 / elapsed:.0f} MiB/s); engine RSS "
              f"{baseline / CHUNK:.0f} MiB at start, peak {peak[0] / CHUNK:.0f} MiB")


def check_classifier_wakeup(executable, root):
    policy = base_policy()
    with socket.create_server(("127.0.0.1", 0)) as origin:
        origin.settimeout(5)
        with engine(executable, root, "wake", origin.getsockname()[1], policy) as (port, events, _):
            with socket.create_connection(("127.0.0.1", port), timeout=5):
                with origin.accept()[0]:
                    idle = events.wait(lambda event: event["type"] == "tunnel" and event["state"] == "open",
                                       timeout=3)
            (ended,) = events.wait_all(lambda event: event.get("flowID") == idle["flowID"] and event.get("state") == "closed")
            assert ended["received"] == ended["sent"] == 0
            with socket.create_connection(("127.0.0.1", port), timeout=5) as silent:
                with origin.accept()[0] as upstream:
                    row = events.wait(lambda event: event["type"] == "tunnel" and event["state"] == "open"
                                      and event["flowID"] != idle["flowID"],
                                      timeout=3)
                    assert row["protocol"] == "tcp" and row["received"] == row["sent"] == 0
                    upstream.sendall(b"late greeting")
                    assert silent.recv(13, socket.MSG_WAITALL) == b"late greeting"
            (closed,) = events.wait_all(lambda event: event.get("flowID") == row["flowID"] and event.get("state") == "closed")
            assert closed["received"] == 13
            for prefix in (b"\x16", b"\x16\x03"):
                with socket.create_connection(("127.0.0.1", port), timeout=5) as client:
                    client.sendall(prefix)
                    with origin.accept()[0] as upstream:
                        upstream.settimeout(.5)
                        try:
                            upstream.recv(len(prefix), socket.MSG_WAITALL)
                        except socket.timeout:
                            pass
                        else:
                            raise AssertionError("classifier forwarded a short TLS prefix before the deadline")
                        upstream.settimeout(4)
                        assert upstream.recv(len(prefix), socket.MSG_WAITALL) == prefix
                        upstream.sendall(b"ack")
                        assert client.recv(3, socket.MSG_WAITALL) == b"ack"
            events.wait(lambda event: event["type"] == "tunnel" and event["protocol"] == "tcp")
    print("PASS classifier opened a silent tunnel and relayed the late greeting and both short TLS prefixes unchanged")


def check_delayed_clients(executable, root, tls_origin):
    policy = base_policy(domains=[HOSTS[0]])
    plain_origin = Origin(root, use_tls=False)
    threading.Thread(target=plain_origin.serve_forever, daemon=True).start()
    marker = secrets.token_hex(6)

    def idle_row(events, prior):
        return events.wait(lambda event: event["type"] == "tunnel" and event["state"] == "open"
                           and event["flowID"] not in prior, timeout=4)

    def request(client, host, suffix):
        client.sendall(f"GET /small?marker={marker}-{suffix} HTTP/1.1\r\nHost: {host}\r\n"
                       "Connection: close\r\n\r\n".encode())
        assert read_headers(client).startswith(b"HTTP/1.1 200")

    def verify_request(events, row, suffix):
        events.wait(lambda event: event.get("flowID") == row["flowID"] and event.get("state") == "discard")
        events.wait(lambda event: event["type"] == "request" and f"{marker}-{suffix}" in event.get("url", ""))

    try:
        with engine(executable, root, "idle-plain", plain_origin.server_address[1], policy,
                    scheme="http") as (port, events, _):
            with socket.create_connection(("127.0.0.1", port), timeout=5) as client:
                row = idle_row(events, ())
                request(client, HOSTS[0], "http")
            verify_request(events, row, "http")
        with engine(executable, root, "idle-tls", tls_origin.server_address[1], policy) as (port, events, _):
            for index, (host, ca) in enumerate(((HOSTS[0], root / "conf" / "mitmproxy-ca-cert.pem"),
                                                (HOSTS[1], root / "ca.pem"))):
                prior = {event["flowID"] for event in events.seen() if event["type"] == "tunnel"}
                with socket.create_connection(("127.0.0.1", port), timeout=5) as raw:
                    row = idle_row(events, prior)
                    context = ssl.create_default_context(cafile=str(ca))
                    with context.wrap_socket(raw, server_hostname=host) as client:
                        names = tuple(value for kind, value in client.getpeercert()["subjectAltName"] if kind == "DNS")
                        assert names == ((HOSTS[0],) if index == 0 else HOSTS)
                        request(client, host, f"tls-{index}")
                if index == 0:
                    verify_request(events, row, "tls-0")
                else:
                    ready = events.wait(lambda event: event.get("flowID") == row["flowID"] and event.get("state") == "classified")
                    assert ready["protocol"] == "tls" and ready["sni"] == HOSTS[1]
                    events.wait(lambda event: event.get("flowID") == row["flowID"] and event.get("state") == "closed")
                    assert not any(f"{marker}-tls-1" in event.get("url", "") for event in events.seen())
        assert f"{marker}-http" in plain_origin.markers()
        assert all(f"{marker}-tls-{index}" in tls_origin.markers() for index in range(2))
    finally:
        plain_origin.shutdown()
        plain_origin.server_close()
    print(f"PASS idle marker={marker}: delayed HTTP, intercepted TLS and tunnelled TLS kept their protocol and consent")


def check_upstream_half_close(executable, root):
    policy = base_policy()
    marker = secrets.token_hex(6)

    def exchange(client, upstream, case):
        payload = f"{marker}-{case}".encode()
        client.settimeout(1)
        upstream.settimeout(2)
        upstream.shutdown(socket.SHUT_WR)
        assert client.recv(1) == b"", "upstream FIN must arrive before the client writes"
        client.sendall(payload)
        assert upstream.recv(len(payload), socket.MSG_WAITALL) == payload
        return len(payload)

    with socket.create_server(("127.0.0.1", 0)) as origin:
        origin.settimeout(5)
        origin_port = origin.getsockname()[1]
        with socket.create_connection(("127.0.0.1", origin_port), timeout=5) as direct, origin.accept()[0] as upstream:
            exchange(direct, upstream, "direct")
            direct.shutdown(socket.SHUT_WR)
            assert upstream.recv(1) == b""

        with engine(executable, root, "half-close", origin_port, policy) as (port, events, _):
            prior = set()

            def tunnel(event):
                return event["type"] == "tunnel" and event["flowID"] not in prior

            for case in ("before-idle", "after-idle"):
                with socket.create_connection(("127.0.0.1", port), timeout=5) as client, origin.accept()[0] as upstream:
                    idle = None
                    if case == "after-idle":
                        (idle,) = events.wait_all(lambda event: tunnel(event) and event["state"] == "open", timeout=4)
                    sent = exchange(client, upstream, case)
                    state = "open" if idle is None else "classified"
                    (row,) = events.wait_all(lambda event: tunnel(event) and event["state"] == state)
                    assert row["protocol"] == "tcp"
                    if idle is not None:
                        assert row["flowID"] == idle["flowID"]
                    assert all(event["state"] in ("open", "classified", "update") for event in events.seen() if tunnel(event))
                    client.shutdown(socket.SHUT_WR)
                    assert upstream.recv(1) == b""
                (closed,) = events.wait_all(lambda event: tunnel(event) and event["state"] == "closed")
                rows = [event for event in events.seen() if tunnel(event)]
                assert {event["flowID"] for event in rows} == {row["flowID"]} == {closed["flowID"]}
                assert sum(event["state"] == "open" for event in rows) == 1
                assert (closed["sent"], closed["received"]) == (sent, 0)
                prior.add(row["flowID"])
    print(f"PASS half-close marker={marker}: direct control and silent upstream FIN before and after idle")


def read_headers(client):
    reply = b""
    while b"\r\n\r\n" not in reply:
        chunk = client.recv(4096)
        assert chunk, "origin closed before response headers arrived"
        reply += chunk
    return reply


def check_refusal_before_dial(executable, root, origin, policy, ca):
    mark = secrets.token_hex(6)
    with engine(executable, root, "no-dial", origin.server_address[1], policy, lazy=True) as (port, _, _):
        accepts = origin.accepted
        with tls_client(port, HOSTS[0], ca) as client:
            client.sendall(f"POST /expect?marker={mark} HTTP/1.1\r\nHost: {HOSTS[1]}\r\n"
                           "Expect: 100-continue\r\nContent-Length: 98304\r\n\r\n".encode())
            client.settimeout(4)
            try:
                response = client.recv(4096)
            except (ConnectionError, ssl.SSLError):
                response = b""
            assert response == b"", response
        assert origin.accepted == accepts and mark not in origin.markers()


def start_h2_probe(executable, root, port, ca, marker, pause=None):
    environment = dict(os.environ, MITTEN_PROBE_PORT=str(port), MITTEN_PROBE_CA=str(ca),
                       MITTEN_PROBE_SNI=HOSTS[0], MITTEN_PROBE_OTHER=HOSTS[1], MITTEN_PROBE_MARKER=marker)
    if pause is not None:
        environment["MITTEN_PROBE_PAUSE_DIR"] = str(pause)
    conf = root / "probe-conf"
    conf.mkdir(exist_ok=True)
    return subprocess.Popen([executable, "-q", "--listen-host", "127.0.0.1", "--listen-port", "0",
                             "--set", f"confdir={conf}", "-s", str(ROOT / "Tests/h2_probe.py")],
                            env=environment, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)


def probe_result(probe):
    stdout, stderr = probe.communicate(timeout=30)
    assert probe.returncode == 0, (stdout, stderr)
    return json.loads(stdout.strip().splitlines()[-1])


def install_any_app_response_hold(events, url):
    rule = {"id": "response-hold", "scope": "anyApp", "enabled": True,
            "match": {"kind": "exact", "method": "GET", "url": url}, "action": {"break": ["response"]}}
    assert events.command("setRules", policyRevision=1, rules=[rule])["ok"]


def check_http2_pause(executable, root, port, ca, policy, events):
    marker = secrets.token_hex(6)
    url = f"https://{HOSTS[0]}/small?marker={marker}-hold"
    install_any_app_response_hold(events, url)
    gate = root / "pause"
    gate.mkdir()
    with start_h2_probe(executable, root, port, ca, marker, pause=gate) as probe:
        try:
            held = events.wait(lambda item: item["type"] == "paused" and item.get("phase") == "response")
            assert held["hold"]["url"] == url and held["hold"]["status"] == 200
            events.wait(lambda item: item["type"] == "response" and item["flowID"] == held["flowID"]
                        and item.get("anyAppResponseBreakpointEligible"))
            assert events.command("setPolicy", **dict(policy, revision=2, paused=True))["ok"]
            (gate / "paused").touch()
            wait_for(lambda: (gate / "answered").exists(), probe)
            edits = dict(status=201, headers=held["hold"]["headers"])
            assert events.command("resume", flowID=held["flowID"], phase="response", edits=edits)["ok"]
            assert events.command("setPolicy", **dict(policy, revision=3, paused=False))["ok"]
            result = probe_result(probe)
            assert result["alpn"] == "h2" and result["streams"] == {"1": "201", "3": "200"}, result
        finally:
            if probe.poll() is None:
                probe.kill()
    all_events = events.seen()
    assert any(event["type"] == "released" and event["flowID"] == held["flowID"] for event in all_events)
    assert f"{marker}-hidden" not in json.dumps(all_events)
    assert len([event for event in all_events if event["type"] == "paused"]) == 1
    print(f"PASS Any App HTTP/2 response breakpoint marker={marker}: held stream resumed with edited 201; "
          "a sibling completed before release and produced no capture row while paused")


def check_wildcard_https(port, ca, origin_ca, origin, events, executable_evidence):
    marker = f"host-wildcard-{secrets.token_hex(6)}"
    wildcard = {"id": "0DEFF370-5525-4FB7-BE29-9F4298DE7678", "scope": "anyApp", "enabled": True,
                "match": {"kind": "pattern", "host": "*.mitten.test", "path": "/*"},
                "action": {"mock": {"status": 203, "headers": [], "body": "wildcard"}}}
    exact = dict(wildcard, id="0DEFF370-5525-4FB7-BE29-9F4298DE7679", match={"kind": "exact", "method": "GET",
                 "url": f"https://{HOSTS[0]}/small?marker={marker}-exact"},
                 action={"mock": {"status": 201, "headers": [], "body": "exact"}})
    head = dict(wildcard, id="empty", action={"mock": {"status": 204, "headers": [], "body": ""}})
    assert events.command("setRules", policyRevision=3, rules=[wildcard, exact, head])["ok"]

    def request(suffix, method="GET", path="/small", payload=b""):
        with tls_client(port, HOSTS[0], ca) as wire:
            wire.sendall(f"{method} {path}?marker={marker}-{suffix} HTTP/1.1\r\nHost: {HOSTS[0]}\r\n"
                         f"Content-Length: {len(payload)}\r\nConnection: close\r\n\r\n".encode() + payload)
            return read_headers(wire)

    def assert_mock(rule, status, shape, scope):
        event = events.wait(lambda item: item["type"] == "response" and item.get("status") == status
                            and marker in item.get("url", ""), consume=True)
        expected = dict(id=rule["id"], scope=scope, match=shape, action="mock", phase="request", outcome="prepared")
        assert event["ruleDecision"] == expected, event

    assert request("matching").startswith(b"HTTP/1.1 203")
    assert_mock(wildcard, 203, "wildcardPrefix", "anyApp")
    assert request("exact").startswith(b"HTTP/1.1 201")
    assert_mock(exact, 201, "exactURL", "anyApp")
    assert request("head", method="HEAD").startswith(b"HTTP/1.1 204")
    executable = "/Applications/Parcel.app/Contents/MacOS/Parcel"
    scoped = dict(wildcard, id="0DEFF370-5525-4FB7-BE29-9F4298DE767A", scope="appPath", executablePath=executable,
                  action={"mock": {"status": 202, "headers": [], "body": "scoped wildcard"}})
    assert events.command("setRules", policyRevision=3, rules=[exact, scoped])["ok"]
    executable_evidence.write_text(json.dumps([executable, 7]))
    assert request("exact").startswith(b"HTTP/1.1 202")
    assert_mock(scoped, 202, "wildcardPrefix", "executable")
    executable_evidence.write_text(json.dumps([executable + " Helper", 7]))
    assert request("exact").startswith(b"HTTP/1.1 201")
    assert_mock(exact, 201, "exactURL", "anyApp")
    executable_evidence.unlink()
    assert all(f"{marker}-{suffix}" not in origin.markers() for suffix in ("matching", "exact", "head"))

    assert events.command("setRules", policyRevision=3, rules=[wildcard])["ok"]
    count, digest = download(port, HOSTS[1], origin_ca, 4096, f"{marker}-unapproved")
    assert (count, digest) == (4096, expected_digest(4096))
    assert f"{marker}-unapproved" in origin.markers()

    breakpoint = dict(wildcard, action={"break": ["response"]})
    assert events.command("setRules", policyRevision=3, rules=[breakpoint])["ok"]
    with ThreadPoolExecutor(max_workers=1) as executor:
        call = executor.submit(request, "hold", "POST", "/upload", b"x" * (96 * 1024))
        held = events.wait(lambda item: item["type"] == "paused" and marker in item["hold"]["url"])
        decision = dict(id=breakpoint["id"], scope="anyApp", match="wildcardPrefix", action="breakpoint",
                        phase="response", outcome="held")
        assert held["ruleDecision"] == decision
        events.wait(lambda item: item.get("flowID") == held["flowID"] and item.get("requestStreamed"))
        assert not call.done() and f"{marker}-hold" in origin.markers()
        assert events.command("resume", flowID=held["flowID"], phase="response")["ok"]
        released = events.wait(lambda item: item["type"] == "released" and item["flowID"] == held["flowID"])
        assert released["ruleDecision"] == dict(decision, outcome="continued")
        assert call.result(timeout=10).startswith(b"HTTP/1.1 200")
    print(f"PASS wildcard HTTPS rules marker={marker}: exact URL and verified executable precedence, "
          "HEAD fell through to an empty mock, streamed upload paused at response, unapproved sibling stayed opaque")


def check_domain_only(executable, root, origin):
    policy = base_policy(domains=[HOSTS[0]])
    mitten_ca = root / "conf/mitmproxy-ca-cert.pem"
    with engine(executable, root, "domain", origin.server_address[1], policy, lazy=True, instrument=True) as (port, events, process):
        wait_for(lambda: mitten_ca.exists(), process)
        marker = secrets.token_hex(6)
        with tls_client(port, HOSTS[0], mitten_ca) as client:
            names = [value for kind, value in client.getpeercert().get("subjectAltName", ())]
            assert names == [HOSTS[0]], names
            client.sendall(f"GET /small?marker={marker}-granted HTTP/1.1\r\nHost: {HOSTS[0]}\r\n\r\n".encode())
            answer = b""
            while not answer.endswith(b"ok"):
                chunk = client.recv(4096)
                assert chunk, "granted control closed before its response"
                answer += chunk
            assert answer.startswith(b"HTTP/1.1 200"), answer
            client.sendall(f"POST /expect?marker={marker}-expect HTTP/1.1\r\nHost: {HOSTS[1]}\r\n"
                           "Expect: 100-continue\r\nContent-Length: 70000\r\n\r\n".encode())
            client.settimeout(5)
            refused = b""
            with contextlib.suppress(ConnectionError, ssl.SSLError):
                while chunk := client.recv(4096):
                    refused += chunk
            assert refused == b"", refused
        assert f"{marker}-granted" in origin.markers() and f"{marker}-expect" not in origin.markers()
        with tls_client(port, HOSTS[0], mitten_ca) as client:
            payload = b"x" * (96 * 1024)
            client.sendall(f"POST /upload?marker={marker}-stream-control HTTP/1.1\r\nHost: {HOSTS[0]}\r\n"
                           f"Content-Length: {len(payload)}\r\nConnection: close\r\n\r\n".encode() + payload)
            assert read_headers(client).startswith(b"HTTP/1.1 200")
        events.wait(lambda item: item["type"] == "stored")
        print(f"PASS HTTP/1 domain-only marker={marker}: certificate names only {HOSTS[0]}; {HOSTS[1]} with "
              "Expect: 100-continue got no 100 and the connection closed, and never reached the origin")

        with start_h2_probe(executable, root, port, mitten_ca, marker) as probe:
            result = probe_result(probe)
        assert result.get("alpn") == "h2", result
        streams = result["streams"]
        assert "reset" in streams.get("1", {}) and "reset" in streams.get("3", {}), result
        assert not any(streams.get(stream, {}).get("informational") for stream in ("1", "3")), result
        assert streams.get("5", {}).get("status") == "200", result
        markers = origin.markers()
        assert f"{marker}-batch" not in markers and f"{marker}-upload" not in markers and f"{marker}-h2-granted" in markers
        time.sleep(.3)
        recorded = json.dumps([event for event in events.seen() if event["type"] != "ready"])
        audit_file = root / "domain.audit"
        audit = audit_file.read_text()
        for refused in ("expect", "batch", "upload"):
            assert f"{marker}-{refused}" not in recorded and f"{marker}-{refused}" not in audit, refused
        allowed = [json.loads(line) for line in audit.splitlines()]
        assert any(row.get("streamed") and f"{marker}-stream-control" in row["url"] for row in allowed), allowed
        print(f"PASS HTTP/2 domain-only marker={marker}: HEADERS and DATA for {HOSTS[1]} in one batch and a "
              "96 KiB upload were reset with no response, the granted authority answered 200 on the same "
              "connection, and no refused request reached the origin or made an event")

        # A connection to the second host is its own, and is tunnelled.
        count, digest = download(port, HOSTS[1], root / "ca.pem", 4096, f"{marker}-second")
        assert (count, digest) == (4096, expected_digest(4096))
        print(f"PASS a fresh connection to {HOSTS[1]} is tunnelled: the client pinning the origin's CA accepted it")
        check_http2_pause(executable, root, port, mitten_ca, policy, events)
        check_wildcard_https(port, mitten_ca, root / "ca.pem", origin, events, root / "domain.executable")
    check_refusal_before_dial(executable, root, origin, policy, mitten_ca)


def check_any_app_mocks(executable, root):
    root = root / "any-app"
    root.mkdir()
    origin_log = root / "parcel.log"
    with contextlib.ExitStack() as resources:
        output = resources.enter_context(origin_log.open("w"))
        parcel = resources.enter_context(subprocess.Popen(
            [sys.executable, ROOT / "Fixtures/traffic.py", "serve", "--scratch", root], stdout=output))
        resources.callback(stop, parcel)
        config = parcel_config(origin_log, parcel)
        origin_ca = Path(config["certificate"])
        mitten_ca = root / "conf/mitmproxy-ca-cert.pem"
        for scheme in ("http", "https"):
            marker = f"any-app-{scheme}-{secrets.token_hex(6)}"
            upstream = config["ports"][scheme]
            url = f"{scheme}://localhost:{upstream}/v1/orders?marker={marker}&escape=%2F"
            policy = base_policy(development=scheme == "https", domains=["localhost"] if scheme == "https" else [])
            mode = "http" if scheme == "http" else "tcp"
            with engine(executable, root, scheme, upstream, policy, scheme=mode, upstream_ca=origin_ca) as (port, events, _):
                def post(target=url, ca=mitten_ca, data=b'{"quantity":0}'):
                    args = ["/usr/bin/curl", "--silent", "--show-error", "--max-time", "10", "--http1.1", "--noproxy", "*",
                            "--connect-to", f"localhost:{upstream}:127.0.0.1:{port}", "--cacert", str(ca),
                            "-H", "Content-Type: application/json", "-H", f"X-Mitten-Test: {marker}",
                            "--data-binary", "@-", "--write-out", "\n%{http_code}", target]
                    content, status = subprocess.run(args, input=data, capture_output=True, check=True).stdout.rsplit(b"\n", 1)
                    return int(status), json.loads(content)

                def count():
                    return sum(json.loads(line).get("marker") == marker for line in origin_log.read_text().splitlines()[1:])

                original = 422, {"error": "quantity must be positive"}
                assert post() == original and count() == 1
                events.wait(lambda item: item.get("anyAppMockEligible") and item["type"] == "request")
                rule = {"id": "any-app", "scope": "anyApp", "enabled": True,
                        "match": {"kind": "exact", "method": "POST", "url": url},
                        "action": {"mock": {"status": 503, "headers": [], "body": '{"mocked":true}'}}}
                assert events.command("setRules", policyRevision=1, rules=[rule])["ok"]
                assert post() == (503, {"mocked": True}) and count() == 1
                events.wait(lambda item: item.get("mocked") and item.get("url") == url)
                if scheme == "http":
                    assert post(url.replace("%2F", "%2f")) == original and count() == 2
                    assert post(data=json.dumps({"quantity": 0, "padding": "a" * (96 * 1024)}).encode()) == original
                    assert count() == 3
                    events.wait(lambda item: item.get("requestStreamed") and item["type"] == "request")
                else:
                    assert events.command("setPolicy", **dict(policy, revision=2, httpsDomains=[]))["ok"]
                    assert post(ca=origin_ca) == original and count() == 2
                    events.wait(lambda item: item["type"] == "tunnel" and item["state"] == "closed")
                    decoded = [event for event in events.seen() if event["type"] == "response" and event.get("url") == url]
                    assert [event["status"] for event in decoded] == [422, 503], decoded
                print(f"PASS Any App {scheme.upper()} mock marker={marker}: curl matched without opt-in and "
                      "the mock sent no HTTP request to Parcel")
                check_any_app_request_breakpoint(events, rule, policy, post, count, original, origin_ca, marker)
                check_any_app_response_breakpoint(events, rule, policy, post, count, original, origin_ca, marker)
                if scheme == "http":
                    check_any_app_early_response(events, rule, port, upstream, count, marker)
                check_executable_rules(events, rule, policy, post, count, original, origin_ca, marker,
                                       root / f"{scheme}.executable")


def assert_client_closed(call):
    try:
        call.result(timeout=12)
    except subprocess.CalledProcessError as error:
        assert error.returncode in (52, 56), error.stderr
    else:
        raise AssertionError("Held exchange was answered after its connection closed")


def check_executable_rules(events, mock, policy, post, count, original, origin_ca, marker, evidence):
    url = mock["match"]["url"]
    https = url.startswith("https:")
    revision = 7 if https else 1
    if https:
        assert events.command("setPolicy", **dict(policy, revision=revision))["ok"]
    parcel = "/Applications/Parcel.app/Contents/MacOS/Parcel"
    exact = dict(mock, id="parcel-path", scope="appPath", executablePath=parcel,
                 action={"mock": {"status": 501, "headers": [], "body": '{"executable":true}'}})
    before = count()
    assert events.command("setRules", policyRevision=revision, rules=[mock, exact])["ok"]
    evidence.write_text(json.dumps([parcel, 7]))
    assert post() == (501, {"executable": True}) and count() == before
    events.wait(lambda item: item.get("ruleExecutablePath") == parcel and item.get("url") == url)

    assert events.command("setRules", policyRevision=revision, rules=[exact])["ok"]
    evidence.write_text(json.dumps([parcel + " Helper", 7]))
    assert post() == original and count() == before + 1
    evidence.write_text(json.dumps([parcel, None]))
    assert post() == original and count() == before + 2

    both = dict(exact, action={"break": ["request", "response"]})
    assert events.command("setRules", policyRevision=revision, rules=[both])["ok"]
    evidence.write_text(json.dumps([parcel, 8]))
    with ThreadPoolExecutor(max_workers=1) as executor:
        call = executor.submit(post)
        request = events.wait(lambda item: item["type"] == "paused" and item["phase"] == "request", consume=True)
        assert request["hold"]["url"] == url and count() == before + 2
        flow = request["flowID"]
        assert events.command("resume", flowID=flow, phase="request")["ok"]
        response = events.wait(lambda item: item["type"] == "paused" and item["phase"] == "response", consume=True)
        assert response["flowID"] == flow and count() == before + 3
        if https:
            assert events.command("setPolicy", **dict(policy, revision=8, httpsDomains=[]))["ok"]
            assert_client_closed(call)
            assert post(ca=origin_ca) == original and count() == before + 4
        else:
            assert events.command("resume", flowID=flow, phase="response")["ok"]
            assert call.result(timeout=12) == original
    evidence.unlink()
    print(f"PASS executable rules {'HTTPS' if https else 'HTTP'} marker={marker}: exact path beat Any App, "
          "the same bundle's helper and an unverified path bypassed, both breakpoint phases held")


def check_any_app_request_breakpoint(events, mock, policy, post, count, original, origin_ca, marker):
    url = mock["match"]["url"]
    https = url.startswith("https:")
    revision = 3 if https else 1
    if https:
        assert events.command("setPolicy", **dict(policy, revision=revision))["ok"]
    breakpoint = dict(mock, id="request-breakpoint", action={"break": ["request"]})
    assert events.command("setRules", policyRevision=revision, rules=[breakpoint, mock])["ok"]
    before = count()

    def wait_for_hold():
        return events.wait(lambda item: item["type"] == "paused" and item.get("phase") == "request"
                           and item["hold"]["url"] == url, consume=True)

    with ThreadPoolExecutor(max_workers=1) as executor:
        call = executor.submit(post)
        paused = wait_for_hold()
        continued = paused["flowID"]
        assert count() == before and not call.done()
        if https:
            request = paused["hold"]
            edits = dict(method=request["method"], url=url, headers=[*request["headers"], ["Host", "other.test"]])
            assert events.command("resume", flowID=continued, phase="request", edits=edits)["error"] == "invalidHeaders"
            assert count() == before and not call.done()
        assert events.command("resume", flowID=continued, phase="request")["ok"]
        assert call.result(timeout=12) == original and count() == before + 1

        call = executor.submit(post)
        aborted = wait_for_hold()["flowID"]
        assert aborted != continued and count() == before + 1 and not call.done()
        assert events.command("abort", flowID=aborted, phase="request")["ok"]
        assert_client_closed(call)
        assert count() == before + 1

        if https:
            call = executor.submit(post)
            revoked = wait_for_hold()["flowID"]
            assert count() == before + 1
            assert events.command("setPolicy", **dict(policy, revision=4, httpsDomains=[]))["ok"]
            assert events.command("resume", flowID=revoked, phase="request")["error"] == "notPaused"
            assert_client_closed(call)
            assert count() == before + 1
            assert post(ca=origin_ca) == original and count() == before + 2
            assert not any(item["type"] == "paused" and item.get("phase") == "request" for item in events.seen())
        else:
            assert post(data=json.dumps({"quantity": 0, "padding": "a" * (96 * 1024)}).encode()) == original
            assert count() == before + 2
    print(f"PASS Any App {'HTTPS' if https else 'HTTP'} request breakpoint marker={marker}: "
          "origin count held steady while paused and after Abort, then advanced by one on Continue; "
          + ("revocation aborted the old hold and passed a fresh tunnel through" if https else "streamed upload passed through"))


def check_any_app_response_breakpoint(events, mock, policy, post, count, original, origin_ca, marker):
    url = mock["match"]["url"]
    https = url.startswith("https:")
    revision = 5 if https else 1
    if https:
        assert events.command("setPolicy", **dict(policy, revision=revision))["ok"]
    breakpoint = dict(mock, id="response-breakpoint", action={"break": ["response"]})
    assert events.command("setRules", policyRevision=revision, rules=[breakpoint, mock])["ok"]

    def wait_for_hold(phase):
        return events.wait(lambda item: item["type"] == "paused" and item.get("phase") == phase
                           and item["hold"]["url"] == url, consume=True)

    before = count()
    with ThreadPoolExecutor(max_workers=1) as executor:
        call = executor.submit(post)
        pause = wait_for_hold("response")
        flow_id = pause["flowID"]
        events.wait(lambda item: item["type"] == "response" and item["flowID"] == flow_id
                    and item.get("anyAppResponseBreakpointEligible"))
        assert pause["hold"]["status"] == original[0] and count() == before + 1 and not call.done()
        edits = dict(status=503, headers=pause["hold"]["headers"], body='{"held":true}')
        assert events.command("resume", flowID=flow_id, phase="response", edits=edits)["ok"]
        assert call.result(timeout=12) == (503, {"held": True}) and count() == before + 1

        call = executor.submit(post)
        flow_id = wait_for_hold("response")["flowID"]
        assert count() == before + 2 and not call.done()
        assert events.command("abort", flowID=flow_id, phase="response")["ok"]
        assert_client_closed(call)
        assert count() == before + 2

        if https:
            call = executor.submit(post)
            flow_id = wait_for_hold("response")["flowID"]
            assert count() == before + 3 and not call.done()
            assert events.command("setPolicy", **dict(policy, revision=6, httpsDomains=[]))["ok"]
            assert events.command("resume", flowID=flow_id, phase="response")["error"] == "notPaused"
            assert_client_closed(call)
            assert post(ca=origin_ca) == original and count() == before + 4
        else:
            both = dict(breakpoint, action={"break": ["request", "response"]})
            assert events.command("setRules", policyRevision=revision, rules=[both, mock])["ok"]
            call = executor.submit(post)
            flow_id = wait_for_hold("request")["flowID"]
            assert count() == before + 2
            assert events.command("resume", flowID=flow_id, phase="request")["ok"]
            assert wait_for_hold("response")["flowID"] == flow_id
            assert count() == before + 3 and not call.done()
            assert events.command("resume", flowID=flow_id, phase="response")["ok"]
            assert call.result(timeout=12) == original

            call = executor.submit(post)
            flow_id = wait_for_hold("request")["flowID"]
            assert events.command("setRules", policyRevision=revision, rules=[dict(both, enabled=False)])["ok"]
            assert events.command("resume", flowID=flow_id, phase="request")["ok"]
            assert call.result(timeout=12) == original and count() == before + 4

            assert events.command("setRules", policyRevision=revision, rules=[mock, both])["ok"]
            payload = {"quantity": 0, "padding": "a" * (96 * 1024)}
            call = executor.submit(post, data=json.dumps(payload).encode())
            flow_id = wait_for_hold("response")["flowID"]
            events.wait(lambda item: item["type"] == "request" and item["flowID"] == flow_id
                        and item.get("requestStreamed"))
            assert count() == before + 5 and not call.done()
            assert events.command("resume", flowID=flow_id, phase="response")["ok"]
            assert call.result(timeout=12) == original
            payload["quantity"] = 1
            assert post(data=json.dumps(payload).encode()) == (201, {"ok": True, "received": payload})
            streamed = events.wait(lambda item: item["type"] == "response" and item.get("status") == 201)
            assert not streamed.get("anyAppResponseBreakpointEligible") and count() == before + 6
    assert not any(item["type"] == "paused" for item in events.seen())
    print(f"PASS Any App {'HTTPS' if https else 'HTTP'} response breakpoint marker={marker}: "
          "Parcel received each request once, edited Continue reached the client and Abort closed it; "
          + ("revocation cancelled the hold and restored opaque HTTPS" if https else
             "both phases held in order, disabling skipped the next phase, and only the buffered response paused"))


def check_any_app_early_response(events, mock, port, upstream, count, marker):
    for finish_upload in (False, True):
        route = "early-headers" if finish_upload else "early"
        path = f"/v1/orders/{route}?marker={marker}"
        url = f"http://localhost:{upstream}{path}"
        rule = dict(mock, id=route, match=dict(mock["match"], url=url), action={"break": ["request", "response"]})
        assert events.command("setRules", policyRevision=1, rules=[rule])["ok"]
        before = count()
        first = 96 * 1024
        length = 128 * 1024 if finish_upload else 2 * MiB
        with socket.create_connection(("127.0.0.1", port), timeout=5) as client:
            client.sendall((f"POST {path} HTTP/1.1\r\nHost: localhost:{upstream}\r\n"
                            f"X-Mitten-Test: {marker}\r\nContent-Length: {length}\r\n\r\n").encode() + b"a" * first)
            if finish_upload:
                events.wait(lambda item: item["type"] == "responseHeaders", consume=True)
                client.sendall(b"a" * (length - first))
            pause = events.wait(lambda item: item["type"] == "paused" and item.get("phase") == "response"
                                and item["hold"]["url"] == url, consume=True)
            flow_id = pause["flowID"]
            assert pause["hold"]["status"] == 413 and count() == before + 1
            response = events.wait(lambda item: item["type"] == "response" and item["flowID"] == flow_id
                                   and item.get("anyAppResponseBreakpointEligible"))
            if finish_upload:
                completion = events.wait(lambda item: item["type"] == "request" and item["flowID"] == flow_id
                                         and "body" in item["request"])
                seen = events.seen()
                assert seen.index(completion) < seen.index(response), seen
            assert not any(item["type"] == "paused" and item.get("phase") == "request" for item in events.seen())
            edits = dict(status=417, headers=pause["hold"]["headers"])
            assert events.command("resume", flowID=flow_id, phase="response", edits=edits)["ok"]
            assert read_headers(client).startswith(b"HTTP/1.1 417")
    print(f"PASS Any App early response breakpoint marker={marker}: edited Parcel's early reply and its "
          "reply whose headers preceded upload completion and whose body followed it")


def check_user_inspection(executable, root, origin):
    mitten_ca = root / "conf/mitmproxy-ca-cert.pem"
    marker = secrets.token_hex(6)
    policy = base_policy(domains=[HOSTS[0]], development=True)
    with engine(executable, root, "inspection-domain", origin.server_address[1], policy) as (port, events, _):
        try:
            with tls_client(port, HOSTS[0], root / "ca.pem"):
                raise AssertionError("A client that trusts only the origin CA accepted inspection")
        except ssl.SSLCertVerificationError:
            pass
        events.wait(lambda event: event.get("category") == "clientTLS" and event.get("host") == HOSTS[0])
        assert download(port, HOSTS[0], mitten_ca, 4, f"{marker}-domain") == (4, expected_digest(4))
        events.wait(lambda event: event.get("type") == "request" and f"{marker}-domain" in event.get("url", ""))
        assert download(port, HOSTS[1], root / "ca.pem", 4, f"{marker}-neighbour") == (4, expected_digest(4))
        assert events.command("setPolicy", **dict(policy, revision=2, httpsDomains=[]))["ok"]
        assert download(port, HOSTS[0], root / "ca.pem", 4, f"{marker}-revoked") == (4, expected_digest(4))
        assert not any(f"{marker}-revoked" in event.get("url", "") for event in events.seen())

    app = {"app": "path:/opt/bin/ordinary-client", "executable": "/opt/bin/ordinary-client", "binding": "unsigned"}
    policy = dict(policy, httpsDomains=[], inspectionApps=[app])
    with engine(executable, root, "inspection-app", origin.server_address[1], policy, inspection_client=app) as (port, events, _):
        assert download(port, HOSTS[1], mitten_ca, 4, f"{marker}-app") == (4, expected_digest(4))
        events.wait(lambda event: event.get("type") == "request" and f"{marker}-app" in event.get("url", ""))
    print(f"PASS user-approved HTTPS inspection marker={marker}: exact host, unsigned executable, CA rejection and revocation")


def check_development_service(executable, root, origin):
    mitten_ca = root / "conf/mitmproxy-ca-cert.pem"
    leaf = hashlib.sha256(ssl.PEM_cert_to_DER_cert((root / "leaf.pem").read_text())).hexdigest()
    endpoint = f"192.0.2.1:{origin.server_address[1]}"
    app = "bundle:com.example.Parcel"
    policy = base_policy(apps=[{"app": app, "binding": "ABCDE12345", "roots": ["/Applications/Parcel.app"],
                                "developmentCode": {"path": "/Applications/Parcel.app/Contents/MacOS/Parcel", "cdHash": "a" * 40}}],
                         httpsApps=[app], development=True,
                         httpsServices=[{"domain": HOSTS[0], "endpoint": endpoint, "leafSHA256": leaf}])
    marker = secrets.token_hex(6)
    with engine(executable, root, "service", origin.server_address[1], policy) as (port, events, _):
        path = f"/small?marker={marker}-opted"
        rule = {"id": "control", "app": app, "enabled": True,
                "match": {"kind": "exact", "method": "GET", "url": f"https://{HOSTS[0]}{path}"},
                "action": {"mock": {"status": 500, "headers": [], "body": "mocked"}}}
        assert events.command("setRules", policyRevision=1, rules=[rule])["ok"]
        with tls_client(port, HOSTS[0], mitten_ca) as client:
            assert [value for _, value in client.getpeercert()["subjectAltName"]] == [HOSTS[0]]
            client.sendall(f"GET {path} HTTP/1.1\r\nHost: {HOSTS[0]}\r\n"
                           "X-Mitten-Allow-Mock: 1\r\n\r\n".encode())
            answer = read_headers(client)
            while not answer.endswith(b"\r\n\r\nok"):
                chunk = client.recv(4096)
                assert chunk
                answer += chunk
            assert answer.startswith(b"HTTP/1.1 200")
            assert f"{marker}-opted" in origin.markers()
            client.sendall(f"GET /small?marker={marker}-deviation HTTP/1.1\r\nHost: ori\u200dgin.mitten.test\r\n\r\n".encode())
            with contextlib.suppress(ConnectionError, ssl.SSLError):
                assert client.recv(4096) == b""
        assert f"{marker}-deviation" not in origin.markers()
        assert any(event.get("url") == rule["match"]["url"] for event in events.seen())
        assert not any(f"{marker}-deviation" in event.get("url", "") for event in events.seen())
        # Python's high-level SSL API converts SNI to an A-label. Change the raw
        # ClientHello bytes instead, to exercise the parser's input boundary.
        incoming, outgoing = ssl.MemoryBIO(), ssl.MemoryBIO()
        context = ssl.create_default_context(cafile=str(root / "ca.pem"))
        raw_sni = context.wrap_bio(incoming, outgoing, server_hostname="oriXYZgin.mitten.test")
        with contextlib.suppress(ssl.SSLWantReadError):
            raw_sni.do_handshake()
        hello = outgoing.read()
        assert b"oriXYZgin.mitten.test" in hello
        with socket.create_connection(("127.0.0.1", port), timeout=5) as tunnel:
            tunnel.sendall(hello.replace(b"oriXYZgin.mitten.test", "ori\u200dgin.mitten.test".encode()))
            events.wait(lambda event: event["type"] == "tunnel" and event.get("protocol") == "tls")
        assert download(port, HOSTS[1], root / "ca.pem", 4, f"{marker}-other") == (4, expected_digest(4))
        assert events.command("setPolicy", **dict(policy, revision=2, httpsServices=[]))["ok"]
        assert download(port, HOSTS[0], root / "ca.pem", 4, f"{marker}-revoked") == (4, expected_digest(4))
        assert events.command("setPolicy", **dict(policy, revision=3, httpsServices=[
            {**policy["httpsServices"][0], "leafSHA256": "0" * 64}]))["ok"]
        with contextlib.suppress(ssl.SSLError, ConnectionError, socket.timeout):
            with tls_client(port, HOSTS[0], mitten_ca, timeout=3):
                raise AssertionError("TLS completed with a different service certificate")
        events.wait(lambda event: event.get("category") == "serviceIdentityChanged")
    print(f"PASS development service marker={marker}: scoped TLS, opted-in request did not mock; "
          "unapproved service, revocation, changed leaf and raw HTTP Host and TLS SNI deviation checked")


def check_development_replacement(executable, root, origin):
    app = "bundle:com.example.Parcel"
    path = "/Applications/Parcel.app/Contents/MacOS/Parcel"
    policy = base_policy(apps=[{"app": app, "binding": "ABCDE12345", "roots": ["/Applications/Parcel.app"],
                                "developmentCode": {"path": path, "cdHash": "a" * 40}}],
                         httpsApps=[app], development=True)
    for team in ("same-team", "other-team"):
        marker, name = secrets.token_hex(6), f"app-rebind-{team}"
        with engine(executable, root, name, origin.server_address[1], policy, signed_client=path) as (port, events, _):
            approved = f"{marker}-approved"
            replacement = f"{marker}-replacement"
            assert download(port, HOSTS[0], root / "conf/mitmproxy-ca-cert.pem", 4, approved) == (4, expected_digest(4))
            events.wait(lambda event: approved in event.get("url", "") and event["type"] == "response")
            (root / f"{name}.replacement").write_text(team)
            assert download(port, HOSTS[0], root / "ca.pem", 4, replacement) == (4, expected_digest(4))
            events.wait(lambda event: event.get("category") == "developmentAppChanged" and event.get("host") == app)
            assert replacement in origin.markers()
            assert not any(replacement in event.get("url", "") for event in events.seen())
        print(f"PASS changed executable marker={marker}: {team} replacement was tunnelled and reported")

    for method, payload in (("GET", b""), ("POST", b"x" * (96 * 1024))):
        marker, name = secrets.token_hex(6), f"app-reuse-{method}"
        with engine(executable, root, name, origin.server_address[1], policy,
                    instrument=True, signed_client=path) as (port, events, _):
            approved, refused = f"{marker}-approved", f"{marker}-refused"
            with tls_client(port, HOSTS[0], root / "conf/mitmproxy-ca-cert.pem") as client:
                client.sendall(f"GET /small?marker={approved} HTTP/1.1\r\nHost: {HOSTS[0]}\r\n\r\n".encode())
                answer = read_headers(client)
                while not answer.endswith(b"\r\n\r\nok"):
                    chunk = client.recv(4096)
                    assert chunk
                    answer += chunk
                assert answer.startswith(b"HTTP/1.1 200")
                (root / f"{name}.replacement").touch()
                client.sendall(f"{method} /small?marker={refused} HTTP/1.1\r\nHost: {HOSTS[0]}\r\n"
                               f"Content-Length: {len(payload)}\r\n\r\n".encode() + payload)
                # The engine closes at once; the margin is for a machine busy with the rest of make test.
                client.settimeout(10)
                with contextlib.suppress(ssl.SSLError, ConnectionError):
                    assert client.recv(4096) == b""
            events.wait(lambda event: event.get("category") == "developmentAppChanged")
            assert refused not in origin.markers()
            assert not any(refused in event.get("url", "") for event in events.seen())
            assert refused not in (root / f"{name}.audit").read_text()
        print(f"PASS reused app TLS marker={marker}: {method} from changed live code was refused before capture")
    print("PASS refusal in a fresh lazy connection made no upstream socket or request; streaming, spool and mock controls passed")


def check_quiesce(executable, root, origin, acknowledged):
    policy = base_policy(domains=[HOSTS[0]])
    name = "quiesce" if acknowledged else "quiesce-timeout"
    gate = root / name
    gate.mkdir()
    ca = root / "conf/mitmproxy-ca-cert.pem"
    marker = secrets.token_hex(6)
    delayed = threading.Event()

    def request(client, suffix):
        client.sendall(f"GET /small?marker={marker}-{suffix} HTTP/1.1\r\nHost: {HOSTS[0]}\r\n"
                       "X-Mitten-Allow-Mock: 1\r\nConnection: close\r\n\r\n".encode())

    def response(client):
        data = bytearray()
        try:
            while chunk := client.recv(4096):
                data.extend(chunk)
        except (ConnectionError, ssl.SSLError):
            pass
        return bytes(data)

    origin.delays[f"{marker}-slow"] = delayed
    try:
        with engine(executable, root, name, origin.server_address[1], policy, lazy=True, provider=gate) as (port, events, process):
            install_any_app_response_hold(events, f"https://{HOSTS[0]}/small?marker={marker}-hold")
            with tls_client(port, HOSTS[0], ca) as held, tls_client(port, HOSTS[0], ca) as slow:
                request(held, "hold")
                events.wait(lambda item: item["type"] == "paused" and item.get("phase") == "response")
                request(slow, "slow")
                wait_for(lambda: f"{marker}-slow" in origin.markers(), process)
                assert events.command("ping")["ok"], "a slow origin must not stall the engine loop"
                events.connection.shutdown(socket.SHUT_RDWR)
                wait_for(lambda: (gate / "quiesce").exists(), process)
                held.settimeout(.2)
                try:
                    held.recv(4096)
                except socket.timeout:
                    pass
                else:
                    raise AssertionError("held response changed while quiesce was awaiting acknowledgement")
                held.settimeout(4)
                if acknowledged:
                    (gate / "acknowledge").touch()
                    delayed.set()
                    assert response(held).endswith(b"\r\n\r\nok")
                    assert response(slow).endswith(b"\r\n\r\nok")
                else:
                    assert response(held) == b"", "no acknowledgement must abort the held response"
                process.wait(timeout=5)
                assert process.returncode == 0
            # The controlled origin is still usable directly after the lease and engine have gone.
            with tls_client(origin.server_address[1], HOSTS[0], root / "ca.pem") as direct:
                request(direct, "direct")
                assert response(direct).endswith(b"\r\n\r\nok")
    finally:
        delayed.set()
        del origin.delays[f"{marker}-slow"]
    assert f"{marker}-direct" in origin.markers()
    print(f"PASS {name} marker={marker}: held response, slow origin and fresh direct control")


# Tests/run_wire_tests.py runs groups in separate processes, each with its own origin and engines.
# Naming no group runs every check in the original order.
GROUPS = ("transport", "idle", "domain", "quiesce")


def main():
    executable = sys.argv[1]
    groups = set(sys.argv[2:] or GROUPS)
    unknown = groups.difference(GROUPS)
    if unknown:
        sys.exit(f"Unknown check groups: {', '.join(sorted(unknown))}; choose from {', '.join(GROUPS)}")
    with tempfile.TemporaryDirectory(prefix="mitten-tunnel-", dir="/tmp") as directory:
        root = Path(directory)
        certificates(root)
        origin = Origin(root)
        threading.Thread(target=origin.serve_forever, daemon=True).start()
        try:
            if "transport" in groups:
                check_tunnels(executable, root, origin)
                check_classifier_wakeup(executable, root)
            if "idle" in groups:
                check_upstream_half_close(executable, root)
                check_delayed_clients(executable, root, origin)
            if "domain" in groups:
                check_any_app_mocks(executable, root)
                check_domain_only(executable, root, origin)
                check_user_inspection(executable, root, origin)
                check_development_service(executable, root, origin)
                check_development_replacement(executable, root, origin)
            if "quiesce" in groups:
                check_quiesce(executable, root, origin, acknowledged=True)
                check_quiesce(executable, root, origin, acknowledged=False)
        finally:
            origin.shutdown()


if __name__ == "__main__":
    main()
