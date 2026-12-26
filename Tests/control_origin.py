"""Drive the shipped addon's control channel through the pinned engine against Parcel on loopback.

Run with the branch-built mitmdump path. The test plays the app: it owns the event
socket, sends breakpoint commands and reads the engine's events. A reverse proxy mounts
the addon's HTTP hooks and its command reader in front of a fixed loopback origin. The
native capture lifecycle and Network Extension acceptance run in the guest.
"""
import argparse
import contextlib
import http.client
import json
import os
from pathlib import Path
import secrets
import select
import socket
import ssl
import subprocess
import sys
import threading
import time

from h2_client import H2
from origin_helpers import (DEFAULT_LIMITS, ENGINE_HOOKS, EventReader, assert_clean_log, connect, event_listener, fixture_root,
                            http_client, lease_port, log_tail, parcel_config, policy as capture_policy, spawn_engine, stop)

ROOT = Path(__file__).resolve().parents[1]
ENGINE_STARTUP_TIMEOUT = 60
ENGINE_EXIT_TIMEOUT = 8
PAUSE_TIMEOUT = 4
COMMAND_LIMIT = 512 * 1024
NORMAL = {"error": "quantity must be positive"}


class App(EventReader):
    """The app's end of the event socket: it reads events continuously, like EventSocket."""

    def __init__(self, connection):
        super().__init__(connection)
        self.ids = 0

    def expect(self, predicate, timeout=6):
        return self.wait(predicate, timeout, consume=True)

    def unread(self, kind):
        return [event for event in self.seen() if event["type"] == kind]

    def command(self, kind, **fields):
        self.ids += 1
        ident = f"c{self.ids}"
        self.send_command(ident, kind, **fields)
        return self.expect(lambda event: event["type"] == "answer" and event["id"] == ident)

    def ok(self, kind, **fields):
        answer = self.command(kind, **fields)
        assert answer["ok"], answer
        return answer

    def refused(self, kind, **fields):
        answer = self.command(kind, **fields)
        assert not answer["ok"], answer
        return answer["error"]

    def paused(self, phase, earliest_expiry=None):
        event = self.expect(lambda event: event["type"] == "paused")
        assert event["phase"] == phase, event
        now = time.time()
        if earliest_expiry is None:
            earliest_expiry = now
        assert earliest_expiry <= event["expires"] <= now + PAUSE_TIMEOUT + 1, event
        return event["flowID"]

    def released(self, flow_id, reason, timeout=6):
        event = self.expect(lambda event: event["type"] == "released" and event["flowID"] == flow_id, timeout)
        assert event["reason"] == reason, event
        return event

    def close(self):
        self.connection.shutdown(socket.SHUT_RDWR)
        self.connection.close()


class Call(threading.Thread):
    """One marked order request from the development client, made in the background."""

    def __init__(self, port, path, marker, ca, opt_in=True, content_type="application/json", response_timeout=8):
        super().__init__(daemon=True)
        self.args = port, path, marker, ca, opt_in, content_type
        self.response_timeout = response_timeout
        self.result = None
        self.elapsed = None
        self.headers = None
        self.body = None
        self.start()

    def run(self):
        port, path, marker, ca, opt_in, content_type = self.args
        client = http_client(port, ca, timeout=8)
        headers = {"Content-Type": content_type, "X-Mitten-Test": marker}
        if opt_in:
            headers["X-Mitten-Allow-Mock"] = "1"
        try:
            client.request("POST", path, body=b'{"quantity":0}', headers=headers)
            client.sock.settimeout(self.response_timeout)
            started = time.monotonic()
            response = client.getresponse()
            self.headers = response.getheaders()
            self.body = response.read()
            self.result = response.status, response.getheader("X-Mitten-Test"), json.loads(self.body)
        except (OSError, http.client.HTTPException) as error:
            self.result = error
        finally:
            if "started" in locals():
                self.elapsed = time.monotonic() - started
            client.close()

    def outcome(self, timeout=10):
        self.join(timeout)
        assert not self.is_alive(), "The client is still waiting"
        return self.result


def run(engine, scheme, development=False, delay=False, remote_delay=False):
    with contextlib.ExitStack() as resources:
        root = fixture_root(resources, "mitten-control-")
        with log_tail(root / "engine.log", f"engine log tail ({scheme})"):
            exercise(engine, scheme, root, development, delay, remote_delay)


def accept_engine(listener, process):
    """Wait for the engine to connect, checking for early exit during cold starts."""
    deadline = time.monotonic() + ENGINE_STARTUP_TIMEOUT
    while process.poll() is None:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise TimeoutError(f"Engine did not connect to the event socket within {ENGINE_STARTUP_TIMEOUT}s")
        if select.select([listener], [], [], min(remaining, .25))[0]:
            return listener.accept()[0]
    raise RuntimeError(f"Engine exited with {process.returncode} before connecting to the event socket")


