"""Exercise the shipped addon hooks and real HTTP transport against Parcel on loopback.

Run with the branch-built mitmdump path. This reverse-proxy check is independent
of the native app selection and Network Extension acceptance in the guest.
"""
import argparse
import contextlib
import json
import os
from pathlib import Path
import secrets
import select
import socket
import socketserver
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import uuid

from h2_client import H2
from large_mock_fixtures import fixtures
from origin_helpers import (DEFAULT_LIMITS, ENGINE_HOOKS, assert_clean_log, fixture_root, http_client, lease_port, log_tail,
                            parcel_config, policy as capture_policy, serve, spawn_engine, stop, wait_for)

ROOT = Path(__file__).resolve().parents[1]


def post(port, path, marker, opt_in=True, ca=None, decode_json=True):
    client = http_client(port, ca)
    headers = {"Content-Type": "application/json", "X-Mitten-Test": marker}
    if opt_in:
        headers["X-Mitten-Allow-Mock"] = "1"
    try:
        client.request("POST", path, body=b'{"quantity":0}', headers=headers)
        response = client.getresponse()
        if response.status == 500:
            assert [value for name, value in response.getheaders() if name.lower() == "set-cookie"] == ["a=1", "b=2"]
        content = response.read()
        return response.status, response.getheader("X-Mitten-Test"), json.loads(content) if decode_json else content
    finally:
        client.close()


