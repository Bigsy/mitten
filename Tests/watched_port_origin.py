"""Watched localhost ports on the pinned engine, without the extension.

Reverse listeners stand in for the extension: they report the loopback destination and an unsigned client with
no grant, as the extension does for a watched port. A real HTTP and a real HTTPS origin answer. Checks:
- a plain HTTP request is shown, reaches the origin and may be mocked by an Any App rule;
- HTTPS stays a tunnel under the origin's own certificate until `localhost` is approved, then it is decoded;
- once a port is no longer watched its open connections close, and rules leave new ones alone.
"""
from contextlib import ExitStack
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from itertools import count
import json
from pathlib import Path
import ssl
import sys

from origin_helpers import (assert_clean_log, connect, fixture_root, http_client, issue_leaf, lease_port, log_tail, make_ca,
                            policy as capture_policy, poll_until, serve, server_context, spawn_engine, wait_for)

ROOT = Path(__file__).resolve().parents[1]


class Origin(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, context=None):
        super().__init__(("127.0.0.1", 0), Handler)
        self.context, self.paths = context, []

    @property
    def port(self):
        return self.server_address[1]

    def finish_request(self, request, address):
        try:
            if self.context is not None:
                request = self.context.wrap_socket(request, server_side=True)
            super().finish_request(request, address)
        except (ConnectionError, ssl.SSLError):
            pass


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_GET(self):
        self.server.paths.append(self.path)
        self.send_response(200)
        self.send_header("Content-Length", "6")
        self.end_headers()
        self.wfile.write(b"origin")

    def log_message(self, *_):
        pass


def harness(root, policy):
    return f"""
import asyncio, json, runpy
from pathlib import Path
from types import SimpleNamespace
from mitmproxy import ctx

root = Path({str(root)!r})
addon = runpy.run_path({str(ROOT / 'Engine/mitten_events.py')!r})
bridge = addon['AllAppsBridge']()
bridge.session = 'watched-port-fixture'
bridge.policy = addon['Policy'].parse({policy!r})
bridge.admit_command = lambda: True
bridge.classifier.modes = ('reverse',)

def record(kind, **fields):
    with (root / 'events').open('a') as log:
        print(json.dumps(dict(type=kind, **fields)), file=log)
    return True

def stream_evidence(client, handler):
    evidence = dict(pid=123, pid_version=7, process_name='/usr/bin/curl', remote_endpoint=client.proxy_mode.address)
    return SimpleNamespace(get_extra_info=evidence.get)

bridge.client_stream = stream_evidence
bridge.send = bridge.send_optional = record

def client_connected(client):
    bridge.connection_handler(client).layer.context.server.address = client.proxy_mode.address
    bridge.client_connected(client)

async def commands():
    while True:
        for path in sorted(root.glob('command-*.json')):
            command = json.loads(path.read_text())
            path.unlink()
            if command['type'] == 'policy':
                bridge.commit_policy(addon['Policy'].parse(command['policy']))
                record('committed', revision=command['policy']['revision'])
            else:
                bridge.handle_command(json.dumps(command).encode())
        await asyncio.sleep(.01)

for name in ('client_disconnected', 'requestheaders', 'request', 'responseheaders', 'response', 'error', 'server_connected',
             'server_connect_error', 'tls_start_client', 'tcp_start', 'tcp_message', 'tcp_end', 'tcp_error'):
    globals()[name] = getattr(bridge, name)

def running():
    global polling
    bridge.loop = ctx.master.event_loop
    assert bridge.classifier.install()
    polling = bridge.loop.create_task(commands())
    (root / 'ready').touch()
"""


