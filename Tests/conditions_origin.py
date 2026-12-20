"""Exercise saved request conditions across real HTTP/1.1 and HTTP/2 exchanges."""
import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, closing
import http.server
import secrets
from time import monotonic
from urllib.parse import urlsplit
from uuid import uuid4

from control_origin import App
from h2_client import H2
from network_simulation_origin import (EXECUTABLE, NORMAL, Origin as ReceiptOrigin, evidence as simulation_evidence,
                                       publish, rule as simulation_rule, seen_request, write_harness)
from origin_helpers import (assert_clean_log, event_listener, fixture_root, http_client, lease_port, log_tail,
                            policy, self_signed, serve, spawn_engine)

JSON = "application/json"
SHIP = b'{"operationName":"ShipOrder"}'
OTHER = b'{"operationName":"ReadOrder"}'
HIGH = b'{"quantity":101}'
LOW = b'{"quantity":100}'
OFFLINE = b"Mitten is simulating an offline connection.\n"
SHAPED = b"x" * (48 * 1024)


def item(source, name, comparison, value=None):
    fields = dict(source=source, name=name, comparison=comparison)
    if value is not None:
        fields["value"] = value
    return fields


def conditions(*items, mode="all"):
    return dict(mode=mode, items=list(items))


def rule(port, path, predicates, **action):
    return dict(id=str(uuid4()), scope="anyApp", enabled=True, conditions=predicates,
                match=dict(kind="pattern", method="POST", host="127.0.0.1", port=port, path=path), action=action)


def mock(port, path, predicates, status=201, body="conditional"):
    return rule(port, path, predicates, mock=dict(status=status, headers=[], body=body))


def target(path, marker, query=""):
    return f"{path}?marker={marker}" + (f"&{query}" if query else "")


class OriginHandler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_POST(self):
        self.connection.settimeout(8)
        receipt = self.server.arrive(self.headers.get("X-Mitten-Test"))
        body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        self.server.update(receipt, body=body, flag=self.headers.get("X-Flag"), path=self.path)
        shaped = urlsplit(self.path).path == "/shape"
        reply = SHAPED if shaped else NORMAL
        self.send_response(200)
        self.send_header("Content-Type", "application/octet-stream" if shaped else JSON)
        self.send_header("Content-Length", str(len(reply)))
        self.send_header("X-Flag", "origin")
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(reply)

    def log_message(self, *_):
        pass


class Origin(ReceiptOrigin):
    def __init__(self, cert, key):
        super().__init__(cert, key)
        self.RequestHandlerClass = OriginHandler


class ConditionalH2(H2):
    """Use the existing fixture's framing and response reader with controlled request bodies."""

    def begin(self, path, marker, body, query="", content_type=JSON):
        stream, self.next_id = self.next_id, self.next_id + 2
        self.streams[stream] = dict(headers=False, data=bytearray(), ended=False, reset=None)
        headers = [(b":method", b"POST"), (b":scheme", b"https"), (b":path", target(path, marker, query).encode()),
                   (b":authority", f"127.0.0.1:{self.port}".encode()), (b"content-type", content_type.encode()),
                   (b"content-length", str(len(body)).encode()), (b"x-mitten-test", marker.encode())]
        self.sock.sendall(self.frame(0x1, 0x4, stream, self.hpack(headers)))
        return stream

    def finish(self, stream, body):
        self.sock.sendall(self.frame(0x0, 0x1, stream, body))

    def exchange(self, path, marker, body, query=""):
        stream = self.begin(path, marker, body, query)
        self.finish(stream, body)
        return self.result(stream)

    def result(self, stream):
        state = self.streams[stream]
        self.pump(lambda: state["ended"] or state["reset"] is not None)
        return state


