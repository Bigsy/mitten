"""Local Parcel listener smoke test. No app, provider, VM, or host settings are changed."""

import argparse
import base64
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import http.client
import json
import os
from pathlib import Path
import secrets
import socket
import ssl
import subprocess
import sys
import traceback
from uuid import uuid4

from listener_origin import launch
from origin_helpers import assert_clean_log, fixture_root, lease_port, parcel_config, policy, stop, wait_for

ROOT = Path(__file__).resolve().parents[1]
FIXTURE = ROOT / "Fixtures/traffic.py"


class CheckFailed(Exception):
    pass


def require(condition, reason):
    if not condition:
        raise CheckFailed(reason)


def receipts(path):
    with path.open() as stream:
        return [json.loads(line) for line in stream if line.startswith('{') and '"method"' in line]


def origin(resources, root, name, *, primary=False):
    log = root / f"{name}.jsonl"
    output = resources.enter_context(log.open("w"))
    args = [sys.executable, "-B", str(FIXTURE), "serve", "--marked-runs"]
    args += ["--scratch", str(root)] if primary else ["--bind", "127.0.0.1", "--port", "0"]
    process = subprocess.Popen(args, stdout=output, stderr=subprocess.DEVNULL, env={"LC_ALL": "C"})
    resources.callback(stop, process)
    if primary:
        config = parcel_config(log, process)
        return config["ports"]["http"], config["ports"]["https"], Path(config["certificate"]), log

    def ready():
        line = log.read_text().splitlines()
        return line[0] if line else None

    first = wait_for(ready, process, attempts=400)
    require(first.startswith("HTTP http://127.0.0.1:"), "secondary origin readiness")
    return int(first.rsplit(":", 1)[1]), log


def order(port, origin_port, marker, quantity, password=None, run_marker=None):
    """One fresh HTTP/1.1 client connection, with proxy auth kept in memory."""
    client = http.client.HTTPConnection("127.0.0.1", port, timeout=8)
    path = f"http://127.0.0.1:{origin_port}/v1/orders" if password is not None else "/v1/orders"
    headers = {"Content-Type": "application/json", "X-Mitten-Test": marker}
    if run_marker:
        headers["X-Mitten-Run"] = run_marker
    if password is not None:
        headers["Proxy-Authorization"] = "Basic " + base64.b64encode(f"mitten:{password}".encode()).decode()
    try:
        client.request("POST", path, body=json.dumps({"quantity": quantity}), headers=headers)
        response = client.getresponse()
        body = response.read()
        try:
            decoded = json.loads(body) if body else None
        except ValueError:
            decoded = None
        return response.status, decoded
    finally:
        client.close()


def denied(port, origin_port, marker, password):
    client = http.client.HTTPConnection("127.0.0.1", port, timeout=8)
    headers = {"Content-Type": "application/json", "X-Mitten-Test": marker}
    if password:
        headers["Proxy-Authorization"] = "Basic " + base64.b64encode(f"mitten:{password}".encode()).decode()
    try:
        client.request("POST", f"http://127.0.0.1:{origin_port}/v1/orders",
                       body='{"quantity":2}', headers=headers)
        response = client.getresponse()
        response.read()
        return response.status
    finally:
        client.close()


def tls_order(origin_port, proxy_port, marker, quantity, ca, password=None):
    context = ssl.create_default_context(cafile=str(ca))
    if proxy_port is None:
        client = http.client.HTTPSConnection("localhost", origin_port, timeout=8, context=context)
    else:
        client = http.client.HTTPSConnection("127.0.0.1", proxy_port, timeout=8, context=context)
        token = base64.b64encode(f"mitten:{password}".encode()).decode()
        client.set_tunnel("localhost", origin_port, headers={"Proxy-Authorization": "Basic " + token})
    try:
        client.request("POST", "/v1/orders", body=json.dumps({"quantity": quantity}),
                       headers={"Content-Type": "application/json", "X-Mitten-Test": marker})
        reply = client.getresponse()
        body = reply.read()
        return reply.status, json.loads(body) if body else None
    finally:
        client.close()


def matching(log, marker):
    return [row for row in receipts(log) if row.get("marker") == marker]