def run(engine, scheme, scoped=False, fixture_directory=None):
    with contextlib.ExitStack() as resources:
        root = fixture_root(resources, "mitten-map-local-")
        log = root / "origin.log"
        output = resources.enter_context(log.open("w"))
        # The check stops this origin and rebinds its port as a silent upstream, so lease the port:
        # concurrent fixtures then cannot take it while it is free.
        upstream = lease_port(resources)
        args = [sys.executable, ROOT/"Fixtures/traffic.py", "serve", "--scratch", str(root), f"--{scheme}-port", str(upstream)]
        if fixture_directory is not None:
            args += ["--mock-fixtures", fixture_directory]
        origin = resources.enter_context(subprocess.Popen(args, stdout=output))
        resources.callback(stop, origin)
        config = parcel_config(log, origin)
        assert config["ports"][scheme] == upstream, config
        ca = root/"conf/mitmproxy-ca-cert.pem" if scheme == "https" else None

        marker = secrets.token_hex(6)
        greeting = f"Parcel {marker} ready\r\n".encode()

        class Greeting(socketserver.BaseRequestHandler):
            def handle(self):
                self.request.sendall(greeting)

        greeter = serve(resources, socketserver.ThreadingTCPServer(("127.0.0.1", 0), Greeting))
        port = lease_port(resources)
        greeting_port = lease_port(resources)

        # Mount only the HTTP hooks in a reverse proxy with a fixed loopback origin.
        # The production load/running hooks belong to the native capture lifecycle.
        events = root / "events"
        harness = root / "hooks.py"
        executable = "/Applications/Parcel.app/Contents/MacOS/Parcel"
        app = "bundle:parcel.fixture"
        team = "PARCEL1234"
        # The real socket is loopback in this fixture. Stamp the destination that the
        # provider would have reported for each kind of lease.
        destination = "127.0.0.1" if scoped else "192.0.2.1"
        policy = capture_policy(apps=[{"app": app, "binding": team, "roots": ["/Applications/Parcel.app"],
                                       "developmentCode": {"path": executable, "cdHash": "a" * 40}}],
                                httpsApps=[] if scoped else [app], development=True)
        if scoped:
            policy.update(localhostPorts={app: upstream}, localhostHTTPS=scheme == "https")
        command = root / "command"
        other = root / "other-client"
        replacement = root / "replacement"
        file_root = root / "MockBodies"
        file_root.mkdir(mode=0o700)
        file_run = file_root / str(uuid.uuid4())
        file_run.mkdir(mode=0o700)
        (file_run / "owner.lock").touch(mode=0o600)
        plan = make_file_plan(root, fixture_directory) if fixture_directory is not None else []
        harness.write_text(
            "import json, runpy\nfrom pathlib import Path\nfrom types import SimpleNamespace\n" + ENGINE_HOOKS +
            "addon, bridge = engine_hooks['make_bridge']()\n"
            f"bridge.policy = addon['Policy'].parse({policy!r})\n"
            "bridge.admit_command = lambda: True\n"
            f"bridge.client_code_hash = lambda pid, version: ('b' if Path({str(replacement)!r}).exists() else 'a') * 40\n"
            "def stream_evidence(client, handler):\n"
            f"    path = '/Applications/Control.app/Contents/MacOS/Control' if Path({str(other)!r}).exists() else {executable!r}\n"
            f"    endpoint = ({destination!r}, client.proxy_mode.address[1])\n"
            f"    origin = dict(pid=123, pid_version=7, process_name=path, remote_endpoint=endpoint, "
            f"granted_identity={app if scoped else None!r}, team_id={team if scoped else None!r})\n"
            "    return SimpleNamespace(get_extra_info=origin.get)\n"
            "bridge.client_stream = stream_evidence\n"
            "def client_connected(client):\n"
            f"    command = Path({str(command)!r})\n"
            "    if command.exists():\n"
            "        bridge.handle_command(command.read_bytes())\n"
            "        command.unlink()\n"
            "    handler = bridge.connection_handler(client)\n"
            "    handler.layer.context.server.address = client.proxy_mode.address\n"
            "    bridge.client_connected(client)\n"
            "def record(kind, **fields):\n"
            f"    with open({str(events)!r}, 'a') as log: print(json.dumps(dict(type=kind, **fields)), file=log)\n"
            "bridge.send = record\n"
            "globals().update(engine_hooks['hooks'](bridge, 'client_disconnected', 'request', 'response',\n"
            "                                       'responseheaders', 'error', 'done'))\n"
            "def requestheaders(flow):\n"
            "    if flow.request.scheme == 'https' and bridge.development_app(flow.client_conn):\n"
            "        basis = bridge.intercepted.get(flow.client_conn.id)\n"
            "        info = bridge.client_info(flow.client_conn.id)\n"
            "        expected = bridge.consent(flow.client_conn, info.consent_key)\n"
            "        assert basis is not None and basis == expected, ('fixture TLS basis', basis, expected)\n"
            f"        assert basis.kind == {'localhost' if scoped else 'app'!r}\n"
            "    bridge.requestheaders(flow)\n"
            "def running():\n    bridge.install_tls_policy()\n"
            "    # Map Local runs with complete bodies kept, as in a capture.\n"
            "    import os\n    from mitmproxy import ctx\n    bridge.loop = ctx.master.event_loop\n"
            "    # Use the production consent decision even when no upstream TLS is available.\n"
            "    bridge.classifier.modes = ('reverse',)\n"
            "    assert bridge.classifier.install()\n"
            f"    spool = {str(root / 'spool')!r}\n    os.mkdir(spool, 0o700)\n"
            f"    bridge.open_spool(spool, {DEFAULT_LIMITS!r}, os.urandom(32))\n"
            "    assert bridge.spool is not None\n"
            f"    if {bool(plan)!r}:\n"
            f"        loader = runpy.run_path({str(Path(__file__).resolve().parent / 'large_mock_fixtures/engine_side.py')!r})\n"
            f"        loader['mock_test_run'](bridge, addon, Path({str(root)!r}), Path({str(file_run)!r}))\n"
            f"    Path({str(root/'ready')!r}).touch()\n")
        engine_log = root / "engine.log"
        proxy = spawn_engine(resources, [
            engine, "--mode", f"reverse:{scheme}://127.0.0.1:{upstream}@127.0.0.1:{port}",
            "--mode", f"reverse:tcp://127.0.0.1:{greeter.server_address[1]}@127.0.0.1:{greeting_port}",
            "--set", "keep_host_header=true",
            "--set", "ssl_verify_upstream_trusted_ca=" + config["certificate"], "--set", "stream_large_bodies=64k", "--set",
            f"confdir={root/'conf'}", "-s", harness], engine_log)
        resources.enter_context(log_tail(engine_log, f"mock engine log ({scheme}, scoped={scoped})"))
        wait_for((root/"ready").exists, proxy)
        send_file_command = file_command_sender(root, proxy)
        path = f"/v1/orders?marker={marker}&escape=%2F"
        url = f"{scheme}://127.0.0.1:{port}{path}"

        def count():
            return sum(json.loads(line)["marker"] == marker for line in log.read_text().splitlines()[1:])

        normal = (422, marker, {"error": "quantity must be positive"})
        assert post(port, path, marker, ca=ca) == normal and count() == 1
        payload = json.dumps({"status": 500, "headers": [["Content-Type", 'application/json; profile="legacy; charset=iso-8859-1"; charset=utf-8'],
                                  ["X-Mitten-Test", marker], ["Set-Cookie", "a=1"], ["Set-Cookie", "b=2"]],
                                  "body": '{"error":"café offline"}'})
        mock = {"id": "0DEFF370-5525-4FB7-BE29-9F4298DE7678", "app": "bundle:parcel.fixture", "enabled": True,
                "match": {"kind": "exact", "method": "POST", "url": url}, "action": {"mock": json.loads(payload)},
                "route": {"addresses": [f"{destination}:{upstream}"]}}
        if scoped:
            mock["localhostPort"] = upstream
        ordinal = 0

        def publish(enabled, rules=None):
            nonlocal ordinal
            ordinal += 1
            command.write_text(json.dumps({"v": 1, "id": str(ordinal), "type": "setRules", "policyRevision": 1,
                                           "rules": (rules if rules is not None else [mock]) if enabled else []}))

        publish(True)
        # The same PID can wait for a server greeting on an unrelated endpoint
        # while its HTTP mock is active. The client sends no bytes.
        with socket.create_connection(("127.0.0.1", greeting_port), timeout=4) as client:
            with client.makefile("rb") as stream:
                assert stream.readline() == greeting
        assert post(port, path, marker, ca=ca) == (500, marker, {"error": "café offline"}) and count() == 1
        received = [json.loads(line) for line in events.read_text().splitlines()]
        mocked = [event for event in received if event.get("mocked")]
        assert len(mocked) == 1 and mocked[0]["status"] == 500
        assert "timing" not in mocked[0], mocked[0]
        assert mocked[0]["ruleDecision"] == dict(id=mock["id"], scope="development", match="exactURL",
                                                action="mock", phase="request", outcome="prepared")
        assert mocked[0]["response"]["body"]["text"] == '{"error":"café offline"}'
        assert post(port, path.replace("%2F", "%2f"), marker, ca=ca) == normal and count() == 2
        assert post(port, path, marker, opt_in=False, ca=ca) == normal and count() == 3
        publish(False)
        assert post(port, path, marker, ca=ca) == normal and count() == 4
        publish(True)
        attempts = 4
        other.touch()
        # This client has no inspection grant and must reach the real origin
        # through a TLS tunnel. Trust only the origin CA for this control.
        other_ca = Path(config["certificate"]) if ca else None
        assert post(port, path, marker, ca=other_ca) == normal
        other.unlink()
        attempts += 1
        assert count() == attempts
        assert [event["ok"] for event in map(json.loads, events.read_text().splitlines())
                if event["type"] == "answer"] == [True, True, True]
        pattern = {**mock, "id": "first-pattern",
                   "match": {"kind": "pattern", "host": "127.0.0.1", "port": port, "path": "/v1/orders*"},
                   "action": {"mock": {"status": 501, "headers": [["X-Mitten-Test", marker]], "body": '{"pattern":1}'}}}
        later = {**pattern, "id": "later-pattern",
                 "action": {"mock": {"status": 502, "headers": [], "body": '{"pattern":2}'}}}
        publish(True, [pattern, mock, later])
        assert post(port, path, marker, ca=ca) == (500, marker, {"error": "café offline"})
        assert post(port, path.replace("%2F", "%2f"), marker, ca=ca) == (501, marker, {"pattern": 1})
        assert count() == attempts
        for record in plan:
            offset = events.stat().st_size
            verify_wire(port, scheme, ca, record)
            wait_for_stored_response(events, proxy, send_file_command, offset, record["marker"], 200, record["wire"]["bytes"])
        if scoped:
            mock["action"]["mock"]["delayMs"] = 100
            publish(True, [mock])
        origin.terminate()
        origin.wait(timeout=5)
        assert post(port, path, marker, ca=ca) == (500, marker, {"error": "café offline"}) and count() == attempts
        # An accepting but silent upstream distinguishes local TLS handling
        # from an attempted upstream handshake that merely fails quickly.
        with socket.socket() as silent:
            silent.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            silent.bind(("127.0.0.1", upstream))
            silent.listen()
            assert post(port, path, marker, ca=ca) == (500, marker, {"error": "café offline"})
            assert not select.select([silent], [], [], .1)[0], "Mock opened an upstream connection"
            replacement.touch()
            dialed = threading.Event()

            def close_dial():
                silent.settimeout(5)
                try:
                    connection, _ = silent.accept()
                except socket.timeout:
                    return
                with connection:
                    dialed.set()

            acceptor = threading.Thread(target=close_dial)
            acceptor.start()
            try:
                status, _, _ = post(port, path, marker, ca=ca, decode_json=False)
            except (ConnectionError, ssl.SSLError, socket.timeout):
                pass
            else:
                assert status == 502, "A different signed build inherited the mock"
            acceptor.join()
            assert dialed.is_set(), "A different signed build was put on the offline mock route"
            events_found = [event for event in map(json.loads, events.read_text().splitlines())
                            if event.get("category") == "developmentAppChanged"]
            assert len(events_found) == (0 if scoped else 1)
            assert all(event["host"] == app for event in events_found)
        if plan:
            replacement.unlink()
            with log_tail(engine_log, "engine log tail"):
                check_file_rules(proxy, events, send_file_command, file_run, port, scheme, ca, mock, plan, log)
        time.sleep(0.2)
        stored = [body for line in events.read_text().splitlines() if '"stored"' in line
                  for body in json.loads(line)["bodies"]]
        assert stored and all(body["complete"] for body in stored), stored
        assert_clean_log(engine_log, proxy)
        mode = "scoped localhost saved rule" if scoped else "saved rule"
        print(f"PASS {mode} {scheme} marker={marker}: real 422, local 500 with origin online, offline and silent (zero upstream connections), "
              "server greeting, duplicate cookies and UTF-8, different query and unmarked request passed, disabled 422, "
              f"{len(stored)} bodies kept complete")