class Fixture:
    def __init__(self, app, origin, port, ca, root, marker):
        self.app, self.origin, self.port, self.ca, self.root, self.marker = app, origin, port, ca, root, marker
        self.delivered = []

    def label(self, suffix):
        return f"{self.marker}-{suffix}"

    def h1(self, path, marker, body, query="", *, content_type=JSON, headers=None):
        with closing(http_client(self.port, self.ca, timeout=8)) as client:
            client.connect()
            started = monotonic()
            client.request("POST", target(path, marker, query), body,
                           {"Content-Type": content_type, "X-Mitten-Test": marker, **(headers or {})})
            response = client.getresponse()
            return response.status, response.read(), response.getheader("X-Flag"), started, monotonic()

    def flow(self, marker):
        return seen_request(self.app, marker)["flowID"]

    def response(self, marker):
        flow = self.flow(marker)
        return self.app.wait(lambda event: event["type"] == "response" and event.get("flowID") == flow)

    def reached(self, marker, body, flag=None):
        receipt = self.origin.first(marker)
        assert receipt is not None and receipt["body"] == body and receipt["flag"] == flag, (marker, receipt)
        self.delivered.append(marker)
        return receipt

    def missed(self, marker, body):
        response = self.response(marker)
        flow = response["flowID"]
        assert not any("ruleDecision" in event or "simulationAttempt" in event or event["type"] == "paused"
                       for event in self.app.seen() if event.get("flowID") == flow), (marker, response)
        self.reached(marker, body)

    def mock_hit(self, marker, saved, status):
        response = self.response(marker)
        assert response["status"] == status and response["mocked"], response
        assert response["ruleDecision"]["id"] == saved["id"] and response["ruleDecision"]["action"] == "mock", response
        assert self.origin.first(marker) is None, marker

    def count(self):
        assert self.origin.counts() == Counter(self.delivered), self.origin.counts()


def check_mocks(fixture, h2):
    app, port = fixture.app, fixture.port
    predicates = conditions(item("json", "$.operationName", "equals", "ShipOrder"),
                            item("header", "Authorization", "missing"), item("query", "region", "equals", "EU+West"))
    saved = mock(port, "/graphql", predicates)
    saved.update(scope="appPath", executablePath=EXECUTABLE)
    publish(app, saved)
    query = "region=EU+West"
    hit = fixture.label("graphql-match")
    assert fixture.h1("/graphql", hit, SHIP, query)[:2] == (201, b"conditional")
    fixture.mock_hit(hit, saved, 201)

    # Every request shares the rule's target except the deliberately different URL.
    cases = [
        ("operation", "/graphql", OTHER, query, JSON, {}),
        ("authorization", "/graphql", SHIP, query, JSON, {"Authorization": "fixture"}),
        ("query", "/graphql", SHIP, "region=EU%20West", JSON, {}),
        ("duplicate-json", "/graphql", b'{"operationName":"ShipOrder","operationName":"ShipOrder"}', query, JSON, {}),
        ("malformed-json", "/graphql", b'{"operationName":"ShipOrder"', query, JSON, {}),
        ("wrong-type", "/graphql", SHIP, query, "text/plain", {}),
        ("streamed", "/graphql", b" " * (70 * 1024) + SHIP, query, JSON, {}),
        ("url", "/other", SHIP, query, JSON, {}),
    ]
    for name, path, body, raw_query, content_type, headers in cases:
        label = fixture.label("graphql-" + name)
        assert fixture.h1(path, label, body, raw_query, content_type=content_type, headers=headers)[:2] == (200, NORMAL), label
        fixture.missed(label, body)

    label = fixture.label("graphql-executable")
    (fixture.root / "other-client").touch()
    try:
        assert fixture.h1("/graphql", label, SHIP, query)[:2] == (200, NORMAL)
        fixture.missed(label, SHIP)
    finally:
        (fixture.root / "other-client").unlink()

    # A true header/query condition can satisfy Any even when JSON evidence is unavailable.
    any_rule = mock(port, "/any", conditions(item("json", "$.operationName", "missing"),
                                            item("query", "allowed", "equals", "yes"), mode="any"))
    fallback = dict(any_rule, id=str(uuid4()), action=dict(mock=dict(status=202, headers=[], body="fallback")))
    del fallback["conditions"]
    publish(app, any_rule, fallback)
    label = fixture.label("any-match")
    state = h2.exchange("/any", label, b"not json", "allowed=yes")
    assert state["ended"] and bytes(state["data"]) == b"conditional", state
    fixture.mock_hit(label, any_rule, 201)
    label = fixture.label("any-fallback")
    state = h2.exchange("/any", label, b"not json")
    assert state["ended"] and bytes(state["data"]) == b"fallback", state
    fixture.mock_hit(label, fallback, 202)

    # A malformed replacement must not remove or silently broaden the accepted predicates.
    refused = dict(any_rule, conditions={"mode": "any", "items": []})
    app.refused("setRules", policyRevision=1, rules=[refused, fallback])
    label = fixture.label("invalid-replacement")
    state = h2.exchange("/any", label, b"not json")
    assert state["ended"] and bytes(state["data"]) == b"fallback", state
    fixture.mock_hit(label, fallback, 202)