def main(engine):
    with ExitStack() as resources:
        root = fixture_root(resources, "mitten-watched-")
        trust = make_ca(root, "origin-ca")
        key, cert = issue_leaf(root, "localhost", trust, "DNS:localhost,IP:127.0.0.1")
        plain, secure = serve(resources, Origin()), serve(resources, Origin(server_context(cert, key)))
        plain_port, secure_port = lease_port(resources), lease_port(resources)
        watched = sorted([plain.port, secure.port])
        policy = capture_policy(development=True, watchedPorts=watched)
        hooks = root / "hooks.py"
        hooks.write_text(harness(root, policy))
        log = root / "engine.log"
        proxy = spawn_engine(resources, [
            engine, "--mode", f"reverse:http://127.0.0.1:{plain.port}@127.0.0.1:{plain_port}",
            "--mode", f"reverse:tcp://127.0.0.1:{secure.port}@127.0.0.1:{secure_port}",
            "--set", "flow_detail=0", "--set", "keep_host_header=true", "--set", f"ssl_verify_upstream_trusted_ca={trust[1]}",
            "--set", f"confdir={root / 'conf'}", "-s", hooks], log)
        numbers = count(1)

        def events(kind, **fields):
            lines = (root / "events").read_text().splitlines() if (root / "events").exists() else []
            return [event for event in map(json.loads, lines)
                    if event["type"] == kind and all(event.get(name) == value for name, value in fields.items())]

        def command(**fields):
            staged = root / "staged"
            staged.write_text(json.dumps(fields))
            staged.rename(root / f"command-{next(numbers):03}.json")

        def commit(revision, **fields):
            command(type="policy", policy=dict(policy, revision=revision, **fields))
            poll_until(lambda: events("committed", revision=revision))

        def get(port, path, authority, ca=None):
            client = http_client(port, ca)
            if ca:
                client.sock = connect(port, ca, host="localhost")
            client.request("GET", path, headers={"Host": authority})
            response = client.getresponse()
            return client, response.status, response.read()

        with log_tail(log, "engine log"):
            wait_for((root / "ready").exists, proxy)
            authority = f"localhost:{plain.port}"
            url = f"http://{authority}"

            kept, status, body = get(plain_port, "/orders", authority)
            assert (status, body) == (200, b"origin"), (status, body)
            poll_until(lambda: events("response"))
            shown = events("request", url=url + "/orders")
            assert shown and shown[0]["destination"] == f"127.0.0.1:{plain.port}", shown
            flow = shown[0]["flowID"]
            assert events("request", flowID=flow, anyAppMockEligible=True), events("request", flowID=flow)
            print("PASS plain HTTP on a watched port is shown and reaches the origin")

            rule = {"id": "6B0E6E1E-6E0C-4B2B-9E57-0C3C0E6C7A10", "scope": "anyApp", "enabled": True,
                    "match": {"kind": "exact", "method": "GET", "url": url + "/mocked"},
                    "action": {"mock": {"status": 503, "headers": [], "body": "mocked"}}}
            command(v=1, id="rules-1", type="setRules", policyRevision=1, rules=[rule])
            poll_until(lambda: events("answer", id="rules-1"))
            assert events("answer", id="rules-1")[0]["ok"], events("answer")
            _, status, body = get(plain_port, "/mocked", authority)
            assert (status, body) == (503, b"mocked") and "/mocked" not in plain.paths, (status, body, plain.paths)
            print("PASS an Any App mock answers a watched port and the origin hears nothing")

            secure_authority = f"localhost:{secure.port}"
            _, status, body = get(secure_port, "/tunnelled", secure_authority, trust[1])
            assert (status, body) == (200, b"origin"), (status, body)
            poll_until(lambda: events("tunnel", state="open"))
            assert events("tunnel", state="open")[0]["sni"] == "localhost", events("tunnel")
            assert not any("/tunnelled" in event.get("url", "") for event in events("request"))
            print("PASS HTTPS on a watched port stays a tunnel under the origin's certificate")

            commit(2, httpsDomains=["localhost"])
            capture_ca = root / "conf/mitmproxy-ca-cert.pem"
            _, status, body = get(secure_port, "/decoded", secure_authority, capture_ca)
            assert (status, body) == (200, b"origin"), (status, body)
            poll_until(lambda: events("request", url=f"https://{secure_authority}/decoded"))
            print("PASS approving localhost decodes new connections")

            commit(3, httpsDomains=["localhost"], watchedPorts=[secure.port])
            kept.sock.settimeout(3)
            assert kept.sock.recv(1) == b"", "the connection stayed open after its port was unwatched"
            _, status, body = get(plain_port, "/mocked", authority)
            assert (status, body) == (200, b"origin"), "a rule acted on an unwatched port"
            print("PASS unwatching closes open connections and stops rules")
        assert_clean_log(log, proxy)


if __name__ == "__main__":
    main(sys.argv[1])