def one_receipt(log, marker, quantity, status, run_marker=None):
    found = matching(log, marker)
    require(len(found) == 1, f"{marker}: expected one origin receipt, got {len(found)}")
    row = found[0]
    require(row.get("method") == "POST" and row.get("path") == "/v1/orders"
            and row.get("payload") == {"quantity": quantity} and row.get("status") == status,
            f"{marker}: origin receipt disagrees with client")
    require(not row.get("authorization") and not row.get("proxyAuthorization"),
            f"{marker}: credential reached origin")
    require(row.get("runMarkers") == ([run_marker] if run_marker else []), f"{marker}: run marker")


def check(name, function):
    try:
        detail = function()
    except Exception as error:
        # Never print exception text: upstream libraries can include private request data.
        if isinstance(error, CheckFailed):
            reason = str(error)
        else:
            last = traceback.extract_tb(error.__traceback__)[-1]
            reason = f"{type(error).__name__} at {Path(last.filename).name}:{last.lineno}"
        print(f"FAIL {name}: {reason}", flush=True)
        return False
    print(f"PASS {name}" + (f": {detail}" if detail else ""), flush=True)
    return True


def exercise(engine):
    marker = "beta-" + secrets.token_hex(5)
    run_marker = str(uuid4())
    results = []
    proceeding = True
    forbidden_markers = []

    def stage(name, function):
        nonlocal proceeding
        if not proceeding:
            print(f"BLOCKED {name}: earlier check failed", flush=True)
            return
        passed = check(name, function)
        results.append(passed)
        proceeding = passed

    with ExitStack() as resources:
        root = fixture_root(resources, "mitten-beta-smoke-")
        port = lease_port(resources)
        http_port, https_port, cert, a_log = origin(resources, root, "a", primary=True)
        b_port, b_log = origin(resources, root, "b")
        password = secrets.token_hex(32)

        def baseline():
            for suffix, quantity, status in (("direct-bad", 0, 422), ("direct-good", 2, 201)):
                proof = f"{marker}-{suffix}"
                actual, body = order(http_port, http_port, proof, quantity)
                require(actual == status, f"{suffix}: client status {actual}")
                require(body.get("error") == "quantity must be positive" if status == 422 else body.get("ok") is True,
                        f"{suffix}: response body")
                one_receipt(a_log, proof, quantity, status)
            require(not receipts(b_log), "secondary origin received baseline order")
            return "direct 422 then 201; A=2, B=0"

        stage("3 Parcel baseline", baseline)
        if not proceeding:
            print(f"MARKER {marker} (synthetic; no credential or raw log retained)")
            print("BLOCKED listener checks: Parcel baseline failed")
            return False

        app, process, engine_log = launch(resources, engine, root, port, password, cert)
        consumed_events = []
        original_expect = app.expect

        def audited_expect(predicate, timeout=6):
            event = original_expect(predicate, timeout)
            consumed_events.append(event)
            return event

        app.expect = audited_expect

        def auth_and_retry():
            for suffix, supplied in (("missing", None), ("wrong", "deliberately-wrong")):
                proof = f"{marker}-{suffix}"
                require(denied(port, http_port, proof, supplied) == 407, f"{suffix}: not refused")
                require(not matching(a_log, proof) and not receipts(b_log), f"{suffix}: origin reached")
            for suffix, quantity, status in (("bad", 0, 422), ("good", 2, 201)):
                proof = f"{marker}-{suffix}"
                actual, body = order(port, http_port, proof, quantity, password, run_marker)
                require(actual == status, f"{suffix}: client status {actual}")
                require(body.get("error") == "quantity must be positive" if status == 422 else body.get("ok") is True,
                        f"{suffix}: response body")
                one_receipt(a_log, proof, quantity, status, run_marker)
                row = app.wait(lambda e: e["type"] == "request" and proof in json.dumps(e))
                require(row.get("destination") == f"127.0.0.1:{http_port}" and not row.get("origin"),
                        f"{suffix}: source/destination")
                app.wait(lambda e: e["type"] == "response" and e.get("flowID") == row.get("flowID")
                         and e.get("status") == status)
            proof = f"{marker}-bypass"
            require(order(http_port, http_port, proof, 2)[0] == 201, "bypass client")
            one_receipt(a_log, proof, 2, 201)
            forbidden_markers.append(proof)
            require(not any(proof in json.dumps(e) for e in app.seen()), "bypass appeared in capture")
            require(not receipts(b_log), "secondary origin received order")
            return "407/407; marked routed 422→201; bypass 201 absent from events"

        stage("4 auth, diagnosis and bypass", auth_and_retry)

        def pause_resume():
            app.ok("setPolicy", **policy(development=True, paused=True, revision=2))
            paused = f"{marker}-paused"
            require(order(port, http_port, paused, 2, password)[0] == 201, "paused routing")
            one_receipt(a_log, paused, 2, 201)
            forbidden_markers.append(paused)
            require(not any(paused in json.dumps(e) for e in app.seen()), "paused row captured")
            app.ok("setPolicy", **policy(development=True, paused=False, revision=3))
            resumed = f"{marker}-resumed"
            require(order(port, http_port, resumed, 2, password)[0] == 201, "resumed routing")
            one_receipt(a_log, resumed, 2, 201)
            app.wait(lambda e: e["type"] == "request" and resumed in json.dumps(e))
            return "routing continued; only resumed request recorded"

        stage("4 pause/resume", pause_resume)

        def https_consent():
            direct = f"{marker}-tls-direct"
            require(tls_order(https_port, None, direct, 2, cert)[0] == 201, "direct TLS")
            one_receipt(a_log, direct, 2, 201)
            opaque = f"{marker}-opaque"
            require(tls_order(https_port, port, opaque, 0, cert, password)[0] == 422, "opaque client status")
            one_receipt(a_log, opaque, 0, 422)
            forbidden_markers.append(opaque)
            require(not any(opaque in json.dumps(e) for e in app.seen()), "opaque path decoded")
            app.ok("setPolicy", **policy(development=True, domains=["localhost"], revision=4))
            for suffix, quantity, status in (("decoded", 0, 422), ("retry", 2, 201)):
                proof = f"{marker}-{suffix}"
                actual, body = tls_order(https_port, port, proof, quantity,
                                         root / "conf/mitmproxy-ca-cert.pem", password)
                require(actual == status, f"{suffix}: client status")
                require(body.get("error") == "quantity must be positive" if status == 422 else body.get("ok") is True,
                        f"{suffix}: body")
                one_receipt(a_log, proof, quantity, status)
                row = app.wait(lambda e: e["type"] == "request" and proof in json.dumps(e))
                require(row.get("destination") == f"localhost:{https_port}" and not row.get("origin"),
                        f"{suffix}: destination/source")
                app.wait(lambda e: e["type"] == "response" and e.get("flowID") == row.get("flowID")
                         and e.get("status") == status)
            app.ok("setPolicy", **policy(development=True, revision=5))
            revoked = f"{marker}-revoked"
            require(tls_order(https_port, port, revoked, 2, cert, password)[0] == 201, "revoked client status")
            one_receipt(a_log, revoked, 2, 201)
            forbidden_markers.append(revoked)
            require(not any(revoked in json.dumps(e) for e in app.seen()), "revoked path decoded")
            return "direct 201; opaque 422; decoded 422→201; revoked opaque 201"

        stage("6 HTTPS consent and revocation", https_consent)

        # The independent wire fixture exercises HTTPS approval/revocation, mapping and
        # breakpoints in depth. This smoke keeps the Parcel assertions tied to A/B receipts.
        url = f"http://127.0.0.1:{http_port}/v1/orders"
        rule = dict(id="beta-smoke", scope="anyApp", enabled=True,
                    match=dict(kind="exact", method="POST", url=url), action={})

        def rules():
            app.ok("setRules", policyRevision=5, rules=[dict(rule, action=dict(mock=dict(
                status=503, headers=[], body="synthetic unavailable")))])
            proof = f"{marker}-mock"
            require(order(port, http_port, proof, 2, password)[0] == 503, "mock client status")
            require(not matching(a_log, proof) and not receipts(b_log), "mock reached origin")
            mocked = app.wait(lambda e: e.get("mocked") and e.get("status") == 503)
            require(mocked.get("destination") == f"127.0.0.1:{http_port}" and not mocked.get("origin"),
                    "mock source/destination")
            app.ok("setRules", policyRevision=5, rules=[])
            proof = f"{marker}-normal"
            require(order(port, http_port, proof, 2, password)[0] == 201, "normal client status")
            one_receipt(a_log, proof, 2, 201)
            require(not matching(b_log, proof), "normal request also reached B")
            app.ok("setRules", policyRevision=5, rules=[dict(rule, action=dict(
                mapRemote=f"http://127.0.0.1:{b_port}", destinationPath="/v1/orders"))])
            proof = f"{marker}-mapped"
            require(order(port, http_port, proof, 2, password)[0] == 201, "mapped client status")
            require(not matching(a_log, proof), "mapped request reached A")
            one_receipt(b_log, proof, 2, 201)
            mapped = app.wait(lambda e: e["type"] == "request" and proof in json.dumps(e))
            require(mapped.get("destination") == f"127.0.0.1:{http_port}" and not mapped.get("origin"),
                    "map source/destination")
            app.ok("setRules", policyRevision=5, rules=[])
            return "mock A/B=0/0; normal A/B=1/0; mapped A/B=0/1"

        stage("7 mock, disable and map", rules)

        def breakpoints():
            def publish(phase):
                app.ok("setRules", policyRevision=5,
                       rules=[dict(rule, action={"break": [phase]})] if phase else [])

            with ThreadPoolExecutor(max_workers=1) as pool:
                publish("request")
                proof = f"{marker}-edited"
                future = pool.submit(order, port, http_port, proof, 0, password)
                held = app.expect(lambda e: e["type"] == "paused" and e.get("phase") == "request")
                require(not matching(a_log, proof), "edited request reached origin before resume")
                saved = held["hold"]
                edits = dict(method="POST", url=url, headers=saved["headers"], body='{"quantity":12}')
                app.ok("resume", flowID=held["flowID"], phase="request", edits=edits)
                require(future.result(timeout=10)[0] == 201, "edited client status")
                one_receipt(a_log, proof, 12, 201)

                proof = f"{marker}-abort-request"
                future = pool.submit(order, port, http_port, proof, 2, password)
                held = app.expect(lambda e: e["type"] == "paused" and e.get("phase") == "request")
                app.ok("abort", flowID=held["flowID"], phase="request")
                try:
                    future.result(timeout=10)
                except (OSError, http.client.HTTPException):
                    pass
                else:
                    raise CheckFailed("aborted request reached client")
                require(not matching(a_log, proof), "aborted request reached origin")

                publish("response")
                proof = f"{marker}-abort-response"
                future = pool.submit(order, port, http_port, proof, 2, password)
                held = app.expect(lambda e: e["type"] == "paused" and e.get("phase") == "response")
                one_receipt(a_log, proof, 2, 201)
                app.ok("abort", flowID=held["flowID"], phase="response")
                try:
                    future.result(timeout=10)
                except (OSError, http.client.HTTPException):
                    pass
                else:
                    raise CheckFailed("aborted response reached client")
                publish(None)
            return "edit 0→12 at A; request abort A=0; response abort A=1"

        stage("7 edit and abort boundaries", breakpoints)

        def teardown():
            # A standalone listener stops with its owning engine; setListener only
            # toggles a companion listener on an All Apps engine.
            app.connection.shutdown(socket.SHUT_WR)
            process.wait(timeout=15)
            app.thread.join(timeout=2)
            require(app.ended and app.termination == "cleanEOF" and app.pending_bytes == 0,
                    "event reader did not drain cleanly after engine exit")
            with socket.socket() as probe:
                require(probe.connect_ex(("127.0.0.1", port)) != 0, "stopped listener reachable")
            proof = f"{marker}-after-stop"
            require(order(http_port, http_port, proof, 2)[0] == 201, "direct after-stop")
            one_receipt(a_log, proof, 2, 201)
            output = assert_clean_log(engine_log)
            events = json.dumps(app.seen() + consumed_events)
            token = base64.b64encode(f"mitten:{password}".encode()).decode()
            require(all(secret not in output and secret not in events for secret in (password, token)),
                    "credential in engine evidence")
            require(not any(proof in events for proof in forbidden_markers), "forbidden row appeared after drain")
            require(not any(r.get("proxyAuthorization") for r in receipts(a_log) + receipts(b_log)),
                    "credential in origin receipt")
            return "socket closed; direct route healthy; no credential in origin/events/log"

        results.append(check("4/10 teardown and credential boundary", teardown))
    print(f"MARKER {marker} (synthetic; no credential or raw log retained)")
    print("BLOCKED native app UI, provider, certificate prompts and saved rule editor: require a controlled guest")
    return all(results)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("engine", type=Path, help="branch-built bundled mitmdump executable")
    args = parser.parse_args()
    if not args.engine.is_file() or not os.access(args.engine, os.X_OK):
        print("BLOCKED engine: build Mitten locally before running the smoke command")
        return 2
    try:
        return 0 if exercise(args.engine.resolve()) else 1
    except Exception:
        print("FAIL setup: fixture or engine did not start; temporary processes and files cleaned")
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
