"""Exercise saved simulations through the pinned HTTP engine and app control socket."""
import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, closing
from hashlib import sha256
import http.client
import http.server
import secrets
import socket
import ssl
from statistics import median
import threading
from time import monotonic, sleep
from urllib.parse import urlsplit
from uuid import uuid4

from control_origin import App
from h2_client import H2
from origin_helpers import (DEFAULT_LIMITS, ENGINE_HOOKS, MiB, assert_clean_log, connect, event_listener, fixture_root,
                            http_client, lease_port, log_tail, policy, self_signed, serve, server_context,
                            spawn_engine, wait_for)


KIB = 1024
UPLOAD_SIZE = 512 * KIB
DOWNLOAD_SIZE = 768 * KIB
SLOW_SIZE = 16 * MiB
H2_WINDOW = 8 * KIB
ADMISSION_LIMIT = 64
BLOCK = bytes(range(256)) * 256
NORMAL = b'{"origin":true}'
EXECUTABLE = "/Applications/Parcel.app/Contents/MacOS/Parcel"
OTHER_EXECUTABLE = "/Applications/Sibling.app/Contents/MacOS/Sibling"
BODY_SIZES = {"/duplex": DOWNLOAD_SIZE, "/slow-reader": SLOW_SIZE}
SHAPE = dict(mode="shape", latencyMs=450, uploadBytesPerSecond=256 * KIB, downloadBytesPerSecond=512 * KIB)
PENDING = dict(mode="timeout", timeoutMs=25_000)


def blocks(size):
    while size:
        data = BLOCK[:min(size, len(BLOCK))]
        yield data
        size -= len(data)


def digest_of(size):
    result = sha256()
    for data in blocks(size):
        result.update(data)
    return result.hexdigest()


def read_progress(stream, size):
    """Hash bytes and sample progress in quarters of the declared length."""
    result, samples = sha256(), []
    received = 0
    while received < size:
        count = min(size - received, size // 4 or size)
        data = stream.read(count)
        assert len(data) == count, (received, count, len(data))
        received += count
        result.update(data)
        samples.append((received, monotonic()))
    return result.hexdigest(), samples


class Origin(http.server.ThreadingHTTPServer):
    def __init__(self, cert, key):
        super().__init__(("127.0.0.1", 0), OriginHandler)
        self.socket = server_context(cert, key).wrap_socket(self.socket, server_side=True)
        self.lock = threading.Lock()
        self.receipts = {}

    def arrive(self, marker):
        receipt = dict(headers=monotonic(), sent=0)
        with self.lock:
            self.receipts.setdefault(marker, []).append(receipt)
        return receipt

    def update(self, receipt, **fields):
        with self.lock:
            receipt.update(fields)

    def first(self, marker):
        with self.lock:
            copies = self.receipts.get(marker, [])
            return dict(copies[0]) if copies else None

    def counts(self):
        with self.lock:
            return Counter({marker: len(receipts) for marker, receipts in self.receipts.items()})


class OriginHandler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_POST(self):
        size = BODY_SIZES.get(urlsplit(self.path).path, 0)
        receipt = self.server.arrive(self.headers.get("X-Mitten-Test"))
        self.connection.settimeout(10)
        if size == SLOW_SIZE:
            # Keep kernel send-ahead small enough for upstream writes to reveal downstream backpressure.
            self.connection.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 32 * KIB)
        try:
            upload, samples = read_progress(self.rfile, int(self.headers.get("Content-Length", "0")))
            self.server.update(receipt, upload=upload, samples=samples)
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream" if size else "application/json")
            self.send_header("Content-Length", str(size or len(NORMAL)))
            self.send_header("Connection", "close")
            self.end_headers()
            sent = 0
            for block in blocks(size) if size else (NORMAL,):
                self.wfile.write(block)
                sent += len(block)
                self.server.update(receipt, sent=sent)
        except OSError as error:
            self.server.update(receipt, interrupted=type(error).__name__)

    do_GET = do_POST

    def log_message(self, *_):
        pass


