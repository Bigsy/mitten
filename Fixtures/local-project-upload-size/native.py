#!/usr/bin/env python3
"""Run a scratch application's Local Project session against a fixture origin."""

import argparse
import base64
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import hashlib
import http.client
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import time
import uuid

from stage import HERE, ROOT
from wire import collect_rusage, digest, pieces

sys.path.insert(0, str(ROOT / "Fixtures/orbstack-clojure"))
from project_client import BINARY_RECEIPT, BINARY_REPLY, BINARY_TYPE, FIXTURE, command
from harness import require, run, wait_for
from run import Proof
from run_app import Acceptance
from run_binary import BinaryAcceptance, UPLOAD_EFFECTS


class Native(BinaryAcceptance):
    def __init__(self, options, proof):
        Acceptance.__init__(self, options.app.resolve(), proof, prefix=f"size-{uuid.uuid4().hex[:8]}-")
        self.options = options
        self.limit = options.limit
        self.evidence = options.evidence
        self.not_captured = set()
        self.direct_peer = self.capture_peer = "127.0.0.1"
        self.config_copy = proof.worker_trust / "client.json"
        self.payload = proof.jars / "limit.bin"
        self.stats = []
        self.milestones = {}
        self.memory_threads = []
        self.finished = threading.Event()
        self.phase = ["idle"]
        self.trace_offset = options.trace.stat().st_size if options.trace.exists() else 0
        with self.payload.open("wb") as target:
            for chunk in pieces(self.limit):
                target.write(chunk)
        if proof.orb:
            overlay = proof.compose_files[-1]
            origin = json.loads(overlay.read_text())["services"]["orders"]
            origin["entrypoint"][2:4] = ["/fixture/native_origin.py"]
            origin["volumes"].append(f"{HERE / 'native_origin.py'}:/fixture/native_origin.py:ro")
            overlay.write_text(json.dumps({"services": {"orders": origin}}))

    def start_fixture(self):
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
            args = [sys.executable, "-B", HERE / "native_origin.py", "--bind", "127.0.0.1", "--http-port", "0",
                    "--https-port", "0", "--identity", f"{proof.project}-orders", "--certs", proof.origin_certs,
                    "--barrier", self.barrier]
            proof.origin, proof.origin_log = proof.launch(args, "origin", env={**os.environ, "PYTHONPATH": str(FIXTURE)})
            origin = wait_for(lambda: next((event for event in self.origin_events() if event["event"] == "origin-ready"), None),
                              "Loopback origin did not start")
            self.start_app(None, http=origin["http_port"], https=origin["https_port"])
        self.ready()
        spool = Path(run(["getconf", "DARWIN_USER_TEMP_DIR"])) / "com.hedworth.Mitten" / "Bodies" / self.session
        require(spool.is_dir(), "Native engine did not open the session body spool")
        engines = [int(line) for line in run(["pgrep", "-P", str(self.pid), "-x", "mitmdump"]).splitlines()]
        require(len(engines) == 1, "Expected the background app's sole pinned engine")
        self.engine = engines[0]
        for name, pid in (("app", self.pid), ("engine", self.engine)):
            samples = []
            self.stats.append((name, samples))
            thread = threading.Thread(target=collect_rusage, args=(pid, spool, self.phase, samples, self.finished),
                                      daemon=True)
            thread.start()
            self.memory_threads.append(thread)
        proof.cleanup.callback(self.finish_memory)

    def finish_memory(self):
        self.finished.set()
        for thread in self.memory_threads:
            thread.join(1)

    def claims(self):
        with self.options.trace.open() as data:
            data.seek(self.trace_offset)
            return [json.loads(line) for line in data.read().splitlines()]

    def note(self, label, **fields):
        self.milestones[label] = {"t": time.monotonic(), "uptime": time.clock_gettime(time.CLOCK_UPTIME_RAW), **fields}
        print(json.dumps({"marker": label, **self.milestones[label]}), flush=True)

    def no_uploads(self, before, markers):
        connections = {entry["connection"] for entry in self.claims() if entry.get("marker") in markers}
        audit = self.audit()[before:]
        require(not any(entry.get("marker") in markers or
                        (entry.get("connection") in connections and entry.get("category") in UPLOAD_EFFECTS)
                        for entry in audit), f"{sorted(markers)}: premature project ingress effects")
        require(not any(entry.get("marker") in markers for entry in self.origin_events()),
                f"{sorted(markers)}: premature origin effects")

    def send(self, conn, scheme, marker, length, *, method="POST", mime=BINARY_TYPE, body=None, hold=False):
        token = self.settings["password"] if scheme == "http" else None
        self.send_headers(conn, scheme, marker, method, (f"Content-Length: {length}", f"Content-Type: {mime}"), token=token)
        if body is not None:
            for part in body:
                conn.sendall(part)
        elif length <= self.limit:
            for part in pieces(length - hold):
                conn.sendall(part)

    @staticmethod
    def read(conn, *, status=200, binary=True, method="POST"):
        with http.client.HTTPResponse(conn, method=method) as reply:
            reply.begin()
            require(reply.status == status, f"expected {status} response, received {reply.status}")
            if binary:
                require(reply.getheader("X-Receipt") == BINARY_RECEIPT and reply.read() == BINARY_REPLY, "invalid receipt")
            else:
                reply.read()

    def receipt_for(self, records, marker, size, scheme, method, mime=BINARY_TYPE, expected=None, direct=False):
        headers = [entry for entry in records if entry["event"] == "origin" and entry.get("marker") == marker]
        require(len(headers) == 1, f"{marker}: found {len(headers)} origin requests")
        entry = headers[0]
        require(entry["method"] == method and entry.get("path") == f"/proof/{marker}"
                and entry["http_version"] == "HTTP/1.1" and entry["tls"] == (scheme == "https")
                and entry["sni"] == (self.host if self.proof.orb and scheme == "https" else None)
                and entry["peer"] == (self.direct_peer if direct else self.capture_peer)
                and entry["host"] == f"{self.host}:{self.ports[scheme]}" and entry["content_types"] == [mime]
                and not (entry["proxy_authorization"] or entry["content_encoding"] or entry["transfer_encoding"])
                and entry["content_lengths"] == [str(size)], str(entry))
        body = [entry for entry in records if entry["event"] == "origin-body" and entry.get("marker") == marker]
        require(body == [{"event": "origin-body", "marker": marker, "bytes": size, "sha256": expected or digest(size)}],
                str(body))
        self.note(marker, bytes=size, sha256=body[0]["sha256"], upstream_peer=entry["peer_port"])
        return entry

    def jdk(self, marker, scheme, *, direct=False):
        proof = self.proof
        settings = None if direct else self.settings
        ca = proof.trust / "origin-ca.crt" if direct else self.public_ca
        args = command(proof.java, "/jars/*" if proof.orb else f"{proof.jars}/*", scheme, marker, self.ports[scheme],
                       origin_host=self.host, settings=settings, trusted_ca=f"/trust/{ca.name}" if proof.orb else ca,
                       client_path="/fixture/client.clj" if proof.orb else FIXTURE / "client.clj",
                       body_file="/jars/limit.bin" if proof.orb else self.payload, method="POST", content_type=BINARY_TYPE)
        (self.barrier / marker).touch()
        password = (settings["password"] if settings else "") + "\n"
        if proof.orb:
            result = proof.compose(proof.project, "exec", "-T", "other" if direct else "worker",
                                   *args, check=False, input=password)
        else:
            result = subprocess.run(args, text=True, input=password, capture_output=True, timeout=30)
        safe = self.safe(result.stdout)
        expected = base64.b64encode(BINARY_REPLY).decode()
        require(result.returncode == 0 and f'response-bytes {marker} 200 ["application/json"] ["{BINARY_RECEIPT}"] {expected}' in safe,
                f"{marker}: JDK failed: {safe}")
        self.receipt_for(self.origin_events(), marker, self.limit, scheme, "POST", direct=direct)

    def boundaries(self):
        for scheme in self.ports:
            fresh, reused, refused, text = (self.prefix + f"boundary-{scheme}-{kind}" for kind in ("below", "exact", "over", "text"))
            for marker in (fresh, reused, refused, text):
                (self.barrier / marker).touch()
            before = len(self.audit())
            with self.wire(scheme) as conn:
                self.send(conn, scheme, fresh, self.limit - 1)
                self.read(conn)
                self.send(conn, scheme, reused, self.limit, method="PUT", hold=True)
                before_end = self.origin_events()
                require(not any(entry.get("marker") == reused for entry in before_end), f"{reused}: early origin headers")
                conn.sendall(next(pieces(self.limit - ((self.limit - 1) // 65536) * 65536))[-1:])
                self.read(conn)
                self.send(conn, scheme, refused, self.limit + 1, method="PATCH")
                self.closed(conn, refused)
            records = self.origin_events()
            first = self.receipt_for(records, fresh, self.limit - 1, scheme, "POST")
            second = self.receipt_for(records, reused, self.limit, scheme, "PUT")
            require(first["peer_port"] == second["peer_port"], f"{reused}: upstream connection was not reused")
            require(not any(entry.get("marker") == refused for entry in records), f"{refused}: reached origin")
            with self.wire(scheme) as conn:
                quote = b'"'
                block = b"m" * 65536
                checksum = hashlib.sha256()

                def json_pieces():
                    yield quote
                    remaining = self.limit - 2
                    while remaining:
                        part = block[:min(remaining, len(block))]
                        yield part
                        remaining -= len(part)
                    yield quote

                for part in json_pieces():
                    checksum.update(part)
                self.send(conn, scheme, text, self.limit, method="PATCH", mime="application/json", body=json_pieces())
                self.read(conn, binary=False)
            self.receipt_for(self.origin_events(), text, self.limit, scheme, "PATCH", "application/json", checksum.hexdigest())
            for marker in (fresh, reused, text):
                self.wait_storage(marker, before)
            require(not any(item.get("marker") == refused for item in self.audit()[before:]), f"{refused}: captured")

    def wait_storage(self, marker, before):
        def seen():
            trail = self.audit()[before:]
            ids = {entry.get("flowID") for entry in trail if entry.get("type") == "request" and entry.get("marker") == marker}
            stored = {flow for entry in trail for flow in entry.get("storedFlowIDs", [])}
            settled = [entry for entry in trail if entry.get("type") == "response" and entry.get("marker") == marker]
            return len(ids) == len(settled) == 1 and ids <= stored

        wait_for(seen, f"{marker}: no completed row and storage record", timeout=15)

    def wave(self, tag, *, stop=False):
        before = len(self.audit())
        self.phase[0] = tag + "-fill"
        markers = [self.prefix + f"{tag}-{index}" for index in range(8)]
        with ExitStack() as clients, ThreadPoolExecutor(max_workers=8) as pool:
            sockets = [clients.enter_context(self.wire("https" if index % 2 else "http")) for index in range(8)]
            for index, (conn, marker) in enumerate(zip(sockets, markers)):
                scheme = "https" if index % 2 else "http"
                token = self.settings["password"] if scheme == "http" else None
                self.send_headers(conn, scheme, marker, "PATCH",
                                  (f"Content-Length: {self.limit}", f"Content-Type: {BINARY_TYPE}"), token=token)

            def fill(conn):
                for part in pieces(self.limit - 1):
                    conn.sendall(part)

            list(pool.map(fill, sockets))
            self.phase[0] = tag + "-held"
            self.note(tag + "-held-began")
            wait_for(lambda: {entry.get("marker") for entry in self.claims() if entry["phase"] == "reserve"} >= set(markers),
                     "Expected eight fixture ingress reservations")
            time.sleep(0.25)
            self.no_uploads(before, set(markers))
            if stop:
                began = time.monotonic()
                self.command("stop")
                list(pool.map(lambda conn: self.closed(conn, tag), sockets))
                self.note(tag + "-client-close", ms=(time.monotonic() - began) * 1000)
                wait_for(lambda: not self.engine_alive(), "Engine remained after native Stop", timeout=5)
                self.note(tag + "-engine-exit", ms=(time.monotonic() - began) * 1000)
                wait_for(lambda: self.app_state().get("phase") == "idle", "Native Stop did not settle")
                self.note(tag + "-app-idle", ms=(time.monotonic() - began) * 1000)
                self.settled(tag)
                self.note(tag + "-cleanup", ms=(time.monotonic() - began) * 1000)
                return
            for marker in markers:
                (self.barrier / marker).touch()
            self.phase[0] = tag + "-finish"
            self.note(tag + "-finish-began")
            begun = time.monotonic()

            def finish(conn):
                conn.sendall(next(pieces(self.limit - ((self.limit - 1) // 65536) * 65536))[-1:])
                self.read(conn)
                return (time.monotonic() - begun) * 1000

            durations = list(pool.map(finish, sockets))
            records = self.origin_events()
            for index, marker in enumerate(markers):
                self.receipt_for(records, marker, self.limit, "https" if index % 2 else "http", "PATCH")
                self.wait_storage(marker, before)
            self.note(tag, completion_ms=durations)

    def engine_alive(self):
        try:
            os.kill(self.engine, 0)
            return True
        except ProcessLookupError:
            return False

    def snapshot_upload(self, marker, *, include_wave=False):
        output = self.root / "app-rows.json"
        output.unlink(missing_ok=True)
        self.command("snapshot")
        wait_for(lambda: output.exists() or self.app_state().get("error"), "Native snapshot unavailable")
        rows = json.loads(self.safe(output.read_text()))["rows"]
        checked = [marker] + ([self.prefix + f"upload-{index}" for index in range(8)] if include_wave else [])
        for expected in checked:
            matching = [row for row in rows if row["url"].endswith("/" + expected)]
            require(len(matching) == 1, f"{expected}: missing or duplicate native row")
            row, = matching
            require(row["requestBytes"] == self.limit and row["offersEdit"] and row["offersCurl"] and row["unchanged"],
                    f"{expected}: wrong native action state")
            checksum = hashlib.sha256()
            with (self.root / row["savedRequest"]).open("rb") as data:
                while chunk := data.read(65536):
                    checksum.update(chunk)
            require(checksum.hexdigest() == digest(self.limit), f"{expected}: Save Body bytes changed")
            require(next(pieces(16)).hex(" ").upper() in row["hex"], f"{expected}: Hex page did not contain upload prefix")
        row, = (row for row in rows if row["url"].endswith("/" + marker))
        for redacted, name in ((False, "app.har"), (True, "app-redacted.har")):
            entries = json.loads(self.safe((self.root / name).read_text()))["log"]["entries"]
            request, = (entry["request"] for entry in entries if entry["request"]["url"].endswith("/" + marker))
            require(request["bodySize"] == self.limit, f"{marker}: HAR length changed")
            if redacted:
                require("postData" not in request, f"{marker}: redacted HAR included binary bytes")
            else:
                data = request["postData"]
                checksum = hashlib.sha256()
                require(data["_encoding"] == "base64", f"{marker}: HAR lost base64 marker")
                for begin in range(0, len(data["text"]), 65536):
                    checksum.update(base64.b64decode(data["text"][begin:begin + 65536], validate=True))
                require(checksum.hexdigest() == digest(self.limit), f"{marker}: HAR bytes changed")
        self.note(marker + "-actions", bytes=self.limit, saved=len(checked))
        return row

    def run_curl(self, row, original):
        marker = self.prefix + "copied-curl"
        command_text = self.safe((self.root / row["curl"]).read_text()).replace(original, marker)
        require("proxy-authorization" not in command_text.lower(), f"{marker}: cURL included a proxy credential")
        (self.barrier / marker).touch()
        script = self.proof.jars / "copied-curl.sh"
        script.write_text(command_text)
        if self.proof.orb:
            result = self.proof.compose(self.proof.project, "exec", "-T", "other", "/bin/bash", "-c",
                                        'exec /bin/bash "$1" 2>/dev/null', "fixture", "/jars/copied-curl.sh", check=False)
            stdout = result.stdout.encode()
        else:
            result = subprocess.run(["/bin/zsh", "-f", str(script)], capture_output=True, timeout=15)
            stdout = result.stdout
        require(result.returncode == 0 and stdout == BINARY_REPLY, f"{marker}: copied command failed ({result.returncode})")
        self.receipt_for(self.origin_events(), marker, self.limit, "http", "POST", direct=True)

    def run_replay(self, original):
        marker = self.prefix + "native-replay"
        (self.root / "replay.json").write_text(json.dumps({"source": original, "destination": marker}))
        (self.barrier / marker).touch()
        self.command("replay-binary")
        wait_for(lambda: any(entry.get("marker") == marker and entry["event"] == "origin-body"
                             for entry in self.origin_events()), f"{marker}: native replay did not complete")
        self.receipt_for(self.origin_events(), marker, self.limit, "http", "POST", direct=True)

    def forward_stop(self):
        marker = self.prefix + "held-forward"
        self.phase[0] = "forward-stop"
        self.start_fixture()
        with self.wire("http") as conn:
            self.send(conn, "http", marker, self.limit)

            def prefix():
                return next((entry for entry in self.origin_events() if entry.get("marker") == marker and
                             entry["event"] == "origin-read-held"), None)

            first = wait_for(prefix, f"{marker}: no measured upstream prefix")
            handed = next((entry for entry in self.claims() if entry.get("marker") == marker and
                           entry["phase"] == "request-generator-returned"), None)
            require(handed is not None, f"{marker}: no request writer handoff")
            self.note(marker + "-held", prefix=first["bytes"], writer=handed["writer_bytes"])
            began = time.monotonic()
            try:
                self.command("stop")
                self.closed(conn, marker)
                self.note(marker + "-client-closed", ms=(time.monotonic() - began) * 1000)
                wait_for(lambda: not self.engine_alive(), "Engine remained after native forwarded Stop", timeout=5)
                self.note(marker + "-engine-exit", ms=(time.monotonic() - began) * 1000)
                wait_for(lambda: self.app_state().get("phase") == "idle", "Native forwarded Stop did not settle")
                self.settled("forward-stop")
                self.note(marker + "-settled", ms=(time.monotonic() - began) * 1000)
            finally:
                (self.barrier / marker).touch()

        def receipt():
            return next((entry for entry in self.origin_events() if entry.get("marker") == marker and
                         entry["event"] == "origin-body"), None)

        final = wait_for(receipt, f"{marker}: no final receipt", timeout=10)
        require(first["bytes"] <= final["bytes"] <= self.limit and final["sha256"] == digest(final["bytes"]),
                f"{marker}: origin prefix digest differs")
        require(sum(entry["event"] == "origin" and entry.get("marker") == marker
                    for entry in self.origin_events()) == 1, f"{marker}: origin observed a retry")
        self.note(marker + "-final", bytes=final["bytes"], sha256=final["sha256"])
        self.command("release-bodies")
        self.command("quit")
        wait_for(lambda: not self.app_is_live(), "Native forwarded Stop fixture did not quit")

    def exercise(self):
        self.start_fixture()
        before = len(self.audit())
        marker = self.prefix + "jdk-http"
        self.jdk(marker, "http")
        self.wait_storage(marker, before)
        self.note("warm")
        self.command("hold-inspector")
        wait_for(lambda: (self.root / "inspector-held.json").exists(), "Offscreen inspector did not hold a selection")
        time.sleep(0.5)
        self.boundaries()
        self.wave("upload")
        self.phase[0] = "actions"
        self.note("actions-began")
        row = self.snapshot_upload(marker, include_wave=True)
        self.run_curl(row, marker)
        if not self.proof.orb:
            self.run_replay(marker)
        self.wave("pending-stop", stop=True)
        self.phase[0] = "stopped-actions"
        self.snapshot_upload(marker)
        spool = Path(row["spool"])
        self.command("release-bodies")
        wait_for(lambda: not spool.exists(), "Completed body spool survived release")
        self.command("clear")
        self.jdk(self.prefix + "direct-after-stop", "https", direct=True)
        self.phase[0] = "restart"
        self.command("start")
        self.ready()
        before = len(self.audit())
        restarted = self.prefix + "jdk-restarted-https"
        self.jdk(restarted, "https")
        self.wait_storage(restarted, before)
        self.command("quit")
        wait_for(lambda: not self.app_is_live(), "Native Quit did not settle")
        self.settled("quit")
        self.note("quit")

    def report(self):
        self.finish_memory()
        (self.evidence / "samples.json").write_text(json.dumps({"pids": {"app": self.pid, "engine": self.engine},
                                                                "samples": dict(self.stats), "milestones": self.milestones}))
        for name in ("app-heartbeat.tsv", "inspector-held.json", "app.stderr", "error.json"):
            path = self.root / name
            if path.exists():
                (self.evidence / name).write_text(self.safe(path.read_text()))
        (self.evidence / "claims.json").write_text(json.dumps(self.claims()))
        (self.evidence / "origin.jsonl").write_text("".join(json.dumps(entry) + "\n" for entry in self.origin_events()))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("limit", type=int)
    parser.add_argument("trace", type=Path)
    parser.add_argument("evidence", type=Path)
    parser.add_argument("--maven", type=Path, default=Path.home() / ".m2/repository")
    parser.add_argument("--java", type=Path, default=Path("/opt/homebrew/opt/openjdk@21/bin/java"))
    parser.add_argument("--orbstack", action="store_true")
    parser.add_argument("--forward-stop", action="store_true")
    options = parser.parse_args()
    os.umask(0o077)
    options.evidence.mkdir(mode=0o700)
    with tempfile.TemporaryDirectory(prefix="mitten-orbstack-proof-", dir="/private/tmp") as scratch, ExitStack() as cleanup:
        proof = Proof(options, Path(scratch), cleanup, origin_name="orders" if options.orbstack else "127.0.0.1")
        driver = Native(options, proof)
        try:
            if options.forward_stop:
                driver.forward_stop()
            else:
                driver.exercise()
        finally:
            if driver.pid and hasattr(driver, "engine"):
                driver.report()


if __name__ == "__main__":
    main()
