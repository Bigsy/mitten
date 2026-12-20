"""Verify automatic rewrites at the real HTTP client, origin, event and spool boundaries."""
import argparse
from collections import Counter
from contextlib import ExitStack
import gzip
import http.server
import json
import secrets
from urllib.parse import parse_qs
import uuid

from h2_client import H2
from origin_helpers import (DEFAULT_LIMITS, ENGINE_HOOKS, assert_clean_log, fixture_root, http_client,
                            lease_port, log_tail, policy, self_signed, serve, server_context, spawn_engine, wait_for)
from spool_reader import SpoolReader


EXECUTABLE = "/Applications/Parcel.app/Contents/MacOS/Parcel"
ORIGIN_BODY = b'{"features" : {"flag": false}, "number": 9007199254740993}\n'
LONG_BODY = b' ' * (70 * 1024) + ORIGIN_BODY
COMPRESSED = gzip.compress(ORIGIN_BODY, mtime=0)


def rule(path, port, kind, name, value="", *, phase="request", executable=None, remove=False, url=None):
    match = ({"kind": "pattern", "host": "127.0.0.1", "port": port, "path": path} if url is None
             else {"kind": "exact", "method": "POST", "url": url})
    fields = dict(id=str(uuid.uuid4()), enabled=True, scope="anyApp", match=match,
                  action={"rewrite": dict(phase=phase, kind=kind, name=name, value=value, remove=remove)})
    if executable:
        fields.update(scope="appPath", executablePath=executable)
    return fields


def write_harness(root, rules, spool_key):
    harness = root / "hooks.py"
    initial_policy = policy(domains=["127.0.0.1"])
    install = dict(v=1, id="install", type="setRules", policyRevision=1, rules=rules)
    revoke = dict(install, id="revoke", rules=[])
    harness.write_text(
        "import json, runpy\nfrom pathlib import Path\nfrom types import SimpleNamespace\n" + ENGINE_HOOKS +
        f"root = Path({str(root)!r})\n"
        "addon, bridge = engine_hooks['make_bridge']()\n"
        f"policy = {initial_policy!r}\n"
        "bridge.policy = addon['Policy'].parse(policy)\n"
        "bridge.admit_command = lambda: True\n"
        "def stream_evidence(client, handler):\n"
        f"    evidence = dict(pid=123, pid_version=1, process_name={EXECUTABLE!r}, "
        "remote_endpoint=('192.0.2.1', client.proxy_mode.address[1]))\n"
        "    return SimpleNamespace(get_extra_info=evidence.get)\n"
        "bridge.client_stream = stream_evidence\n"
        "def client_connected(client):\n"
        "    handler = bridge.connection_handler(client)\n"
        "    handler.layer.context.server.address = client.proxy_mode.address\n"
        "    bridge.client_connected(client)\n"
        "def record(kind, **fields):\n"
        "    with (root / 'events').open('a') as log: print(json.dumps(dict(type=kind, **fields)), file=log)\n"
        "bridge.send = record\n"
        "globals().update(engine_hooks['hooks'](bridge, 'client_disconnected', 'request', 'requestheaders',\n"
        "                                       'responseheaders', 'error', 'done'))\n"
        "def requestheaders(flow):\n"
        "    if flow.request.path.startswith('/paused?'):\n"
        "        bridge.policy = addon['Policy'].parse(dict(policy, paused=True))\n"
        "        try: bridge.requestheaders(flow)\n"
        "        finally: bridge.policy = addon['Policy'].parse(policy)\n"
        "    else: bridge.requestheaders(flow)\n"
        "def response(flow):\n"
        "    if flow.request.path.startswith('/revoked?'):\n"
        f"        bridge.handle_command(json.dumps({revoke!r}).encode())\n"
        "    bridge.response(flow)\n"
        "def running():\n"
        "    from mitmproxy import ctx\n"
        "    from mitten_simulation_transport import install_simulation_transport\n"
        "    install_simulation_transport()\n"
        "    bridge.loop = ctx.master.event_loop\n"
        "    bridge.install_tls_policy()\n"
        "    bridge.classifier.modes = ('reverse',)\n"
        "    assert bridge.classifier.install()\n"
        "    (root / 'spool').mkdir(mode=0o700)\n"
        f"    bridge.open_spool(str(root / 'spool'), {DEFAULT_LIMITS!r}, bytes.fromhex({spool_key.hex()!r}))\n"
        "    assert bridge.spool is not None\n"
        f"    bridge.handle_command(json.dumps({install!r}).encode())\n"
        "    (root / 'ready').touch()\n")
    return harness