def check_breakpoints(fixture):
    app, port = fixture.app, fixture.port
    saved = rule(port, "/rpc", conditions(item("json", "$.method", "equals", "createPatient")),
                 **{"break": ["request", "response"]})
    publish(app, saved)
    miss = fixture.label("rpc-miss")
    unchanged = b'{"method":"lookupPatient"}'
    assert fixture.h1("/rpc", miss, unchanged)[:2] == (200, NORMAL)
    fixture.missed(miss, unchanged)

    hit = fixture.label("rpc-break")
    initial = b'{"method":"createPatient"}'
    with ThreadPoolExecutor(max_workers=1) as worker:
        pending = worker.submit(fixture.h1, "/rpc", hit, initial)
        flow = fixture.flow(hit)
        request = app.expect(lambda event: event["type"] == "paused" and event["flowID"] == flow)
        assert request["phase"] == "request" and request["ruleDecision"]["id"] == saved["id"], request
        assert fixture.origin.first(hit) is None and not pending.done()
        hold = request["hold"]
        assert hold["body"].encode() == initial, hold
        # The response phase remains conditional on the original request, even after an edit.
        app.ok("resume", flowID=flow, phase="request",
               edits=dict(method=hold["method"], url=hold["url"], headers=hold["headers"], body=unchanged.decode()))
        app.released(flow, "resume")
        response = app.expect(lambda event: event["type"] == "paused" and event["flowID"] == flow)
        assert response["phase"] == "response" and response["ruleDecision"]["id"] == saved["id"], response
        fixture.reached(hit, unchanged)
        app.ok("resume", flowID=flow, phase="response")
        app.released(flow, "resume")
        assert pending.result(timeout=8)[:2] == (200, NORMAL)


def check_rewrites(fixture):
    app, port = fixture.app, fixture.port
    predicates = conditions(item("json", "$.quantity", "greaterThan", "100"))
    request = rule(port, "/rewrite-request", predicates,
                   rewrite=dict(phase="request", kind="header", name="X-Flag", value="rewritten", remove=False))
    response = rule(port, "/rewrite-response", predicates,
                    rewrite=dict(phase="response", kind="header", name="X-Flag", value="rewritten", remove=False))
    publish(app, request, response)
    for phase, saved in (("request", request), ("response", response)):
        path = saved["match"]["path"]
        miss = fixture.label("rewrite-" + phase + "-miss")
        assert fixture.h1(path, miss, LOW)[:3] == (200, NORMAL, "origin")
        fixture.missed(miss, LOW)
        hit = fixture.label("rewrite-" + phase + "-match")
        assert fixture.h1(path, hit, HIGH)[:3] == (200, NORMAL, "rewritten" if phase == "response" else "origin")
        fixture.reached(hit, HIGH, flag="rewritten" if phase == "request" else None)
        flow = fixture.flow(hit)
        event = app.wait(lambda event: event.get("flowID") == flow and event["type"] == phase
                         and "rewriteEvidence" in event)
        assert event["ruleDecision"]["id"] == saved["id"] and event["ruleDecision"]["outcome"] == "rewritten", event