def write_harness(root, capture_policy):
    harness = root / "hooks.py"
    harness.write_text(
        "import os, runpy\nfrom pathlib import Path\nfrom types import SimpleNamespace\n" + ENGINE_HOOKS +
        f"root = Path({str(root)!r})\n"
        "addon, bridge = engine_hooks['make_bridge']('network-simulation', root)\n"
        f"bridge.policy = addon['Policy'].parse({capture_policy!r})\n"
        "bridge.acknowledged_routing = bridge.policy.routing_part()\n"
        "bridge.classifier.modes = ('reverse',)\n"
        "def client_stream(client, handler):\n"
        "    other = (root / 'other-client').exists()\n"
        f"    path = {OTHER_EXECUTABLE!r} if other else {EXECUTABLE!r}\n"
        "    evidence = dict(pid=124 if other else 123, pid_version=1, process_name=path,\n"
        "                    remote_endpoint=('192.0.2.1', client.proxy_mode.address[1]))\n"
        "    return SimpleNamespace(get_extra_info=evidence.get)\n"
        "bridge.client_stream = client_stream\n"
        "def acknowledge_stop(actions):\n"
        "    assert actions.endswith('mitten:quiesce'), actions\n"
        "    (root / 'quiesced').touch()\n"
        "    bridge.loop.call_soon(bridge.provider_waiters['quiesce'].set_result, True)\n"
        "bridge.redirector = lambda: SimpleNamespace(set_intercept=acknowledge_stop)\n"
        "def client_connected(client):\n"
        "    handler = bridge.connection_handler(client)\n"
        "    handler.layer.context.server.address = client.proxy_mode.address\n"
        "    bridge.client_connected(client)\n"
        "globals().update(engine_hooks['hooks'](bridge, 'client_disconnected', 'requestheaders', 'request',\n"
        "                                       'responseheaders', 'response', 'error', 'done'))\n"
        "def running():\n"
        "    from mitten_simulation_transport import install_simulation_transport\n"
        "    install_simulation_transport()\n"
        "    engine_hooks['serve_events'](bridge, root / 'events')\n"
        "    assert bridge.classifier.install()\n"
        "    (root / 'spool').mkdir(mode=0o700)\n"
        f"    bridge.start_runtime(str(root / 'spool'), {DEFAULT_LIMITS!r}, os.urandom(32))\n"
        "    assert bridge.spool is not None\n"
        "    bridge.send('ready')\n")
    return harness


def rule(port, path, simulation):
    return dict(id=str(uuid4()), scope="anyApp", enabled=True,
                match=dict(kind="pattern", host="127.0.0.1", port=port, path=path),
                action=dict(simulation=simulation))


def exact_rule(port, path, marker, **action):
    return dict(id=str(uuid4()), scope="anyApp", enabled=True, action=action,
                match=dict(kind="exact", method="POST", url=f"https://127.0.0.1:{port}{target(path, marker)}"))


def publish(app, *rules, revision=1):
    app.ok("setRules", policyRevision=revision, rules=list(rules))


def seen_request(app, marker):
    return app.wait(lambda event: event["type"] == "request" and any(
        name.lower() == "x-mitten-test" and value == marker
        for name, value in event.get("request", {}).get("headers", [])))


def evidence(app, marker, saved, outcome, *, attempt=None, terminal=None):
    flow = seen_request(app, marker)["flowID"]
    scope = "executable" if saved["scope"] == "appPath" else "anyApp"
    match = "exactURL" if saved["match"]["kind"] == "exact" else "hostPath"
    decision = dict(id=saved["id"], scope=scope, match=match, action="simulation", phase="request", outcome=outcome)
    try:
        event = app.wait(lambda event: event.get("flowID") == flow and event.get("ruleDecision") == decision
                         and (terminal is None or event["type"] == terminal), timeout=4)
    except AssertionError as error:
        records = [(item["type"], item.get("ruleDecision"), item.get("simulationAttempt"), item.get("reason"))
                   for item in app.seen() if item.get("flowID") == flow]
        raise AssertionError((marker, decision, records)) from error
    assert event["simulationEvidence"] == saved["action"]["simulation"], event
    if attempt is not None:
        assert type(event.get("simulationAttempt")) is int and event["simulationAttempt"] == attempt, event
    else:
        assert "simulationAttempt" not in event, event
    return event


def target(path, marker):
    return f"{path}?marker={marker}"


