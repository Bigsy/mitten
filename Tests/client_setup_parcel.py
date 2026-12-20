"""Reproduce curl and Node Client Setup against two disposable Parcel HTTPS origins."""

import argparse
import base64
from contextlib import ExitStack, contextmanager
from dataclasses import dataclass, field
import json
import os
from pathlib import Path
import secrets
import shutil
import socket
import subprocess
from urllib.parse import urlsplit

from beta_listener_smoke import one_receipt, origin, receipts, require
from control_origin import App, NORMAL
from listener_origin import launch
from origin_helpers import fixture_root, lease_port, policy

NODE_SCRIPT = Path(__file__).with_suffix(".mjs").resolve()
CLIENT_ENV = {"LC_ALL": "C"}
CA_ERRORS = {"UNABLE_TO_VERIFY_LEAF_SIGNATURE", "UNABLE_TO_GET_ISSUER_CERT_LOCALLY",
             "SELF_SIGNED_CERT_IN_CHAIN", "DEPTH_ZERO_SELF_SIGNED_CERT"}


@dataclass(frozen=True)
class Parcel:
    origin: str
    origin_ca: Path
    origin_log: Path
    unrelated_origin: str
    unrelated_ca: Path
    unrelated_log: Path
    capture_ca: Path
    port: int
    password: str = field(repr=False)
    app: App


@contextmanager
def parcel_fixture(engine):
    """Start a protected loopback listener using the production engine's test control."""
    with ExitStack() as resources:
        root = fixture_root(resources, "mitten-client-setup-")
        _, primary, origin_ca, origin_log = origin(resources, root, "parcel", primary=True)
        _, secondary, unrelated_ca, unrelated_log = origin(resources, root, "unrelated", primary=True)
        port = lease_port(resources)
        password = secrets.token_hex(32)
        app, process, log = launch(resources, engine, root, port, password, origin_ca)
        yield Parcel(f"https://localhost:{primary}", origin_ca, origin_log,
                     f"https://127.0.0.1:{secondary}", unrelated_ca, unrelated_log,
                     root / "conf/mitmproxy-ca-cert.pem", port, password, app)
        app.connection.shutdown(socket.SHUT_WR)
        require(process.wait(timeout=15) == 0, "listener did not exit cleanly")
        app.thread.join(timeout=3)
        require(app.termination == "cleanEOF", "engine events did not drain")
        output = log.read_text(errors="replace")
        require("Traceback" not in output and "Addon error" not in output, "engine addon failed")
        token = base64.b64encode(f"mitten:{password}".encode()).decode()
        events = json.dumps(app.seen())
        require(all(secret not in text for secret in (password, token) for text in (events, output)),
                "proxy credentials reached engine logs or events")
    require(not root.exists(), "fixture scratch remained")
    for released_port in (port, primary, secondary):
        with socket.socket() as probe:
            probe.settimeout(2)
            require(probe.connect_ex(("127.0.0.1", released_port)) != 0, "fixture port stayed open")


def curl_order(curl, origin, ca, marker, quantity, *, port=None, password=None):
    argv = [curl, "--disable", "--silent", "--http1.1", "--connect-timeout", "4", "--max-time", "8",
            "--cacert", str(ca), "--header", "Content-Type: application/json",
            "--header", f"X-Mitten-Test: {marker}", "--data-binary", json.dumps({"quantity": quantity}),
            "--write-out", "\n%{http_connect} %{http_code}"]
    config = ""
    if port is not None:
        argv.extend(["--proxy", f"http://127.0.0.1:{port}", "--proxy-basic", "--config", "-"])
        if password is not None:
            config = f'proxy-user = "mitten:{password}"\n'
    result = subprocess.run([*argv, f"{origin}/v1/orders"], input=config, text=True,
                            env=CLIENT_ENV, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=10)
    body, _, statuses = result.stdout.rpartition("\n")
    connected, status = map(int, statuses.split())
    return {"exit": result.returncode, "connect": connected, "status": status,
            "body": json.loads(body) if result.returncode == 0 else None}


