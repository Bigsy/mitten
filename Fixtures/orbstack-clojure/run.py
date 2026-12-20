#!/usr/bin/env python3
"""Run the stock-engine proof on loopback or an already-running OrbStack endpoint."""

import argparse
from contextlib import ExitStack
import json
import os
from pathlib import Path
import secrets
import shutil
import signal
import subprocess
import sys
import tempfile
import uuid

from harness import (FIXTURE, JARS, certificates, events, invoke, raw_status, reachable, require, run, safe_output, stop,
                     wait_for)


class Proof:
    def __init__(self, options, directory, cleanup, *, origin_name="orders"):
        self.options = options
        self.directory = directory
        self.cleanup = cleanup
        self.project = f"mittenproof{uuid.uuid4().hex[:12]}"
        self.second = f"{self.project}other"
        self.orb = options.orbstack
        self.docker = ["docker", "--context", "orbstack"]
        self.compose_files = [FIXTURE / "compose.yaml"]
        self.java = "java" if self.orb else options.java
        self.all_tokens = []
        self.relay_dir = directory / "relay"
        self.trust = directory / "trust"
        self.worker_trust = directory / "worker-trust"
        self.jars = directory / "jars"
        self.certs = directory / "certs"
        self.origin_certs = directory / "origin"
        for path in (self.relay_dir, self.trust, self.worker_trust, self.jars, self.certs, self.origin_certs):
            path.mkdir()
        for jar in JARS:
            artifact, version = jar.split("/")
            name = f"{artifact}-{version}.jar"
            shutil.copyfile(options.maven / "org/clojure" / jar / name, self.jars / name)
        certificates(self.certs, origin_name)
        shutil.copyfile(self.certs / "origin-ca.crt", self.trust / "origin-ca.crt")
        shutil.copyfile(self.trust / "origin-ca.crt", self.worker_trust / "origin-ca.crt")
        self.hosts = directory / "hosts"
        self.hosts.write_text("127.0.0.1 orders\n")
        self.origin_service = "orders"

    def compose(self, project, *args, check=True, **kwargs):
        env = {**os.environ, "PROOF_PROJECT": project, "PROOF_CERTS": str(self.origin_certs),
               "PROOF_TRUST": str(self.trust), "PROOF_WORKER_TRUST": str(self.worker_trust),
               "PROOF_JARS": str(self.jars), "PROOF_RELAY": str(self.relay_dir), "PROOF_LEASE": "180"}
        files = [argument for path in self.compose_files for argument in ("-f", str(path))]
        invocation = self.docker + ["compose", "--env-file", "/dev/null", *files, "-p", project, *args]
        return (run if check else invoke)(invocation, env=env, **kwargs)

    def project_down(self, project):
        self.compose(project, "down", "--timeout", "2")
        for resource in ("container", "network", "volume"):
            remain = run(self.docker + [resource, "ls", "-q", "--filter", f"label=com.docker.compose.project={project}"])
            require(not remain, f"{project}: leftover {resource}")

    def launch(self, invocation, name, **kwargs):
        log = self.directory / f"{name}.log"
        with log.open("w") as output:
            process = subprocess.Popen(invocation, stdout=output, stderr=subprocess.STDOUT, **kwargs)
        self.cleanup.callback(stop, process)
        return process, log

    def select_leaf(self, leaf):
        for suffix in ("key", "crt"):
            target = self.origin_certs / f"origin.{suffix}"
            shutil.copyfile(self.certs / f"{leaf}.{suffix}", target)
            target.chmod(0o600)

    def origin_logs(self, project, service):
        if self.orb:
            return self.compose(project, "logs", "--no-color", "--no-log-prefix", service)
        return self.origin_log.read_text()

    def origin_ready(self, project, service):
        return any(e["event"] == "origin-ready" for e in events(self.origin_logs(project, service)))

    def start_origin(self, leaf="valid"):
        self.select_leaf(leaf)
        if self.orb:
            self.compose(self.project, "up", "-d", self.origin_service)
        else:
            self.origin, self.origin_log = self.launch(
                [sys.executable, "-B", FIXTURE / "services.py", "origin", "--bind", "127.0.0.1",
                 "--identity", f"{self.project}-{self.origin_service}", "--certs", self.origin_certs], "origin")
        wait_for(lambda: self.origin_ready(self.project, self.origin_service),
                 f"origin is unavailable: {self.origin_logs(self.project, self.origin_service)}")

    def switch_leaf(self, leaf):
        if self.orb:
            self.select_leaf(leaf)
            self.compose(self.project, "up", "-d", "--force-recreate", self.origin_service)
            wait_for(lambda: self.origin_ready(self.project, self.origin_service), "origin failed to restart")
        else:
            stop(self.origin)
            self.start_origin(leaf)

    def container(self, project, service):
        return self.compose(project, "ps", "-q", service)

    def container_ip(self, service, project=None):
        project = project or self.project
        container = self.container(project, service)
        require(container, f"no container for {service}")
        data = json.loads(run(self.docker + ["inspect", container]))[0]
        require(not data["HostConfig"]["PortBindings"], f"{service} publishes a host port")
        return data["NetworkSettings"]["Networks"][project + "_default"]["IPAddress"]

    def start_relay(self, lease=180):
        if self.orb:
            self.compose(self.project, "up", "-d", "--force-recreate", "relay")
            self.relay_endpoint = (self.container_ip("relay"), 8877)
        else:
            self.relay, self.relay_log = self.launch(
                [sys.executable, "-B", FIXTURE / "services.py", "relay", "--bind", "127.0.0.1", "--port", "0",
                 "--dns-name", "localhost", "--secret", self.relay_dir / "token", "--lease", str(lease)], "relay")
            ready = wait_for(lambda: events(self.relay_log.read_text()), "relay failed to bind")
            self.relay_endpoint = ("127.0.0.1", ready[0]["port"])
        wait_for(lambda: reachable(self.relay_endpoint), f"Mac cannot reach relay {self.relay_endpoint}")
        print(f"Mac to relay reachable at {self.relay_endpoint}")

    def relay_dials(self):
        log = self.compose(self.project, "logs", "--no-color", "--no-log-prefix", "relay") if self.orb else self.relay_log.read_text()
        return [event for event in events(log) if event["event"] == "relay-dial"]

    def stop_relay(self):
        if self.orb:
            self.compose(self.project, "stop", "--timeout", "2", "relay")
        else:
            stop(self.relay)
        require(not reachable(self.relay_endpoint), "relay still accepts connections")

    def credentials(self):
        self.ingress, self.upstream = (secrets.token_urlsafe(32) for _ in range(2))
        self.all_tokens.extend((("worker", self.ingress), ("relay", self.upstream)))
        (self.relay_dir / "token").write_text(self.upstream)

    def start_engine(self):
        self.session = uuid.uuid4().hex
        conf = self.directory / self.session
        conf.mkdir()
        config = conf / "proof.json"
        config.write_text(json.dumps({"project": self.project, "session": self.session,
                                      "ingress": self.ingress, "upstream": self.upstream}))
        relay_host, relay_port = self.relay_endpoint
        self.engine, self.engine_log = self.launch(
            [self.options.mitmdump, "--listen-host", "127.0.0.1", "--listen-port", "0",
             "--mode", f"upstream:http://{relay_host}:{relay_port}", "--set", f"confdir={conf}",
             "--set", "connection_strategy=lazy", "--set", "upstream_cert=false", "--set", "http2=false",
             "--set", "rawtcp=false",
             "--set", "flow_detail=0", "--set", "ssl_insecure=false",
             "--set", f"ssl_verify_upstream_trusted_ca={self.trust / 'origin-ca.crt'}",
             "-s", FIXTURE / "engine_addon.py"], f"engine-{self.session}",
            env={**os.environ, "MITTEN_PROOF_CONFIG": str(config), "PYTHONDONTWRITEBYTECODE": "1"})

        def bound_port():
            for line in self.engine_log.read_text().splitlines():
                if line.startswith("proof-ready "):
                    return int(line.split()[1])
            if self.engine.poll() is not None:
                raise RuntimeError(self.safe(self.engine_log.read_text()))

        try:
            port = wait_for(bound_port, "engine did not bind a loopback port")
        except RuntimeError as error:
            raise RuntimeError(f"{error}\n{self.safe(self.engine_log.read_text())}") from error
        self.ingress_endpoint = ("127.0.0.1", port)
        ca = conf / "mitmproxy-ca-cert.pem"
        wait_for(ca.exists, "engine did not export its public CA")
        shutil.copyfile(ca, self.worker_trust / "capture-ca.crt")
        print(f"stock engine session {self.session} bound to {self.ingress_endpoint}")
        if self.orb:
            port = str(self.ingress_endpoint[1])
            self.compose(self.project, "exec", "-T", "worker", "timeout", "5", "bash", "-c",
                         f"true >/dev/tcp/host.docker.internal/{port}")
            print(f"worker to loopback ingress reachable via host.docker.internal:{port}")
        require(reachable(self.ingress_endpoint), "host ingress is unavailable")

    def safe(self, output):
        return safe_output(output, self.all_tokens)

    def jvm(self, caller, scheme, marker, *, proxy=False, password=None, ca="origin-ca.crt", project=None,
            enable_basic=True):
        project = project or self.project
        trust_dir = self.worker_trust if caller == "worker" else self.trust
        java = [self.java, "-Dclojure.main.report=stderr"]
        if proxy and enable_basic:
            java += ["-Djdk.http.auth.tunneling.disabledSchemes=", "-Djdk.http.auth.proxying.disabledSchemes="]
        if self.orb:
            args = java + ["-cp", "/jars/*", "clojure.main", "/fixture/client.clj", scheme, marker, f"/trust/{ca}"]
            host = "host.docker.internal"
        else:
            args = java + [f"-Djdk.net.hosts.file={self.hosts}", "-cp", f"{self.jars}/*",
                                "clojure.main", FIXTURE / "client.clj", scheme, marker, trust_dir / ca]
            host = "127.0.0.1"
        if proxy:
            args += [host, str(self.ingress_endpoint[1])]
        input_text = (password or "") + "\n"
        if self.orb:
            result = self.compose(project, "exec", "-T", caller, *args, check=False, input=input_text)
        else:
            result = invoke(args, input=input_text)
        output = self.safe(result.stdout)
        require("Clojure 1.12.5 java.net.http.HttpClient" in output, output)
        print(output.strip())
        return result.returncode, output

    def rows(self):
        return events(self.safe(self.engine_log.read_text()), "proof-row ")

    def origin_requests(self, project, service):
        return [e for e in events(self.safe(self.origin_logs(project, service))) if e["event"] == "origin"]

    def success(self, caller, scheme, marker, proxied=False, project=None):
        project = project or self.project
        service = self.origin_service if project == self.project else "orders"
        expected_origin = f"{project}-{service}"
        status, output = self.jvm(caller, scheme, marker, project=project, proxy=proxied,
                                  password=self.ingress if proxied else None,
                                  ca="capture-ca.crt" if proxied else "origin-ca.crt")
        require(status == 0 and f"response {marker} 200 {expected_origin} {marker}" in output, output)
        matched = [event for event in self.origin_requests(project, service) if event["marker"] == marker]
        port = {"http": 8080, "https": 8443}[scheme]
        require(len(matched) == 1 and matched[0]["host"] == f"orders:{port}" and
                matched[0]["path"] == f"/proof/{marker}" and matched[0]["sni"] == ("orders" if scheme == "https" else None)
                and not matched[0]["proxy_authorization"] and matched[0]["tls"] == (scheme == "https"), str(matched))
        if proxied:
            require(matched[0]["peer"] == self.relay_endpoint[0], f"origin peer differs from relay: {matched[0]}")
        elif self.orb:
            require(matched[0]["peer"] == self.container_ip(caller, project), f"origin peer differs from caller: {matched[0]}")
        expected_row = {"session": self.session, "project": self.project, "service": "worker", "marker": marker,
                        "url": f"{scheme}://orders:{port}/proof/{marker}", "status": 200,
                        "body": f"{expected_origin} {marker}"}
        rows = [row for row in self.rows() if row["marker"] == marker]
        require(rows == ([expected_row] if proxied else []), f"unexpected fixture rows: {rows}")
        print(json.dumps(matched[0]))
        if proxied:
            print(json.dumps(rows[0]))

    def rejected(self, marker, call):
        prior_dials = self.relay_dials()
        prior_origin = self.origin_requests(self.project, self.origin_service)
        prior_rows = self.rows()
        call()
        require((self.relay_dials(), self.origin_requests(self.project, self.origin_service), self.rows()) ==
                (prior_dials, prior_origin, prior_rows), f"{marker} reached the relay, origin or rows")

    def raw_status(self, method, authority, token, *, endpoint=None, user="worker", tunneled=None):
        return raw_status(endpoint or self.ingress_endpoint, method, authority, token, user=user,
                          capture_ca=self.worker_trust / "capture-ca.crt", tunneled=tunneled)

    def denied_raw(self, expected, method, authority, token, **kwargs):
        actual = self.raw_status(method, authority, token, **kwargs)
        require(actual == expected, f"{method} {authority}: expected {expected}, received {actual}")
        print(f"raw denial {method} {authority} {actual}" + (f" after CONNECT {kwargs['tunneled']}" if 'tunneled' in kwargs else ""))

    def check_admission(self):
        def connect_default():
            status, output = self.jvm("worker", "https", "default-connect-basic", proxy=True, password=self.ingress,
                                      ca="capture-ca.crt", enable_basic=False)
            require(status == 0 and "response default-connect-basic 407 " in output, output)

        self.rejected("default-connect-basic", connect_default)
        for scheme in ("http", "https"):
            for kind, token in (("missing", None), ("wrong", secrets.token_urlsafe(32))):
                marker = f"{kind}-{scheme}"
                if token:
                    self.all_tokens.append(("worker", token))

                def attempt():
                    status, output = self.jvm("other", scheme, marker, proxy=True, password=token)
                    challenge = status == 0 and f"response {marker} 407 " in output
                    exhausted = status == 2 and "too many authentication attempts" in output
                    require(challenge or (token is not None and exhausted), output)

                self.rejected(marker, attempt)
        for method, authority in (("GET", "elsewhere:8080"), ("CONNECT", "elsewhere:8443")):
            self.rejected("other-authority", lambda: self.denied_raw(403, method, authority, self.ingress))
        for sni, host in (("elsewhere", "orders:8443"), ("orders", "elsewhere:8443")):
            self.rejected("mismatched-tunnel", lambda: self.denied_raw(403, "CONNECT", "orders:8443", self.ingress,
                                                                       tunneled=(sni, host)))
        for method, port in (("GET", 8080), ("CONNECT", 8443)):
            self.rejected("relay-missing-auth", lambda: self.denied_raw(407, method, f"orders:{port}", None,
                                                                       endpoint=self.relay_endpoint))
            self.rejected("relay-wrong-authority", lambda: self.denied_raw(403, method, f"elsewhere:{port}", self.upstream,
                                                                           endpoint=self.relay_endpoint, user="relay"))

    def check_tls(self):
        def untrusted_capture():
            status, output = self.jvm("worker", "https", "missing-capture-ca", proxy=True, password=self.ingress)
            require(status == 2 and "SSLHandshakeException" in output and "PKIX" in output, output)

        self.rejected("missing-capture-ca", untrusted_capture)
        for leaf, diagnostic in (("wrong-name", "Hostname mismatch"), ("untrusted", "unable to get local issuer certificate")):
            self.switch_leaf(leaf)
            before = len(self.relay_dials())
            offset = self.engine_log.stat().st_size
            status, output = self.jvm("worker", "https", leaf, proxy=True, password=self.ingress, ca="capture-ca.crt")
            require(status == 0 and f"response {leaf} 502" in output, output)
            engine_output = self.safe(self.engine_log.read_bytes()[offset:].decode())
            require(diagnostic.lower() in engine_output.lower(), engine_output)
            require(len(self.relay_dials()) > before and not self.origin_requests(self.project, self.origin_service)
                    and all(row["marker"] != leaf for row in self.rows()), f"wrong upstream TLS result for {leaf}")
            print(f"engine rejected {leaf}: {diagnostic}")
        self.switch_leaf("valid")

    def replace_origin(self):
        old_ip = self.container_ip("orders")
        self.compose(self.project, "up", "-d", "replacement")
        new_ip = self.container_ip("replacement")
        require(new_ip and old_ip != new_ip, "replacement origin kept the old IP")
        wait_for(lambda: self.origin_ready(self.project, "replacement"), "replacement origin unavailable")
        self.compose(self.project, "stop", "--timeout", "2", "orders")
        self.compose(self.project, "rm", "-f", "orders")
        self.origin_service = "replacement"
        print(f"unpublished orders changed IP {old_ip} -> {new_ip}")
        self.captured_pair("replaced", new_ip)

    def captured_pair(self, label, expected_ip):
        for scheme, port in (("http", 8080), ("https", 8443)):
            marker = f"{label}-{scheme}"
            offset = len(self.relay_dials())
            self.success("worker", scheme, marker, proxied=True)
            dials = self.relay_dials()[offset:]
            require(len(dials) == 1 and dials[0]["ip"] == expected_ip and dials[0]["port"] == port
                    and dials[0]["host"] == ("orders" if self.orb else "localhost")
                    and dials[0]["marker"] == (marker if scheme == "http" else None), str(dials))
            print(json.dumps(dials[0]))

    def exercise(self):
        self.credentials()
        if self.orb:
            for project in (self.project, self.second):
                self.cleanup.callback(self.project_down, project)
            self.compose(self.project, "up", "-d", "worker", "other")
        self.start_origin()
        if self.orb:
            self.compose(self.second, "up", "-d", "orders", "other")
            wait_for(lambda: self.origin_ready(self.second, "orders"), "second origin unavailable")
        self.start_relay()
        self.start_engine()
        ip = self.container_ip("orders") if self.orb else "127.0.0.1"
        self.captured_pair("captured", ip)
        for scheme in ("http", "https"):
            self.success("other", scheme, f"direct-other-{scheme}")
            if self.orb:
                self.success("other", scheme, f"direct-second-{scheme}", project=self.second)
        self.check_admission()
        self.check_tls()
        if self.orb:
            self.replace_origin()

        old_ingress, old_upstream = self.ingress, self.upstream
        stop(self.engine)
        require(not reachable(self.ingress_endpoint), "stopped engine still listens")
        self.stop_relay()
        print(f"stop closed ingress {self.ingress_endpoint} and relay {self.relay_endpoint}")
        status, output = self.jvm("worker", "https", "stopped-proxy", proxy=True, password=old_ingress, ca="capture-ca.crt")
        require(status == 2 and "ConnectException" in output, output)
        for scheme in ("http", "https"):
            self.success("worker", scheme, f"restored-direct-{scheme}")

        self.credentials()
        self.start_relay()
        self.start_engine()
        for method, port in (("GET", 8080), ("CONNECT", 8443)):
            authority = f"orders:{port}"
            self.rejected("old-ingress", lambda: self.denied_raw(407, method, authority, old_ingress))
            self.rejected("old-upstream", lambda: self.denied_raw(407, method, authority, old_upstream,
                                                                  endpoint=self.relay_endpoint, user="relay"))
        ip = self.container_ip(self.origin_service) if self.orb else "127.0.0.1"
        self.captured_pair("rotated", ip)
        self.engine.kill()
        self.engine.wait(timeout=5)
        require(not reachable(self.ingress_endpoint), "killed engine still listens")
        self.stop_relay()
        print(f"engine death closed ingress {self.ingress_endpoint} and fixture closed relay {self.relay_endpoint}")
        if not self.orb:
            self.start_relay(lease=2)
            self.relay.wait(timeout=5)
            require(not reachable(self.relay_endpoint) and "relay-expired" in self.relay_log.read_text(),
                    "standalone relay did not expire")
            print("standalone relay lease expired and listener closed")