def call(port, ca, path, marker, upload=b"", download=0, *, method="POST", url_marker=None):
    with closing(http_client(port, ca, timeout=10)) as client:
        client.connect()
        started = monotonic()
        try:
            client.request(method, target(path, url_marker or marker), upload, {"X-Mitten-Test": marker})
            response = client.getresponse()
        except (http.client.RemoteDisconnected, ConnectionResetError, BrokenPipeError, ssl.SSLEOFError):
            return None, started, monotonic(), None
        headers = monotonic()
        if download:
            assert int(response.getheader("Content-Length")) == download, response.getheaders()
            body = read_progress(response, download)
            assert response.read(1) == b""
        else:
            body = response.read()
        return response.status, started, headers, body


def check_progress(samples, since, rate):
    size, finished = samples[-1]
    middle = next(sample for sample in samples if sample[0] >= size / 2)
    for received, arrived in (middle, (size, finished)):
        expected, elapsed = received / rate, arrived - since
        assert abs(elapsed - expected) <= expected * .2, (rate, received, elapsed, expected, samples)

    # A rescheduled reader can record a slow quarter followed by a fast one.
    # Check cumulative progress against early bursts, with room for one in-flight slice.
    for received, arrived in samples[:-1]:
        assert arrived - since >= (received * .8 - 16 * KIB) / rate, (rate, received, arrived - since, samples)
    return [end - start for (_, start), (_, end) in zip([(0, since), *samples], samples)]


def check_shaping(app, origin, port, ca, marker):
    shaped = marker + "-duplex"
    saved = rule(port, "/duplex", SHAPE)
    latency_only = rule(port, "/latency", dict(mode="shape", latencyMs=SHAPE["latencyMs"]))
    rewrite = exact_rule(port, "/duplex", shaped,
                         rewrite=dict(phase="request", kind="header", name="X-Not-Streamed", value="1", remove=False))
    # The exact request rewrite would win on a buffered request, but can't edit this streamed upload.
    publish(app, rewrite, saved, latency_only)
    delivered, delays = [], []
    for index in range(3):
        baseline = f"{marker}-baseline-{index}"
        delayed = f"{marker}-latency-{index}"
        status, started, _, body = call(port, ca, "/control", baseline)
        assert (status, body) == (200, NORMAL)
        baseline_latency = origin.first(baseline)["headers"] - started
        status, started, _, body = call(port, ca, "/latency", delayed)
        assert (status, body) == (200, NORMAL)
        delays.append(origin.first(delayed)["headers"] - started - baseline_latency)
        evidence(app, delayed, latency_only, "simulated")
        delivered.extend((baseline, delayed))

    configured_delay = SHAPE["latencyMs"] / 1000
    assert abs(median(delays) - configured_delay) <= .1, delays

    control = marker + "-parallel"
    with ThreadPoolExecutor(max_workers=1) as worker:
        pending = worker.submit(call, port, ca, "/duplex", shaped, b"".join(blocks(UPLOAD_SIZE)), DOWNLOAD_SIZE)
        seen_request(app, shaped)
        app.ok("ping")
        status, _, sibling_end, body = call(port, ca, "/control", control)
        assert (status, body) == (200, NORMAL)
        status, started, headers, (content, samples) = pending.result(timeout=12)
    receipt = origin.first(shaped)
    latency = receipt["headers"] - started
    assert latency >= configured_delay - .1, latency
    assert status == 200 and sibling_end < headers, (status, sibling_end, headers)
    assert receipt["upload"] == digest_of(UPLOAD_SIZE) and content == digest_of(DOWNLOAD_SIZE)
    upstream = check_progress(receipt["samples"], receipt["headers"], SHAPE["uploadBytesPerSecond"])
    downstream = check_progress(samples, headers, SHAPE["downloadBytesPerSecond"])
    event = evidence(app, shaped, saved, "simulated")
    assert seen_request(app, shaped)["requestStreamed"]
    for side, size in (("request", UPLOAD_SIZE), ("response", DOWNLOAD_SIZE)):
        def stored(item):
            return item["type"] == "stored" and any(record["flowID"] == event["flowID"] and record["side"] == side
                                                   and record["complete"] and record["bytes"] == size
                                                   for record in item["bodies"])

        app.wait(stored)
    print(f"PASS {shaped} median latency offset {median(delays):.3f}s, duplex admission {latency:.3f}s, "
          f"upload intervals {[round(value, 3) for value in upstream]}, "
          f"download intervals {[round(value, 3) for value in downstream]}", flush=True)
    return delivered + [control, shaped]