def run(engine):
    with ExitStack() as resources:
        root = fixture_root(resources, "mitten-rewrites-")
        key = secrets.token_bytes(32)
        token = secrets.token_hex(6)
        received = {}
        receipts = []

        class Origin(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def do_POST(self):
                path, _, query = self.path.partition("?")
                raw = self.rfile.read(int(self.headers["Content-Length"]))
                receipts.append((path, tuple(parse_qs(query).get("marker", ()))))
                received[path] = (self.path, self.headers.get_all("X-Flag"), raw)
                response = COMPRESSED if path == "/compressed" else LONG_BODY if path == "/stream-response" else ORIGIN_BODY
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(response)))
                self.send_header("X-Unrelated", "left")
                self.send_header("X-Unrelated", "right")
                self.send_header("X-Flag", "old")
                if path == "/compressed":
                    self.send_header("Content-Encoding", "gzip")
                if path == "/validator":
                    self.send_header("ETag", '"original"')
                self.end_headers()
                self.wfile.write(response)

            def log_message(self, *_):
                pass

        origin = serve(resources, http.server.ThreadingHTTPServer(("127.0.0.1", 0), Origin))
        cert, private_key = self_signed(root, "rewrite-origin", "IP:127.0.0.1", "127.0.0.1")
        tls_origin = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Origin)
        tls_origin.socket = server_context(cert, private_key).wrap_socket(tls_origin.socket, server_side=True)
        serve(resources, tls_origin)
        port, h2_port = lease_port(resources), lease_port(resources)
        original_query = f"/request-query?marker={token}&keep=%2f+%3B&&f%6cag=old&empty="
        original_url = f"http://127.0.0.1:{port}{original_query}"
        rules = [
            rule("/request-header", port, "header", "X-Flag", "fallback"),
            rule("/request-header", port, "header", "X-Flag", "winner", executable=EXECUTABLE),
            rule("/request-query", port, "query", "flag", "é /", url=original_url),
            rule("/request-query", port, "header", "X-Flag", "different phase", phase="response"),
            rule("/request-json", port, "json", "/features/flag", '{"n": 1e-400}'),
            rule("/stream-request", port, "header", "X-Flag", "cannot apply"),
            rule("/stream-precedence", port, "header", "X-Flag", "cannot apply", executable=EXECUTABLE),
            rule("/stream-precedence", port, "status", "", "503", phase="response"),
            rule("/paused", port, "header", "X-Flag", "cannot apply"),
            rule("/response-header", port, "header", "X-Flag", phase="response", remove=True),
            rule("/response-status", port, "status", "", "503", phase="response"),
            rule("/duplicate-query", port, "query", "flag", "cannot apply"),
            rule("/h2", h2_port, "json", "/features/flag", "true", phase="response"),
            *[rule(path, port, "json", "/features/flag", "true", phase="response")
              for path in ("/response-json", "/stream-response", "/compressed", "/validator", "/revoked")],
        ]
        harness = write_harness(root, rules, key)
        log = root / "engine.log"
        engine_process = spawn_engine(resources, [engine,
            "--mode", f"reverse:http://127.0.0.1:{origin.server_address[1]}@127.0.0.1:{port}",
            "--mode", f"reverse:https://127.0.0.1:{tls_origin.server_address[1]}@127.0.0.1:{h2_port}",
            # Negotiate HTTP/2 with the client before dialing the HTTP/1.1 TLS origin.
            "--set", "connection_strategy=lazy", "--set", f"ssl_verify_upstream_trusted_ca={cert}",
            "--set", "keep_host_header=true", "--set", "stream_large_bodies=64k",
            "--set", f"confdir={root / 'conf'}", "-s", harness], log)
        resources.enter_context(log_tail(log, "rewrite engine log"))
        wait_for((root / "ready").exists, engine_process)
        reader = resources.enter_context(SpoolReader(engine))

        def events():
            # A single append can still be in progress while the test reads.
            text = (root / "events").read_text()
            return [json.loads(line) for line in text.split("\n")[:-1]]

        assert any(item == {"type": "answer", "id": "install", "ok": True} for item in events()), events()

        def exchange(path, raw=ORIGIN_BODY):
            client = http_client(port)
            target = path if "?" in path else f"{path}?marker={token}"
            try:
                client.request("POST", target, raw, {"Content-Type": "application/json", "X-Flag": "old"})
                response = client.getresponse()
                return response.status, response.getheaders(), response.read()
            finally:
                client.close()

        def evidence(path, phase, *, outcome="rewritten", **fields):
            def find():
                results = [item for item in events() if item["type"] == phase and "rewriteEvidence" in item
                           and f"{path}?" in item["url"]]
                return results or None

            [event] = wait_for(find, engine_process)
            proof = event["rewriteEvidence"]
            assert proof == dict(phase=phase, **fields), event
            assert event["ruleDecision"]["action"] == "rewrite" and event["ruleDecision"]["outcome"] == outcome, event
            return event

        def stored(event, side, expected):
            def find():
                return next((item for entry in events() if entry["type"] == "stored" for item in entry["bodies"]
                             if item["flowID"] == event["flowID"] and item["side"] == side), None)

            record = wait_for(find, engine_process)
            assert record["complete"] and record["bytes"] == len(expected), record
            assert reader.read(root / "spool" / f"{event['flowID']}.{side}", key) == expected

        assert exchange("/request-header")[0] == 200
        assert received["/request-header"][1] == ["winner"]
        event = evidence("/request-header", "request", kind="header", name="X-Flag", before="old", after="winner")
        assert event["ruleDecision"]["scope"] == "executable"
        assert ["X-Flag", "winner"] in event["request"]["headers"], event

        assert exchange(original_query)[0] == 200
        edited_query = original_query.replace("f%6cag=old", "f%6cag=%C3%A9%20%2F")
        assert received["/request-query"][0] == edited_query
        event = evidence("/request-query", "request", kind="query", name="flag", before="=old", after="=%C3%A9%20%2F")
        assert event["url"] == f"http://127.0.0.1:{port}{edited_query}", event
        [response] = [item for item in events() if item["type"] == "response" and item["flowID"] == event["flowID"]]
        assert response["url"] == event["url"] and "rewriteEvidence" not in response and "ruleDecision" not in response

        assert exchange("/request-json")[0] == 200
        changed = ORIGIN_BODY.replace(b"false", b'{"n": 1e-400}')
        assert received["/request-json"][2] == changed
        event = evidence("/request-json", "request", kind="json", name="/features/flag", before="false", after='{"n": 1e-400}')
        assert event["request"]["body"]["text"].encode() == changed
        stored(event, "request", changed)

        assert exchange("/stream-request", LONG_BODY)[0] == 200
        assert received["/stream-request"][1:] == (["old"], LONG_BODY)
        event = evidence("/stream-request", "request", outcome="skipped", kind="header", name="X-Flag", reason="streamed")
        assert event["requestStreamed"]
        assert exchange("/stream-precedence", LONG_BODY)[0] == 503
        assert received["/stream-precedence"][1:] == (["old"], LONG_BODY)
        evidence("/stream-precedence", "response", kind="status", name="", before="200", after="503")
        assert exchange("/paused")[0] == 200 and received["/paused"][1] == ["old"]
        assert all("/paused?" not in item.get("url", "") for item in events())

        status, headers, raw = exchange("/response-header")
        assert (status, raw) == (200, ORIGIN_BODY)
        assert not [value for name, value in headers if name.lower() == "x-flag"], headers
        assert [value for name, value in headers if name.lower() == "x-unrelated"] == ["left", "right"], headers
        evidence("/response-header", "response", kind="header", name="X-Flag", before="old")

        status, headers, raw = exchange("/response-status")
        assert (status, raw) == (503, ORIGIN_BODY)
        evidence("/response-status", "response", kind="status", name="", before="200", after="503")

        expected = ORIGIN_BODY.replace(b"false", b"true")
        status, headers, raw = exchange("/response-json")
        assert (status, raw) == (200, expected)
        assert [value for name, value in headers if name.lower() == "content-length"] == [str(len(expected))]
        event = evidence("/response-json", "response", kind="json", name="/features/flag", before="false", after="true")
        assert event["response"]["body"]["text"].encode() == expected
        stored(event, "response", expected)

        duplicate = f"/duplicate-query?marker={token}&flag=old&f%6cag=duplicate"
        assert exchange(duplicate)[0] == 200 and received["/duplicate-query"][0] == duplicate
        evidence("/duplicate-query", "request", outcome="skipped", kind="query", name="flag", reason="ambiguousTarget")
        for path, unchanged, reason in (("/compressed", COMPRESSED, "unsupportedEncoding"),
                                        ("/validator", ORIGIN_BODY, "bodyBound"),
                                        ("/stream-response", LONG_BODY, "streamed")):
            assert exchange(path)[2] == unchanged, path
            evidence(path, "response", outcome="skipped", kind="json", name="/features/flag", reason=reason)

        h2 = H2(h2_port, root / "conf/mitmproxy-ca-cert.pem")
        resources.callback(h2.close)
        stream = h2.request(f"/h2?marker={token}", token)
        h2.pump(lambda: h2.streams[stream]["ended"])
        assert bytes(h2.streams[stream]["data"]) == expected
        evidence("/h2", "response", kind="json", name="/features/flag", before="false", after="true")

        assert exchange("/revoked")[2] == ORIGIN_BODY
        evidence("/revoked", "response", outcome="skipped", kind="json", name="/features/flag", reason="ruleRevoked")
        disabled_target = f"/revoked?marker={token}-disabled"
        assert exchange(disabled_target)[2] == ORIGIN_BODY
        [disabled] = [item for item in events() if item["type"] == "response" and item["url"].endswith(disabled_target)]
        assert "rewriteEvidence" not in disabled and "ruleDecision" not in disabled
        expected_receipts = Counter({(item["match"].get("path", "/request-query"), (token,)): 1 for item in rules})
        expected_receipts[("/revoked", (token + "-disabled",))] = 1
        assert Counter(receipts) == expected_receipts, receipts
        assert not any(item["type"] == "paused" for item in events())
        assert_clean_log(log, engine_process)
        print(f"Saved rewrite transport, capture and spool checks passed (marker {token})")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("engine")
    run(parser.parse_args().engine)