def exercise(engine, scheme, root, development, delay, remote_delay=False):
    with contextlib.ExitStack() as resources:
        log = root / "origin.log"
        output = resources.enter_context(log.open("w"))
        origin = resources.enter_context(subprocess.Popen(
            [sys.executable, ROOT/"Fixtures/traffic.py", "serve", "--scratch", str(root)], stdout=output))
        resources.callback(stop, origin)
        config = parcel_config(log, origin)
        upstream = config["ports"][scheme]
        ca = root/"conf/mitmproxy-ca-cert.pem" if scheme == "https" else None
        port = lease_port(resources)
        sibling_port = lease_port(resources) if delay else None
        mode = f"reverse:{scheme}://127.0.0.1:{upstream}@127.0.0.1:{port}"
        marker = secrets.token_hex(6)

        # The test owns the event socket, as the app does in a capture session.
        listener = event_listener(resources, root/"events")
        harness = root / "hooks.py"
        scoped = (scheme == "http" or delay) and not remote_delay
        sibling_id = "bundle:parcel.sibling"
        app_id, team = "bundle:parcel.fixture", "PARCEL1234"
        # Every run holds flows with saved breakpoint rules, which need a development policy.
        path = "/Applications/Parcel.app/Contents/MacOS/Parcel"
        policy = capture_policy(apps=[{"app": app_id, "binding": team, "roots": ["/Applications/Parcel.app"],
                                       "developmentCode": {"path": path, "cdHash": "a" * 40}}],
                                httpsApps=[] if scoped else [app_id], development=True)
        if scoped:
            policy.update(localhostPorts={app_id: upstream}, localhostHTTPS=scheme == "https")
        if delay:
            if scoped:
                policy["localhostPorts"][sibling_id] = upstream
            else:
                policy["httpsApps"].append(sibling_id)
                policy["httpsDomains"] = ["127.0.0.1"]
            policy["apps"].append({"app": sibling_id, "binding": team, "roots": ["/Applications/Sibling.app"],
                                   "developmentCode": {"path": "/Applications/Sibling.app/Contents/MacOS/Sibling",
                                                       "cdHash": "a" * 40}})
        arm = (
            "from pathlib import Path\nfrom types import SimpleNamespace\n"
            f"bridge.policy = addon['Policy'].parse({policy!r})\n"
            f"bridge.client_code_hash = lambda pid, version: ('b' if Path({str(root/'different-build')!r}).exists() else 'a') * 40\n"
            "def stream_evidence(client, handler):\n"
            f"    path = '/Applications/Control.app/Contents/MacOS/Control' if Path({str(root/'other-app')!r}).exists() else {path!r}\n"
            f"    sibling = client.sockname[1] == {sibling_port!r}\n"
            "    if sibling: path = '/Applications/Sibling.app/Contents/MacOS/Sibling'\n"
            f"    origin = dict(pid=123, pid_version=7, process_name=path, remote_endpoint={('127.0.0.1' if scoped else '192.0.2.1', upstream)!r},\n"
            f"                  granted_identity={sibling_id if scoped else None!r} if sibling else {app_id if scoped else None!r}, team_id={team if scoped else None!r})\n"
            f"    if {remote_delay!r}:\n"
            f"        identity = {sibling_id!r} if sibling else {app_id!r}\n"
            "        if identity in bridge.policy.inspection_apps:\n"
            f"            origin.update(granted_identity=identity, team_id={team!r})\n"
            f"    if Path({str(root/'wrong-port')!r}).exists(): origin['remote_endpoint'] = ('127.0.0.1', {upstream + 1})\n"
            "    return SimpleNamespace(get_extra_info=origin.get)\n"
            "bridge.client_stream = stream_evidence\n")
        if delay:
            arm += (
                "bridge.scoped_localhost = True\n"
                "bridge.acknowledged_routing = bridge.policy.routing_part()\n"
                "bridge.classifier.modes = ('reverse',)\n"
                "def policy_change(actions):\n"
                "    end = actions.endswith('mitten:quiesce')\n"
                "    key = 'quiesce' if end else int(actions.split('mitten:rev=')[1].split(',')[0])\n"
                "    def ack():\n"
                "        bridge.send('fixtureProviderAck', revision=key)\n"
                "        waiter = bridge.provider_waiters.get(key)\n"
                "        if waiter is not None and not waiter.done(): waiter.set_result(True)\n"
                "    bridge.send('fixtureProviderUpdate', revision=key)\n"
                "    def ready():\n"
                f"        if end or Path({str(root/'provider-ack')!r}).exists(): ack()\n"
                "        elif key in bridge.provider_waiters: bridge.loop.call_later(.025, ready)\n"
                "    bridge.loop.call_soon(ready)\n"
                "bridge.redirector = lambda: SimpleNamespace(set_intercept=policy_change)\n")
        harness.write_text(
            "import asyncio, copy, os, runpy\n" + ENGINE_HOOKS +
            f"addon, bridge = engine_hooks['make_bridge']('control-{marker}', {str(root)!r})\n" + arm +
            f"bridge.pause_timeout = {PAUSE_TIMEOUT}\n"
            "async def request(flow):\n"
            "    bridge.request(flow)\n"
            "    if flow.id in bridge.mock_delays:\n"
            "        bridge.send('fixtureDelay', flowID=flow.id, marker=flow.request.headers.get('x-mitten-test'))\n"
            "    if flow.request.headers.get('x-mitten-probe') == 'streams':\n"
            "        found = bridge.http_stream(flow)\n"
            f"        if {not delay!r} and found is not None:\n"
            "            # Keep the probe active while the runtime evicts earlier streams.\n"
            "            layer, stream = found\n"
            "            deadline = bridge.loop.time() + 3\n"
            "            while set(layer.streams) != {stream.stream_id} and bridge.loop.time() < deadline:\n"
            "                await asyncio.sleep(.025)\n"
            "        bridge.send('probe', flowID=flow.id, streams=sorted(found[0].streams) if found else None)\n"
            "def client_connected(client):\n"
            "    handler = bridge.connection_handler(client)\n"
            "    handler.layer.context.server.address = client.proxy_mode.address\n"
            "    bridge.client_connected(client)\n"
            f"    if os.path.exists({str(root/'lazy')!r}):\n"
            "        handler.layer.context.options = copy.copy(handler.layer.context.options)\n"
            "        handler.layer.context.options.connection_strategy = 'lazy'\n"
            "globals().update(engine_hooks['hooks'](bridge, 'client_disconnected', 'responseheaders', 'response', 'error', 'done'))\n"
            "def server_connect(data):\n"
            f"    if {delay!r}: bridge.send('fixtureDial', clientPort=data.client.sockname[1])\n"
            "def requestheaders(flow):\n"
            "    bridge.requestheaders(flow)\n"
            "    marker = flow.request.headers.get('x-mitten-test', '')\n"
            f"    if {delay!r} and marker.endswith('-header-stale'):\n"
            "        from mitten_flow_state import flow_state\n"
            "        assert flow_state(flow).selected_rule\n"
            "        bridge.send('fixtureHeaders', marker=marker)\n"
            "def running():\n"
            f"    engine_hooks['serve_events'](bridge, {str(root/'events')!r})\n"
            f"    if {delay!r}: assert bridge.classifier.install()\n"
            "    # Breakpoints run with complete bodies kept, as in a capture.\n"
            "    spool = os.path.join(os.path.dirname(bridge.rules_path), 'spool')\n"
            "    os.mkdir(spool, 0o700)\n"
            f"    bridge.start_runtime(spool, {DEFAULT_LIMITS!r}, os.urandom(32))\n"
            "    assert bridge.spool is not None\n"
            "    bridge.send('ready', spool=2)\n")
        proxy = spawn_engine(resources, [engine, "--mode", mode]
                             + (["--mode", f"reverse:{scheme}://127.0.0.1:{upstream}@127.0.0.1:{sibling_port}"] if delay else [])
                             + ["--set", "keep_host_header=true", "--set", "ssl_verify_upstream_trusted_ca=" + config["certificate"],
                                "--set", "stream_large_bodies=64k", "--set", f"confdir={root/'conf'}", "-s", harness],
                             root/"engine.log")
        connection = resources.enter_context(accept_engine(listener, proxy))
        # The kernel names the launched engine process as the peer, which EventSocket requires.
        assert connection.getsockopt(0, 2) == proxy.pid, (connection.getsockopt(0, 2), proxy.pid)
        app = App(connection)
        app.expect(lambda event: event["type"] == "ready", timeout=15)

        if delay:
            if remote_delay:
                exercise_remote_delay(app, port, ca, app_id, sibling_port, root, marker, proxy, policy)
            else:
                exercise_delay(app, port, upstream, ca, app_id, sibling_port, sibling_id, root, config, marker, proxy, policy)
            return
        if development:
            exercise_development(app, port, upstream, ca, app_id, scoped, root, config, marker, proxy)
            return

        path = f"/v1/orders?marker={marker}&escape=%2F"
        rule = {"id": "hold-orders", "app": app_id, "enabled": True,
                "match": {"kind": "exact", "method": "POST", "url": f"{scheme}://127.0.0.1:{port}{path}"}}
        if scoped:
            rule["localhostPort"] = upstream
        normal = (422, marker, NORMAL)

        def hold(*phases):
            """Publish the order's breakpoint rule for these phases, or no rules at all."""
            app.ok("setRules", policyRevision=1, rules=[dict(rule, action={"break": list(phases)})] if phases else [])

        def count():
            return sum(json.loads(line)["marker"] == marker for line in log.read_text().splitlines()[1:])

        def assert_held(call, flow, expected):
            releases = [event for event in app.unread("released") if event["flowID"] == flow]
            receipts = count()
            assert call.is_alive() and call.headers is None and receipts == expected and not releases, (
                call.result, call.headers, receipts, releases)

        # Framing, malformed and oversized commands and unknown versions keep the session.
        app.send(b"{not json\n" + b"x" * (COMMAND_LIMIT + 1) + b"\n")
        assert [app.expect(lambda event: event["type"] == "answer" and event["id"] is None)["error"]
                for _ in range(2)] == ["malformedCommand", "oversizedCommand"]
        app.send(json.dumps({"v": 2, "id": "future", "type": "setRules", "rules": []}).encode() + b"\n")
        assert app.expect(lambda event: event.get("id") == "future")["error"] == "unsupportedVersion"
        hold("request")

        # Pause the request, refuse an edit, then resume it unchanged.
        call = Call(port, path, marker, ca)
        flow = app.paused("request")
        app.ok("ping")
        assert_held(call, flow, 0)
        assert app.refused("resume", flowID=flow, phase="request", request={"body": '{"quantity":12}'}) == "editsUnsupported"
        assert_held(call, flow, 0)
        # Removing the rule leaves the paused flow in the queue until it is resumed.
        hold()
        assert_held(call, flow, 0)
        app.ok("resume", flowID=flow, phase="request")
        app.released(flow, "resume")
        assert call.outcome() == normal and count() == 1
        reply = app.expect(lambda event: event["type"] == "response" and event["flowID"] == flow)
        assert reply["status"] == 422 and marker in reply["url"]

        # Unrelated requests pass straight through: no opt-in, or a different query.
        hold("request")
        for other, opt_in in ((path, False), (path.replace("%2F", "%2f"), True)):
            started = time.monotonic()
            assert Call(port, other, marker, ca, opt_in).outcome() == normal
            assert time.monotonic() - started < 1
        assert app.refused("resume", flowID="sync", phase="request") == "notPaused"
        assert not app.unread("paused") and count() == 3

        # Abort a paused request: the origin never sees it and the client is disconnected.
        call = Call(port, path, marker, ca)
        flow = app.paused("request")
        app.ok("abort", flowID=flow, phase="request")
        app.released(flow, "abort")
        assert isinstance(call.outcome(), (OSError, http.client.HTTPException)) and count() == 3, call.result
        assert app.expect(lambda event: event["type"] == "error" and event["flowID"] == flow)["reason"] == "Connection killed."

        # Pause the origin's response, then resume it; abort a second one.
        hold("response")
        call = Call(port, path, marker, ca)
        flow = app.paused("response")
        app.ok("ping")
        assert_held(call, flow, 4)
        app.ok("resume", flowID=flow, phase="response")
        assert call.outcome() == normal
        call = Call(port, path, marker, ca)
        flow = app.paused("response")
        app.ok("abort", flowID=flow, phase="response")
        assert isinstance(call.outcome(), (OSError, http.client.HTTPException)) and count() == 5, call.result

        # A pause times out and resumes unchanged; a late resume is refused.
        hold("request")
        started = time.monotonic()
        earliest_expiry = time.time() + PAUSE_TIMEOUT
        call = Call(port, path, marker, ca)
        flow = app.paused("request", earliest_expiry=earliest_expiry)
        release = app.released(flow, "timeout", timeout=PAUSE_TIMEOUT + 3)
        elapsed = time.monotonic() - started
        assert elapsed >= PAUSE_TIMEOUT, (elapsed, release)
        assert call.outcome() == normal and count() == 6
        assert app.refused("resume", flowID=flow, phase="request") == "notPaused"

        # A client that disconnects while paused leaves the queue and never reaches the origin.
        raw = connect(port, ca)
        body = b'{"quantity":0}'
        raw.sendall(f"POST {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-Mitten-Test: {marker}\r\n"
                    f"X-Mitten-Allow-Mock: 1\r\nContent-Type: application/json\r\nContent-Length: {len(body)}\r\n\r\n".encode() + body)
        flow = app.paused("request")
        raw.close()
        app.released(flow, "clientClosed")
        assert app.expect(lambda event: event["type"] == "error" and event["flowID"] == flow)["reason"]
        assert count() == 6

        h2 = ""
        other = path.replace("%2F", "%2f")
        if scheme == "https":
            # The fixture origin speaks HTTP/1.1. The lazy upstream strategy for new connections lets
            # the client negotiate HTTP/2 with the proxy itself.
            (root / "lazy").touch()
            client = H2(port, ca)
            for phase, reached in (("request", 0), ("response", 1)):
                # A stream reset while paused releases the pause at once; siblings carry on.
                hold(phase)
                before = count()
                stream = client.request(path, marker)
                flow = app.paused(phase)
                assert count() == before + reached
                client.reset(stream)
                app.released(flow, "clientClosed", timeout=1)
                if phase == "request":
                    # After a response pause the runtime records the reset without an error hook.
                    assert "reset" in app.expect(lambda event: event["type"] == "error" and event["flowID"] == flow)["reason"]
                assert client.body(client.request(other, marker)) == NORMAL and count() == before + reached + 1
            # Abort resets one stream, and the addon drops it from the runtime's stream table.
            hold("request")
            stream = client.request(path, marker)
            flow = app.paused("request")
            app.ok("abort", flowID=flow, phase="request")
            client.pump(lambda: client.streams[stream]["reset"] is not None)
            probe = client.request(other, marker, probe=True)
            assert client.body(probe) == NORMAL
            streams = app.expect(lambda event: event["type"] == "probe")["streams"]
            assert streams == [probe], f"Streams retained: {streams}"
            client.close()
            h2 = ("; HTTP/2 stream resets released request and response pauses at once with siblings served, "
                  "an aborted stream left the stream table, and a response held by a closed receive window "
                  "reached the client after close")

        # Closing the app's connection resumes paused requests unchanged, then stops the engine once
        # their clients have what they need.
        before = count()
        if scheme == "https":
            stalled = H2(port, ca, window=0)
            stream = stalled.request(path, marker)
            app.paused("request")
        call = Call(port, path, marker, ca)
        flow = app.paused("request")
        app.ok("ping")
        assert_held(call, flow, before)
        app.close()
        assert call.outcome() == normal, call.result
        if scheme == "https":
            # The response headers arrive, but the body waits for the client's receive window.
            stalled.pump(lambda: stalled.streams[stream]["headers"])
            time.sleep(.3)
            assert not stalled.streams[stream]["data"] and proxy.poll() is None
            stalled.open_window(stream)
            assert stalled.body(stream) == NORMAL
            stalled.close()
        assert count() == before + (2 if scheme == "https" else 1)
        assert proxy.wait(timeout=ENGINE_EXIT_TIMEOUT) == 0, (root/"engine.log").read_text()[-2000:]
        engine_log = assert_clean_log(root/"engine.log")
        if "MITTEN_KEEP_ENGINE_LOG" in os.environ:
            Path(os.environ["MITTEN_KEEP_ENGINE_LOG"]).write_text(engine_log)
        # Complete bodies were kept throughout, alongside the pauses.
        assert any(event["type"] == "stored" for event in app.events), "No complete bodies were kept"
        print(f"PASS {scheme} marker={marker}: paused request held from the origin, edit refused, held after its rule was removed, "
              "resumed 422; unrelated requests passed; abort killed before the origin; response paused, resumed and aborted; "
              "timeout resumed 422 and a late resume was refused; client disconnect left the queue; "
              f"closing the control connection resumed 422 and stopped the engine{h2}")