def check_precedence(app, port, ca, marker):
    label = marker + "-exact-mock"
    shape = rule(port, "/precedence", dict(mode="shape", latencyMs=1000))
    mock = exact_rule(port, "/precedence", label, mock=dict(status=201, headers=[], body="mock"))
    publish(app, shape, mock)
    status, _, _, body = call(port, ca, "/precedence", label)
    assert (status, body) == (201, b"mock")
    flow = seen_request(app, label)["flowID"]
    response = app.wait(lambda event: event["type"] == "response" and event.get("flowID") == flow)
    assert response["ruleDecision"]["id"] == mock["id"] and response["mocked"], response
    assert all("simulationEvidence" not in item for item in app.seen() if item.get("flowID") == flow)


def check_continue(app, origin, port, ca, marker):
    label = marker + "-continue"
    size, delay = 96 * KIB, 200
    saved = rule(port, "/continue", dict(mode="shape", latencyMs=delay, uploadBytesPerSecond=256 * KIB))
    publish(app, saved)
    with connect(port, ca) as wire:
        headers = (f"POST {target('/continue', label)} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n"
                   f"Expect: 100-continue\r\nContent-Length: {size}\r\nX-Mitten-Test: {label}\r\n\r\n")
        started = monotonic()
        wire.sendall(headers.encode("ascii"))
        with wire.makefile("rb") as interim:
            status = interim.readline()
            assert status.split()[1:2] == [b"100"], status
            while (line := interim.readline()) != b"\r\n":
                assert line, "Proxy closed before the interim response finished"
        assert monotonic() - started >= delay / 1000 - .05
        wire.sendall(b"".join(blocks(size)))
        with http.client.HTTPResponse(wire) as response:
            response.begin()
            assert (response.status, response.read()) == (200, NORMAL)
    assert origin.first(label)["upload"] == digest_of(size)
    evidence(app, label, saved, "simulated")
    return [label]


def h2_request(h2, path, marker):
    return h2.request(target(path, marker), marker)


def h2_normal(h2, path, marker):
    stream = h2_request(h2, path, marker)
    assert h2.body(stream) == {"origin": True}


def check_slow_reader(app, origin, port, h2, marker):
    saved = rule(port, "/slow-reader", dict(mode="shape", downloadBytesPerSecond=512 * KIB))
    publish(app, saved)
    shaped, sibling = marker + "-slow-reader", marker + "-same-socket"
    stream = h2_request(h2, "/slow-reader", shaped)
    state = h2.streams[stream]
    h2.pump(lambda: len(state["data"]) == H2_WINDOW)
    h2_normal(h2, "/control", sibling)
    app.ok("ping")
    sleep(.5)
    sent = origin.first(shaped)["sent"]
    assert len(state["data"]) == H2_WINDOW and not state["ended"] and sent < SLOW_SIZE // 2, (len(state["data"]), sent)
    evidence(app, shaped, saved, "simulated")

    # Disabling the simulation releases the byte pacing, while the receive window still governs delivery.
    publish(app)
    evidence(app, shaped, saved, "cancelled")
    h2.open_window(0, SLOW_SIZE)
    h2.open_window(stream, SLOW_SIZE - H2_WINDOW)
    h2.pump(lambda: state["ended"], timeout=8)
    assert len(state["data"]) == SLOW_SIZE and sha256(state["data"]).hexdigest() == digest_of(SLOW_SIZE)
    wait_for(lambda: origin.first(shaped)["sent"] == SLOW_SIZE, attempts=20)
    del h2.streams[stream]

    publish(app, saved)
    interrupted, after_reset = marker + "-slow-reader-reset", marker + "-after-reader-reset"
    stream = h2_request(h2, "/slow-reader", interrupted)
    h2.pump(lambda: len(h2.streams[stream]["data"]) == H2_WINDOW)
    h2.reset(stream)
    evidence(app, interrupted, saved, "cancelled")
    h2_normal(h2, "/control", after_reset)
    assert origin.first(interrupted)["sent"] < SLOW_SIZE

    print(f"PASS {shaped} received {H2_WINDOW} bytes with its window held and origin wrote {sent}. "
          "Disabling the rule drained the full body. The sibling completed during the hold and after a reader reset.", flush=True)
    return [shaped, sibling, interrupted, after_reset]