def case_path(record):
    return f"/v1/mock/{record['case']}?marker={record['marker']}&escape=%2F"


def make_file_plan(root, directory):
    manifest = json.loads((directory / "manifest.json").read_text())["cases"]
    result = []
    for case in ("text-at-edit-limit", "binary-below-body-limit", "binary-at-body-limit", "stacked-text"):
        record = {"case": case, **manifest[case]}
        outcome, payload = fixtures.decoded_outcome((directory / record["file"]).read_bytes(), record["contentEncoding"])
        assert outcome == record["expected"] and fixtures.digest(payload) == record["decoded"]
        local = root / (case + ".decoded")
        local.write_bytes(payload)
        entry = record["decoded"]
        record["bodyFile"] = {**entry, "name": str(uuid.uuid4()), "mode": outcome}
        result.append(record)
    (root / "file-plan.json").write_text(json.dumps(result))
    return result


def verify_wire(port, scheme, ca, record):
    client = http_client(port, ca if scheme == "https" else None, timeout=8)
    try:
        client.request("POST", case_path(record), b'{"quantity":0}', {"X-Mitten-Test": record["marker"]})
        response = client.getresponse()
        assert response.status == 200
        assert response.getheader("Content-Encoding") == record["contentEncoding"]
        assert fixtures.digest(response.read()) == record["wire"]
    finally:
        client.close()


