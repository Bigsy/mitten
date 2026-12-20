#!/usr/bin/env python3
"""Prove per-project explicit capture against two disposable local Clojure clients."""

import argparse
from contextlib import ExitStack
import hashlib
import json
import os
from pathlib import Path
import platform
import secrets
import shutil
import signal
import socket
import ssl
import subprocess
import sys
import tempfile
import uuid

from harness import (FIXTURE, JARS, certificates, events, raw_status, reachable, require, run, safe_output, send_raw, stop,
                     wait_for)


HOST = "127.0.0.1"
PROJECTS = ("alpha", "bravo")


def file_sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def extract_runtime(archive, directory):
    lock = json.loads((FIXTURE.parents[1] / "Engine/Runtime/runtime.lock.json").read_text())
    expected = lock["archives"][platform.machine()]["sha256"]
    require(file_sha256(archive) == expected, "stock engine archive does not match the runtime lock")
    run(["/usr/bin/tar", "-xzf", archive, "-C", directory])
    app = directory / "mitmproxy.app"
    run(["/usr/bin/codesign", "--verify", "--deep", "--strict", app])
    engine = app / "Contents/MacOS/mitmdump"
    version = run([engine, "--version"])
    require(f"Mitmproxy: {lock['mitmproxy']} binary" in version, version)
    print(f"stock archive sha256={expected} executable={engine} sha256={file_sha256(engine)}")
    print(version)
    return engine