def check_faults(app, origin, port, ca, h2, marker):
    offline = rule(port, "/offline", dict(mode="offline"))
    timeout = rule(port, "/timeout", dict(mode="timeout", timeoutMs=700))
    drop = rule(port, "/drop", dict(mode="drop"))
    publish(app, offline, timeout, drop)
    for path, selected, want_status, outcome in (("/offline", offline, 503, "offline"),
                                                 ("/timeout", timeout, None, "timedOut"),
                                                 ("/drop", drop, None, "dropped")):
        label = marker + path.replace("/", "-")
        status, start, ended, _ = call(port, ca, path, label)
        assert status == want_status and origin.first(label) is None, (label, status, origin.first(label))
        if selected is timeout:
            assert .62 <= ended - start <= 2.5, (label, start, ended)
        event = evidence(app, label, selected, outcome)
        if selected is offline:
            response = app.wait(lambda item: item["type"] == "response" and item.get("flowID") == event["flowID"])
            assert "timing" not in response, response
    label, sibling = marker + "-h2-drop", marker + "-h2-after-drop"
    stream = h2_request(h2, "/drop", label)
    h2.pump(lambda: h2.streams[stream]["reset"] is not None)
    assert not h2.streams[stream]["headers"]
    evidence(app, label, drop, "dropped")
    h2_normal(h2, "/control", sibling)
    print(f"PASS {marker} offline 503, timed timeout, H1 close and H2 stream reset; all have zero origin receipts", flush=True)
    return [sibling]


def check_attempt_recovery(app, origin, port, ca, marker, root):
    saved = rule(port, "/duplex", dict(mode="offline", attemptLimit=2))
    fallback = dict(saved, id=str(uuid4()), match=dict(saved["match"], path="/dup*"),
                    action=dict(mock=dict(status=201, headers=[], body="fallback")))
    publish(app, fallback, saved)
    delivered = []

    first = marker + "-retry-first"
    status, _, _, _ = call(port, ca, "/duplex", first)
    assert status == 503 and origin.first(first) is None
    evidence(app, first, saved, "offline", attempt=1, terminal="response")

    # A different publication and a different client executable share the same All Apps activation.
    unrelated = rule(port, "/unrelated", dict(mode="drop", attemptLimit=1))
    publish(app, unrelated, fallback, saved)
    second = marker + "-retry-second"
    (root / "other-client").touch()
    try:
        status, _, _, _ = call(port, ca, "/duplex", second)
        assert status == 503 and origin.first(second) is None
        assert seen_request(app, second)["ruleExecutablePath"] == OTHER_EXECUTABLE
        evidence(app, second, saved, "offline", attempt=2, terminal="response")
    finally:
        (root / "other-client").unlink()

    # Recovery is a normal buffered or streamed upload. The lower-priority mock remains fenced.
    for name, raw in (("buffered", BLOCK[:99]), ("streamed", b"".join(blocks(UPLOAD_SIZE)))):
        label = f"{marker}-retry-{name}"
        status, started, headers, (digest, _) = call(port, ca, "/duplex", label, raw, DOWNLOAD_SIZE)
        receipt = origin.first(label)
        assert status == 200 and digest == digest_of(DOWNLOAD_SIZE), (label, status, digest)
        assert receipt["upload"] == sha256(raw).hexdigest(), receipt
        assert started <= receipt["headers"] <= headers, (started, receipt, headers)
        event = evidence(app, label, saved, "passedThrough", attempt=3, terminal="response")
        assert event["status"] == 200 and not event["mocked"], event
        assert event["timing"]["responseEnd"] == event["ended"], event
        assert bool(seen_request(app, label).get("requestStreamed")) == (name == "streamed")
        delivered.append(label)

    # Each publication is acknowledged before traffic runs. Disable exposes the fallback and Enable resets the counter.
    publish(app, unrelated, fallback, dict(saved, enabled=False))
    disabled = marker + "-retry-disabled"
    status, _, _, body = call(port, ca, "/duplex", disabled)
    assert (status, body) == (201, b"fallback") and origin.first(disabled) is None
    flow = seen_request(app, disabled)["flowID"]
    response = app.wait(lambda event: event["type"] == "response" and event.get("flowID") == flow)
    assert response["ruleDecision"]["id"] == fallback["id"] and "simulationAttempt" not in response, response
    publish(app, unrelated, fallback, saved)
    restarted = marker + "-retry-reenabled"
    assert call(port, ca, "/duplex", restarted)[0] == 503 and origin.first(restarted) is None
    evidence(app, restarted, saved, "offline", attempt=1, terminal="response")
    print(f"PASS {marker} offline attempts 1, 2, 3, 3, Disable/Enable back to 1. "
          "Two recovered origin receipts preserve buffered and streamed bytes; the fallback mock runs only while disabled.",
          flush=True)
    return delivered