def exercise_development(app, port, upstream, ca, app_id, scoped, root, config, marker, proxy):
    scheme = "https" if ca else "http"
    path = f"/v1/orders?marker={marker}&escape=%2F"
    url = f"{scheme}://127.0.0.1:{port}{path}"
    normal = (422, marker, NORMAL)
    rule = {"id": "0DEFF370-5525-4FB7-BE29-9F4298DE7678", "app": app_id, "enabled": True,
            "match": {"kind": "exact", "method": "POST", "url": url}, "action": {"break": ["request", "response"]}}
    if scoped:
        rule["localhostPort"] = upstream
    assert app.refused("setRules", policyRevision=2, rules=[rule]) == "policyNotInstalled"
    incorrect = dict(rule, localhostPort=upstream + 1)
    assert app.refused("setRules", policyRevision=1, rules=[incorrect]) == "developmentGrantRequired"

    def publish(*rules):
        app.ok("setRules", policyRevision=1, rules=list(rules))

    def origin_requests():
        return [json.loads(line) for line in (root/"origin.log").read_text().splitlines()[1:]]

    def hold(phase):
        event = app.expect(lambda event: event["type"] == "paused")
        assert event["phase"] == phase and event["hold"]["url"].startswith(url), event
        assert event["ruleDecision"] == dict(id=rule["id"], scope="development", match="exactURL",
                                            action="breakpoint", phase=phase, outcome="held")
        return event["flowID"], event["hold"]

    publish(rule)
    # Matching URL alone is insufficient. Control includes another process on the same port.
    for flag, target, opt_in in ((None, path, False), (None, path.replace("%2F", "%2f"), True),
                                 ("other-app", path, True)):
        if flag:
            (root/flag).touch()
        assert Call(port, target, marker, ca, opt_in).outcome() == normal
        if flag:
            (root/flag).unlink()
    assert not app.unread("paused")

    mock = dict(rule, id="mock-orders", action={"mock": {"status": 503, "headers": [], "body": '{"mock":true}'}})
    publish(mock, rule)
    assert Call(port, path, marker, ca).outcome() == (503, None, {"mock": True})
    assert not app.unread("paused") and len(origin_requests()) == 3

    publish(rule, mock)
    call = Call(port, path, marker, ca, content_type="application/x-ndjson")
    flow, request = hold("request")
    assert request["body"] == '{"quantity":0}' and len(origin_requests()) == 3
    assert "x-mitten-allow-mock" not in [name.lower() for name, value in request["headers"]]
    edits = dict(method="POST", url=url + "&edited=1", headers=request["headers"], body='{"quantity":12}')
    assert app.refused("resume", flowID=flow, phase="request", edits=dict(edits, method="HEAD")) == "bodyNotAllowed"
    assert app.refused("resume", flowID=flow, phase="request", edits=dict(edits, url=url.replace("127.0.0.1", "localhost"))) == "destinationLocked"
    assert app.refused("resume", flowID=flow, phase="request", edits=dict(edits, headers=[["Content-Length", "1"]])) == "invalidHeaders"
    app.ok("resume", flowID=flow, phase="request", edits=edits)
    released = app.released(flow, "resume")
    assert released["ruleDecision"] == dict(id=rule["id"], scope="development", match="exactURL",
                                           action="breakpoint", phase="request", outcome="continued")
    same, reply = hold("response")
    assert same == flow and reply["status"] == 201
    assert app.refused("abort", flowID=flow, phase="request") == "notPaused"
    app.ok("resume", flowID=flow, phase="response")
    assert call.outcome() == (201, marker, {"ok": True, "received": {"quantity": 12}})
    assert origin_requests()[-1]["marker"] == marker and "edited=1" in origin_requests()[-1]["path"]

    sibling = dict(rule, id="break-other-target", match=dict(rule["match"], url=url + "&other=1"))
    for change, replacement in (("remove", []), ("disable", [dict(rule, enabled=False)]),
                                ("edit", [dict(rule, action={"break": ["response"]})])):
        publish(rule, sibling)
        label = f"{marker}-{change}"
        call = Call(port, path, label, ca)
        flow, _ = hold("request")
        assert not any(row["marker"] == label for row in origin_requests())
        publish(*replacement, sibling)
        app.ok("resume", flowID=flow, phase="request")
        assert call.outcome() == (422, label, NORMAL)
        assert not app.unread("paused")
        assert sum(row["marker"] == label for row in origin_requests()) == 1

    response_rule = dict(rule, action={"break": ["response"]})
    publish(response_rule)
    call = Call(port, path, marker, ca)
    flow, reply = hold("response")
    assert reply["status"] == 422 and json.loads(reply["body"]) == NORMAL
    publish()  # Replacing the rule set cannot strand an existing hold.
    edits = dict(status=500, headers=reply["headers"])
    assert app.refused("resume", flowID=flow, phase="response", edits=dict(edits, status=204)) == "bodyNotAllowed"
    app.ok("resume", flowID=flow, phase="response", edits=edits)
    released = app.released(flow, "resume")
    assert released["ruleDecision"] == dict(id=rule["id"], scope="development", match="exactURL",
                                           action="breakpoint", phase="response", outcome="continued")
    assert call.outcome() == (500, marker, NORMAL)

    request_rule = dict(rule, action={"break": ["request"]})
    publish(request_rule)
    count = len(origin_requests())
    call = Call(port, path, marker, ca)
    flow, _ = hold("request")
    app.ok("abort", flowID=flow, phase="request")
    assert isinstance(call.outcome(), (OSError, http.client.HTTPException)) and len(origin_requests()) == count
    app.released(flow, "abort")
    assert app.expect(lambda event: event["type"] == "error" and event["flowID"] == flow)["reason"]

    raw = connect(port, ca)
    raw.sendall(f"POST {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-Mitten-Allow-Mock: 1\r\n"
                "Content-Type: application/json\r\nContent-Length: 14\r\n\r\n".encode() + b'{"quantity":0}')
    flow, _ = hold("request")
    raw.close()
    app.released(flow, "clientClosed")
    assert app.expect(lambda event: event["type"] == "error" and event["flowID"] == flow)["reason"]
    assert len(origin_requests()) == count

    call = Call(port, path, marker, ca)
    flow, _ = hold("request")
    app.released(flow, "timeout", timeout=PAUSE_TIMEOUT + 3)
    assert call.outcome() == normal
    assert app.refused("resume", flowID=flow, phase="request") == "notPaused"

    # Reject a replacement binary, then restore the local build only for the final close check.
    (root/"different-build").touch()
    assert Call(port, path, marker, ca).outcome() == normal and not app.unread("paused")
    (root/"different-build").unlink()
    if not scoped:
        # The remote grant remains tainted until a new policy revision. Its other cases already ran above.
        app.close()
    else:
        call = Call(port, path, marker, ca)
        hold("request")
        app.close()
        assert call.outcome() == normal
    assert proxy.wait(timeout=ENGINE_EXIT_TIMEOUT) == 0
    assert_clean_log(root/"engine.log")
    direct_ca = config["certificate"] if ca else None
    assert Call(upstream, path, marker, direct_ca).outcome() == normal
    print(f"PASS {scheme} saved-rule marker={marker}: edited request 201 and response 500, exact precedence, "
          "grant and opt-in isolation, abort, disconnect, timeout, direct traffic after close")