class LocalProof:
    def __init__(self, options, directory, cleanup, mitmdump):
        self.mitmdump = mitmdump
        self.java = options.java.resolve(strict=True)
        self.directory = directory
        self.cleanup = cleanup
        self.prefix = "local-" + uuid.uuid4().hex[:8]
        self.credentials = []
        self.ports = {"http": options.http_port, "https": options.https_port}
        self.certs = directory / "certs"
        self.origin_certs = directory / "origin"
        self.barrier = directory / "release"
        self.jars = directory / "jars"
        for path in (self.certs, self.origin_certs, self.barrier, self.jars):
            path.mkdir()
        for dependency in JARS:
            artifact, version = dependency.split("/")
            name = f"{artifact}-{version}.jar"
            shutil.copyfile(options.maven / "org" / "clojure" / dependency / name, self.jars / name)
        for project in PROJECTS:
            root = directory / project
            source = root / "src"
            source.mkdir(parents=True)
            (source / f"{project}.clj").write_text(
                f"(ns {project} (:require [clojure.java.io :as io]))\n"
                "(defn -main [& args]\n"
                f'  (println "project" "{project}" (System/getProperty "user.dir"))\n'
                f'  (println "source" (.getCanonicalPath (io/file (.toURI (io/resource "{project}.clj")))))\n'
                '  (binding [*command-line-args* args] (load-file (System/getProperty "mitten.proof.client"))))\n'
            )
        certificates(self.certs, origin_name=HOST)
        self.origin_ca = self.certs / "origin-ca.crt"
        self.origin = None
        self.engine = None

    def output(self, path):
        return safe_output(path.read_text(), self.credentials)

    def launch(self, args, log, **kwargs):
        with log.open("w") as output:
            process = subprocess.Popen(args, stdout=output, stderr=subprocess.STDOUT, **kwargs)
        self.cleanup.callback(stop, process)
        return process

    def start_origin(self, leaf="valid"):
        if self.origin is not None:
            stop(self.origin)
            self.output(self.origin_log)
        for suffix in ("key", "crt"):
            shutil.copyfile(self.certs / f"{leaf}.{suffix}", self.origin_certs / f"origin.{suffix}")
        self.origin_log = self.directory / "origin.log"
        self.origin = self.launch([
            sys.executable, "-B", FIXTURE / "services.py", "origin", "--bind", HOST, "--identity", self.prefix,
            "--certs", self.origin_certs, "--barrier", self.barrier, "--http-port", str(self.ports["http"]),
            "--https-port", str(self.ports["https"]),
        ], self.origin_log)
        wait_for(lambda: any(e["event"] == "origin-ready" for e in events(self.output(self.origin_log))),
                 f"origin did not bind {self.ports}")

    def start_engine(self, project):
        self.project = project
        self.session = uuid.uuid4().hex
        self.token = secrets.token_urlsafe(32)
        self.credentials.append(("worker", self.token))
        confdir = self.directory / self.session
        confdir.mkdir()
        config = confdir / "proof.json"
        config.write_text(json.dumps({
            "session": self.session, "project": project, "ingress": self.token,
            "authorities": {"http": [[HOST, self.ports["http"]]],
                            "https": [[HOST, self.ports["https"]], ["localhost", self.ports["https"]]]},
        }))
        self.engine_log = confdir / "engine.log"
        self.engine = self.launch([
            self.mitmdump, "--mode", "regular", "--listen-host", HOST, "--listen-port", "0",
            "--set", f"confdir={confdir}", "--set", "connection_strategy=lazy", "--set", "upstream_cert=false",
            "--set", "http2=false", "--set", "rawtcp=false", "--set", "flow_detail=0", "--set", "ssl_insecure=false",
            "--set", f"ssl_verify_upstream_trusted_ca={self.origin_ca}", "-s", FIXTURE / "engine_addon.py",
        ], self.engine_log, env={**os.environ, "MITTEN_PROOF_CONFIG": str(config), "PYTHONDONTWRITEBYTECODE": "1"})

        def ready():
            output = self.output(self.engine_log)
            if self.engine.poll() is not None:
                raise RuntimeError(output)
            return next((int(line.split()[1]) for line in output.splitlines() if line.startswith("proof-ready ")), None)

        self.endpoint = (HOST, wait_for(ready, "regular proxy did not report its loopback listener"))
        self.capture_ca = confdir / "mitmproxy-ca-cert.pem"
        wait_for(self.capture_ca.exists, "missing public capture CA")
        fingerprint = hashlib.sha256(ssl.PEM_cert_to_DER_cert(self.capture_ca.read_text())).hexdigest()
        print(f"session {self.session} selected={project} listener={self.endpoint[1]} capture-ca-sha256={fingerprint}")
        return fingerprint

    def origin_rows(self):
        return [event for event in events(self.output(self.origin_log)) if event["event"] == "origin"]

    def engine_events(self):
        return events(self.output(self.engine_log), "proof-event ")

    def engine_rows(self):
        return events(self.output(self.engine_log), "proof-row ")

    def jvm(self, project, scheme, marker, *, proxied=False, ca=None, basic=True, host=HOST, password=None):
        args = [self.java, "-Dclojure.main.report=stderr", f"-Dmitten.proof.client={FIXTURE / 'client.clj'}"]
        if proxied and basic:
            args += ["-Djdk.http.auth.tunneling.disabledSchemes=", "-Djdk.http.auth.proxying.disabledSchemes="]
        endpoint, port = self.endpoint if proxied else ("", "")
        root = self.directory / project
        args += ["-cp", f"{self.jars}/*:{root / 'src'}", "clojure.main", "-m", project,
                 scheme, marker, ca or (self.capture_ca if proxied else self.origin_ca),
                 endpoint, str(port), host, str(self.ports[scheme])]
        log = self.directory / f"{marker}.log"
        process = self.launch(args, log, cwd=root, stdin=subprocess.PIPE)
        with process.stdin as stdin:
            if proxied:
                stdin.write(((self.token if password is None else password) + "\n").encode())
        return process, log

    def check_client(self, process, log, project):
        status = process.wait(timeout=15)
        output = self.output(log)
        require(f"project {project} {self.directory / project}" in output and
                f"source {self.directory / project / 'src' / (project + '.clj')}" in output and
                "Clojure 1.12.5 java.net.http.HttpClient" in output, output)
        return status, output

    @staticmethod
    def tcp_tuple(pid):
        result = subprocess.run(["/usr/sbin/lsof", "-nP", "-a", "-p", str(pid), "-iTCP",
                                 "-sTCP:ESTABLISHED", "-Fn"], capture_output=True, text=True, timeout=3)
        sockets = [line[1:] for line in result.stdout.splitlines() if line.startswith("n") and "->" in line]
        require(len(sockets) == 1, f"PID {pid}: expected one established TCP socket, got {sockets}")
        return sockets[0]

    def route(self, process, project, row, proxied):
        pid = process.pid
        executable = Path(run(["/bin/ps", "-p", str(pid), "-o", "comm="])).resolve()
        cwd = run(["/usr/sbin/lsof", "-a", "-p", str(pid), "-d", "cwd", "-Fn"]).splitlines()[-1][1:]
        require(executable == self.java and Path(cwd) == self.directory / project, f"PID {pid}: wrong JVM or project")
        client = self.tcp_tuple(pid)
        origin = f"{row['peer']}:{row['peer_port']}->{row['local'][0]}:{row['local'][1]}"
        if proxied:
            source, target = client.split("->")
            require(target == f"{HOST}:{self.endpoint[1]}", f"JVM bypassed ingress: {client}")
            ingress = [e for e in self.engine_events() if e["event"] == "ingress"
                       and f"{e['peer'][0]}:{e['peer'][1]}" == source
                       and f"{e['local'][0]}:{e['local'][1]}" == target]
            require(len(ingress) == 1, f"JVM socket did not join to ingress: {client}")
            key = ingress[0]["client"]
            upstream = [e for e in self.engine_events() if e["event"] == "upstream" and e["client"] == key
                        and f"{e['local'][0]}:{e['local'][1]}->{e['peer'][0]}:{e['peer'][1]}" == origin]
            require(len(upstream) == 1, f"ingress {key} did not join to origin: {origin}")
            route = f"{client} | {origin} via {key}"
        else:
            require(client == origin, f"JVM did not connect directly: {client} vs {origin}")
            if self.engine is not None:
                source = client.split("->")[0]
                require(not any(f"{e['peer'][0]}:{e['peer'][1]}" == source for e in self.engine_events()
                                if e["event"] == "ingress"), f"direct JVM also contacted ingress: {client}")
            route = client
        print(f"{row['marker']} pid={pid} java={executable} cwd={cwd} route={route}")

    def positive(self, phase, scheme, *, projects=PROJECTS, host=HOST):
        jobs = []
        for project in projects:
            marker = f"{self.prefix}-{phase}-{project}-{scheme}"
            proxied = self.engine is not None and project == self.project
            process, log = self.jvm(project, scheme, marker, proxied=proxied, host=host)
            jobs.append((project, marker, proxied, process, log))
        try:
            for project, marker, proxied, process, _ in jobs:
                row = wait_for(lambda: next((e for e in self.origin_rows() if e["marker"] == marker), None),
                               f"{marker}: no origin request")
                self.route(process, project, row, proxied)
                require(row["host"] == f"{host}:{self.ports[scheme]}" and row["path"] == f"/proof/{marker}"
                        and row["tls"] == (scheme == "https") and not row["proxy_authorization"]
                        and row["sni"] == ("localhost" if host == "localhost" else None), str(row))
        finally:
            for _, marker, _, _, _ in jobs:
                (self.barrier / marker).touch()
        for project, marker, proxied, process, log in jobs:
            status, output = self.check_client(process, log, project)
            body = f"{self.prefix} {marker}"
            require(status == 0 and f"response {marker} 200 {body}" in output.splitlines(), output)
            lines = output.splitlines()
            selection = f"selector {scheme} {host} {self.ports[scheme]} {'proxy' if proxied else 'direct'}"
            require({line for line in lines if line.startswith("selector ")} == {selection}, output)
            runtime = next(line for line in lines if line.startswith("runtime "))
            print(f"{marker} {selection} | {runtime}")
            if scheme == "https":
                kind = 7 if host == HOST else 2
                require(f"peer-san {marker} {kind} {host}" in output.splitlines(), output)
                print(f"{marker} peer SAN type={kind} name={host}")
            require(sum(e["marker"] == marker for e in self.origin_rows()) == 1, f"{marker}: duplicate origin request")
            if self.engine is not None:
                expected = {"session": self.session, "project": project, "service": "worker", "marker": marker,
                            "url": f"{scheme}://{host}:{self.ports[scheme]}/proof/{marker}", "status": 200, "body": body}
                rows = [r for r in self.engine_rows() if r["marker"] == marker]
                require(rows == ([expected] if proxied else []), f"{marker}: wrong proof rows {rows}")
                admissions = [e for e in self.engine_events() if e["event"] == "request-admitted" and e["marker"] == marker]
                require(len(admissions) == int(proxied), f"{marker}: wrong ingress admissions {admissions}")
                if proxied:
                    require(admissions[0]["sni"] == ("localhost" if host == "localhost" else None), str(admissions))

    def direct_only(self, project, scheme):
        # With only the direct JVM running, every inlet event before the sentinel is unexpected.
        offset = len(self.engine_events())
        self.positive("isolated-direct", scheme, projects=(project,))
        marker = f"{self.prefix}-sentinel-{project}-{scheme}"
        with socket.create_connection(self.endpoint, timeout=5) as sentinel:
            peer = list(sentinel.getsockname())
            require(send_raw(sentinel, "GET", f"{HOST}:{self.ports['http']}", None, marker=marker) == 407,
                    "ingress did not answer the sentinel")
        observed = self.engine_events()[offset:]
        ingress = [e for e in observed if e["event"] == "ingress"]
        require(len(ingress) == 1 and ingress[0]["peer"] == peer, f"unexpected ingress during isolated direct run: {observed}")
        require(all(e["client"] == ingress[0]["client"] and e["event"] in ("ingress", "request-denied", "response")
                    for e in observed), str(observed))
        for event in ("request-denied", "response"):
            require(any(e["event"] == event and e["marker"] == marker and e["status"] == 407 for e in observed), str(observed))
        print(f"{marker}: only sentinel reached ingress across {project}'s direct {scheme} JVM lifetime")

    def rejection(self, expected, method, authority, token, credential, *, tunneled=None):
        offset = len(self.engine_events())
        before = len(self.origin_rows()), len(self.engine_rows())
        actual = raw_status(self.endpoint, method, authority, token, capture_ca=self.capture_ca, tunneled=tunneled)
        require(actual == expected, f"{method} {authority}: expected {expected}, got {actual}")
        observed = self.engine_events()[offset:]
        event = "request-denied" if method == "GET" or tunneled else "connect"
        require(any(e["event"] == event and e["status"] == expected and e["credential"] == credential
                    for e in observed), f"missing rejection evidence: {observed}")
        require(not any(e["event"] in ("dial", "request-admitted") for e in observed), str(observed))
        require((len(self.origin_rows()), len(self.engine_rows())) == before, "rejected request produced origin or proof rows")
        print(f"wire denial {method} {authority} {credential} -> {expected} inner={tunneled}")

    def rejected_jvm_connect(self, marker, ca, *, basic=True):
        offset = len(self.engine_events())
        before = len(self.origin_rows()), len(self.engine_rows())
        process, log = self.jvm(self.project, "https", marker, proxied=True, ca=ca, basic=basic)
        status, output = self.check_client(process, log, self.project)
        observed = self.engine_events()[offset:]
        connects = [e for e in observed if e["event"] == "connect"]
        if not basic:
            require(status == 0 and f"response {marker} 407 " in output, output)
            require(connects and all(e["status"] == 407 and e["credential"] == "missing" for e in connects), str(connects))
        else:
            require(status == 2 and "SSLHandshakeException" in output and "PKIX" in output, output)
            require(any(e["status"] == 200 and e["credential"] == "valid" for e in connects), str(connects))
        require(not any(e["event"] in ("dial", "request-admitted") for e in observed), str(observed))
        require((len(self.origin_rows()), len(self.engine_rows())) == before, f"{marker}: reached origin or proof rows")
        print(output.strip())

    def check_admission(self):
        wrong = secrets.token_urlsafe(32)
        self.credentials.append(("worker", wrong))
        for method, scheme in (("GET", "http"), ("CONNECT", "https")):
            port = self.ports[scheme]
            for token, verdict in ((None, "missing"), (wrong, "invalid")):
                self.rejection(407, method, f"{HOST}:{port}", token, verdict)
                self.jvm_credentials_rejected(scheme, method, verdict, token or "")
            for target in (f"elsewhere:{port}", f"{HOST}:{1 if port != 1 else 2}"):
                self.rejection(403, method, target, self.token, "valid")
        target = f"{HOST}:{self.ports['https']}"
        for sni, host in ((HOST, f"elsewhere:{self.ports['https']}"), ("localhost", target)):
            self.rejection(403, "CONNECT", target, self.token, "missing", tunneled=(sni, host))
        marker = self.prefix + "-conflicting-project"
        (self.barrier / marker).touch()
        require(raw_status(self.endpoint, "GET", f"{HOST}:{self.ports['http']}", self.token,
                           marker=marker, project="bravo") == 200, "conflicting project label request failed")
        rows = [r for r in self.engine_rows() if r["marker"] == marker]
        require(len(rows) == 1 and rows[0]["project"] == self.project == "alpha", str(rows))
        origins = [e for e in self.origin_rows() if e["marker"] == marker]
        require(len(origins) == 1 and not origins[0]["proxy_authorization"], str(origins))
        print(f"{marker} attributed to {self.project}")

    def jvm_credentials_rejected(self, scheme, method, verdict, password):
        marker = f"{self.prefix}-jvm-{verdict}-{scheme}"
        offset = len(self.engine_events())
        before = len(self.origin_rows()), len(self.engine_rows())
        process, log = self.jvm("bravo", scheme, marker, proxied=True, password=password)
        status, output = self.check_client(process, log, "bravo")
        observed = self.engine_events()[offset:]
        event = "connect" if method == "CONNECT" else "request-denied"
        decisions = [e for e in observed if e["event"] == event]
        require(any(e["status"] == 407 and e["credential"] == verdict for e in decisions)
                and all(e["status"] == 407 for e in decisions), str(observed))
        exhausted = verdict == "invalid" and status == 2 and "too many authentication attempts" in output
        require(exhausted or (status == 0 and f"response {marker} 407 " in output), output)
        require(not any(e["event"] in ("dial", "request-admitted") for e in observed), str(observed))
        require((len(self.origin_rows()), len(self.engine_rows())) == before, f"{marker}: request reached origin or rows")
        print(output.strip())

    def check_upstream_tls(self):
        for leaf, diagnostic in (("wrong-name", "mismatch"), ("untrusted", "unable to get local issuer certificate")):
            self.start_origin(leaf)
            marker = f"{self.prefix}-{leaf}"
            offset = len(self.engine_events())
            process, log = self.jvm(self.project, "https", marker, proxied=True)
            status, output = self.check_client(process, log, self.project)
            observed = self.engine_events()[offset:]
            failures = [e for e in observed if e["event"] == "upstream-tls-failed"]
            require(any(e["event"] == "dial" for e in observed) and failures
                    and all(diagnostic in (e["error"] or "").lower() for e in failures), str(observed))
            require(status == 0 and f"response {marker} 502 " in output, output)
            require(not self.origin_rows() and all(r["marker"] != marker for r in self.engine_rows()), marker)
            print(f"{marker} upstream TLS failed: {failures[0]['error']}")
        self.start_origin()

    def stop_engine(self):
        with socket.create_connection(self.endpoint, timeout=5) as held:
            authority = f"{HOST}:{self.ports['https']}"
            require(send_raw(held, "CONNECT", authority, self.token) == 200, "could not hold an admitted connection")
            stop(self.engine)
            require(held.recv(1) == b"", "admitted connection survived stop")
        require(not reachable(self.endpoint), "ingress listener survived stop")
        self.output(self.engine_log)
        self.engine = None
        print(f"stopped {self.session}; listener {self.endpoint[1]} and held CONNECT closed")

    def exercise(self):
        self.start_origin()
        for scheme in self.ports:
            self.positive("baseline", scheme)
        first_fingerprint = self.start_engine("alpha")
        for scheme in self.ports:
            self.positive("first", scheme)
            self.direct_only("bravo", scheme)
        self.positive("named", "https", host="localhost")
        self.check_admission()
        self.rejected_jvm_connect(self.prefix + "-default-basic", self.capture_ca, basic=False)
        self.rejected_jvm_connect(self.prefix + "-no-capture-ca", self.origin_ca)
        self.check_upstream_tls()
        self.positive("recovered", "https", projects=("alpha",))
        old_token, old_ca = self.token, self.capture_ca
        self.stop_engine()
        for scheme in self.ports:
            marker = f"{self.prefix}-stopped-{scheme}"
            before = len(self.origin_rows())
            process, log = self.jvm("alpha", scheme, marker, proxied=True)
            status, output = self.check_client(process, log, "alpha")
            require(status == 2 and "ConnectException" in output and len(self.origin_rows()) == before, output)
            print(output.strip())
            self.positive("restored", scheme, projects=("alpha",))
        second_fingerprint = self.start_engine("bravo")
        require(second_fingerprint != first_fingerprint, "capture CA did not rotate")
        for scheme in self.ports:
            self.positive("reversed", scheme)
            self.direct_only("alpha", scheme)
        for method, scheme in (("GET", "http"), ("CONNECT", "https")):
            self.rejection(407, method, f"{HOST}:{self.ports[scheme]}", old_token, "invalid")
        self.rejected_jvm_connect(self.prefix + "-old-ca", old_ca)
        self.stop_engine()
        stop(self.origin)
        self.output(self.origin_log)
        require(not any(reachable((HOST, port)) for port in self.ports.values()), "origin survived cleanup")