def check_attempt_scope(app, origin, port, ca, marker, root):
    url_marker = marker + "-exact-url"
    saved = exact_rule(port, "/exact-attempt", url_marker, simulation=dict(mode="offline", attemptLimit=2))
    saved.update(scope="appPath", executablePath=EXECUTABLE)
    publish(app, saved)
    delivered = []

    def miss(name, *, method="POST", selected_url=url_marker, executable=EXECUTABLE):
        label = f"{marker}-exact-{name}"
        status, _, _, body = call(port, ca, "/exact-attempt", label, method=method, url_marker=selected_url)
        assert (status, body) == (200, NORMAL)
        request = seen_request(app, label)
        assert request["ruleExecutablePath"] == executable and request["method"] == method, request
        app.wait(lambda event: event["type"] == "response" and event.get("flowID") == request["flowID"])
        assert all("simulationEvidence" not in event and "simulationAttempt" not in event
                   for event in app.seen() if event.get("flowID") == request["flowID"])
        delivered.append(label)

    miss("url-miss", selected_url=marker + "-different-query")
    miss("method-miss", method="GET")
    first = marker + "-exact-first"
    assert call(port, ca, "/exact-attempt", first, url_marker=url_marker)[0] == 503 and origin.first(first) is None
    evidence(app, first, saved, "offline", attempt=1, terminal="response")

    (root / "other-client").touch()
    try:
        miss("executable-miss", executable=OTHER_EXECUTABLE)
    finally:
        (root / "other-client").unlink()
    second, recovered = marker + "-exact-second", marker + "-exact-recovered"
    assert call(port, ca, "/exact-attempt", second, url_marker=url_marker)[0] == 503 and origin.first(second) is None
    evidence(app, second, saved, "offline", attempt=2, terminal="response")
    status, _, _, body = call(port, ca, "/exact-attempt", recovered, url_marker=url_marker)
    assert (status, body) == (200, NORMAL)
    evidence(app, recovered, saved, "passedThrough", attempt=3, terminal="response")
    delivered.append(recovered)
    print(f"PASS {marker} exact URL, method and verified executable isolation. Only the two matching requests failed.", flush=True)
    return delivered


