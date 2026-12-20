#!/usr/bin/env python3
"""Check bodyless DELETE through the native Loopback or private Compose session."""

import argparse
from contextlib import ExitStack
import json
import os
from pathlib import Path
import shutil
import sys
import tempfile
import uuid

from project_client import FIXTURE, command, read_configuration
from harness import events, invoke, reachable, require, run, wait_for
from run import Proof
from run_app import Acceptance, har_header_values, header_values


class DeleteAcceptance(Acceptance):
    def __init__(self, app, proof):
        prefix = f"delete-{uuid.uuid4().hex[:8]}-"
        cases = {"cold-http": "reply"}
        for scheme in ("http", "https"):
            cases.update({f"captured-{scheme}": "reply", f"direct-{scheme}": "reply", f"fault-{scheme}": "close"})
        self.records = {f"{prefix}{case}": mode for case, mode in cases.items()}
        self.seed = proof.directory / "delete-seed.json"
        self.seed.write_text(json.dumps(self.records))
        super().__init__(app, proof, prefix=prefix, delete_seed=self.seed)

    def origin_events(self):
        return events(self.safe(self.proof.origin_logs(self.proof.project, "orders")))

    def receipts(self):
        return [event for event in self.origin_events() if event["event"] == "origin" and event["method"] == "DELETE"]

    def audit(self):
        path = self.root / f"audit-{self.session}.jsonl"
        return [json.loads(line) for line in self.safe(path.read_text()).splitlines()]

    def check_receipt(self, marker, scheme, peer):
        observed = self.origin_events()
        matches = [event for event in observed if event["event"] == "origin" and event.get("marker") == marker]
        require(len(matches) == 1, f"{marker}: expected one origin receipt, found {len(matches)}")
        receipt = matches[0]
        tls = scheme == "https"
        require(receipt["method"] == "DELETE" and receipt["path"] == self.path(marker) and receipt["http_version"] == "HTTP/1.1"
                and receipt["host"] == f"{self.host}:{self.ports[scheme]}" and receipt["tls"] == tls
                and receipt["sni"] == ("orders" if tls and self.proof.orb else None)
                and receipt["peer"] == peer and not receipt["proxy_authorization"]
                and receipt["content_lengths"] in ([], ["0"]), str(receipt))
        state = [event for event in observed if event["event"] == "delete-state" and event["marker"] == marker]
        require(state == [{"event": "delete-state", "marker": marker, "deleted": True, "present": False}], str(state))
        print(json.dumps(receipt), json.dumps(state[0]), flush=True)
        return receipt

    @staticmethod
    def path(marker):
        return f"/proof/records/{marker}?source=fixture"

    def jvm(self, marker, scheme, *, direct=False, prime=None, fault=False):
        proof = self.proof
        settings = None if direct else self.settings
        ca_name = "origin-ca.crt" if direct else "capture-ca.crt"
        ca = f"/trust/{ca_name}" if proof.orb else (proof.trust / ca_name if direct else self.public_ca)
        args = command(proof.java, "/jars/*" if proof.orb else f"{proof.jars}/*", scheme, marker, self.ports[scheme],
                       origin_host=self.host, settings=settings, trusted_ca=ca,
                       client_path="/fixture/client.clj" if proof.orb else FIXTURE / "client.clj",
                       method="DELETE", prime_marker=prime)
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
        if fault:
            require((result.returncode == 2 and f"failure {marker} java.io." in output)
                    or (result.returncode == 0 and f"response {marker} 502 " in output), output)
        else:
            require(result.returncode == 0 and f"response {marker} 200 {proof.project}-orders deleted {marker}" in output,
                    output)

    def exercise_delete(self, case, scheme, *, direct=False, prime=False, fault=False):
        marker = self.prefix + case
        prime_marker = marker + "-prime" if prime else None
        if prime_marker:
            (self.barrier / prime_marker).touch()
        before = len(self.audit())
        self.jvm(marker, scheme, direct=direct, prime=prime_marker, fault=fault)
        receipt = self.check_receipt(marker, scheme, self.direct_peer if direct else self.capture_peer)
        if direct:
            require(not any(event.get("category") in {"ingress", "requestAdmitted", "dial"}
                            for event in self.audit()[before:]), f"{marker}: direct client entered the session")
            return marker

        def end_event():
            trace = self.audit()[before:]
            return trace if any(event.get("marker") == marker and event["type"] in {"response", "error"}
                                for event in trace) else None

        trace = wait_for(end_event, f"{marker}: request did not settle")
        expected_markers = {marker, prime_marker} if prime else {marker}
        admitted = [event for event in trace if event.get("category") == "requestAdmitted"]
        ids = {event["flowID"] for event in trace if event.get("marker") == marker and event["type"] == "request"}
        require(len(ids) == 1 and len(admitted) == len(expected_markers)
                and sum(event["flowID"] in ids for event in admitted) == 1, str(trace))
        require({event.get("marker") for event in trace if event["type"] == "request" and event.get("marker")}
                == expected_markers, str(trace))
        decisions = [event for event in trace if event.get("category") in {"requestDenied", "requestAdmitted", "terminalRefusal"}]
        if scheme == "http":
            require([event["category"] for event in decisions] == ["requestDenied"] + ["requestAdmitted"] * (2 if prime else 1)
                    and decisions[0]["status"] == 407 and decisions[0]["reason"] == "missing", str(decisions))
        else:
            require([event["category"] for event in decisions] == ["requestAdmitted"] * (2 if prime else 1)
                    and [event.get("status") for event in trace if event.get("category") == "connectDenied"] == [407], str(trace))
        require(not any(event.get("category") == "dial" for event in trace[:trace.index(admitted[0])]),
                "Authentication challenge produced an upstream dial")
        if prime:
            require(admitted[-1]["flowID"] in ids and len([event for event in self.origin_events()
                    if event.get("marker") == prime_marker and event.get("method") == "GET"]) == 1, str(trace))
        if self.proof.orb:
            require(any(event.get("category") == "orbStackOrigin" and event.get("flowID") in ids
                        and event["destination"] == f"{receipt['local'][0]}:{self.ports[scheme]}" for event in trace), str(trace))
        else:
            require(any(event.get("category") == "upstream" and event.get("flowID") in ids
                        and event["upstreamLocal"] == f"{receipt['peer']}:{receipt['peer_port']}" for event in trace), str(trace))
        print(json.dumps({"marker": marker, "flowID": ids.pop(), "prime": prime_marker,
                          "decisions": [(event["category"], event.get("status")) for event in decisions]}), flush=True)
        return marker

    def check_rows(self, expected, direct, faults):
        rows = [row for row in self.snapshot() if row["method"] == "DELETE"]
        har = json.loads(self.safe((self.root / "app.har").read_text()))["log"]["entries"]
        require(len(rows) == len(expected) and all(marker not in row["url"] for row in rows for marker in direct), str(rows))
        for marker, scheme in expected.items():
            url = f"{scheme}://{self.host}:{self.ports[scheme]}{self.path(marker)}"
            matching = [row for row in rows if row["url"] == url]
            require(len(matching) == 1, str(matching))
            row = matching[0]
            require(row["requestBytes"] == 0 and row["requestStored"] is False and "savedRequest" not in row
                    and header_values(row["requestHeaders"], "x-request-marker") == [marker], str(row))
            if marker in faults:
                require(row["status"] == 502 or (row["status"] == 0 and row["error"]), str(row))
            else:
                body = f"{self.proof.project}-orders deleted {marker}"
                require(row["status"] == 200 and row["body"] == row["renderedDeleteResponse"] == body, str(row))
            captured = [entry["request"] for entry in har if entry["request"]["url"] == url]
            require(len(captured) == 1 and captured[0]["bodySize"] == 0 and "postData" not in captured[0]
                    and har_header_values(captured[0], "x-request-marker") == [marker], str(captured))

    def exercise(self):
        proof = self.proof
        relay_baseline = self.relay_ids() if proof.orb else set()
        if proof.orb:
            proof.cleanup.callback(proof.project_down, proof.project)
            proof.compose(proof.project, "up", "-d", "worker", "other")
            proof.start_origin()
            network = run(proof.docker + ["network", "inspect", "--format", "{{.Id}}", proof.project + "_default"])
            self.start_app(network)
        else:
            proof.select_leaf("valid")
            proof.origin, proof.origin_log = proof.launch(
                [sys.executable, "-B", FIXTURE / "services.py", "origin", "--bind", "127.0.0.1", "--http-port", "0",
                 "--https-port", "0", "--identity", f"{proof.project}-orders", "--certs", proof.origin_certs,
                 "--delete-seed", self.seed], "origin")
            origin = wait_for(lambda: next((event for event in self.origin_events() if event["event"] == "origin-ready"), None),
                              "Loopback origin unavailable")
            self.start_app(None, http=origin["http_port"], https=origin["https_port"])
        self.ready()
        origin = next(event for event in self.origin_events() if event["event"] == "origin-ready")
        require(set(origin["delete_records"]) == self.records.keys() and not self.receipts(), "Startup mutated a record")
        self.capture_peer = self.direct_peer = "127.0.0.1"
        if proof.orb:
            relays = self.relay_ids() - relay_baseline
            require(len(relays) == 1, "Expected one app-owned relay")
            relay = relays.pop()
            for container in (relay, proof.container(proof.project, "orders")):
                info = json.loads(run(proof.docker + ["container", "inspect", container]))[0]
                require(not info["HostConfig"]["PortBindings"], "Private route published a port")
                if container == relay:
                    self.capture_peer = info["NetworkSettings"]["Networks"][proof.project + "_default"]["IPAddress"]
            self.direct_peer = proof.container_ip("other", proof.project)
            private = proof.worker_trust / "client.json"
            shutil.copyfile(self.session_directory / "client.json", private)
            private.chmod(0o600)
            self.settings = read_configuration(private)
            proof.compose(proof.project, "exec", "-T", "worker", "test", "-r", "/trust/client.json")
            proof.compose(proof.project, "exec", "-T", "worker", "test", "-r", "/trust/capture-ca.crt")
            require(proof.compose(proof.project, "exec", "-T", "worker", "stat", "-c", "%a", "/trust/client.json") == "600",
                    "Elected configuration is not mode 0600")
        expected = {self.exercise_delete("cold-http", "http"): "http"}
        direct, faults = set(), set()
        for scheme in ("http", "https"):
            expected[self.exercise_delete(f"captured-{scheme}", scheme, prime=True)] = scheme
            direct.add(self.exercise_delete(f"direct-{scheme}", scheme, direct=True))
            fault = self.exercise_delete(f"fault-{scheme}", scheme, prime=True, fault=True)
            faults.add(fault)
            expected[fault] = scheme
        receipts = self.receipts()
        require(len(receipts) == len(self.records) and {receipt["marker"] for receipt in receipts} == self.records.keys(),
                "Unexpected origin receipt count before inspection")
        self.check_rows(expected, direct, faults)
        require(self.receipts() == receipts, "Selecting or reading a native row changed origin receipts")
        self.command("stop")
        wait_for(lambda: self.app_state().get("phase") == "idle", "App did not finish Stop")
        require(not self.session_directory.exists() and not reachable(self.endpoint)
                and (not proof.orb or self.relay_ids() == relay_baseline), "Stop left session resources")
        audit = self.audit()
        require(any(event["type"] == "settled" and event["droppedPreviews"] == 0 for event in audit)
                and all(event["type"] not in {"invalid", "overflow"} for event in audit), "Incomplete session audit")
        admitted = [event["flowID"] for event in audit if event.get("category") == "requestAdmitted"]
        requests = {event["flowID"]: event["marker"] for event in audit if event["type"] == "request" and event.get("marker")}
        expected_markers = set(expected) | {marker + "-prime" for marker in expected if marker != self.prefix + "cold-http"}
        require(len(admitted) == len(expected_markers) and set(admitted) == requests.keys()
                and set(requests.values()) == expected_markers, "Unexpected admission after settlement")
        require(self.receipts() == receipts, "Stop changed origin receipts")
        self.command("quit")
        wait_for(lambda: not self.app_is_live(), "Disposable app did not quit")
        for name in ("app.stdout", "app.stderr"):
            self.safe((self.root / name).read_text())
        print(f"PASS {self.prefix} one receipt per explicit DELETE, zero direct ingress, clean Stop and Quit", flush=True)


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("--maven", type=Path, default=Path.home() / ".m2/repository")
    parser.add_argument("--java", type=Path, default=Path("/opt/homebrew/opt/openjdk@21/bin/java"))
    parser.add_argument("--orbstack", action="store_true")
    options = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="mitten-orbstack-proof-", dir="/private/tmp") as scratch, ExitStack() as cleanup:
        proof = Proof(options, Path(scratch), cleanup, origin_name="orders" if options.orbstack else "127.0.0.1")
        DeleteAcceptance(options.app.resolve(), proof).exercise()


if __name__ == "__main__":
    main()