def main():
    os.umask(0o077)
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runtime-archive", required=True, type=Path)
    parser.add_argument("--java", required=True, type=Path)
    parser.add_argument("--maven", type=Path, default=Path.home() / ".m2/repository")
    parser.add_argument("--http-port", type=int, default=31015)
    parser.add_argument("--https-port", type=int, default=31016)
    options = parser.parse_args()
    ports = {options.http_port, options.https_port}
    if len(ports) != 2 or not all(1024 <= port <= 65535 and port not in {8080, 8443} for port in ports):
        parser.error("choose two distinct custom ports between 1024 and 65535")
    localhost = {item[4][0] for item in socket.getaddrinfo("localhost", 0, type=socket.SOCK_STREAM)}
    require(localhost and localhost <= {HOST, "::1"}, f"localhost resolves outside loopback: {localhost}")
    with tempfile.TemporaryDirectory(prefix="mitten-local-proof-", dir="/private/tmp") as temporary, ExitStack() as cleanup:
        directory = Path(temporary)
        mitmdump = extract_runtime(options.runtime_archive, directory)
        LocalProof(options, directory, cleanup, mitmdump).exercise()
    require(not Path(temporary).exists(), "proof scratch directory survived cleanup")
    print("PASS: local Clojure projects, listeners and proof scratch files")


if __name__ == "__main__":
    main()