def check_attempt_concurrency(app, origin, port, ca, h2, marker):
    timeout_ms = 1500
    timeout = rule(port, "/attempt-timeout", dict(mode="timeout", timeoutMs=timeout_ms, attemptLimit=2))
    drop = rule(port, "/attempt-drop", dict(mode="drop", attemptLimit=1))
    publish(app, timeout, drop)
    cancelled = marker + "-attempt-cancelled"
    stream = h2_request(h2, "/attempt-timeout", cancelled)
    seen_request(app, cancelled)
    h2.reset(stream)
    evidence(app, cancelled, timeout, "cancelled", attempt=1, terminal="error")
    assert origin.first(cancelled) is None

    # Several requests share one downstream connection while the second timeout is held.
    streams = {}
    for index in range(4):
        label = f"{marker}-attempt-concurrent-{index}"
        streams[h2_request(h2, "/attempt-timeout", label)] = label

    def complete(stream):
        return h2.streams[stream]["ended"] or h2.streams[stream]["reset"] is not None

    h2.pump(lambda: all(complete(stream) for stream in streams))
    failed = [stream for stream in streams if h2.streams[stream]["reset"] is not None]
    assert len(failed) == 1, {stream: h2.streams[stream] for stream in streams}
    [failed_stream] = failed
    timed_out = streams[failed_stream]
    assert not h2.streams[failed_stream]["headers"] and origin.first(timed_out) is None
    event = evidence(app, timed_out, timeout, "timedOut", attempt=2, terminal="error")
    elapsed = event["ended"] - event["started"]
    assert timeout_ms / 1000 - .1 <= elapsed <= 4, event
    delivered = []
    for stream, label in streams.items():
        if stream != failed_stream:
            assert bytes(h2.streams[stream]["data"]) == NORMAL, h2.streams[stream]
            response = evidence(app, label, timeout, "passedThrough", attempt=3, terminal="response")
            assert response["ended"] < event["ended"], (response, event)
            delivered.append(label)

    dropped, recovered = marker + "-attempt-dropped", marker + "-attempt-drop-recovered"
    stream = h2_request(h2, "/attempt-drop", dropped)
    h2.pump(lambda: h2.streams[stream]["reset"] is not None)
    assert not h2.streams[stream]["headers"] and origin.first(dropped) is None
    evidence(app, dropped, drop, "dropped", attempt=1, terminal="error")
    h2_normal(h2, "/attempt-drop", recovered)
    evidence(app, recovered, drop, "passedThrough", attempt=2, terminal="response")
    cross_connection = marker + "-attempt-drop-h1"
    status, _, _, body = call(port, ca, "/attempt-drop", cross_connection)
    assert (status, body) == (200, NORMAL)
    evidence(app, cross_connection, drop, "passedThrough", attempt=2, terminal="response")
    print(f"PASS {marker} one cancelled and one {elapsed:.3f}s timeout use both slots. "
          "Three overlapping HTTP/2 siblings recovered before the timeout. Drop recovered on HTTP/2 and HTTP/1.1.",
          flush=True)
    return delivered + [recovered, cross_connection]


def check_admission(app, port, h2, marker):
    limit = rule(port, "/pending", PENDING)
    probe = rule(port, "/probe", dict(mode="shape", latencyMs=20))
    publish(app, limit, probe)
    streams = {}
    for index in range(ADMISSION_LIMIT + 1):
        label = f"{marker}-limit-{index}"
        streams[h2_request(h2, "/pending", label)] = label

    def rejected():
        return [stream for stream in streams if h2.streams[stream]["reset"] is not None]

    h2.pump(rejected)
    [refused] = rejected()
    evidence(app, streams[refused], limit, "unavailable")
    assert all(not h2.streams[stream]["headers"] for stream in streams)
    control = marker + "-capacity-control"
    h2_normal(h2, "/control", control)

    # A reset returns one slot while all the other timeout holds are still pending.
    cancelled = next(stream for stream in streams if stream != refused)
    flow = seen_request(app, streams[cancelled])["flowID"]
    h2.reset(cancelled)
    app.wait(lambda event: event["type"] == "error" and event.get("flowID") == flow)
    capacity = marker + "-capacity-restored"
    h2_normal(h2, "/probe", capacity)
    evidence(app, capacity, probe, "simulated")

    publish(app)
    h2.pump(lambda: all(stream == cancelled or h2.streams[stream]["reset"] is not None for stream in streams))
    for stream, label in streams.items():
        if stream not in (refused, cancelled):
            evidence(app, label, limit, "cancelled")
    print(f"PASS {marker} {ADMISSION_LIMIT + 1} same-socket holds refuse one stream. "
          "Control, reset, capacity recovery and rule removal succeeded.", flush=True)
    return [control, capacity]