def exercise_remote_delay(app, port, ca, app_id, sibling_port, root, marker, proxy, policy):
    """Existing remote scopes, with real pinned hooks and a counted Parcel loopback origin."""
    scheme = "https" if ca else "http"
    path = "/v1/orders?escape=%2F"
    executable = "/Applications/Parcel.app/Contents/MacOS/Parcel"
    immediate = (569, marker, {"delay": "remote"})
    revision = 1

    def rule(scope="anyApp", pattern=False, ms=5000, listen=port):
        match = dict(kind="exact", method="POST", url=f"{scheme}://127.0.0.1:{listen}{path}")
        if pattern:
            match = dict(kind="pattern", method="POST", scheme=scheme, host="127.0.0.1", port=listen, path="/v1/orders*")
        fields = dict(id="0DEFF370-5525-4FB7-BE29-9F4298DE7679", enabled=True, match=match,
                      action={"mock": dict(status=569, headers=[["X-Mitten-Test", marker]],
                                           body='{"delay":"remote"}', delayMs=ms)})
        if scope == "development":
            fields["app"] = app_id
        else:
            fields["scope"] = scope
            if scope == "appPath":
                fields["executablePath"] = executable
        return fields

    sibling = dict(rule(ms=0, listen=sibling_port), id="sibling")

    def publish(*rules):
        app.ok("setRules", policyRevision=revision, rules=[*rules, sibling])

    def admission(label):
        return app.expect(lambda event: event["type"] == "fixtureDelay" and event["marker"] == label)["flowID"]

    def terminal(flow, kind):
        event = app.expect(lambda event: event["type"] == kind and event["flowID"] == flow)
        if kind == "error":
            assert "ruleDecision" not in event and not event.get("mocked"), event
        return event

    def cancelled(call, flow):
        result = call.outcome(3)
        assert isinstance(result, (http.client.RemoteDisconnected, ConnectionResetError, ssl.SSLEOFError)), result
        assert call.headers is None, call.headers
        terminal(flow, "error")

    for scope in ("development", "anyApp", "appPath"):
        for pattern in (False, True):
            selected = rule(scope, pattern, ms=100)
            publish(selected)
            label = f"{marker}-{scope}-{pattern}"
            call = Call(port, path, label, ca)
            flow = admission(label)
            assert call.outcome() == immediate
            event = terminal(flow, "response")
            assert event["mocked"] and event["ruleDecision"] == dict(
                id=selected["id"], scope="executable" if scope == "appPath" else scope,
                match="hostPrefix" if pattern else "exactURL", action="mock", phase="request", outcome="prepared"), event

    # The explicit executable wins even over an exact Any App rule. A
    # development winner keeps its existing priority over both web scopes.
    broad = dict(rule(ms=0), id="broad", action={"mock": dict(status=570, headers=[], body="{}")})
    publish(broad, rule("appPath", pattern=True, ms=2000))
    label = marker + "-precedence"
    call = Call(port, path, label, ca)
    flow = admission(label)
    app.ok("ping")
    assert Call(sibling_port, path, marker + "-sibling", ca).outcome(1.5) == immediate
    assert call.is_alive() and call.headers is None
    assert call.outcome() == immediate
    terminal(flow, "response")
    publish(broad, dict(rule("appPath", ms=0), id="executable-competitor"), rule("development"))
    label = marker + "-development-precedence"
    call = Call(port, path, label, ca)
    flow = admission(label)
    publish()  # Removing the winner cannot fall through to another scope.
    cancelled(call, flow)

    # A real client timeout closes the admitted request, with no origin receipt.
    publish(rule())
    label = marker + "-timeout"
    call = Call(port, path, label, ca, response_timeout=.5)
    flow = admission(label)
    assert isinstance(call.outcome(2), (socket.timeout, TimeoutError)), call.result
    terminal(flow, "error")

    if ca:
        # Remote routes keep their existing eager connection behavior. Use
        # the fixture's existing lazy override to negotiate HTTP/2 locally
        # against the HTTP/1-only Parcel origin, then restore ordinary routes.
        (root / "lazy").touch()
        parallel_path = path + "&parallel=1"
        parallel = dict(rule(ms=0), id="parallel",
                        match=dict(rule()["match"], url=f"{scheme}://127.0.0.1:{port}{parallel_path}"))
        publish(rule("appPath"), parallel)
        with contextlib.closing(H2(port, ca)) as h2:
            held = h2.request(path, marker + "-h2-client-reset")
            flow = admission(marker + "-h2-client-reset")
            assert h2.body(h2.request(parallel_path, marker + "-h2-sibling")) == immediate[2]
            h2.reset(held)
            terminal(flow, "error")
            assert not h2.streams[held]["headers"]
            assert h2.body(h2.request(parallel_path, marker + "-after-reset")) == immediate[2]
            held = h2.request(path, marker + "-h2-rule-removed")
            flow = admission(marker + "-h2-rule-removed")
            publish(parallel)
            h2.pump(lambda: h2.streams[held]["reset"] is not None, timeout=3)
            terminal(flow, "error")
            assert not h2.streams[held]["headers"]
            assert h2.body(h2.request(parallel_path, marker + "-after-cancel")) == immediate[2]
        (root / "lazy").unlink()

    # Remove the development authorization while a hold is pending. TLS also
    # has an independent host approval, which must not rescue the old hold.
    publish(rule("development"))
    label = marker + "-app-revoke"
    call = Call(port, path, label, ca)
    flow = admission(label)
    revision = 2
    replacement = dict(policy, revision=revision, httpsApps=["bundle:parcel.sibling"])
    app.ok("setPolicy", **replacement)
    cancelled(call, flow)
    assert Call(sibling_port, path, marker + "-unrevoked-sibling", ca).outcome() == immediate

    if ca:
        # New connections now use the independent host approval. Revoking it
        # cancels that hold even though a different app approval still exists.
        publish(rule("appPath"))
        label = marker + "-host-revoke"
        call = Call(port, path, label, ca)
        flow = admission(label)
        revision = 3
        app.ok("setPolicy", **dict(replacement, revision=revision, httpsDomains=[]))
        cancelled(call, flow)
        app.ok("setPolicy", **dict(policy, revision=4))
        revision = 4

    # Remote nonstandard ports can depend on a provider app routing grant
    # independently of the approval used to inspect TLS. Revoke that original
    # route before provider acknowledgement, retaining app/host TLS approvals.
    routing = [dict(app=entry["app"], binding=entry["binding"], roots=entry["roots"]) for entry in policy["apps"]]
    revision += 1
    (root / "provider-ack").touch()
    app.ok("setPolicy", **dict(policy, revision=revision, inspectionApps=routing))
    (root / "provider-ack").unlink()
    publish(rule("appPath"))
    label = marker + "-routing-revoke"
    call = Call(port, path, label, ca)
    flow = admission(label)
    revision += 1
    app.send(json.dumps(dict(v=1, id="routing-revoke", type="setPolicy",
                             **dict(policy, revision=revision, inspectionApps=routing[1:]))).encode() + b"\n")
    app.expect(lambda event: event["type"] == "fixtureProviderUpdate" and event["revision"] == revision)
    cancelled(call, flow)
    assert not any(event.get("revision") == revision for event in app.unread("fixtureProviderAck"))
    assert Call(sibling_port, path, marker + "-routing-sibling", ca).outcome() == immediate
    (root / "provider-ack").touch()
    assert app.expect(lambda event: event["type"] == "answer" and event["id"] == "routing-revoke")["ok"]

    publish(rule())
    label = marker + "-stop"
    call = Call(port, path, label, ca)
    admission(label)
    dials = len(app.unread("fixtureDial"))
    assert len((root/"origin.log").read_text().splitlines()) == 1
    app.close()
    result = call.outcome(3)
    assert isinstance(result, (http.client.RemoteDisconnected, ConnectionResetError, ssl.SSLEOFError)), result
    assert call.headers is None
    assert proxy.wait(timeout=ENGINE_EXIT_TIMEOUT) == 0
    assert len((root/"origin.log").read_text().splitlines()) == 1
    assert_clean_log(root/"engine.log")
    print(f"PASS {scheme} remote delayed Map Local marker={marker}: all scopes and matchers, precedence, "
          f"timeout, removal, original-grant revocation, siblings, Stop; {dials} existing-strategy dials, zero HTTP receipts")


