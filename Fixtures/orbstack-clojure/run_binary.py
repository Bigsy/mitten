#!/usr/bin/env python3
"""Check binary uploads through a native Loopback or private Compose session."""

import argparse
import base64
from contextlib import ExitStack, contextmanager
import hashlib
import http.client
import json
import os
from pathlib import Path
import shlex
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import time
import uuid

from project_client import (BINARY_PATTERN, BINARY_RECEIPT, BINARY_REPLY, BINARY_TYPE, BODY_METHODS,
                            FIXTURE, command, read_configuration)
from harness import events, invoke, raw_status, reachable, require, run, send_raw, wait_for
from run import Proof
from run_app import Acceptance, har_header_values, header_values


PAYLOAD = BINARY_PATTERN * 4096
DIGEST = "d901e016de6efa127c5a6d9af213f18a970106b76603bc327cbf849ea1c8972f"
MIXED_TYPE = "Application/Octet-Stream"
UPLOAD_EFFECTS = {"requestAdmitted", "dial", "upstream", "orbStackOrigin"}


class BinaryAcceptance(Acceptance):
    def __init__(self, options, proof):
        super().__init__(options.app.resolve(), proof, prefix=f"binary-{uuid.uuid4().hex[:8]}-")
        self.evidence = options.evidence
        self.captured_uploads = {}
        self.not_captured = set()
        self.direct_peer = self.capture_peer = "127.0.0.1"
        self.config_copy = proof.worker_trust / "client.json"
        for name, payload in (("short", BINARY_PATTERN), ("limit", PAYLOAD), ("over", PAYLOAD + b"\0")):
            (proof.jars / f"{name}.bin").write_bytes(payload)

    def origin_events(self):
        return events(self.safe(self.proof.origin_logs(self.proof.project, "orders")))

    def audit(self):
        return [json.loads(line) for line in self.safe((self.root / f"audit-{self.session}.jsonl").read_text()).splitlines()]

    def ready(self):
        super().ready()
        if not self.proof.orb:
            return
        relays = self.relay_ids() - self.baseline
        require(len(relays) == 1, "Expected one session-owned relay")
        relay = relays.pop()
        info = json.loads(run(self.proof.docker + ["inspect", relay]))[0]
        require(not info["HostConfig"]["PortBindings"], "The relay published a host port")
        self.capture_peer = info["NetworkSettings"]["Networks"][self.proof.project + "_default"]["IPAddress"]
        shutil.copyfile(self.session_directory / "client.json", self.config_copy)
        self.config_copy.chmod(0o600)
        self.settings = read_configuration(self.config_copy)
        for name in ("client.json", "capture-ca.crt"):
            self.proof.compose(self.proof.project, "exec", "-T", "worker", "test", "-r", f"/trust/{name}")
            self.proof.compose(self.proof.project, "exec", "-T", "other", "test", "!", "-e", f"/trust/{name}")
        mode = self.proof.compose(self.proof.project, "exec", "-T", "worker", "stat", "-c", "%a", "/trust/client.json")
        require(mode == "600", f"Elected client configuration mode was {mode}")

    def receipt(self, marker, scheme, method, mime, payload, peer):
        observed = self.origin_events()
        receipts = [event for event in observed if event["event"] == "origin" and event.get("marker") == marker]
        require(len(receipts) == 1, f"{marker}: expected one origin receipt, got {len(receipts)}")
        receipt = receipts[0]
        require(receipt["path"] == f"/proof/{marker}" and receipt["method"] == method
                and receipt["host"] == f"{self.host}:{self.ports[scheme]}"
                and receipt["http_version"] == "HTTP/1.1" and receipt["peer"] == peer
                and receipt["tls"] == (scheme == "https")
                and receipt["sni"] == (self.host if self.proof.orb and scheme == "https" else None)
                and receipt["content_types"] == [mime] and receipt["content_lengths"] == [str(len(payload))]
                and not (receipt["proxy_authorization"] or receipt["content_encoding"] or receipt["transfer_encoding"]),
                str(receipt))
        bodies = [event for event in observed if event["event"] == "origin-body" and event.get("marker") == marker]
        require(bodies == [{"event": "origin-body", "marker": marker, "bytes": len(payload),
                            "sha256": hashlib.sha256(payload).hexdigest()}], str(bodies))
        print(json.dumps(receipt), json.dumps(bodies[0]), flush=True)
        return receipt

    def jvm(self, suffix, scheme, method, mime, *, source="limit", direct=False, oversized=False):
        marker = self.prefix + suffix
        (self.barrier / marker).touch()
        proof = self.proof
        settings = None if direct else self.settings
        ca = proof.trust / "origin-ca.crt" if direct else self.public_ca
        before = len(self.audit())
        args = command(proof.java, "/jars/*" if proof.orb else f"{proof.jars}/*", scheme, marker, self.ports[scheme],
                       origin_host=self.host, settings=settings, trusted_ca=f"/trust/{ca.name}" if proof.orb else ca,
                       client_path="/fixture/client.clj" if proof.orb else FIXTURE / "client.clj",
                       body_file=f"/jars/{source}.bin" if proof.orb else proof.jars / f"{source}.bin",
                       method=method, content_type=mime)
        password = (settings["password"] if settings else "") + "\n"
        if proof.orb:
            result = proof.compose(proof.project, "exec", "-T", "other" if direct else "worker", *args,
                                   check=False, input=password)
        else:
            result = invoke(args, input=password)
        output = self.safe(result.stdout)
        print(output.strip(), flush=True)
        route = "direct" if direct else "proxy"
        require(f"selector {scheme} {self.host} {self.ports[scheme]} {route}" in output, output)
        if oversized:
            require(result.returncode == 2 and f"failure {marker} " in output, output)
            wait_for(lambda: any(event.get("category") == "terminalRefusal" for event in self.audit()[before:]),
                     f"{marker}: no terminal framing refusal")
            self.not_captured.add(marker)
            self.no_uploads(before, {marker})
            return
        reply = base64.b64encode(BINARY_REPLY).decode()
        require(result.returncode == 0 and
                f'response-bytes {marker} 200 ["application/json"] ["{BINARY_RECEIPT}"] {reply}' in output, output)
        payload = (proof.jars / f"{source}.bin").read_bytes()
        peer = self.direct_peer if direct else self.capture_peer
        receipt = self.receipt(marker, scheme, method, mime, payload, peer)
        if direct:
            require(not any(event.get("category") in UPLOAD_EFFECTS | {"ingress"} for event in self.audit()[before:]),
                    f"{marker}: the direct caller entered project capture")
            self.not_captured.add(marker)
            return
        self.captured_uploads[marker] = (scheme, method, mime, payload)
        self.check_admission(before, marker, scheme, receipt)

    def check_admission(self, before, marker, scheme, receipt):
        def captured():
            trace = self.audit()[before:]
            ids = {event["flowID"] for event in trace if event.get("marker") == marker and event["type"] == "request"}
            stored = {flow for event in trace for flow in event.get("storedFlowIDs", [])}
            response = any(event.get("marker") == marker and event["type"] == "response" for event in trace)
            return (trace, ids) if len(ids) == 1 and ids <= stored and response else None

        trace, ids = wait_for(captured, f"{marker}: no completed session upload")
        admitted = [event["flowID"] for event in trace if event.get("category") == "requestAdmitted"]
        require(len(admitted) == 1 and set(admitted) == ids, str(trace))
        require(any(event.get("flowID") in ids and (
            (self.proof.orb and event.get("category") == "orbStackOrigin"
             and event.get("destination") == f"{receipt['local'][0]}:{self.ports[scheme]}")
            or (not self.proof.orb and event.get("category") == "upstream"
                and event.get("upstreamLocal") == f"{receipt['peer']}:{receipt['peer_port']}")) for event in trace),
                f"{marker}: receipt did not match the audited origin")

    def no_uploads(self, before, markers):
        require(not any(event.get("category") in UPLOAD_EFFECTS or event["type"] in {"request", "response", "stored"}
                        for event in self.audit()[before:]), f"{sorted(markers)}: upload changed session state")
        require(not any(event.get("marker") in markers for event in self.origin_events()),
                f"{sorted(markers)}: denied request reached the origin")

    @contextmanager
    def wire(self, scheme):
        with socket.create_connection(self.endpoint, timeout=5) as raw:
            if scheme == "http":
                yield raw
            else:
                require(send_raw(raw, "CONNECT", f"{self.host}:{self.ports['https']}", self.settings["password"],
                                 user="mitten") == 200, "Fixture CONNECT failed")
                trust = ssl.create_default_context(cafile=self.public_ca)
                with trust.wrap_socket(raw, server_hostname=self.host) as tls:
                    yield tls

    def send_headers(self, wire, scheme, marker, method, fields, *, token=None, authority=None, target=None):
        authority = authority or f"{self.host}:{self.ports[scheme]}"
        path = f"/proof/{marker}"
        target = target or (f"http://{authority}{path}" if scheme == "http" else path)
        if token is not None:
            value = base64.b64encode(f"mitten:{token}".encode()).decode()
            fields = (*fields, f"Proxy-Authorization: Basic {value}")
        head = [f"{method} {target} HTTP/1.1", f"Host: {authority}", f"X-Request-Marker: {marker}", *fields, "", ""]
        wire.sendall("\r\n".join(head).encode())

    @staticmethod
    def closed(connection, marker, *, allow_parser_error=False):
        data = b""
        try:
            while part := connection.recv(4096):
                data += part
                require(len(data) < 16_000, f"{marker}: unexpected response to refused framing")
        except ConnectionResetError:
            pass
        require(not data or (allow_parser_error and data.startswith(b"HTTP/1.1 400 ")),
                f"{marker}: unexpected response {data.splitlines()[0][:80]!r}" if data else marker)

    def refusals(self):
        body_type = f"Content-Type: {BINARY_TYPE}"
        valid = (body_type, "Content-Length: 16")
        invalid = [
            ("POST", fields) for fields in (
                (body_type,), (body_type, "Content-Length: 0"), (body_type, "Content-Length: 016"),
                (body_type, "Content-Length: 65537"), (*valid, "Content-Length: 16"),
                ("Content-Length: 16",), (*valid, body_type),
                ("Content-Type: application/x-octet-stream", "Content-Length: 16"),
                (f"{body_type}; charset=utf-8", "Content-Length: 16"), (f"{body_type}; profile=test", "Content-Length: 16"),
                (*valid, "Content-Encoding: identity"), (*valid, "Content-Encoding: gzip"),
                (body_type, "Transfer-Encoding: chunked"), (*valid, "Expect: 100-continue"),
                (*valid, "Trailer: Digest"), (*valid, "Connection: upgrade", "Upgrade: websocket"),
            )
        ] + [(method, valid) for method in ("GET", "HEAD", "DELETE", "OPTIONS", "post", "PuT", "PaTcH")]
        markers = set()
        before = len(self.audit())
        for scheme in self.ports:
            for index, (method, fields) in enumerate(invalid):
                marker = f"{self.prefix}refused-{scheme}-{index}"
                markers.add(marker)
                with self.wire(scheme) as wire:
                    authority = "unapproved.invalid:80" if scheme == "http" else None
                    self.send_headers(wire, scheme, marker, method, fields, authority=authority)
                    self.closed(wire, marker, allow_parser_error=True)
        for scope, authority in (("host", f"unapproved.invalid:{self.ports['http']}"),
                                 ("port", f"{self.host}:{self.ports['https']}"), ("scheme", None)):
            for auth_case, status, token in (("missing", 407, None), ("wrong", 407, "wrong"),
                                               ("valid", 403, self.settings["password"])):
                marker = f"{self.prefix}refused-{scope}-{auth_case}"
                markers.add(marker)
                target = f"https://{self.host}:{self.ports['http']}/proof/{marker}" if scope == "scheme" else None
                with self.wire("http") as wire:
                    self.send_headers(wire, "http", marker, "POST", valid, token=token, authority=authority, target=target)
                    wire.sendall(BINARY_PATTERN)
                    with http.client.HTTPResponse(wire) as response:
                        response.begin()
                        require(response.status == status, f"{marker}: expected {status}, got {response.status}")
        for token in (None, "wrong"):
            require(raw_status(self.endpoint, "CONNECT", f"{self.host}:{self.ports['https']}", token, user="mitten") == 407,
                    "CONNECT accepted a missing or wrong credential")
        require(raw_status(self.endpoint, "CONNECT", f"unapproved.invalid:{self.ports['https']}",
                           self.settings["password"], user="mitten") == 403, "CONNECT accepted unapproved authority")
        self.no_uploads(before, markers)
        self.not_captured.update(markers)
        print(f"Refused marked uploads {', '.join(sorted(markers))}", flush=True)

    @contextmanager
    def hold(self, suffix, scheme):
        marker = self.prefix + suffix
        before = len(self.audit())
        self.not_captured.add(marker)
        with self.wire(scheme) as wire:
            fields = (f"Content-Type: {BINARY_TYPE}", f"Content-Length: {len(PAYLOAD)}")
            token = self.settings["password"] if scheme == "http" else None
            self.send_headers(wire, scheme, marker, "PATCH", fields, token=token)
            wire.sendall(PAYLOAD[:-1])
            time.sleep(0.25)
            self.no_uploads(before, {marker})
            yield
            self.closed(wire, marker)
        self.no_uploads(before, {marker})
        print(f"{marker}: closed with one byte outstanding and no upload effects", flush=True)

    def check_snapshot(self, label, *, retained):
        native = self.snapshot()
        rows = {row["url"]: row for row in native}
        require(len(rows) == len(native), "Duplicate inspector URL")
        har = {}
        for redacted in (False, True):
            path = self.root / ("app-redacted.har" if redacted else "app.har")
            entries = json.loads(self.safe(path.read_text()))["log"]["entries"]
            har[redacted] = {entry["request"]["url"]: entry for entry in entries}
            require(len(har[redacted]) == len(entries), "Duplicate HAR URL")
        require(not any(url.endswith(tuple(self.not_captured)) for table in (rows, *har.values()) for url in table),
                "A direct or denied request appeared in the inspector or HAR")
        spools = set()
        for marker, (scheme, method, mime, payload) in self.captured_uploads.items():
            url = f"{scheme}://{self.host}:{self.ports[scheme]}/proof/{marker}"
            row = rows[url]
            require(row["method"] == method and row["status"] == 200 and row["requestKind"] == "binary"
                    and row["requestMIME"] == BINARY_TYPE and row["requestBytes"] == len(payload)
                    and header_values(row["requestHeaders"], "content-type") == [mime]
                    and header_values(row["responseHeaders"], "x-receipt") == [BINARY_RECEIPT]
                    and json.loads(row["renderedBinaryResponse"]) == json.loads(BINARY_REPLY), str(row))
            if retained:
                expected_hex = payload[:16].hex(" ").upper()
                require(row["offersEdit"] and row["offersCurl"] and row["unchanged"]
                        and f": {expected_hex};" in row["hex"],
                        f"{marker}: wrong Hex or request action state")
                saved = self.root / row["savedRequest"]
                require(saved.read_bytes() == payload, f"{marker}: Save Body changed bytes")
                curl = self.safe((self.root / row["curl"]).read_text())
                args = shlex.split(curl.replace("\\\n", ""))
                require("--data-binary" in args and args[args.index("--data-binary") + 1] == "@-"
                        and base64.b64encode(payload).decode() in args
                        and "proxy-authorization" not in curl.lower(), f"{marker}: cURL lost its verified bytes")
                spools.add(Path(row["spool"]))
                if self.evidence and label == "live":
                    shutil.copyfile(saved, self.evidence / f"{marker}.bin")
            else:
                require(not row["offersEdit"] and not row["offersCurl"] and "savedRequest" not in row and "hex" not in row,
                        f"{marker}: released bytes were still usable")
            for redacted, table in har.items():
                entry = table[url]
                request, reply = entry["request"], entry["response"]
                require(request["method"] == method and request["bodySize"] == len(payload)
                        and har_header_values(request, "content-type") == [BINARY_TYPE if redacted else mime]
                        and not har_header_values(request, "proxy-authorization")
                        and not har_header_values(reply, "proxy-authorization"),
                        f"{marker}: unexpected {'redacted' if redacted else 'unredacted'} HAR request")
                if retained and not redacted:
                    post = request["postData"]
                    require(post["mimeType"] == mime and post["_encoding"] == "base64"
                            and base64.b64decode(post["text"], validate=True) == payload, f"{marker}: HAR lost bytes")
                else:
                    require("postData" not in request, f"{marker}: HAR included a withheld payload")
                    if retained:
                        require("Body omitted because its contents could not be reliably redacted." in request["comment"],
                                f"{marker}: redacted HAR lost its omission note")
                receipt = "[REDACTED]" if redacted else BINARY_RECEIPT
                require(reply["status"] == 200 and har_header_values(reply, "content-type") == ["application/json"]
                        and har_header_values(reply, "x-receipt") == [receipt]
                        and (json.loads(reply["content"]["text"]) == json.loads(BINARY_REPLY) if redacted or not retained
                             else reply["content"]["text"].encode() == BINARY_REPLY), f"{marker}: HAR changed the reply")
        if self.evidence:
            for name in ("app-rows.json", "app.har", "app-redacted.har"):
                shutil.copyfile(self.root / name, self.evidence / f"{label}-{name}")
        return rows, spools

    def send_loopback_actions(self, rows):
        original = self.prefix + "post-http"
        row = rows[f"http://{self.host}:{self.ports['http']}/proof/{original}"]
        replay = self.prefix + "replay-http"
        curl = self.prefix + "curl-http"
        (self.root / "replay.json").write_text(json.dumps({"source": original, "destination": replay}))
        self.command("replay-binary")
        (self.barrier / replay).touch()
        wait_for(lambda: any(event.get("marker") == replay and event["event"] == "origin-body"
                             for event in self.origin_events()), "The explicit replay did not reach the origin")
        self.receipt(replay, "http", "POST", BINARY_TYPE, PAYLOAD, "127.0.0.1")
        copied = self.safe((self.root / row["curl"]).read_text())
        (self.barrier / curl).touch()
        result = subprocess.run(["/bin/zsh", "-fc", copied.replace(original, curl)], capture_output=True, timeout=15)
        self.safe(result.stdout.decode())
        diagnostic = self.safe(result.stderr.decode())
        require(result.returncode == 0 and result.stdout == BINARY_REPLY,
                f"{curl}: copied command did not return the origin reply ({result.returncode})\n{diagnostic}")
        self.receipt(curl, "http", "POST", BINARY_TYPE, PAYLOAD, "127.0.0.1")

    def settled(self, label):
        require(not self.session_directory.exists() and not reachable(self.endpoint), f"{label}: session resources remain")
        require(not self.proof.orb or self.relay_ids() == self.baseline, f"{label}: the session relay remains")
        trace = self.audit()
        require(any(event["type"] == "settled" and event["droppedPreviews"] == 0 for event in trace)
                and all(event["type"] not in {"invalid", "overflow"} for event in trace), f"{label}: incomplete audit")
        if self.evidence:
            (self.evidence / f"{label}-audit.jsonl").write_text("".join(json.dumps(event) + "\n" for event in trace))
        self.config_copy.unlink(missing_ok=True)
        self.public_ca.unlink()

    def exercise(self):
        proof = self.proof
        self.baseline = self.relay_ids() if proof.orb else set()
        if proof.orb:
            proof.cleanup.callback(proof.project_down, proof.project)
            proof.compose(proof.project, "up", "-d", "worker", "other")
            proof.start_origin()
            network = run(proof.docker + ["network", "inspect", "--format", "{{.Id}}", proof.project + "_default"])
            self.direct_peer = proof.container_ip("other")
            proof.container_ip("orders")
            self.start_app(network)
        else:
            proof.select_leaf("valid")
            proof.origin, proof.origin_log = proof.launch(
                [sys.executable, "-B", FIXTURE / "services.py", "origin", "--bind", "127.0.0.1", "--http-port", "0",
                 "--https-port", "0", "--identity", f"{proof.project}-orders", "--certs", proof.origin_certs], "origin")
            origin = wait_for(lambda: next((e for e in self.origin_events() if e["event"] == "origin-ready"), None),
                              "Loopback origin did not start")
            self.start_app(None, http=origin["http_port"], https=origin["https_port"])
        self.ready()
        for scheme in self.ports:
            self.jvm(f"direct-{scheme}", scheme, "POST", BINARY_TYPE, direct=True)
        self.jvm("smoke-http", "http", "POST", BINARY_TYPE, source="short")
        for scheme in self.ports:
            for method in BODY_METHODS:
                mime = MIXED_TYPE if method == "PUT" else BINARY_TYPE
                self.jvm(f"{method.lower()}-{scheme}", scheme, method, mime)
            self.jvm(f"over-limit-{scheme}", scheme, "PATCH", BINARY_TYPE, source="over", oversized=True)
        self.refusals()
        receipts = self.origin_events()
        rows, spools = self.check_snapshot("live", retained=True)
        require(self.origin_events() == receipts, "Opening drafts or generating cURL caused origin traffic")
        if not proof.orb:
            self.send_loopback_actions(rows)
        old = self.settings["password"]
        with self.hold("pending-stop-https", "https"):
            self.command("stop")
            wait_for(lambda: self.app_state().get("phase") == "idle", "Stop did not settle")
        self.settled("stop")
        self.check_snapshot("stopped", retained=True)
        self.command("release-bodies")
        wait_for(lambda: not any(path.exists() for path in spools), "Released capture spools remain")
        self.check_snapshot("released", retained=False)
        self.command("clear")
        self.jvm("direct-after-stop", "https", "POST", BINARY_TYPE, direct=True)
        self.command("start")
        self.ready()
        require(self.settings["password"] != old and
                raw_status(self.endpoint, "CONNECT", f"{self.host}:{self.ports['https']}", old, user="mitten") == 407,
                "A stale session credential worked after restart")
        self.captured_uploads.clear()
        self.jvm("restarted-https", "https", "PATCH", MIXED_TYPE)
        _, spools = self.check_snapshot("restarted", retained=True)
        with self.hold("pending-quit-http", "http"):
            self.command("quit")
            wait_for(lambda: not self.app_is_live(), "Quit did not settle")
        self.settled("quit")
        require(not any(path.exists() for path in spools), "Quit left the restarted capture spool")
        for name in ("app.stdout", "app.stderr"):
            self.safe((self.root / name).read_text())
        print(f"PASS {self.prefix} binary capture, exports, request actions, Stop, restart and Quit", flush=True)


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("--maven", type=Path, default=Path.home() / ".m2/repository")
    parser.add_argument("--java", type=Path, default=Path("/opt/homebrew/opt/openjdk@21/bin/java"))
    parser.add_argument("--orbstack", action="store_true")
    parser.add_argument("--evidence", type=Path, help="Directory to retain checked native data and session audits")
    options = parser.parse_args()
    require(len(PAYLOAD) == 65536 and hashlib.sha256(PAYLOAD).hexdigest() == DIGEST, "Unexpected binary fixture")
    if options.evidence:
        options.evidence.mkdir(mode=0o700)
    with tempfile.TemporaryDirectory(prefix="mitten-orbstack-proof-", dir="/private/tmp") as scratch, ExitStack() as cleanup:
        proof = Proof(options, Path(scratch), cleanup, origin_name="orders" if options.orbstack else "127.0.0.1")
        BinaryAcceptance(options, proof).exercise()


if __name__ == "__main__":
    main()