def wait_for_stored_response(events, proxy, send, offset, marker, status, size, *, decision=None):
    """Wait for this transfer's stored copy before queuing another fixture body."""
    def stored_response():
        with events.open("rb") as log:
            log.seek(offset)
            rows = [json.loads(line) for line in log if line.endswith(b"\n")]
        response = next((row for row in rows if row["type"] == "response" and row["status"] == status
                         and any(name.lower() == "x-mitten-test" and value == marker
                                 for name, value in row["response"]["headers"])), None)
        if response is None:
            return None
        if decision is not None:
            assert response["ruleDecision"] == decision, response
        return next((body for row in rows if row["type"] == "stored" for body in row["bodies"]
                     if body["flowID"] == response["flowID"] and body["side"] == "response"), None)

    try:
        body = wait_for(stored_response, proxy)
    except TimeoutError as error:
        raise AssertionError(f"No stored HTTP {status} response for {marker}") from error
    assert body["complete"] and body["bytes"] == size, (marker, status, size, body)
    # A close record can arrive before the writer releases its batch's queue charge.
    try:
        wait_for(lambda: send("probe")["queued"] == 0, proxy)
    except TimeoutError as error:
        raise AssertionError(f"Spool queue did not drain after HTTP {status} response for {marker}") from error


def file_command_sender(root, proxy):
    events = root / "events"
    command = root / "file-command"
    sequence = 0

    def send(kind, **fields):
        nonlocal sequence
        sequence += 1
        ident = "file-" + str(sequence)
        pending = command.with_suffix(".tmp")
        pending.write_text(json.dumps(dict(v=1, id=ident, type=kind, **fields)))
        pending.rename(command)

        def answer():
            with events.open("rb") as log:
                return next((event for event in (json.loads(line) for line in log if line.endswith(b"\n"))
                             if event.get("id") == ident), None)
        return wait_for(answer, proxy)

    return send