def main():
    os.umask(0o077)
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mitmdump", required=True, type=Path)
    parser.add_argument("--orbstack", action="store_true")
    parser.add_argument("--java", default="java")
    parser.add_argument("--maven", type=Path, default=Path.home() / ".m2/repository")
    options = parser.parse_args()
    version = run([options.mitmdump, "--version"])
    require("Mitmproxy: 12.3.2 binary" in version, version)
    print(version)
    if options.orbstack:
        endpoint = run(["docker", "context", "inspect", "orbstack", "--format", '{{(index .Endpoints "docker").Host}}'])
        require(endpoint == f"unix://{Path.home()}/.orbstack/run/docker.sock", f"unexpected OrbStack endpoint: {endpoint}")
        require(Path(endpoint.removeprefix("unix://")).is_socket(), "OrbStack socket is absent")
        version_format = "{{.Server.Version}} {{.Server.Os}}/{{.Server.Arch}}"
        print(run(["docker", "--context", "orbstack", "version", "--format", version_format]))
        print(run(["docker", "compose", "version"]))
    with tempfile.TemporaryDirectory(prefix="mitten-orbstack-proof-", dir="/private/tmp") as temporary, ExitStack() as cleanup:
        proof = Proof(options, Path(temporary), cleanup)
        print(f"{'OrbStack' if options.orbstack else 'loopback only'} proof project {proof.project}")
        proof.exercise()
    require(not Path(temporary).exists(), "proof scratch directory survived cleanup")
    print("PASS: fixture listeners and private temporary files removed" + (" and both Compose projects removed" if options.orbstack else ""))


if __name__ == "__main__":
    main()