def exercise_delay(app, port, upstream, ca, app_id, sibling_port, sibling_id, root, config, marker, proxy, policy):
    scheme = "https" if ca else "http"
    path = "/v1/orders?escape=%2F"
    url = f"{scheme}://127.0.0.1:{port}{path}"
    payload = b'{"delay":"saved"}'
    rule = {"id": "0DEFF370-5525-4FB7-BE29-9F4298DE7679", "app": app_id, "enabled": True, "localhostPort": upstream,
            "match": {"kind": "exact", "method": "POST", "url": url},
            "route": {"addresses": [f"127.0.0.1:{upstream}"]},
            "action": {"mock": {"status": 569, "headers": [["X-Mitten-Test", marker], ["X-Delay", "saved"]],
                                "body": payload.decode()}}}
    sibling_rule = dict(rule, id="sibling", app=sibling_id,
                        match=dict(rule["match"], url=f"{scheme}://127.0.0.1:{sibling_port}{path}"))
    immediate = (569, marker, {"delay": "saved"})

    def publish(ms=None, revision=1):
        rule_mock = rule["action"]["mock"]
        rules = [sibling_rule]
        if ms is not None:
            rules.insert(0, dict(rule, action={"mock": dict(rule_mock, delayMs=ms)}))
        app.ok("setRules", policyRevision=revision, rules=rules)

    def admission(label):
        return app.expect(lambda event: event["type"] == "fixtureDelay" and event["marker"] == label)["flowID"]

    def terminal(flow, kind):
        event = app.expect(lambda event: event["type"] == kind and event["flowID"] == flow)
        assert "upstream" not in event, event
        if kind == "error":
            assert "ruleDecision" not in event, event
        return event

    def dial_and_receipt_counts():
        return len(app.unread("fixtureDial")), len((root/"origin.log").read_text().splitlines()) - 1

    def assert_closed(call, timeout=3):
        failure = call.outcome(timeout)
        assert isinstance(failure, (http.client.RemoteDisconnected, ConnectionResetError, ssl.SSLEOFError)), failure
        assert not isinstance(failure, TimeoutError)

    publish(0)
    assert Call(port, path, marker + "-zero", ca).outcome() == immediate
    assert dial_and_receipt_counts() == (0, 0)
    publish(2000)
    assert Call(port, path, marker + "-opt", ca, opt_in=False).outcome() == (422, marker + "-opt", NORMAL)
    for flag in ("other-app", "different-build", "wrong-port"):
        (root/flag).touch()
        label = f"{marker}-{flag}"
        direct_ca = config["certificate"] if ca else None
        # Wrong evidence cannot opt in to TLS interception. The client trusts
        # both fixture certificates for this direct TLS tunnel control.
        connection_ca = ca
        if ca:
            combined = root/"combined.pem"
            combined.write_bytes(ca.read_bytes() + Path(direct_ca).read_bytes())
            connection_ca = combined
        assert Call(port, path, label, connection_ca).outcome() == (422, label, NORMAL)
        (root/flag).unlink()
    # Replacing only the delay after headers cancels the earlier admission
    # decision. The complete request must not acquire the replacement action.
    label = marker + "-header-stale"
    raw = connect(port, ca)
    with raw:
        raw.sendall((f"POST {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-Mitten-Allow-Mock: 1\r\n"
                     f"X-Mitten-Test: {label}\r\nContent-Type: application/json\r\nContent-Length: 14\r\n\r\n").encode())
        app.expect(lambda event: event["type"] == "fixtureHeaders" and event["marker"] == label)
        publish(5000)
        raw.sendall(b'{"quantity":0}')
        with http.client.HTTPResponse(raw) as reply:
            reply.begin()
            assert (reply.status, reply.getheader("X-Mitten-Test"), json.loads(reply.read())) == (422, label, NORMAL)
    publish(2000)
    assert not app.unread("fixtureDelay")
    counts = dial_and_receipt_counts()
    assert counts == (5, 5), counts

    # A real per-request deadline starts after the request was sent. Its
    # socket times out and closes while the saved deadline is still ahead.
    label = marker + "-timeout"
    call = Call(port, path, label, ca, response_timeout=.5)
    flow = admission(label)
    assert isinstance(call.outcome(1.5), (socket.timeout, TimeoutError)) and .35 <= call.elapsed < 1.5, (call.result, call.elapsed)
    terminal(flow, "error")

    label = marker + "-expiry"
    call = Call(port, path, label, ca, response_timeout=5)
    flow = admission(label)
    app.ok("ping")
    publish(2000)  # An unchanged action keeps the original pending reply.
    sibling = Call(sibling_port, path, marker + "-parallel-h1", ca)
    assert sibling.outcome(1.5) == immediate
    assert call.is_alive() and call.headers is None
    assert call.outcome() == immediate
    assert 1.75 <= call.elapsed < 4.5, call.elapsed
    assert call.body == payload and ("x-delay", "saved") in [(k.lower(), v) for k, v in call.headers]
    reply = terminal(flow, "response")
    assert reply["mocked"] and reply["ended"] - reply["started"] >= 1.75, reply
    assert reply["ruleDecision"] == dict(id=rule["id"], scope="development", match="exactURL",
                                        action="mock", phase="request", outcome="prepared")
    assert not app.unread("paused")

    publish(5000)
    label = marker + "-replace-h1"
    call = Call(port, path, label, ca)
    flow = admission(label)
    publish(100)
    assert_closed(call)
    terminal(flow, "error")

    if ca:
        # One HTTP/2 stream can be held while the rest of the connection makes
        # progress. Keep all requests on lazy routes and expect zero dials.
        parallel_path = "/v1/orders?parallel=1"
        parallel_rule = dict(rule, id="parallel", match=dict(rule["match"], url=url.replace(path, parallel_path)))
        delayed_rule = dict(rule, action={"mock": dict(rule["action"]["mock"], delayMs=5000)})
        app.ok("setRules", policyRevision=1, rules=[delayed_rule, parallel_rule, sibling_rule])
        with contextlib.closing(H2(port, ca)) as h2:
            label = marker + "-h2-client-reset"
            held = h2.request(path, label)
            flow = admission(label)
            assert h2.body(h2.request(parallel_path, marker + "-parallel-h2")) == immediate[2]
            assert not h2.streams[held]["headers"]
            h2.reset(held)
            terminal(flow, "error")
            assert h2.body(h2.request(parallel_path, marker + "-post-reset-h2", probe=True)) == immediate[2]
            assert not h2.streams[held]["headers"]

            label = marker + "-h2-server-reset"
            held = h2.request(path, label)
            flow = admission(label)
            app.ok("setRules", policyRevision=1, rules=[parallel_rule, sibling_rule])
            h2.pump(lambda: h2.streams[held]["reset"] is not None, timeout=3)
            terminal(flow, "error")
            assert not h2.streams[held]["headers"]
            assert h2.body(h2.request(parallel_path, marker + "-post-cancel-h2")) == immediate[2]

    # Revocation closes delayed replies and both breakpoint phases in the exact scope
    # before provider acknowledgement, even after the breakpoint rules are removed.
    request_path, response_path = path + "&phase=request", path + "&phase=response"
    breaks = [dict(id=f"break-{phase}", app=app_id, enabled=True, localhostPort=upstream,
                   match=dict(rule["match"], url=url + f"&phase={phase}"), action={"break": [phase]})
              for phase in ("request", "response")]
    delayed = dict(rule, action={"mock": dict(rule["action"]["mock"], delayMs=5000)})
    app.ok("setRules", policyRevision=1, rules=[delayed, sibling_rule, *breaks])
    label = marker + "-revoke"
    call = Call(port, path, label, ca)
    admission(label)
    request_call = Call(port, request_path, marker + "-request-revoked", ca)
    request_flow = app.paused("request")
    response_call = Call(port, response_path, marker + "-response-revoked", ca)
    response_flow = app.paused("response")
    publish(5000)
    names = dict(policy["localhostPorts"])
    del names[app_id]
    revision = dict(policy, revision=2, localhostPorts=names)
    app.send(json.dumps(dict(v=1, id="revoke", type="setPolicy", **revision)).encode() + b"\n")
    app.expect(lambda event: event["type"] == "fixtureProviderUpdate" and event["revision"] == 2)
    assert_closed(call, 1.6)
    for phase, flow, held in (("request", request_flow, request_call), ("response", response_flow, response_call)):
        assert app.released(flow, "revoked")["phase"] == phase
        assert_closed(held, 1.6)
        assert app.refused("resume", flowID=flow, phase=phase) == "notPaused"
    assert not app.unread("fixtureProviderAck")
    (root/"provider-ack").touch()
    assert app.expect(lambda event: event["type"] == "answer" and event["id"] == "revoke")["ok"]
    for phase, flow in (("request", request_flow), ("response", response_flow)):
        for action in ("resume", "abort"):
            assert app.refused(action, flowID=flow, phase=phase) == "notPaused"
    assert Call(sibling_port, path, marker + "-unrevoked", ca).outcome() == immediate
    assert dial_and_receipt_counts() == (counts[0] + 1, counts[1] + 1)
    direct_ca = config["certificate"] if ca else None
    assert Call(upstream, path, marker + "-direct-revoke", direct_ca).outcome() == (422, marker + "-direct-revoke", NORMAL)

    app.ok("setPolicy", **dict(policy, revision=3))
    publish(5000, revision=3)
    label = marker + "-stop"
    call = Call(port, path, label, ca)
    admission(label)
    assert dial_and_receipt_counts() == (counts[0] + 1, counts[1] + 2)
    app.close()
    assert_closed(call)
    assert proxy.wait(timeout=ENGINE_EXIT_TIMEOUT) == 0
    assert Call(upstream, path, marker + "-direct-stop", direct_ca).outcome() == (422, marker + "-direct-stop", NORMAL)
    receipts = [json.loads(line)["marker"] for line in (root/"origin.log").read_text().splitlines()[1:]]
    assert sorted(receipts) == sorted(marker + "-" + name for name in
                                      ("opt", "other-app", "different-build", "wrong-port", "header-stale",
                                       "response-revoked", "direct-revoke", "direct-stop"))
    assert_clean_log(root/"engine.log")
    print(f"PASS {scheme} delayed Map Local marker={marker}: timeouts, exact synthetic reply, unrelated progress, "
          "pre-ack revoke of delayed reply and both breakpoint phases, prompt Stop and fresh direct requests")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("engine", type=Path)
    executable = parser.parse_args().engine.resolve()
    for protocol in ("http", "https"):
        run(executable, protocol)
        run(executable, protocol, development=True)
        run(executable, protocol, development=True, delay=True)
        run(executable, protocol, development=True, delay=True, remote_delay=True)