def check_pause_and_stop(app, port, ca, h2, marker, capture_policy, proxy, root, origin, origin_ca):
    pending = rule(port, "/pending", dict(PENDING, attemptLimit=2))
    publish(app, pending)
    held = marker + "-pause-held"
    stream = h2_request(h2, "/pending", held)
    seen_request(app, held)
    app.ok("setPolicy", **dict(capture_policy, revision=2, paused=True))
    h2.pump(lambda: h2.streams[stream]["reset"] is not None)
    evidence(app, held, pending, "cancelled", attempt=1, terminal="error")
    paused = marker + "-while-paused"
    h2_normal(h2, "/pending", paused)
    assert all(not event.get("url", "").endswith(f"?marker={paused}") for event in app.seen())
    app.ok("setPolicy", **dict(capture_policy, revision=3))
    publish(app, pending, revision=3)

    revoked = marker + "-approval-revoked"
    with ThreadPoolExecutor(max_workers=1) as worker:
        waiting = worker.submit(call, port, ca, "/pending", revoked)
        seen_request(app, revoked)
        app.ok("setPolicy", **dict(capture_policy, revision=4, httpsDomains=[]))
        assert waiting.result(timeout=5)[0] is None
        evidence(app, revoked, pending, "cancelled", attempt=2, terminal="error")
    app.ok("setPolicy", **dict(capture_policy, revision=5))
    publish(app, pending, revision=5)
    recovered = marker + "-after-resume"
    status, _, _, body = call(port, ca, "/pending", recovered)
    assert (status, body) == (200, NORMAL)
    evidence(app, recovered, pending, "passedThrough", attempt=3, terminal="response")

    pending = rule(port, "/pending", PENDING)
    publish(app, pending, revision=5)
    halted = marker + "-stop-held"
    with ThreadPoolExecutor(max_workers=1) as worker:
        waiting = worker.submit(call, port, ca, "/pending", halted)
        seen_request(app, halted)
        app.close()
        assert waiting.result(timeout=5)[0] is None
    assert proxy.wait(timeout=6) == 0 and (root / "quiesced").exists()
    direct = marker + "-after-stop"
    status, _, _, body = call(origin.server_port, origin_ca, "/pending", direct)
    assert (status, body) == (200, NORMAL)
    print(f"PASS {marker} Pause and HTTPS revocation cancelled attempts 1 and 2. "
          "Paused traffic passed through, recovery remained active, and marked direct traffic resumed after Stop.", flush=True)
    return [paused, recovered, direct]


def run(engine):
    with ExitStack() as resources:
        root = fixture_root(resources, "mitten-simulation-")
        log = root / "engine.log"
        resources.enter_context(log_tail(log, "network simulation engine log", size=None))
        origin_ca, key = self_signed(root, "origin", "IP:127.0.0.1", "127.0.0.1")
        origin = serve(resources, Origin(origin_ca, key))
        port = lease_port(resources)
        listener = event_listener(resources, root / "events", timeout=30)
        capture_policy = policy(domains=["127.0.0.1"])
        harness = write_harness(root, capture_policy)
        proxy = spawn_engine(resources, [engine, "--mode", f"reverse:https://127.0.0.1:{origin.server_port}@127.0.0.1:{port}",
                                         "--set", "flow_detail=0",
                                         "--set", "connection_strategy=lazy", "--set", "keep_host_header=true",
                                         "--set", f"ssl_verify_upstream_trusted_ca={origin_ca}", "--set", "stream_large_bodies=64k",
                                         "--set", f"confdir={root / 'conf'}", "-s", harness], log)
        app = App(resources.enter_context(listener.accept()[0]))
        app.expect(lambda event: event["type"] == "ready", timeout=30)
        ca = root / "conf/mitmproxy-ca-cert.pem"
        marker = secrets.token_hex(6)
        delivered = check_shaping(app, origin, port, ca, marker)
        check_precedence(app, port, ca, marker)
        delivered += check_continue(app, origin, port, ca, marker)
        delivered += check_attempt_recovery(app, origin, port, ca, marker, root)
        delivered += check_attempt_scope(app, origin, port, ca, marker, root)
        with closing(H2(port, ca, window=H2_WINDOW)) as h2:
            delivered += check_slow_reader(app, origin, port, h2, marker)
            delivered += check_faults(app, origin, port, ca, h2, marker)
            delivered += check_attempt_concurrency(app, origin, port, ca, h2, marker)
            delivered += check_admission(app, port, h2, marker)
            delivered += check_pause_and_stop(app, port, ca, h2, marker, capture_policy, proxy, root, origin, origin_ca)
        assert origin.counts() == Counter(delivered), origin.counts()
        assert_clean_log(log)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("engine")
    run(parser.parse_args().engine)