def check_replacements(fixture, h2):
    app, port = fixture.app, fixture.port
    original = mock(port, "/changing", conditions(item("json", "$.operationName", "equals", "ShipOrder")))
    replacement = dict(original, conditions=conditions(item("json", "$.operationName", "equals", "ReadOrder")))
    for body, suffix in ((SHIP, "old-match"), (OTHER, "new-match")):
        publish(app, original)
        label = fixture.label("changing-" + suffix)
        stream = h2.begin("/changing", label, body)
        fixture.flow(label)  # Complete headers admitted; the body has not been sent.
        publish(app, replacement)
        h2.finish(stream, body)
        state = h2.result(stream)
        assert state["ended"] and bytes(state["data"]) == NORMAL, state
        fixture.missed(label, body)
    label = fixture.label("changing-after")
    state = h2.exchange("/changing", label, OTHER)
    assert state["ended"] and bytes(state["data"]) == b"conditional", state
    fixture.mock_hit(label, replacement, 201)


def check_simulations(fixture, h2):
    app, port = fixture.app, fixture.port
    predicates = conditions(item("json", "$.quantity", "greaterThan", "100"))
    saved = dict(simulation_rule(port, "/simulate", dict(mode="offline", attemptLimit=2)), conditions=predicates)
    publish(app, saved)

    def h1_case(suffix, body, status, *, attempt=None, outcome=None):
        label = fixture.label(suffix)
        assert fixture.h1("/simulate", label, body)[:2] == (status, NORMAL if status == 200 else OFFLINE), label
        if outcome:
            simulation_evidence(app, label, saved, outcome, attempt=attempt, terminal="response")
            if status == 200:
                fixture.reached(label, body)
            else:
                assert fixture.origin.first(label) is None, label
        else:
            fixture.missed(label, body)

    def h2_case(suffix, body, response, *, attempt=None, outcome=None):
        label = fixture.label(suffix)
        state = h2.exchange("/simulate", label, body)
        assert state["ended"] and bytes(state["data"]) == response, state
        if outcome:
            simulation_evidence(app, label, saved, outcome, attempt=attempt, terminal="response")
            if response == NORMAL:
                fixture.reached(label, body)
            else:
                assert fixture.origin.first(label) is None, label
        else:
            fixture.missed(label, body)

    h1_case("sim-h1-miss", LOW, 200)
    h1_case("sim-h1-fail", HIGH, 503, attempt=1, outcome="offline")
    h2_case("sim-h2-miss", LOW, NORMAL)
    h2_case("sim-h2-fail", HIGH, OFFLINE, attempt=2, outcome="offline")
    h2_case("sim-h2-recover", HIGH, NORMAL, attempt=3, outcome="passedThrough")
    h1_case("sim-h1-recover", HIGH, 200, attempt=3, outcome="passedThrough")

    # Editing just the predicates starts a new counted activation; prior misses consume no slot.
    saved = dict(saved, conditions=conditions(item("json", "$.quantity", "lessThan", "101")))
    publish(app, saved)
    h1_case("sim-after-edit-miss", HIGH, 200)
    h2_case("sim-after-edit-fail", LOW, OFFLINE, attempt=1, outcome="offline")

    # A late HTTP/2 failure resets only its own stream, and recovery can reuse the same peer.
    drop = dict(simulation_rule(port, "/drop", dict(mode="drop", attemptLimit=1)), conditions=predicates)
    publish(app, drop)
    hit, sibling = fixture.label("drop-hit"), fixture.label("drop-sibling")
    pending = h2.begin("/drop", hit, HIGH)
    other = h2.begin("/drop", sibling, LOW)
    h2.finish(pending, HIGH)
    h2.finish(other, LOW)
    state = h2.result(pending)
    assert state["reset"] is not None and not state["headers"], state
    simulation_evidence(app, hit, drop, "dropped", attempt=1, terminal="error")
    assert fixture.origin.first(hit) is None
    state = h2.result(other)
    assert state["ended"] and bytes(state["data"]) == NORMAL, state
    fixture.missed(sibling, LOW)
    recovered = fixture.label("drop-recovered")
    state = h2.exchange("/drop", recovered, HIGH)
    assert state["ended"] and bytes(state["data"]) == NORMAL, state
    simulation_evidence(app, recovered, drop, "passedThrough", attempt=2, terminal="response")
    fixture.reached(recovered, HIGH)


