"""Wire acceptance for Map Remote on the pinned mitmdump.

Reverse listeners supply the source socket addresses. The production classifier,
rule transaction, and request hooks run with fixture provider evidence.
"""
from contextlib import ExitStack
import hashlib
import http.client
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from itertools import count
import json
import os
from pathlib import Path
import secrets
import socket
import socketserver
import ssl
import subprocess
import sys

from origin_helpers import (assert_clean_log, fixture_root, issue_leaf, lease_port, log_tail, make_ca, policy as capture_policy,
                            serve as start_server, server_context, spawn_engine, wait_for)

ROOT = Path(__file__).resolve().parents[1]
APP = "bundle:parcel.fixture"
TEAM = "PARCEL1234"
EXECUTABLE = "/Applications/Parcel.app/Contents/MacOS/Parcel"
CDHASH = "a" * 40


def tls_context(root, name, authority, san):
    key, cert = issue_leaf(root, name, authority, san)
    return server_context(cert, key)


class Origin(ThreadingHTTPServer):
    def __init__(self, marker, context=None):
        super().__init__(("127.0.0.1", 0), ParcelHandler)
        self.marker = marker
        self.context = context
        self.connections = 0
        self.requests = []
        self.sni = []
        if context:
            context.set_servername_callback(self.record_sni)

    @property
    def port(self):
        return self.server_address[1]

    def get_request(self):
        connection = super().get_request()
        self.connections += 1
        return connection

    def record_sni(self, _socket, name, _context):
        self.sni.append(name)

    def finish_request(self, request, address):
        if self.context is None:
            return super().finish_request(request, address)
        try:
            with self.context.wrap_socket(request, server_side=True) as tls:
                super().finish_request(tls, address)
        except (ConnectionError, ssl.SSLError):
            pass


class ParcelHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_POST(self):
        if self.headers.get("Transfer-Encoding") == "chunked":
            chunks = []
            while size := int(self.rfile.readline().strip(), 16):
                chunks.append(self.rfile.read(size))
                assert self.rfile.read(2) == b"\r\n"
            trailers = []
            while (line := self.rfile.readline()) != b"\r\n":
                trailers.append(line)
            assert not trailers, trailers
            content = b"".join(chunks)
        else:
            content = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        details = dict(target=self.raw_requestline.split(b" ")[1].decode("ascii"), method=self.command,
                       digest=hashlib.sha256(content).hexdigest(), headers=list(self.headers.items()), peer=self.client_address)
        self.server.requests.append(details)
        reply = self.server.marker.encode()
        self.send_response(502 if self.headers.get("X-Mitten-Test") == "map-origin-502" else 200)
        self.send_header("Content-Length", str(len(reply) + (99 if self.server.marker == "partial" else 0)))
        self.send_header("Set-Cookie", "origin=destination")
        self.send_header("Strict-Transport-Security", "max-age=600")
        self.send_header("Alt-Svc", 'h3=":443"')
        self.send_header("Clear-Site-Data", '"cookies"')
        self.end_headers()
        self.wfile.write(reply)
        if self.server.marker == "partial":
            self.close_connection = True

    do_PUT = do_POST

    def log_message(self, *args):
        pass


class Greeting(socketserver.BaseRequestHandler):
    def handle(self):
        self.request.sendall(b"parcel-ready\r\n")