def node_order(node, origin, ca, marker, quantity, *, port=None, password=None, proxy=None):
    environment = dict(CLIENT_ENV, NODE_EXTRA_CA_CERTS=str(ca))
    args = [node]
    if port is not None:
        credentials = f"mitten:{password}@" if password is not None else ""
        environment["HTTPS_PROXY"] = f"http://{credentials}127.0.0.1:{port}"
    if proxy == "flag":
        args.append("--use-env-proxy")
    if proxy == "env":
        environment["NODE_USE_ENV_PROXY"] = "1"
    result = subprocess.run([*args, str(NODE_SCRIPT), origin, marker, str(quantity)], stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL, env=environment, text=True, timeout=10)
    require(bool(result.stdout), f"{marker}: Node produced no result (exit {result.returncode})")
    return dict(json.loads(result.stdout), exit=result.returncode)


def marked(snapshot, marker):
    return any(name.lower() == "x-mitten-test" and value == marker
               for name, value in snapshot.get("headers", []))


def exercise(engine, curl, node):
    run = f"l2-{secrets.token_hex(5)}"
    parent_environment = dict(os.environ)
    with parcel_fixture(engine) as parcel:
        app = parcel.app
        destination = urlsplit(parcel.origin).netloc
        print(f"MARKER {run}", flush=True)
        missed = []
        decoded = []
        tunnels = set()
        tls_failures = []
        expected_receipts = {parcel.origin_log: [], parcel.unrelated_log: []}

        def check(client, runtime, phase, outcome, *, quantity=0, unrelated=False, **settings):
            marker = f"{run}-{runtime}-{phase}"
            origin_url, origin_ca, log = ((parcel.unrelated_origin, parcel.unrelated_ca, parcel.unrelated_log)
                                          if unrelated else (parcel.origin, parcel.origin_ca, parcel.origin_log))
            ca = parcel.capture_ca if outcome == "decoded" else origin_ca
            result = client(origin_url, ca, marker, quantity, **settings)
            if outcome == "trust":
                if runtime == "curl":
                    require((result["exit"], result["connect"]) == (60, 200), f"{marker}: expected curl TLS refusal")
                else:
                    require(result["exit"] == 1 and result.get("error") in CA_ERRORS,
                            f"{marker}: expected Node TLS refusal")
                diagnostic = app.wait(lambda event: event.get("category") == "clientTLS" and
                                      event.get("host") == "localhost" and
                                      all(event is not earlier for earlier in tls_failures))
                tls_failures.append(diagnostic)
                missed.append(marker)
                print(f"PASS {marker} client trust failure (exit {result['exit']}, "
                      f"{result.get('error', 'CONNECT 200')}); clientTLS; receipts 0", flush=True)
                return
            if outcome == "auth":
                require(result["exit"] != 0 and result["connect"] == 407, f"{marker}: expected proxy 407")
                missed.append(marker)
                print(f"PASS {marker} CONNECT 407; receipts 0", flush=True)
                return

            status = 422 if quantity == 0 else 201
            body = NORMAL if quantity == 0 else {"ok": True, "received": {"quantity": quantity}}
            require(result["exit"] == 0 and result.get("status") == status and result.get("body") == body,
                    f"{marker}: expected Parcel {status}, got exit {result['exit']} status {result.get('status')}"
                    f" error {result.get('error')}")
            if runtime == "curl":
                require(result["connect"] == (200 if "port" in settings else 0), f"{marker}: curl routing mismatch")
            one_receipt(log, marker, quantity, status)
            expected_receipts[log].append(marker)
            if outcome == "decoded":
                row = app.wait(lambda event: event["type"] == "request" and marked(event.get("request", {}), marker))
                require(row.get("source") == "proxyListener" and row.get("destination") == destination and
                        row.get("method") == "POST" and row.get("url") == f"{origin_url}/v1/orders",
                        f"{marker}: decoded request source, destination or method")
                request_body = app.wait(lambda event: event["type"] == "request" and
                                        event.get("flowID") == row["flowID"] and "body" in event.get("request", {}))
                require(json.loads(request_body["request"]["body"]["text"]) == {"quantity": quantity},
                        f"{marker}: decoded request body mismatch")
                reply = app.wait(lambda event: event["type"] == "response" and event.get("flowID") == row["flowID"])
                require(reply.get("status") == status and marked(reply.get("response", {}), marker) and
                        json.loads(reply["response"]["body"]["text"]) == body, f"{marker}: decoded response mismatch")
                decoded.append(row["flowID"])
            else:
                missed.append(marker)
                if outcome == "opaque":
                    row = app.wait(lambda event: event["type"] == "tunnel" and event.get("state") == "closed" and
                                   event.get("flowID") not in tunnels and event.get("destination") == destination)
                    require(row.get("protocol") == "tls" and row.get("source") == "proxyListener" and
                            row.get("sent", 0) > 0 and row.get("received", 0) > 0, f"{marker}: opaque TLS row mismatch")
                    tunnels.add(row["flowID"])
            print(f"PASS {marker} HTTP {status}; {outcome}; receipts 1", flush=True)

        def curl_client(*args, **settings):
            return curl_order(curl, *args, **settings)

        def node_client(*args, **settings):
            return node_order(node, *args, **settings)

        routed = {"port": parcel.port, "password": parcel.password}
        node_routed = dict(routed, proxy="flag")
        check(curl_client, "curl", "clean", "direct")
        check(node_client, "node", "clean", "direct")
        check(node_client, "node", "no-opt-in", "direct", **routed)
        check(curl_client, "curl", "missing-auth", "auth", port=parcel.port)
        check(curl_client, "curl", "before-approval", "opaque", **routed)
        check(node_client, "node", "before-approval", "opaque", **node_routed)
        app.ok("setPolicy", **policy(development=True, domains=["localhost"], revision=2))
        check(curl_client, "curl", "origin-ca-only", "trust", **routed)
        check(node_client, "node", "origin-ca-only", "trust", **node_routed)
        check(curl_client, "curl", "invalid", "decoded", **routed)
        check(curl_client, "curl", "corrected", "decoded", quantity=1, **routed)
        check(node_client, "node", "invalid", "decoded", **node_routed)
        check(node_client, "node", "corrected", "decoded", quantity=1, **node_routed)
        check(node_client, "node", "env-opt-in", "decoded", quantity=1, **dict(routed, proxy="env"))
        check(node_client, "node", "unrelated", "direct", quantity=1, unrelated=True)
        app.ok("setPolicy", **policy(development=True, revision=3))
        check(curl_client, "curl", "revoked", "opaque", quantity=1, **routed)
        check(node_client, "node", "revoked", "opaque", quantity=1, **node_routed)

        for log, expected in expected_receipts.items():
            require([row["marker"] for row in receipts(log)] == expected, "unexpected or duplicate Parcel receipts")
    events = parcel.app.seen()
    capture = json.dumps(events)
    require(not any(marker in capture for marker in missed), "inaccessible marker appeared in engine events")
    for kind in ("request", "response"):
        require({event["flowID"] for event in events if event["type"] == kind} == set(decoded),
                f"unexpected decoded {kind}")
    require({event["flowID"] for event in events if event["type"] == "tunnel"} == tunnels,
            "unexpected tunnel, including on direct or unrelated requests")
    require(os.environ == parent_environment, "parent environment changed")
    print(f"PASS {run} receipts main={len(expected_receipts[parcel.origin_log])} unrelated=1; "
          f"decoded={len(decoded)} opaque={len(tunnels)}; ports closed, scratch removed, parent environment unchanged",
          flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("engine", help="path to the bundled mitmdump")
    parser.add_argument("--curl", default="/usr/bin/curl", help="curl binary")
    parser.add_argument("--node", default="node", help="Node binary with --use-env-proxy support")
    args = parser.parse_args()
    node = shutil.which(args.node)
    curl = shutil.which(args.curl)
    if node is None or curl is None:
        parser.error("require executable curl and Node binaries")
    exercise(Path(args.engine).resolve(), curl, node)