def check_shaping(fixture, h2):
    app, port = fixture.app, fixture.port
    saved = dict(simulation_rule(port, "/shape", dict(mode="shape", latencyMs=350, downloadBytesPerSecond=32 * 1024)),
                 conditions=conditions(item("json", "$.quantity", "greaterThan", "100")))
    publish(app, saved)
    invalid = dict(saved, action=dict(simulation=dict(saved["action"]["simulation"], uploadBytesPerSecond=32 * 1024)))
    app.refused("setRules", policyRevision=1, rules=[invalid])
    miss = fixture.label("shape-miss")
    assert fixture.h1("/shape", miss, LOW)[:2] == (200, SHAPED)
    fixture.missed(miss, LOW)
    for protocol in ("h1", "h2"):
        label = fixture.label("shape-" + protocol)
        if protocol == "h1":
            status, body, _, started, finished = fixture.h1("/shape", label, HIGH)
            assert (status, body) == (200, SHAPED)
        else:
            started = monotonic()
            state = h2.exchange("/shape", label, HIGH)
            finished = monotonic()
            assert state["ended"] and bytes(state["data"]) == SHAPED, state
        receipt = fixture.reached(label, HIGH)
        # Allow scheduler variance and a transport slice of immediate DATA credit.
        assert receipt["headers"] - started >= .28, (label, receipt["headers"] - started)
        assert finished - receipt["headers"] >= .7, (label, finished - receipt["headers"])
        simulation_evidence(app, label, saved, "simulated")
        print(f"PASS {label}: admission {receipt['headers'] - started:.3f}s, response {finished - receipt['headers']:.3f}s",
              flush=True)


def run(engine):
    with ExitStack() as resources:
        root = fixture_root(resources, "mitten-conditions-")
        log = root / "engine.log"
        resources.enter_context(log_tail(log, "request conditions engine log", size=None))
        origin_ca, key = self_signed(root, "origin", "IP:127.0.0.1", "127.0.0.1")
        origin = serve(resources, Origin(origin_ca, key))
        port = lease_port(resources)
        listener = event_listener(resources, root / "events", timeout=30)
        harness = write_harness(root, policy(domains=["127.0.0.1"]))
        proxy = spawn_engine(resources, [engine, "--mode", f"reverse:https://127.0.0.1:{origin.server_port}@127.0.0.1:{port}",
                                         "--set", "flow_detail=0", "--set", "connection_strategy=lazy",
                                         "--set", "keep_host_header=true", "--set", f"ssl_verify_upstream_trusted_ca={origin_ca}",
                                         "--set", "stream_large_bodies=64k", "--set", f"confdir={root / 'conf'}", "-s", harness], log)
        app = App(resources.enter_context(listener.accept()[0]))
        app.expect(lambda event: event["type"] == "ready", timeout=30)
        ca = root / "conf/mitmproxy-ca-cert.pem"
        marker = secrets.token_hex(6)
        print(f"Request conditions wire fixture marker {marker}", flush=True)
        fixture = Fixture(app, origin, port, ca, root, marker)
        with closing(ConditionalH2(port, ca)) as h2:
            h2.open_window(0, 1024 * 1024)
            check_mocks(fixture, h2)
            check_breakpoints(fixture)
            check_rewrites(fixture)
            check_replacements(fixture, h2)
            check_simulations(fixture, h2)
            check_shaping(fixture, h2)
        fixture.count()
        assert_clean_log(log, proxy)
        print(f"PASS marker {marker}: {len(fixture.delivered)} origin receipts, each exactly once. "
              "Conditional mock, breakpoint, rewrite, replacement, and HTTP/1.1 + HTTP/2 simulation checks passed.", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("engine")
    run(parser.parse_args().engine)