def check_file_rules(proxy, events, send, run_directory, port, scheme, ca, base, plan, log):
    def publish(rules, error=None):
        reply = send("setRules", policyRevision=1, rules=rules)
        assert reply["ok"] == (error is None) and reply.get("error") == error, reply

    def budget():
        return send("probe")["bytes"]

    def decision(record, outcome):
        ident = str(uuid.uuid5(uuid.NAMESPACE_URL, "mitten-fixture/mock/" + record["case"]))
        return dict(id=ident, scope="development", match="exactURL", action="mock",
                    phase="request", outcome=outcome)

    def make_rule(record):
        path = case_path(record)
        payload = {"status": 203, "bodyFile": record["bodyFile"],
                   "headers": [["Content-Type", record["contentType"]], ["X-Mitten-Test", record["marker"]]],
                   "delayMs": 100}
        return {**base, "id": decision(record, "prepared")["id"], "match": {"kind": "exact", "method": "POST",
                "url": f"{scheme}://127.0.0.1:{port}{path}"}, "action": {"mock": payload}}

    def assert_reply(record):
        offset = events.stat().st_size
        client = http_client(port, ca, timeout=8)
        try:
            client.request("POST", case_path(record), b'{"quantity":0}',
                           {"X-Mitten-Test": record["marker"], "X-Mitten-Allow-Mock": "1"})
            response = client.getresponse()
            assert response.status == 203, response.status
            assert response.getheader("Content-Length") == str(record["decoded"]["bytes"])
            assert response.getheader("Content-Type") == record["contentType"]
            assert response.getheader("Content-Encoding") is None
            assert response.getheader("X-Mitten-Test") == record["marker"]
            assert fixtures.digest(response.read()) == record["decoded"]
        finally:
            client.close()
        wait_for_stored_response(events, proxy, send, offset, record["marker"], 203, record["decoded"]["bytes"],
                                 decision=decision(record, "prepared"))

    rules = [make_rule(record) for record in plan]
    publish(rules)
    for record in plan:
        assert_reply(record)

    # Withhold an HTTP/2 receive window and retire the old set while its reply owns the bytes.
    # A second full-size reply cannot fit until the outstanding stream resets.
    binary = next(record for record in plan if record["case"] == "binary-at-body-limit")
    if scheme == "https":
        stalled = H2(port, ca, window=0)
        try:
            offset = events.stat().st_size
            stream = stalled.request(case_path(binary), binary["marker"])
            stalled.pump(lambda: stalled.streams[stream]["headers"])
            assert not stalled.streams[stream]["data"]
            wait_for_stored_response(events, proxy, send, offset, binary["marker"], 203, binary["decoded"]["bytes"],
                                     decision=decision(binary, "prepared"))
            assert binary["decoded"]["bytes"] <= budget() <= 32 << 20
            publish(rules)
            offset = events.stat().st_size
            exhausted = post(port, case_path(binary), binary["marker"], ca=ca, decode_json=False)
            assert exhausted[0] == 503, exhausted

            def exhausted_events():
                with events.open("rb") as event_log:
                    event_log.seek(offset)
                    rows = [json.loads(line) for line in event_log if line.endswith(b"\n")]
                return rows if any(row["type"] == "response" and row.get("status") == 503 for row in rows) else None

            rows = wait_for(exhausted_events, proxy)
            assert any(row.get("category") == "mockReplyCapacity" for row in rows), rows
            unavailable = next(row for row in rows if row["type"] == "response" and row.get("status") == 503)
            assert unavailable["mocked"] and unavailable["ruleDecision"] == decision(binary, "unavailable")
            stalled.reset(stream)
            wait_for(lambda: budget() == 0, proxy)
            assert_reply(binary)
            offset = events.stat().st_size
            stream = stalled.request(case_path(binary), binary["marker"])
            stalled.pump(lambda: stalled.streams[stream]["headers"])
            wait_for_stored_response(events, proxy, send, offset, binary["marker"], 203, binary["decoded"]["bytes"])
            publish([])
            assert budget() > 0
        finally:
            stalled.close()
        wait_for(lambda: budget() == 0, proxy)
        publish(rules)

    # A failed admission and removed run files cannot change the last admitted snapshot.
    broken = run_directory / binary["bodyFile"]["name"]
    with broken.open("r+b") as file:
        file.seek(-1, os.SEEK_END)
        last = file.read(1)[0]
        file.seek(-1, os.SEEK_END)
        file.write(bytes([last ^ 1]))
    publish(rules, "mockBodyUnavailable")
    assert_reply(binary)
    for record in plan:
        (run_directory / record["bodyFile"]["name"]).unlink()
    publish(rules, "mockBodyUnavailable")
    for record in plan:
        assert_reply(record)
    wait_for(lambda: budget() == 0, proxy)
    markers = [record["marker"] for record in plan]
    for marker in markers:
        assert sum(json.loads(line)["marker"] == marker for line in log.read_text().splitlines()[1:]) == 1
    print(f"PASS {scheme} private body publication: offline decoded sizes and digests, atomic refusal, cleanup, "
          f"reply budgets{' and HTTP/2 reset/disconnect' if ca else ''}, markers={','.join(markers)}")



if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("engine", type=Path)
    executable = parser.parse_args().engine.resolve()
    with tempfile.TemporaryDirectory(prefix="mitten-large-mock-fixtures-") as scratch:
        directory = Path(scratch) / "bodies"
        fixtures.generate(directory)
        fixtures.check(directory)
        for protocol in ("http", "https"):
            run(executable, protocol)
            run(executable, protocol, scoped=True, fixture_directory=directory)