def run(engine, use_tls, *, any_app=False):
    with ExitStack() as resources:
        root = fixture_root(resources, "mitten-map-remote-")
        trust = make_ca(root, "trusted")
        untrusted = make_ca(root, "untrusted")

        def serve(server):
            return start_server(resources, server)

        source = serve(Origin("source", tls_context(root, "source", trust, "DNS:source.test") if use_tls else None))
        destination = serve(Origin("destination", tls_context(root, "destination", trust, "DNS:localhost,IP:127.0.0.1")))
        cleartext = serve(Origin("cleartext"))
        partial = serve(Origin("partial"))
        wrong = serve(Origin("wrong-san", tls_context(root, "wrong", trust, "DNS:somewhere.test")))
        unknown = serve(Origin("unknown-ca", tls_context(root, "unknown", untrusted, "DNS:localhost")))
        greeter = serve(socketserver.ThreadingTCPServer(("127.0.0.1", 0), Greeting))
        scheme = "https" if use_tls else "http"
        proxy_port = lease_port(resources)
        greeting_port = lease_port(resources)
        reverse_mode = "tcp" if any_app and use_tls else scheme
        proxy_mode = f"reverse:{reverse_mode}://127.0.0.1:{source.port}@127.0.0.1:{proxy_port}"
        greeting_mode = f"reverse:tcp://127.0.0.1:{greeter.server_address[1]}@127.0.0.1:{greeting_port}"
        policy = capture_policy(apps=[{"app": APP, "binding": TEAM, "roots": ["/Applications/Parcel.app"],
                                       "developmentCode": {"path": EXECUTABLE, "cdHash": CDHASH}}],
                                development=True, localhostPorts={APP: source.port}, localhostHTTPS=use_tls)
        if any_app:
            policy = capture_policy(domains=["source.test"] if use_tls else [])
        query = "?item=first&item=last&empty=&space=a+b&escaped=%23%2f"
        target = "/v1/a%2Fb" + query
        override = "/dev/a%2Fb/%3f/%23/%25/%C3%A9/"
        source_authority = f"source.test:{source.port}"
        url = f"{scheme}://{source_authority}{target}"
        mapped_origin = f"https://localhost:{destination.port}"
        same_socket_origin = f"{scheme}://127.0.0.1:{source.port}"
        timeout_port = lease_port(resources)
        refused_port = lease_port(resources)
        origin_only = {"id": "0DEFF370-5525-4FB7-BE29-9F4298DE7678", "app": APP, "enabled": True,
                       "localhostPort": source.port,
                       "match": {"kind": "exact", "method": "POST", "url": url}, "action": {"mapRemote": mapped_origin}}
        if any_app:
            del origin_only["app"], origin_only["localhostPort"]
            origin_only["scope"] = "anyApp"

        def rewrite(path=override, origin=mapped_origin, **fields):
            return dict(origin_only, action={"mapRemote": origin, "destinationPath": path}, **fields)

        rule = rewrite()
        same_socket_rule = rewrite(origin=same_socket_origin)
        harness = root / "hooks.py"
        harness.write_text(f"""
import asyncio, copy, json, runpy
from pathlib import Path
from types import SimpleNamespace
from mitmproxy import ctx

root = Path({str(root)!r})
addon = runpy.run_path({str(ROOT / 'Engine/mitten_events.py')!r})
bridge = addon['AllAppsBridge']()
bridge.session = 'map-fixture'
bridge.policy = addon['Policy'].parse({policy!r})
bridge.scoped_localhost = {not any_app!r}
bridge.admit_command = lambda: True
bridge.client_code_hash = lambda pid, version: {CDHASH!r}
bridge.classifier.modes = ('reverse',)
dialer = addon['LoopbackFallback'](modes=('reverse',), bridge=bridge)

def record(kind, **fields):
    with (root / 'events').open('a') as log:
        print(json.dumps(dict(type=kind, **fields)), file=log)
    if kind == 'paused':
        bridge.loop.call_soon(bridge.release, fields['flowID'], 'fixture')

def record_optional(kind, **fields):
    record(kind, **fields)
    return True

def stream_evidence(client, handler):
    endpoint = client.proxy_mode.address
    evidence = dict(pid=123, pid_version=7, remote_endpoint=("192.0.2.1", endpoint[1]) if {any_app!r} else endpoint,
                    process_name={EXECUTABLE!r} if not (root / 'other').exists() else '/Applications/Other.app',
                    granted_identity={APP!r}, team_id={TEAM!r})
    return SimpleNamespace(get_extra_info=evidence.get)

bridge.client_stream = stream_evidence
bridge.send = record
bridge.send_optional = record_optional

def client_connected(client):
    command = root / 'command'
    if command.exists():
        bridge.handle_command(command.read_bytes())
        command.unlink()
    replacement = root / 'policy'
    if replacement.exists():
        bridge.commit_policy(addon['Policy'].parse(json.loads(replacement.read_bytes())))
        replacement.unlink()
    context = bridge.connection_handler(client).layer.context
    context.server.address = client.proxy_mode.address
    if {any_app and use_tls!r} and client.proxy_mode.address[1] == {source.port!r}:
        # The source fixture speaks HTTP/1.1 while the client can negotiate H2 with Mitten.
        context.options = copy.copy(context.options)
        context.options.connection_strategy = 'lazy'
    bridge.client_connected(client)

client_disconnected = bridge.client_disconnected
requestheaders = bridge.requestheaders
request = bridge.request
responseheaders = bridge.responseheaders
response = bridge.response
error = bridge.error
server_connect = dialer.server_connect
server_connect_error = dialer.server_connect_error

def running():
    from mitten_simulation_transport import install_simulation_transport
    install_simulation_transport()
    bridge.loop = ctx.master.event_loop
    assert bridge.classifier.install()
    bridge.install_tls_policy()
    assert dialer.install()
    real_connect = dialer.original.open_connection
    async def delayed(host, port, **options):
        if port == {timeout_port}:
            await asyncio.sleep(addon['DIAL_LIMIT'] + 1)
        return await real_connect(host, port, **options)
    dialer.original = SimpleNamespace(open_connection=delayed)
    dialer.dial.__func__.__globals__['DIAL_LIMIT'] = 0.5
    (root / 'ready').touch()
""")
        engine_log = root / "engine.log"
        arguments = [
            engine, "--mode", proxy_mode, "--mode", greeting_mode,
            "--set", "keep_host_header=true", "--set", f"ssl_verify_upstream_trusted_ca={trust[1]}",
            "--set", "stream_large_bodies=64k", "--set", f"confdir={root/'conf'}", "-s", harness]
        proxy = spawn_engine(resources, arguments, engine_log)
        with log_tail(engine_log, "engine startup log"):
            wait_for((root / "ready").exists, proxy)

        def check_greeting():
            with socket.create_connection(("127.0.0.1", greeting_port), timeout=4) as conn:
                assert conn.makefile("rb").readline() == b"parcel-ready\r\n"

        transaction_ids = count(1)

        def publish(rules, *, policy_revision=1, error=None):
            ident = f"rules-{next(transaction_ids)}"
            (root / "command").write_text(json.dumps(dict(
                v=1, id=ident, type="setRules", policyRevision=policy_revision, rules=rules)))
            # This independent TCP connection delivers the command without dialing the source.
            check_greeting()
            answer = wait_for(lambda: next((row for row in logs() if row.get("id") == ident), None), proxy)
            assert answer["type"] == "answer" and answer["ok"] == (error is None) and answer.get("error") == error, answer

        def connect(*, opaque=False):
            plain = socket.create_connection(("127.0.0.1", proxy_port), timeout=5)
            if not use_tls:
                return plain
            context = ssl.create_default_context(cafile=trust[1] if opaque else root / "conf/mitmproxy-ca-cert.pem")
            if not opaque and not any_app:
                context.load_verify_locations(cafile=trust[1])
            return context.wrap_socket(plain, server_hostname="source.test")

        def send_headers(wire, path, marker, fields, opt_in=True, method="POST"):
            content = f"{method} {path} HTTP/1.1\r\nHost: {source_authority}\r\nX-Mitten-Test: {marker}\r\n"
            if opt_in:
                content += "X-Mitten-Allow-Mock: 1\r\n"
            wire.sendall(content.encode() + b"".join(f"{key}: {value}\r\n".encode() for key, value in fields) + b"\r\n")

        def receive(wire, *, allow_close_before_status=False):
            with http.client.HTTPResponse(wire) as response:
                if allow_close_before_status:
                    # Once any response byte arrives, require a complete 502.
                    try:
                        pending = response.fp.peek(1)
                    except ConnectionResetError:
                        pending = b""
                    if not pending:
                        return None, b"", {}
                response.begin()
                return response.status, response.read(), dict(response.getheaders())

        def exchange(path=target, body=b"parcel order\0", *, headers=(), marker="map-small", opt_in=True, chunked=False,
                     allow_close_before_status=False, method="POST", opaque=False):
            framing = ("Transfer-Encoding", "chunked") if chunked else ("Content-Length", str(len(body)))
            if chunked:
                body = (b"".join(f"{len(piece):x}\r\n".encode() + piece + b"\r\n"
                                 for piece in (body[:40000], body[40000:])) + b"0\r\n\r\n")
            with connect(opaque=opaque) as wire:
                send_headers(wire, path, marker, (framing, *headers), opt_in, method)
                wire.sendall(body)
                return receive(wire, allow_close_before_status=allow_close_before_status)

        def logs():
            # An append can be in progress while the test reads. Only complete NDJSON records count.
            return [json.loads(line) for line in (root / "events").read_bytes().split(b"\n")[:-1]]

        def recorded_exchange(marker, since):
            def find():
                rows = logs()[since:]
                request = next((row for row in rows if row["type"] == "request" and any(
                    key.lower() == "x-mitten-test" and value == marker
                    for key, value in row.get("request", {}).get("headers", []))), None)
                if request is None:
                    return None
                response = next((row for row in rows if row.get("flowID") == request["flowID"]
                                 and row["type"] == "response"), None)
                return (request, response) if response is not None else None

            return wait_for(find, proxy)

        def map_decision(outcome, rule_id=rule["id"], match="exactURL"):
            return dict(id=rule_id, scope="anyApp" if any_app else "development", match=match,
                        action="mapRemote", phase="request", outcome=outcome)

        def check_map_error(marker, destination_url, reason, outcome="failed"):
            events = logs()
            requests = [row for row in events if any(key.lower() == "x-mitten-test" and value == marker
                        for key, value in row.get("request", {}).get("headers", []))]
            assert len(requests) == 1, (marker, requests)
            errors = [row for row in events if row["type"] == "error" and row["flowID"] == requests[0]["flowID"]
                      and row.get("mappedOrigin") == destination_url and row.get("mappedPath") == override]
            assert any(row["url"] == url and reason in row["reason"].lower() for row in errors), (marker, errors)
            assert requests[0]["ruleDecision"] == map_decision("rejected" if outcome == "rejected" else "routed")
            assert all(row["ruleDecision"] == map_decision(outcome) for row in errors), errors

        def check_h2(*, reject=False, request_target=target, listener=None, mapped_target=None, marker=None):
            environment = dict(os.environ, MITTEN_MAP_PORT=str(proxy_port),
                               MITTEN_MAP_CA=str(root / "conf/mitmproxy-ca-cert.pem"),
                               MITTEN_MAP_AUTHORITY=source_authority, MITTEN_MAP_TARGET=request_target,
                               MITTEN_MAP_H2_REJECT=str(int(reject)), MITTEN_MAP_ANY_APP=str(int(any_app)),
                               MITTEN_MAP_H2_MARKER=marker or ("map-h2-same-socket" if reject else "map-h2-stream"))
            descriptors = ()
            if listener is not None:
                descriptors = (listener.fileno(),)
                environment.update(MITTEN_MAP_H2_SOCKET=str(listener.fileno()),
                                   MITTEN_MAP_H2_CERT=str(root / "destination"), MITTEN_MAP_H2_MAPPED_TARGET=mapped_target)
            probe = subprocess.run([engine, "-q", "--listen-host", "127.0.0.1", "--listen-port", "0",
                                    "--set", f"confdir={root/'probe-conf'}", "-s", ROOT / "Tests/map_remote_h2.py"],
                                   capture_output=True, text=True, timeout=15, env=environment, pass_fds=descriptors)
            assert probe.returncode == 0, (probe.stdout, probe.stderr)

        def check_h2_siblings(before, request_target, marker="map-h2-stream"):
            siblings = source.requests[before:]
            assert {dict(row["headers"])["x-mitten-test"]: row["target"] for row in siblings} == {
                f"{marker}-3": "/unmatched", f"{marker}-5": request_target,
            }

        def check_patterns(credentials, revision):
            scope = "any-app" if any_app else "development"
            marker_prefix = f"pattern-map-{scope}-{scheme}-{secrets.token_hex(6)}"
            wildcard = dict(origin_only, id="E5309EF0-CCF0-49EC-9B73-ABA827661972",
                            match={"kind": "pattern", "method": "POST", "scheme": scheme,
                                   "host": "*.test", "port": source.port, "path": "/v1/*"})
            # A literal path, any method and either scheme, with an explicit replacement path.
            fixed = dict(rule, id="B58FF402-1817-4A2C-ACBD-1F0C46C4E8EA",
                         match={"kind": "pattern", "host": "source.test", "port": source.port, "path": "/v1/a%2Fb"})
            exact = rewrite(origin=f"http://127.0.0.1:{cleartext.port}")
            origins = (source, destination, cleartext)

            def counts():
                return tuple(len(origin.requests) for origin in origins)

            def verify(label, origin, *, path=target, expected_target=None, winner=None, shape=None,
                       method="POST", body=b"parcel pattern\0", headers=(), chunked=False, opaque=False,
                       opt_in=not any_app):
                marker = f"{marker_prefix}-{label}"
                before_counts, before_events = counts(), len(logs())
                status, reply, response_headers = exchange(path, body, marker=marker, method=method, headers=headers,
                                                           opt_in=opt_in, chunked=chunked, opaque=opaque)
                assert (status, reply) == (200, origin.marker.encode()), marker
                assert counts() == tuple(n + (candidate is origin) for n, candidate in zip(before_counts, origins)), marker
                record = origin.requests[-1]
                assert record["target"] == (path if expected_target is None else expected_target), (marker, record)
                assert record["method"] == method and record["digest"] == hashlib.sha256(body).hexdigest(), (marker, record)
                fields = {key.lower(): value for key, value in record["headers"]}
                assert fields["x-mitten-test"] == marker
                if winner is not None:
                    assert fields["host"] == winner["action"]["mapRemote"].split("://")[1]
                    assert not {"authorization", "cookie", "proxy-authorization", "x-mitten-allow-mock", "forwarded",
                                "x-forwarded-for", "x-original-host", "referer", "x-remove-me"} & fields.keys(), record
                    assert not {"set-cookie", "strict-transport-security", "alt-svc", "clear-site-data"} & {
                        key.lower() for key in response_headers}, response_headers
                requests = [row for row in logs()[before_events:] if any(key.lower() == "x-mitten-test" and value == marker
                            for key, value in row.get("request", {}).get("headers", []))]
                if opaque:
                    assert not requests, (marker, requests)
                    print(f"  {marker}: opaque source receipt", flush=True)
                    return
                assert len(requests) == 1, (marker, requests)
                request = requests[0]
                flow = request["flowID"]
                response = wait_for(lambda: next((row for row in logs()[before_events:]
                    if row.get("flowID") == flow and row["type"] == "response"), None), proxy)
                for row in (request, response):
                    assert row["url"] == f"{scheme}://{source_authority}{path}", (marker, row)
                    assert row["method"] == method, (marker, row)
                    if winner is None:
                        assert not {"mappedOrigin", "mappedPath", "ruleDecision"} & row.keys(), (marker, row)
                    else:
                        assert row["mappedOrigin"] == winner["action"]["mapRemote"], (marker, row)
                        assert row.get("mappedPath") == winner["action"].get("destinationPath"), (marker, row)
                        assert row["ruleDecision"] == map_decision("routed", winner["id"], shape), (marker, row)
                if winner is not None:
                    timing = response["timing"]
                    assert timing["connection"] == "new" and timing["upstreamTLS"] is (origin.context is not None), response
                    assert ("tlsEstablished" in timing) is (origin.context is not None), response
                    assert response["upstream"]["remote"] == f"127.0.0.1:{origin.port}", response
                if headers:
                    assert ["Authorization", "Bearer test"] in request["request"]["headers"]
                print(f"  {marker}: {flow}, {origin.marker}" + (f", {winner['id']}" if winner else ""), flush=True)

            initial_counts = counts()
            publish([wildcard], policy_revision=revision)
            # Two mapped requests on a single client connection. Compare the actual origin peer and
            # its TLS SNI, so reuse evidence cannot accidentally refer to the original source socket.
            timing_markers = [f"{marker_prefix}-timing-{label}" for label in ("first", "reused")]
            events_before, receipts_before, sni_before = len(logs()), len(destination.requests), len(destination.sni)
            source_before = len(source.requests)
            with connect() as wire:
                for timing_marker in timing_markers:
                    send_headers(wire, target, timing_marker, [("Content-Length", "3")], opt_in=not any_app)
                    wire.sendall(b"one")
                    assert receive(wire)[:2] == (200, b"destination")
            first, second = destination.requests[receipts_before:]
            assert len(source.requests) == source_before and first["peer"] == second["peer"], (first, second)
            assert destination.sni[sni_before:] == ["localhost"], destination.sni[sni_before:]
            replies = []
            for timing_marker in timing_markers:
                _, reply = recorded_exchange(timing_marker, events_before)
                timing = reply["timing"]
                assert timing["upstreamTLS"] is True and reply["mappedOrigin"] == mapped_origin, reply
                assert reply["upstream"] == dict(local=f"{first['peer'][0]}:{first['peer'][1]}",
                                                   remote=f"127.0.0.1:{destination.port}"), reply
                replies.append(reply)
            first_timing, reused = (reply["timing"] for reply in replies)
            assert first_timing["connection"] == "new" and (
                replies[0]["started"] <= first_timing["connectStart"] <= first_timing["tcpEstablished"]
                <= first_timing["tlsEstablished"] <= first_timing["responseStart"]), replies[0]
            assert reused["connection"] == "reused" and set(reused).isdisjoint(
                {"connectStart", "tcpEstablished", "tlsEstablished"}), replies[1]
            print(f"PASS {timing_markers[1]} mapped TLS reused the same destination peer with its own SNI", flush=True)
            verify("raw-target", destination, headers=credentials, winner=wildcard, shape="wildcardPrefix")
            verify("empty-query", destination, path="/v1/next%2f//?", winner=wildcard,
                   shape="wildcardPrefix", body=bytes(range(256)) * 400, chunked=True)
            for label, path, method in (("path-miss", "/v10/a%2Fb" + query, "POST"),
                                        ("method-miss", target, "PUT")):
                verify(label, source, path=path, method=method)
            if not any_app:
                verify("no-opt-in", source, opt_in=False)
            wrong_scheme = "http" if use_tls else "https"
            publish([dict(wildcard, match=dict(wildcard["match"], scheme=wrong_scheme))], policy_revision=revision)
            verify("scheme-miss", source)
            publish([dict(wildcard, match=dict(wildcard["match"], host="other.test"))], policy_revision=revision)
            verify("host-miss", source)
            if any_app:
                publish([dict(wildcard, match=dict(wildcard["match"], port=destination.port))], policy_revision=revision)
                verify("port-miss", source)
            publish([dict(wildcard, enabled=False)], policy_revision=revision)
            verify("disabled", source)
            publish([fixed], policy_revision=revision)
            verify("fixed-path", destination, method="PUT", expected_target=override + query,
                   winner=fixed, shape="hostPath")
            verify("fixed-path-empty-query", destination, method="PUT", path="/v1/a%2Fb?", expected_target=override + "?",
                   winner=fixed, shape="hostPath")
            verify("literal-path-miss", source, path="/v1/a%2fb" + query)
            for order, rules in (("pattern-first", [wildcard, exact]), ("exact-first", [exact, wildcard])):
                publish(rules, policy_revision=revision)
                verify(order, cleartext, expected_target=override + query, winner=exact, shape="exactURL")
                verify(f"{order}-query-miss", destination, path=target + "&more=%2f", winner=wildcard,
                       shape="wildcardPrefix")

            publish([wildcard], policy_revision=revision)
            # Invalid replacements must leave the prior rule active, even when the replacement
            # would only overlap the source on a different path or with another method.
            overlapping = {"mapRemote": f"{scheme}://{source_authority}"}
            invalid = [("wildcard-overlap", dict(wildcard, action=overlapping,
                                                match=dict(wildcard["match"], method="PUT", path="/unmatched"))),
                       ("literal-overlap", dict(fixed, action=overlapping))]
            if any_app:
                default_source = {"kind": "pattern", "host": "*.test", "path": "/unmatched"}
                invalid.append(("default-port-overlap", dict(wildcard, match=default_source,
                                                             action={"mapRemote": "https://source.test"})))
            else:
                no_port = {key: value for key, value in wildcard["match"].items() if key != "port"}
                invalid.append(("missing-development-port", dict(wildcard, match=no_port)))
                invalid.append(("wrong-development-port",
                                dict(wildcard, match=dict(wildcard["match"], port=destination.port))))
            for label, replacement in invalid:
                publish([replacement], policy_revision=revision, error="invalidRules")
                verify(label, destination, winner=wildcard, shape="wildcardPrefix")

            if use_tls:
                before_counts, before_events = counts(), len(logs())
                h2_marker = f"{marker_prefix}-h2"
                check_h2(marker=h2_marker)
                assert counts() == (before_counts[0] + 2, before_counts[1] + 1, before_counts[2])
                check_h2_siblings(before_counts[0], target, h2_marker)
                record = destination.requests[-1]
                assert record["target"] == target and record["method"] == "POST" and record["digest"] == hashlib.sha256(
                    b"x" * 100000).hexdigest(), record
                assert dict(record["headers"])["x-mitten-test"] == f"{h2_marker}-1", record
                for stream in (1, 3, 5):
                    request, response = recorded_exchange(f"{h2_marker}-{stream}", before_events)
                    flow = request["flowID"]
                    timing = response["timing"]
                    assert timing.get("connection") != "new" and set(timing).isdisjoint(
                        {"connectStart", "tcpEstablished", "tlsEstablished"}), response
                    if stream == 1:
                        assert "connection" not in timing and "upstreamTLS" not in timing, response
                        assert response["upstream"]["remote"] == f"127.0.0.1:{destination.port}", response
                        assert destination.sni[-1] == "localhost", destination.sni
                    for row in (request, response):
                        if stream == 1:
                            assert row["mappedOrigin"] == mapped_origin and "mappedPath" not in row, row
                            assert row["ruleDecision"] == map_decision("routed", wildcard["id"], "wildcardPrefix"), row
                        else:
                            assert not {"mappedOrigin", "mappedPath", "ruleDecision"} & row.keys(), row
                    print(f"  {h2_marker}-{stream}: {flow}, " + (
                        f"destination, {wildcard['id']}" if stream == 1 else "source"), flush=True)
                if any_app:
                    # The wildcard match must not grant HTTPS inspection to every matching name.
                    # With source.test's exact approval withdrawn, the trusted origin receives TLS itself.
                    (root / "policy").write_text(json.dumps(dict(policy, revision=revision + 1, httpsDomains=["other.test"])))
                    check_greeting()
                    verify("approval-revoked", source, opaque=True)
            print(f"PASS Pattern Map Remote {scope} {scheme.upper()} marker={marker_prefix}: "
                  f"source, destination and alternate request counts {initial_counts} -> {counts()}", flush=True)

        with log_tail(engine_log, "engine log", size=None):
            publish([rule])
            credentials = [("Authorization", "Bearer test"), ("Cookie", "source=1"), ("Cookie", "source=2"),
                           ("Proxy-Authorization", "Basic eA=="), ("Forwarded", "host=source.test"),
                           ("X-Forwarded-For", "192.0.2.1"), ("X-Original-Host", "source.test"),
                           ("Connection", "Keep-Alive, X-Remove-Me"), ("X-Remove-Me", "test"),
                           ("Referer", "https://source.test/private"), ("Origin", "https://source.test")]
            marker = f"any-app-map-{scheme}-{secrets.token_hex(6)}" if any_app else "map-small"
            status, content, response_headers = exchange(headers=credentials, opt_in=not any_app, marker=marker)
            assert (status, content) == (200, b"destination"), (status, content)
            assert not {"Set-Cookie", "Alt-Svc", "Strict-Transport-Security", "Clear-Site-Data"} & response_headers.keys()
            assert not source.requests
            if not any_app:
                assert source.connections == 0
            assert destination.sni == ["localhost"]
            record = destination.requests[0]
            assert record["target"] == override + query and record["method"] == "POST"
            assert record["digest"] == hashlib.sha256(b"parcel order\0").hexdigest()
            assert dict(record["headers"]) == {
                "Host": f"localhost:{destination.port}", "X-Mitten-Test": marker,
                "Content-Length": "13", "Origin": "https://source.test",
            }, record
            events = logs()
            rows = [event for event in events if event.get("url") == url]
            assert {row["type"] for row in rows} == {"request", "response"}, rows
            assert all(row["mappedOrigin"] == mapped_origin for row in rows)
            assert all(row["mappedPath"] == override for row in rows)
            flow = next(row["flowID"] for row in rows if row["type"] == "response")
            exchange_rows = [row for row in events if row.get("flowID") == flow]
            assert [row["type"] for row in exchange_rows] == ["request", "request", "response"]
            assert all(row["ruleDecision"] == map_decision("routed") for row in exchange_rows), exchange_rows
            original = next(row["request"]["headers"] for row in rows if row["type"] == "request")
            assert ["Authorization", "Bearer test"] in original and ["Host", source_authority] in original

            if any_app:
                assert any(row.get("anyAppMapRemoteEligible") for row in rows)
                assert not any(row.get("anyAppResponseBreakpointEligible") for row in rows), rows
                large = bytes(range(256)) * 400
                for chunked in (False, True):
                    assert exchange(body=large, opt_in=False, chunked=chunked, marker=marker)[:2] == (200, b"destination")
                    assert destination.requests[-1]["digest"] == hashlib.sha256(large).hexdigest()
                    assert destination.requests[-1]["target"] == override + query
                assert not source.requests and len(destination.requests) == 3
                assert exchange(path=target.replace("%2f", "%2F"), opt_in=False, marker=marker)[:2] == (200, b"source")
                competing = dict(rule, id="mock", action={"mock": {"status": 201, "headers": [], "body": "mock"}})
                publish([competing, rule])
                assert exchange(opt_in=False, marker=marker)[:2] == (201, b"mock")
                publish([rule, competing])
                assert exchange(opt_in=False, marker=marker)[:2] == (200, b"destination")
                assert len(source.requests) == 1 and len(destination.requests) == 4
                if use_tls:
                    with socket.create_server(("127.0.0.1", 0)) as listener:
                        upstream = f"https://localhost:{listener.getsockname()[1]}"
                        publish([rewrite(origin=upstream)])
                        check_h2(listener=listener, mapped_target=override + query)
                    check_h2_siblings(1, target)
                    publish([same_socket_rule])
                    check_h2(reject=True)
                    check_map_error("map-h2-same-socket-1", same_socket_origin, "shares the source socket address", "rejected")
                    receipts = len(source.requests)
                    publish([rewrite(origin=f"https://localhost:{wrong.port}")])
                    assert exchange(opt_in=False, marker=marker)[0] == 502 and not wrong.requests
                    assert len(source.requests) == receipts
                    publish([rule])
                    (root / "policy").write_text(json.dumps(dict(policy, revision=2, httpsDomains=[])))
                    check_greeting()
                    assert exchange(opt_in=False, marker=marker, opaque=True)[:2] == (200, b"source")
                    assert len(source.requests) == receipts + 1
                else:
                    publish([dict(rule, enabled=False)])
                    assert exchange(opt_in=False, marker=marker)[:2] == (200, b"source")
                    assert len(source.requests) == 2
                assert len(destination.requests) == 4
                if not use_tls:
                    selected = dict(rule, id="executable-map", scope="appPath", executablePath=EXECUTABLE)
                    publish([selected])
                    assert exchange(opt_in=False, marker=marker)[:2] == (200, b"destination")
                    (root / "other").touch()
                    assert exchange(opt_in=False, marker=marker)[:2] == (200, b"source")
                    (root / "other").unlink()
                    assert len(source.requests) == 3 and len(destination.requests) == 5
                if not use_tls:
                    development = capture_policy(
                        apps=[{"app": APP, "binding": TEAM, "roots": ["/Applications/Parcel.app"],
                               "developmentCode": {"path": EXECUTABLE, "cdHash": CDHASH}}],
                        revision=2, development=True, httpsApps=[APP])
                    (root / "policy").write_text(json.dumps(development))
                    check_greeting()
                    scoped = {key: value for key, value in competing.items() if key != "scope"}
                    scoped["app"] = APP
                    selected["action"] = {"mapRemote": f"http://127.0.0.1:{cleartext.port}"}
                    publish([rule, selected, scoped], policy_revision=2)
                    assert exchange(marker=marker)[:2] == (201, b"mock")
                    assert exchange(marker=marker, body=large)[:2] == (200, b"cleartext")
                    (root / "other").touch()
                    assert exchange(marker=marker, body=large)[:2] == (200, b"destination")
                    (root / "other").unlink()
                    assert len(source.requests) == 3 and len(destination.requests) == 6
                    assert len(cleartext.requests) == 1
                (root / "policy").write_text(json.dumps(dict(policy, revision=3)))
                check_greeting()
                check_patterns(credentials, revision=3)
                assert_clean_log(engine_log, proxy)
                print(f"PASS Any App Map Remote {scheme.upper()} marker={marker}: exact match, credential stripping, "
                      "streamed upload, precedence and passthrough")
                return

            large = bytes(range(256)) * 400
            publish([origin_only])
            assert exchange(body=large, marker="map-fixed")[:2] == (200, b"destination")
            assert destination.requests[-1]["target"] == target
            assert destination.requests[-1]["digest"] == hashlib.sha256(large).hexdigest()
            origin_only_event = next(row for row in logs() if ["X-Mitten-Test", "map-fixed"] in row.get("request", {}).get("headers", []))
            assert "mappedPath" not in origin_only_event
            publish([rewrite("/")])
            assert exchange(marker="map-root")[:2] == (200, b"destination")
            assert destination.requests[-1]["target"] == "/" + query
            for suffix in ("", "?"):
                original = "/v1/a%2Fb" + suffix
                publish([rewrite(match={**rule["match"], "url": f"{scheme}://{source_authority}{original}"})])
                assert exchange(path=original, marker=f"map-query-length-{len(suffix)}", body=large,
                                chunked=True)[:2] == (200, b"destination")
                assert destination.requests[-1]["target"] == override + suffix
                assert destination.requests[-1]["digest"] == hashlib.sha256(large).hexdigest()
            assert source.connections == 0
            publish([rule])
            if use_tls:
                before_h2 = len(source.requests)
                check_h2()
                mapped = destination.requests[-1]
                assert mapped["digest"] == hashlib.sha256(b"x" * 100000).hexdigest()
                assert mapped["target"] == override + query
                assert dict(mapped["headers"])["x-mitten-test"] == "map-h2-stream-1"
                check_h2_siblings(before_h2, target)
                for request_target, mapped_target in ((target, override + query), ("/v1/a%2Fb?", override + "?")):
                    before_h2 = len(source.requests)
                    before_events = len(logs())
                    with socket.create_server(("127.0.0.1", 0)) as listener:
                        h2_origin = f"https://localhost:{listener.getsockname()[1]}"
                        h2_url = f"{scheme}://{source_authority}{request_target}"
                        publish([rewrite(origin=h2_origin, match={**rule["match"], "url": h2_url})])
                        check_h2(listener=listener, request_target=request_target, mapped_target=mapped_target)
                    check_h2_siblings(before_h2, request_target)
                    requests = {}
                    for row in logs()[before_events:]:
                        for key, value in row.get("request", {}).get("headers", []):
                            if key.lower() == "x-mitten-test":
                                requests[value] = row
                    assert requests["map-h2-stream-1"]["mappedOrigin"] == h2_origin
                    assert requests["map-h2-stream-1"]["mappedPath"] == override
                    assert requests["map-h2-stream-1"]["url"] == h2_url
                    assert all("mappedPath" not in requests[f"map-h2-stream-{stream}"] for stream in (3, 5))
                before_h2 = len(source.requests)
                publish([same_socket_rule])
                check_h2(reject=True)
                siblings = source.requests[before_h2:]
                markers = [value for record in siblings for key, value in record["headers"] if key.lower() == "x-mitten-test"]
                assert len(siblings) == 2 and sorted(markers) == ["map-h2-same-socket-3", "map-h2-same-socket-5"], markers
                check_map_error("map-h2-same-socket-1", same_socket_origin, "shares the source socket address", "rejected")
                publish([rule])

            def admit_before_body(wire, marker, size=3):
                send_headers(wire, target, marker, [("Content-Length", str(size))])
                wait_for(lambda: any(["X-Mitten-Test", marker] in row.get("request", {}).get("headers", [])
                                     for row in logs()), proxy)

            check_greeting()
            assert exchange(path="/unmatched")[:2] == (200, b"source")
            assert exchange(path=target.replace("%2f", "%2F"), marker="map-query-escape-miss")[:2] == (200, b"source")
            assert exchange(path=target.replace("first&item=last", "last&item=first"),
                            marker="map-query-order-miss")[:2] == (200, b"source")
            assert exchange(method="PUT", marker="map-method-miss")[:2] == (200, b"source")
            assert exchange(opt_in=False)[:2] == (200, b"source")
            assert exchange(headers=[("X-Mitten-Allow-Mock", "1")])[:2] == (200, b"source")
            (root / "other").touch()
            assert exchange()[:2] == (200, b"source")
            (root / "other").unlink()

            pattern_mock = dict(rule, id="pattern", match={"kind": "pattern", "host": "source.test",
                                "port": source.port, "path": "/v1/*"}, action={"mock": {"status": 201, "headers": [], "body": "mock"}})
            exact_mock = dict(pattern_mock, id="exact", match=rule["match"])
            breakpoint = dict(rule, id="breakpoint", action={"break": ["request"]})
            for rules, expected in (
                    ([pattern_mock, rule], (200, b"destination")), ([rule, pattern_mock], (200, b"destination")),
                    ([exact_mock, rule], (201, b"mock")), ([rule, exact_mock], (200, b"destination")),
                    ([breakpoint, rule], (200, b"source")), ([rule, breakpoint], (200, b"destination"))):
                publish(rules)
                assert exchange()[:2] == expected, rules
            assert sum(row["type"] == "paused" for row in logs()) == 1

            alternate = rewrite("/second", id="map-second")
            for first, second, expected in ((rule, alternate, override), (alternate, rule, "/second")):
                publish([first, second])
                assert exchange(marker="map-exact-order")[:2] == (200, b"destination")
                assert destination.requests[-1]["target"] == expected + query

            edited_mock = dict(exact_mock, action={"mock": {"status": 202, "headers": [], "body": "edited"}})
            for label, replacement in (("disable", [dict(exact_mock, enabled=False), rule]),
                                       ("remove", [rule]), ("edit", [edited_mock, rule])):
                publish([exact_mock, rule])
                with connect() as wire:
                    admit_before_body(wire, f"mock-retired-{label}")
                    publish(replacement)
                    check_greeting()
                    wire.sendall(b"old")
                    assert receive(wire)[:2] == (200, b"source"), label
                expected = (202, b"edited") if label == "edit" else (200, b"destination")
                assert exchange()[:2] == expected

            publish([breakpoint, rule])
            with connect() as wire:
                admit_before_body(wire, "breakpoint-retired-edit")
                publish([dict(breakpoint, action={"break": ["response"]}), rule])
                check_greeting()
                wire.sendall(b"old")
                assert receive(wire)[:2] == (200, b"source")
            assert sum(row["type"] == "paused" for row in logs()) == 1
            assert exchange()[:2] == (200, b"source")
            assert [row["phase"] for row in logs() if row["type"] == "paused"] == ["request", "response"]

            both = dict(breakpoint, action={"break": ["request", "response"]})
            for label, first, chunked, expected, phases in (
                    ("fixed-mock", exact_mock, False, destination, []),
                    ("fixed-request", breakpoint, False, destination, []),
                    ("late-mock", exact_mock, True, source, []),
                    ("late-request", breakpoint, True, source, []),
                    ("fixed-response", both, False, source, ["response"]),
                    ("late-response", both, True, source, ["response"])):
                publish([first, rule])
                before_events = len(logs())
                source_count, destination_count = len(source.requests), len(destination.requests)
                marker = f"map-stream-{label}"
                assert exchange(body=large, chunked=chunked, marker=marker)[:2] == (200, expected.marker.encode())
                assert len(source.requests) == source_count + (expected is source)
                assert len(destination.requests) == destination_count + (expected is destination)
                record = expected.requests[-1]
                assert dict(record["headers"])["X-Mitten-Test"] == marker
                assert record["digest"] == hashlib.sha256(large).hexdigest()
                assert record["target"] == (override + query if expected is destination else target)
                events = logs()[before_events:]
                flow = next(row["flowID"] for row in events if ["X-Mitten-Test", marker]
                            in row.get("request", {}).get("headers", []))
                assert any(row.get("flowID") == flow and row.get("requestStreamed") for row in events)
                assert [(row["flowID"], row["phase"]) for row in events if row["type"] == "paused"] == [
                    (flow, phase) for phase in phases]
            print(f"PASS {scheme} scoped stream precedence: fixed and length-unknown uploads, "
                  "exact source/destination counts and buffered response holds")

            publish([rule])
            assert exchange()[:2] == (200, b"destination")
            publish([rewrite("//invalid")], error="invalidRules")
            assert exchange()[:2] == (200, b"destination")
            assert destination.requests[-1]["target"] == override + query

            publish([{**rule, "action": {"mapRemote": f"http://127.0.0.1:{cleartext.port}"}}])
            assert exchange()[:2] == (200, b"cleartext")
            publish([{**rule, "action": {"mapRemote": f"https://127.0.0.1:{destination.port}"}}])
            assert exchange()[:2] == (200, b"destination") and destination.sni[-1] is None

            before = source.connections
            before_receipts = len(source.requests)
            for marker, destination_url, reason in (
                    ("map-refused-port", f"http://127.0.0.1:{refused_port}", "connect call failed"),
                    ("map-dial-timeout", f"http://127.0.0.1:{timeout_port}", "timed out"),
                    ("map-same-socket", same_socket_origin, "shares the source socket address"),
                    ("map-truncated-response", f"http://127.0.0.1:{partial.port}", "closed")):
                publish([rewrite(origin=destination_url)])
                same_socket = marker == "map-same-socket"
                try:
                    status, _, _ = exchange(marker=marker, allow_close_before_status=same_socket)
                except socket.timeout as error:
                    raise AssertionError(f"{scheme} {marker}: no terminal client result for {destination_url}") from error
                except (http.client.RemoteDisconnected, http.client.IncompleteRead, ConnectionResetError):
                    assert marker == "map-truncated-response", marker
                else:
                    assert status == 502 or (same_socket and status is None), (marker, status)
                check_map_error(marker, destination_url, reason, "rejected" if same_socket else "failed")
                assert source.connections == before and len(source.requests) == before_receipts, marker
            for invalid in (wrong, unknown):
                failed_origin = f"https://localhost:{invalid.port}"
                publish([rewrite(origin=failed_origin)])
                marker = f"map-{invalid.marker}"
                status, _, _ = exchange(marker=marker)
                assert status == 502 and source.connections == before and not invalid.requests
                check_map_error(marker, failed_origin, "certificate")
            if use_tls:
                # The alias resolves to the same socket, but the source leaf
                # only covers source.test. The client must get a hostname error.
                alias = f"https://localhost:{source.port}"
                publish([{**rule, "action": {"mapRemote": alias}}])
                assert exchange()[0] == 502 and source.sni[-1] == "localhost"
                assert source.connections == before + 1
                assert any(row.get("mappedOrigin") == alias and "certificate" in row["reason"].lower()
                           for row in logs() if row["type"] == "error")
            publish([rule])
            edited = rewrite("/edited%2f//", id="0DEFF370-5525-4FB7-BE29-9F4298DE7679")
            before_edit_events = len(logs())
            with connect() as wire:
                admit_before_body(wire, "map-before-edit", size=len(large))
                wire.sendall(large[:32768])
                publish([edited])
                wire.sendall(large[32768:])
                assert receive(wire)[:2] == (200, b"destination")
                assert destination.requests[-1]["target"] == override + query
                assert destination.requests[-1]["digest"] == hashlib.sha256(large).hexdigest()
                send_headers(wire, target, "map-after-edit", [("Content-Length", "3")])
                wire.sendall(b"two")
                assert receive(wire)[:2] == (200, b"destination")
                assert destination.requests[-1]["target"] == "/edited%2f//" + query
            edit_events = logs()[before_edit_events:]
            for marker, winner in (("map-before-edit", rule), ("map-after-edit", edited)):
                flow = next(row["flowID"] for row in edit_events if ["X-Mitten-Test", marker]
                            in row.get("request", {}).get("headers", []))
                reply = next(row for row in edit_events if row.get("flowID") == flow and row["type"] == "response")
                assert reply["ruleDecision"] == map_decision("routed", winner["id"]), reply
            for label, replacement in (("disable", [dict(edited, enabled=False)]), ("remove", [])):
                publish([edited])
                with connect() as wire:
                    admit_before_body(wire, f"map-before-{label}", size=len(large))
                    wire.sendall(large[:32768])
                    publish(replacement)
                    wire.sendall(large[32768:])
                    assert receive(wire)[:2] == (200, b"destination")
                    assert destination.requests[-1]["target"] == "/edited%2f//" + query
                    send_headers(wire, target, f"map-after-{label}", [("Content-Length", "3")])
                    wire.sendall(b"two")
                    assert receive(wire)[:2] == (200, b"source")
            publish([rule])
            source_count, destination_count = len(source.requests), len(destination.requests)
            before_events = len(logs())
            assert exchange(marker="map-origin-502")[:2] == (502, b"destination")
            assert (len(source.requests), len(destination.requests)) == (source_count, destination_count + 1)
            reply = next(row for row in logs()[before_events:] if row["type"] == "response")
            assert reply["ruleDecision"] == map_decision("routed")
            check_patterns(credentials, revision=1)
            publish([rule])
            before_pause = len(logs())
            (root / "policy").write_text(json.dumps(dict(policy, revision=2, paused=True)))
            assert exchange()[:2] == (200, b"destination")
            paused_origin = source.connections, len(source.requests)
            publish([same_socket_rule], policy_revision=2)
            status, _, _ = exchange(marker="map-paused-same-socket", allow_close_before_status=True)
            assert status in (502, None), status
            assert (source.connections, len(source.requests)) == paused_origin, "map-paused-same-socket"
            paused_events = [row for row in logs()[before_pause:] if row["type"] in ("request", "response", "error")]
            assert not paused_events, paused_events
            publish([rule], policy_revision=2)
            (root / "policy").write_text(json.dumps(dict(policy, revision=3, localhostPorts={})))
            assert exchange()[:2] == (200, b"source")
            assert not (root / "policy").exists()
            (root / "policy").write_text(json.dumps(policy))
            assert exchange()[:2] == (200, b"source")
            source.shutdown()
            source.server_close()
            publish([rule])
            assert exchange()[:2] == (200, b"destination")
            if not use_tls:
                with socket.create_server(("127.0.0.1", source.port)) as same_port:
                    same_port.settimeout(.25)
                    with connect():
                        try:
                            conn, _ = same_port.accept()
                        except socket.timeout:
                            pass  # The enabled rule arms this dedicated HTTP port before client bytes.
                        else:
                            conn.close()
                            raise AssertionError("The armed source port opened a server-first connection")
                        publish([])
                        check_greeting()
                    same_port.settimeout(4)
                    with connect() as waiting, same_port.accept()[0] as origin:
                        origin.sendall(b"parcel-ready\r\n")
                        assert waiting.makefile("rb").readline() == b"parcel-ready\r\n"
        assert_clean_log(engine_log, proxy)
        print(f"Map Remote pinned wire checks passed for {scheme.upper()} source traffic.")


if __name__ == "__main__":
    for tls in (False, True):
        run(sys.argv[1], tls)
        run(sys.argv[1], tls, any_app=True)
