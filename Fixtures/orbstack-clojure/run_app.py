#!/usr/bin/env python3
"""Exercise the actual background Mitten app with isolated OrbStack Compose projects."""

import argparse
import base64
from contextlib import ExitStack, contextmanager
import hashlib
import http.client
import json
import os
from pathlib import Path
import shutil
import signal
import socket
import ssl
import tempfile
import time
from types import SimpleNamespace

from project_client import (BODY_METHODS, FORM_AUTHORIZATION, FORM_BODY, FORM_TYPE, REDACTED_FORM_BODY,
                            command, read_configuration)
from harness import events, raw_status, reachable, require, run, send_raw, wait_for
from run import Proof


BODY_LIMIT = 65_536
RELAY_AUTH_PREFIX = base64.b64encode(b"mitten-relay").decode()


class Acceptance:
    def __init__(self, app, proof, *, prefix="orb-app-", delete_seed=None):
        self.app = app
        self.proof = proof
        self.root = proof.directory
        self.prefix = prefix
        self.pid = None
        self.public_ca = proof.worker_trust / "capture-ca.crt"
        self.barrier = self.root / "barrier"
        self.barrier.mkdir()
        if proof.orb:
            overlay = self.root / "app-compose.json"
            origin = {"entrypoint": ["python", "-B", "/fixture/services.py", "origin", "--bind", "0.0.0.0",
                                     "--certs", "/certs", "--barrier", "/barrier"],
                      "volumes": [f"{self.barrier}:/barrier:ro"]}
            if delete_seed is not None:
                origin["entrypoint"] += ["--delete-seed", "/delete-seed.json"]
                origin["volumes"].append(f"{delete_seed}:/delete-seed.json:ro")
            overlay.write_text(json.dumps({"services": {"orders": origin, "replacement": origin}}))
            proof.compose_files.append(overlay)

    def relay_ids(self):
        return set(run(self.proof.docker + ["container", "ls", "--all", "--quiet", "--no-trunc",
                                           "--filter", "label=dev.mitten.orbstack.session"]).splitlines())

    def app_state(self):
        error = self.root / "error.json"
        if error.exists():
            raise RuntimeError(error.read_text())
        state = self.root / "app-state.json"
        if state.exists():
            data = json.loads(state.read_text())
            self.pid = data["pid"]
            return data
        return {}

    def command(self, value):
        pending = self.root / "command.pending"
        pending.write_text(value)
        pending.rename(self.root / "app-command")

    def app_is_live(self):
        if self.pid is None:
            return False
        invocation = self.proof.safe(run_or_empty(["ps", "-p", str(self.pid), "-o", "command="]))
        return invocation.startswith(f"{self.app / 'Contents/MacOS/Mitten'} --mitten-orbstack-acceptance ")

    def stop_app(self):
        if self.app_is_live():
            os.kill(self.pid, signal.SIGTERM)

    def report_audit(self, *, settled):
        path = self.root / f"audit-{self.session}.jsonl"
        require(path.exists(), "App did not write the authenticated frame audit")
        entries = [json.loads(line) for line in self.safe(path.read_text()).splitlines()]
        require(any(item.get("category") == "orbStackOrigin" for item in entries), "App did not audit a relay origin")
        if settled:
            require(any(item.get("type") == "settled" and item.get("droppedPreviews") == 0 for item in entries),
                    "App did not audit clean settlement")
        print(json.dumps([entry for entry in entries if entry.get("marker") or entry.get("category") in ("orbStackOrigin", "clientTLS", "upstreamTLS")
                          or entry.get("type") == "settled"]))

    def start_app(self, network, *, http=8080, https=8443):
        self.ports = {"http": http, "https": https}
        self.host = "orders" if network else "127.0.0.1"
        (self.root / "app-input.json").write_text(json.dumps({"name": self.proof.project + " / worker", "networkID": network,
            "origin": self.host if network else None, "http": str(http), "https": str(https),
            "upstreamCA": str(self.proof.trust / "origin-ca.crt")}))
        self.proof.cleanup.callback(self.stop_app)
        run(["open", "-g", "-n", "--stdout", self.root / "app.stdout", "--stderr", self.root / "app.stderr",
             "--env", f"MITTEN_PROJECT_TRACE={self.root / 'audit'}",
             "--env", f"MITTEN_PROJECT_MARKER_PREFIX={self.prefix}", self.app, "--args",
             "--mitten-orbstack-acceptance", self.root, "-MittenAcceptanceMenu", "YES"])

    def ready(self):
        def live_state():
            data = self.app_state()
            return data if data.get("phase") == "live" else None

        try:
            state = wait_for(live_state, "The background app did not report live", timeout=50)
        except RuntimeError:
            for name in ("app-state.json", "app.stdout", "app.stderr"):
                path = self.root / name
                if path.exists():
                    print(self.safe(path.read_text()))
            for path in self.root.glob("audit-*.jsonl"):
                print(self.safe(path.read_text()))
            raise
        settings_file = Path(state["file"])
        self.settings = read_configuration(settings_file)
        self.session = state["session"]
        self.proof.all_tokens.append(("mitten", self.settings["password"]))
        require(self.settings["proxyHost"] == ("host.docker.internal" if self.proof.orb else "127.0.0.1"),
                "unexpected elected client endpoint")
        require(set(self.settings["origins"]) == {f"{scheme}://{self.host}:{port}" for scheme, port in self.ports.items()},
                "unexpected origins")
        self.endpoint = ("127.0.0.1", self.settings["proxyPort"])
        self.session_directory = settings_file.parent
        shutil.copyfile(self.settings["captureCA"], self.public_ca)
        print(f"App session {self.session} pid {self.pid} on {self.endpoint}")

    def request(self, scheme, suffix, *, proxied=True, caller="worker", project=None, ca=None, status=200, failure=None,
                body_file=None, method=None, content_type=None):
        marker = self.prefix + suffix
        (self.barrier / marker).touch()
        settings = self.settings if proxied else None
        args = command("java", "/jars/*", scheme, marker, 8080 if scheme == "http" else 8443,
                       origin_host="orders", settings=settings, trusted_ca=f"/trust/{ca or ('capture-ca.crt' if proxied else 'origin-ca.crt')}",
                       client_path="/fixture/client.clj", body_file=body_file, method=method, content_type=content_type)
        result = self.proof.compose(project or self.proof.project, "exec", "-T", caller, *args, check=False,
                                    input=(settings["password"] if settings else "") + "\n")
        output = self.safe(result.stdout)
        print(output.strip())
        if failure:
            require(result.returncode == 2 and failure in output, output)
        else:
            require(result.returncode == 0 and f"response {marker} {status} " in output, output)
        return marker

    def safe(self, output):
        require("mitten-relay:" not in output and RELAY_AUTH_PREFIX not in output, "proof output contains relay authorization")
        return self.proof.safe(output)

    def snapshot(self):
        output = self.root / "app-rows.json"
        output.unlink(missing_ok=True)
        self.command("snapshot")
        wait_for(lambda: output.exists() or self.app_state().get("error"), "App inspector snapshot unavailable")
        snapshot = json.loads(self.safe(output.read_text()))
        har = json.loads(self.safe((self.root / "app.har").read_text()))
        for entry in har["log"]["entries"]:
            for message in (entry["request"], entry["response"]):
                require(all(header["name"].lower() != "proxy-authorization" for header in message["headers"]),
                        "HAR contained proxy authorization")
        require(snapshot["nativeRows"] == len(snapshot["rows"]), str(snapshot))
        print(json.dumps(snapshot))
        return snapshot["rows"]

    def captured(self, suffix, origin, relay_ip=None):
        rows = self.snapshot()
        for scheme, port in (("http", 8080), ("https", 8443)):
            marker = f"{self.prefix}{suffix}-{scheme}"
            matches = [row for row in rows if row["url"] == f"{scheme}://orders:{port}/proof/{marker}"]
            require(len(matches) == 1 and matches[0]["status"] == 200 and matches[0]["body"] == f"{origin} {marker}", str(matches))
            requests = [event for event in self.proof.origin_requests(self.proof.project, self.proof.origin_service) if event["marker"] == marker]
            require(len(requests) == 1 and not requests[0]["proxy_authorization"] and requests[0]["host"] == f"orders:{port}"
                    and requests[0]["sni"] == ("orders" if scheme == "https" else None)
                    and (relay_ip is None or requests[0]["peer"] == relay_ip), str(requests))
            print(json.dumps(requests[0]))
        return rows

    def pair(self, label):
        for scheme in ("http", "https"):
            self.request(scheme, f"{label}-{scheme}")

    def upload_headers(self, connection, method, marker, length, content_type, *, authorized=True, host="orders:8080"):
        auth = ""
        if authorized:
            token = base64.b64encode(f"mitten:{self.settings['password']}".encode()).decode()
            auth = f"Proxy-Authorization: Basic {token}\r\n"
        connection.sendall((f"{method} http://orders:8080/proof/{marker} HTTP/1.1\r\nHost: {host}\r\n"
                            f"{auth}X-Request-Marker: {marker}\r\n"
                            f"Content-Type: {content_type}\r\nContent-Length: {length}\r\n\r\n").encode())

    def form_with_application_authorization(self):
        marker = self.prefix + "form-app-auth"
        (self.barrier / marker).touch()
        with socket.create_connection(self.endpoint, timeout=4) as raw:
            require(send_raw(raw, "CONNECT", "orders:8443", self.settings["password"], user="mitten") == 200,
                    "Form CONNECT refused")
            trust = ssl.create_default_context(cafile=self.public_ca)
            with trust.wrap_socket(raw, server_hostname="orders") as connection:
                connection.sendall((f"POST /proof/{marker} HTTP/1.1\r\nHost: orders:8443\r\n"
                                    f"X-Request-Marker: {marker}\r\nAuthorization: {FORM_AUTHORIZATION}\r\n"
                                    f"Content-Type: {FORM_TYPE}\r\nContent-Length: {len(FORM_BODY)}\r\n\r\n").encode()
                                   + FORM_BODY)
                with http.client.HTTPResponse(connection) as reply:
                    reply.begin()
                    require(reply.status == 200, "Form with application authorization refused")
                    require(json.loads(reply.read()) == {"result": f"{self.proof.project}-orders {marker}"},
                            "Raw form got the wrong response")
        return marker

    def check_uploads(self, relay_ip):
        proof = self.proof
        admitted, direct = {}, {}
        for method in BODY_METHODS:
            for scheme in ("http", "https"):
                label = method.lower()
                start = f'{{ "method" : "{method}", "scheme" : "{scheme}", "café" : "☕", "data" : "'.encode()
                end = b'" }\n'
                json_body = start + b"x" * (BODY_LIMIT - len(start) - len(end)) + end
                edn_body = f'; literal EDN\n{{:method :{label}  :scheme :{scheme}  :item #mitten/item "café ☕"}}\n'.encode()
                for media, content_type, body in (("json", "application/json", json_body), ("edn", "application/edn", edn_body),
                                                  ("form", FORM_TYPE, FORM_BODY)):
                    prefix = label if media == "json" else f"{media}-{label}"
                    filename = f"{prefix}-{scheme}.{media}"
                    for trust in (proof.trust, proof.worker_trust):
                        (trust / filename).write_bytes(body)
                    args = {"body_file": f"/trust/{filename}", "method": None if method == "POST" else method,
                            "content_type": content_type if media != "json" else None}
                    case = (method, scheme, content_type, body)
                    admitted[self.request(scheme, f"{prefix}-{scheme}", **args)] = case
                    direct[self.request(scheme, f"{prefix}-direct-{scheme}", proxied=False, caller="other", **args)] = case

        app_auth = self.form_with_application_authorization()
        admitted[app_auth] = ("POST", "https", FORM_TYPE, FORM_BODY)
        denied = set()
        oversized = [(method.lower(), method, "application/json") for method in BODY_METHODS]
        for label, method, content_type in oversized + [("edn-put", "PUT", "application/edn"), ("form-put", "PUT", FORM_TYPE)]:
            marker = self.prefix + label + "-over-limit"
            with socket.create_connection(self.endpoint, timeout=4) as connection:
                self.upload_headers(connection, method, marker, BODY_LIMIT + 1, content_type)
                require(connection.recv(1024) == b"", f"Oversize {method} was not closed at the headers gate")
            denied.add(marker)
        marker = self.prefix + "form-wrong-host"
        for authorized, status in ((False, 407), (True, 403)):
            with socket.create_connection(self.endpoint, timeout=4) as connection:
                self.upload_headers(connection, "POST", marker, 2, FORM_TYPE, authorized=authorized, host="other:8080")
                connection.sendall(b"a=")
                with http.client.HTTPResponse(connection) as reply:
                    reply.begin()
                    require(reply.status == status, f"Wrong-host form returned {reply.status}, expected {status}")
        denied.add(marker)
        head = self.prefix + "head"
        (self.barrier / head).touch()
        with socket.create_connection(self.endpoint, timeout=4) as connection:
            require(send_raw(connection, "HEAD", "orders:8080", self.settings["password"], user="mitten", marker=head) == 200,
                    "HEAD regression on the opted-in Compose route")

        rows = self.snapshot()
        har = json.loads((self.root / "app.har").read_text())["log"]["entries"]
        observed = events(self.safe(proof.origin_logs(proof.project, proof.origin_service)))
        redacted = self.safe((self.root / "app-redacted.har").read_text())
        require(all(marker not in redacted for marker in ("synthetic-form-flat", "synthetic-form-nested", FORM_AUTHORIZATION)),
                "Redacted HAR contained a form secret")
        redacted_entries = {entry["request"]["url"]: entry for entry in json.loads(redacted)["log"]["entries"]}
        require(any(row.get("renderedFormResponse") for row in rows), "Native inspector did not render a form response")
        direct_ip = proof.container_ip("other", proof.project)
        for marker, (method, scheme, content_type, body) in (admitted | direct).items():
            authorization = [FORM_AUTHORIZATION] if marker == app_auth else []
            digest = hashlib.sha256(body).hexdigest()
            receipts = [entry for entry in observed if entry.get("marker") == marker and entry["event"] == "origin"]
            bodies = [entry for entry in observed if entry.get("marker") == marker and entry["event"] == "origin-body"]
            peer = relay_ip if marker in admitted else direct_ip
            port = 8080 if scheme == "http" else 8443
            url = f"{scheme}://orders:{port}/proof/{marker}"
            require(len(receipts) == 1 and receipts[0]["method"] == method and receipts[0]["peer"] == peer
                    and receipts[0]["content_type"] == content_type
                    and receipts[0]["host"] == f"orders:{port}" and receipts[0]["path"] == f"/proof/{marker}"
                    and receipts[0]["tls"] == (scheme == "https") and receipts[0]["sni"] == ("orders" if scheme == "https" else None)
                    and not receipts[0]["proxy_authorization"], str(receipts))
            require(bodies == [{"event": "origin-body", "marker": marker, "bytes": len(body), "sha256": digest}], str(bodies))
            if content_type == FORM_TYPE:
                headers = [entry["headers"] for entry in observed if entry["event"] == "form-headers" and entry["marker"] == marker]
                require(len(headers) == 1 and header_values(headers[0], "authorization") == authorization,
                        f"{marker}: unexpected origin application authorization header")
            matches = [entry["request"] for entry in har if entry["request"]["url"].endswith(f"/proof/{marker}")]
            native = [row for row in rows if row["url"].endswith(f"/proof/{marker}")]
            if marker in admitted:
                require(len(native) == 1 and native[0]["method"] == method and native[0]["url"] == url
                        and native[0]["status"] == 200, str(native))
                if content_type == "application/edn":
                    require(native[0].get("ednText") == body.decode(), f"Native EDN preview differs for {marker}")
                stored = native[0].get("savedRequest")
                require(stored and (self.root / stored).read_bytes() == body, f"Native Save Body differs from the origin for {marker}")
                require(len(matches) == 1 and matches[0]["method"] == method and matches[0]["url"] == url
                        and matches[0]["bodySize"] == len(body)
                        and matches[0].get("postData", {}).get("mimeType") == content_type
                        and matches[0].get("postData", {}).get("text", "").encode() == body
                        and "Complete body unavailable" not in matches[0].get("comment", ""),
                        f"Native HAR differs from the complete request body for {marker}")
                if content_type == FORM_TYPE:
                    exchange = next(entry for entry in har if entry["request"]["url"] == url)
                    self.check_form_response(native[0], exchange, redacted_entries[url], marker, authorization)
            else:
                require(not native and not matches, f"Direct marker appeared in the inspector or HAR: {marker}")
            print(f"{marker}: one origin {method}, byte count {len(body)}, SHA-256 {digest}"
                  + (", native Save Body and HAR match" if marker in admitted else ", no native row"))
        require(any(row["url"].endswith(f"/proof/{head}") and row["status"] == 200 for row in rows), "HEAD missing in native rows")
        for marker in sorted(denied):
            require(all(entry.get("marker") != marker for entry in observed)
                    and all(not row["url"].endswith(f"/proof/{marker}") for row in rows), f"{marker}: oversize upload was admitted")
            print(f"{marker}: rejected with no origin receipt or native row")

    def check_form_response(self, row, unredacted, redacted, marker, authorization):
        response = {"result": f"{self.proof.project}-orders {marker}"}
        require(row["formText"].encode() == FORM_BODY and json.loads(row["body"]) == response
                and header_values(row["requestHeaders"], "authorization") == authorization
                and header_values(row["responseHeaders"], "x-receipt") == ["form-received"],
                f"{marker}: native inspector lost the form or its response")
        if "renderedFormResponse" in row:
            require(json.loads(row["renderedFormResponse"]) == response, f"{marker}: rendered response differs")
        for exchange, body, auth, receipt in (
            (unredacted, FORM_BODY, authorization, "form-received"),
            (redacted, REDACTED_FORM_BODY, ["[REDACTED]"] if authorization else [], "[REDACTED]"),
        ):
            request, reply = exchange["request"], exchange["response"]
            require(request["postData"]["text"].encode() == body and reply["status"] == 200
                    and json.loads(reply["content"]["text"]) == response
                    and har_header_values(request, "authorization") == auth
                    and har_header_values(reply, "x-receipt") == [receipt]
                    and not any(har_header_values(message, "proxy-authorization") for message in (request, reply)),
                    f"{marker}: HAR did not apply the expected form and response policy")

    @contextmanager
    def hold_partial_upload(self, method, content_type="application/json"):
        media = {"application/edn": "edn-", FORM_TYPE: "form-"}.get(content_type, "")
        label = media + method.lower()
        marker = self.prefix + label + "-pending-stop"
        with socket.create_connection(self.endpoint, timeout=4) as connection:
            self.upload_headers(connection, method, marker, 2, content_type)
            connection.sendall(b"{")
            time.sleep(0.25)
            yield
            require(not connection.recv(1), f"{marker}: partial upload survived Stop")
        require(all(entry.get("marker") != marker for entry in
                    self.proof.origin_requests(self.proof.project, self.proof.origin_service)), f"{marker}: reached the origin")
        require(all(not row["url"].endswith(f"/proof/{marker}") for row in self.snapshot()), f"{marker}: made a row")
        print(f"{marker}: Stop closed the partial {method} with no origin receipt or native row")

    def check_overlapping_session(self, network, baseline, first_relay):
        with tempfile.TemporaryDirectory(prefix="mitten-orbstack-proof-", dir="/private/tmp") as scratch, ExitStack() as cleanup:
            second_proof = Proof(self.proof.options, Path(scratch), cleanup)
            second_proof.trust = self.proof.trust
            other = Acceptance(self.app, second_proof)
            other.start_app(network)
            other.ready()
            active = self.relay_ids() - baseline
            require(len(active) == 2 and first_relay in active and reachable(self.endpoint),
                    "A second app interrupted the first relay")
            other.command("stop")
            wait_for(lambda: other.app_state().get("phase") == "idle", "Second app did not stop")
            require(self.relay_ids() == baseline | {first_relay} and reachable(self.endpoint),
                    "Stopping the second app changed the first relay")
            other.command("quit")
            wait_for(lambda: not other.app_is_live(), "Second app did not exit")
        print("Two simultaneous app sessions retained independent relay ownership")

    @contextmanager
    def hold_origin(self, purpose):
        marker = self.prefix + "held-" + purpose
        with socket.create_connection(self.endpoint, timeout=4) as connection:
            require(send_raw(connection, "CONNECT", "orders:8443", self.settings["password"], user="mitten") == 200,
                    "held CONNECT refused")
            context = ssl.create_default_context(cafile=self.public_ca)
            with context.wrap_socket(connection, server_hostname="orders") as tls:
                tls.sendall(f"GET /proof/{marker} HTTP/1.1\r\nHost: orders:8443\r\nX-Request-Marker: {marker}\r\n\r\n".encode())
                wait_for(lambda: any(event["marker"] == marker for event in
                                    self.proof.origin_requests(self.proof.project, self.proof.origin_service)),
                         "Held HTTPS request did not reach the origin")
                yield tls
                require(not tls.recv(1), f"{purpose} did not close the held origin tunnel")

    def exercise(self):
        proof = self.proof
        baseline = self.relay_ids()
        for project in (proof.project, proof.second):
            proof.cleanup.callback(proof.project_down, project)
        proof.compose(proof.project, "up", "-d", "worker", "other")
        proof.start_origin()
        proof.compose(proof.second, "up", "-d", "orders", "other")
        wait_for(lambda: proof.origin_ready(proof.second, "orders"), "Second origin unavailable")
        network = run(proof.docker + ["network", "inspect", "--format", "{{.Id}}", proof.project + "_default"])
        self.start_app(network)
        self.ready()
        relays = self.relay_ids() - baseline
        require(len(relays) == 1, "expected one app-owned container")
        relay = relays.pop()
        self.check_overlapping_session(network, baseline, relay)
        data = json.loads(run(proof.docker + ["container", "inspect", relay]))[0]
        relay_ip = data["NetworkSettings"]["Networks"][proof.project + "_default"]["IPAddress"]
        self.pair("captured")
        markers = []
        for scheme in ("http", "https"):
            for scope, project in (("other", proof.project), ("second", proof.second)):
                marker = self.request(scheme, f"direct-{scope}-{scheme}", proxied=False, caller="other", project=project)
                matches = [event for event in proof.origin_requests(project, "orders") if event["marker"] == marker]
                require(len(matches) == 1 and matches[0]["peer"] == proof.container_ip("other", project), str(matches))
                markers.append(marker)
        rows = self.captured("captured", proof.project + "-orders", relay_ip)
        require(all(not row["url"].endswith(tuple(markers)) for row in rows), "direct service made a row")
        for method, port in (("GET", 8080), ("CONNECT", 8443)):
            for username, credential in (("mitten", None), ("other", self.settings["password"])):
                require(raw_status(self.endpoint, method, f"orders:{port}", credential, user=username) == 407,
                        "Invalid credential admitted")
            require(raw_status(self.endpoint, method, f"elsewhere:{port}", self.settings["password"], user="mitten") == 403,
                    "Unapproved authority admitted")
        for name in (None, "elsewhere"):
            with socket.create_connection(self.endpoint, timeout=4) as raw:
                require(send_raw(raw, "CONNECT", "orders:8443", self.settings["password"], user="mitten") == 200,
                        "TLS name control did not reach the ClientHello gate")
                trust = ssl.create_default_context(cafile=self.public_ca)
                # Prove the engine closes before offering any certificate, even with hostname checking relaxed here.
                trust.check_hostname = False
                try:
                    with trust.wrap_socket(raw, server_hostname=name):
                        raise RuntimeError("Unapproved SNI received a capture certificate")
                except (ssl.SSLEOFError, ConnectionResetError):
                    print(f"App refused ClientHello with SNI {name!r}")
        require(self.snapshot() == rows, "Authorization denials made inspector rows")
        self.check_uploads(relay_ip)
        self.request("https", "missing-capture-ca", ca="origin-ca.crt", failure="SSLHandshakeException")
        for leaf in ("wrong-name", "untrusted"):
            proof.switch_leaf(leaf)
            marker = self.request("https", leaf, status=502)
            require(all(event["marker"] != marker for event in proof.origin_requests(proof.project, "orders")), leaf)
        proof.switch_leaf("valid")
        old_ip = proof.container_ip("orders")
        proof.compose(proof.project, "up", "-d", "replacement")
        wait_for(lambda: proof.origin_ready(proof.project, "replacement"), "Replacement origin unavailable")
        new_ip = proof.container_ip("replacement")
        require(old_ip != new_ip, "Replacement reused the origin's IP")
        proof.compose(proof.project, "stop", "--timeout", "2", "orders")
        proof.compose(proof.project, "rm", "-f", "orders")
        proof.origin_service = "replacement"
        self.pair("replaced")
        self.captured("replaced", proof.project + "-replacement", relay_ip)
        print(f"App capture followed orders from {old_ip} to {new_ip}")
        old_settings = self.settings.copy()
        shutil.copyfile(self.public_ca, proof.worker_trust / "old-capture-ca.crt")
        with (self.hold_origin("stop"), self.hold_partial_upload("POST"), self.hold_partial_upload("PATCH"),
              self.hold_partial_upload("PATCH", "application/edn"), self.hold_partial_upload("PATCH", FORM_TYPE)):
            self.command("stop")
            wait_for(lambda: self.app_state().get("phase") == "idle", "App did not finish Stop")
        require(not self.session_directory.exists() and not reachable(self.endpoint) and self.relay_ids() == baseline,
                "Stop left app-owned resources")
        self.report_audit(settled=True)
        for scheme in ("http", "https"):
            self.request(scheme, f"restored-{scheme}", proxied=False)
        self.command("start")
        self.ready()
        require(self.settings["password"] != old_settings["password"], "App reused the credential")
        require(raw_status(self.endpoint, "CONNECT", "orders:8443", old_settings["password"], user="mitten") == 407,
                "Old credential admitted on restart")
        self.request("https", "old-capture-ca", ca="old-capture-ca.crt", failure="SSLHandshakeException")
        self.pair("rotated")
        self.captured("rotated", proof.project + "-replacement")
        with self.hold_origin("quit"):
            self.command("quit")
            try:
                wait_for(lambda: not self.app_is_live(), "The disposable app did not quit")
            except RuntimeError:
                print(self.app_state())
                self.report_audit(settled=False)
                raise
        require(not self.session_directory.exists() and not reachable(self.endpoint) and self.relay_ids() == baseline,
                "Quit left app-owned resources")
        self.report_audit(settled=True)
        for name in ("app.stdout", "app.stderr"):
            self.safe((self.root / name).read_text())
        print("PASS: actual app inspector rows, replacement DNS, Stop and deferred Quit")


def header_values(headers, name):
    return [value for field, value in headers if field.lower() == name]


def har_header_values(message, name):
    return header_values(((header["name"], header["value"]) for header in message["headers"]), name)


def run_or_empty(args):
    from harness import invoke
    outcome = invoke(args)
    return outcome.stdout.strip() if outcome.returncode == 0 else ""


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("--maven", type=Path, default=Path.home() / ".m2/repository")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="mitten-orbstack-proof-", dir="/private/tmp") as scratch, ExitStack() as cleanup:
        proof = Proof(SimpleNamespace(orbstack=True, maven=args.maven), Path(scratch), cleanup)
        Acceptance(args.app.resolve(), proof).exercise()


if __name__ == "__main__":
    main()
