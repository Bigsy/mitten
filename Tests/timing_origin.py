"""Observe delayed Parcel requests over real TCP, keep-alive and TLS through the pinned engine."""
import argparse
from contextlib import ExitStack, closing
import json
from pathlib import Path
import secrets
import sys
import threading
import time

from origin_helpers import (ENGINE_HOOKS, EventReader, assert_clean_log, event_listener, fixture_root,
                            http_client, lease_port, log_tail, policy, self_signed, serve, server_context,
                            spawn_engine)

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Fixtures"))
from traffic import HEADER, LoopbackServer, Origin


DELAY = .25
PAYLOAD = {"quantity": 2, "description": "Parcel timing proof"}
RAW = json.dumps(PAYLOAD).encode()


def timed_handler(receipts, release):
    class TimedOrigin(Origin):
        def record_order(self, receipt, status=None):
            marker = receipt["marker"]
            receipts[marker] = dict(receipt, peer=self.client_address, status=status)
            if marker.endswith("-slow"):
                time.sleep(DELAY)

        def reply(self, status, payload, *, finish_upload=0):
            marker = self.headers[HEADER]
            raw = json.dumps(payload, separators=(",", ":")).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            self.send_header(HEADER, marker)
            self.end_headers()
            middle = len(raw) // 2
            self.wfile.write(raw[:middle])
            self.wfile.flush()
            if marker.endswith("-slow"):
                # The test waits for the pinned response-headers hook before releasing the rest.
                # Thus the read/transfer phase assertions also work on busy CI runners.
                assert release[marker].wait(10), marker
            self.wfile.write(raw[middle:])

    return TimedOrigin


def write_harness(root, eager_port):
    harness = root / "hooks.py"
    harness.write_text(
        "import copy, runpy\nfrom types import SimpleNamespace\n" + ENGINE_HOOKS +
        f"addon, bridge = engine_hooks['make_bridge']('timing', {str(root)!r})\n"
        f"bridge.policy = addon['Policy'].parse({policy(domains=['127.0.0.1'])!r})\n"
        "def stream_evidence(client, handler):\n"
        "    evidence = dict(pid=123, pid_version=1, process_name='/Applications/Parcel.app/Contents/MacOS/Parcel',\n"
        "                    remote_endpoint=('192.0.2.1', client.proxy_mode.address[1]))\n"
        "    return SimpleNamespace(get_extra_info=evidence.get)\n"
        "bridge.client_stream = stream_evidence\n"
        "def client_connected(client):\n"
        "    handler = bridge.connection_handler(client)\n"
        "    handler.layer.context.server.address = client.proxy_mode.address\n"
        "    bridge.client_connected(client)\n"
        f"    if client.sockname[1] == {eager_port!r}:\n"
        "        handler.layer.context.options = copy.copy(handler.layer.context.options)\n"
        "        handler.layer.context.options.connection_strategy = 'eager'\n"
        "def server_connected(data):\n"
        "    bridge.server_connected(data)\n"
        "    bridge.send('fixtureDial', listenPort=data.client.sockname[1])\n"
        "def responseheaders(flow):\n"
        "    bridge.responseheaders(flow)\n"
        "    bridge.send('fixtureResponseHeaders', flowID=flow.id)\n"
        "globals().update(engine_hooks['hooks'](bridge, 'client_disconnected', 'request', 'requestheaders',\n"
        "                                       'response', 'error', 'done'))\n"
        "def running():\n"
        f"    engine_hooks['serve_events'](bridge, {str(root / 'events')!r})\n"
        "    bridge.start_runtime(None, None, None)\n"
        "    bridge.send('ready')\n"
    )
    return harness


def exchange(client, app, receipts, release, marker, *, slow=False):
    path = f"/v1/orders?marker={marker}"
    if slow:
        release[marker] = threading.Event()
    started = time.time()
    client.putrequest("POST", path)
    client.putheader("Content-Type", "application/json")
    client.putheader("Content-Length", str(len(RAW)))
    client.putheader(HEADER, marker)
    client.endheaders()
    request = app.wait(lambda event: event["type"] == "request" and event.get("url", "").endswith(path))
    if slow:
        client.send(RAW[:len(RAW) // 2])
        time.sleep(DELAY)
        client.send(RAW[len(RAW) // 2:])
        app.wait(lambda event: event["type"] == "fixtureResponseHeaders" and event["flowID"] == request["flowID"])
        time.sleep(DELAY)
        release[marker].set()
    else:
        client.send(RAW)
    response = client.getresponse()
    assert (response.status, response.getheader(HEADER), json.loads(response.read())) == (
        201, marker, {"ok": True, "received": PAYLOAD})
    event = app.wait(lambda item: item["type"] == "response" and item["flowID"] == request["flowID"])
    assert receipts[marker]["payload"] == PAYLOAD and receipts[marker]["status"] == 201, receipts[marker]
    assert event["status"] == 201 and event["started"] == request["started"], event
    timing = event["timing"]
    assert started <= event["started"] <= timing["requestEnd"] <= timing["responseStart"] <= event["ended"], event
    assert event["ended"] == timing["responseEnd"], event
    if slow:
        phases = (timing["requestEnd"] - event["started"], timing["responseStart"] - timing["requestEnd"],
                  timing["responseEnd"] - timing["responseStart"])
        assert all(phase >= DELAY * .8 for phase in phases), (marker, phases, event)
        print(f"PASS {marker}: read, wait, receive = {tuple(round(phase, 3) for phase in phases)}s", flush=True)
    return event


def verify_new(event, *, tls):
    timing = event["timing"]
    assert timing["connection"] == "new" and timing["upstreamTLS"] is tls, event
    assert event["started"] <= timing["connectStart"] <= timing["tcpEstablished"] <= timing["responseStart"], event
    if tls:
        assert timing["tcpEstablished"] <= timing["tlsEstablished"] <= timing["responseStart"], event
    else:
        assert "tlsEstablished" not in timing, event


def verify_no_setup(event, *, reused, tls=None):
    timing = event["timing"]
    assert timing.get("connection") == ("reused" if reused else None), event
    assert timing.get("upstreamTLS") is tls, event
    assert set(timing).isdisjoint({"connectStart", "tcpEstablished", "tlsEstablished"}), event


def run(engine):
    with ExitStack() as resources:
        root = fixture_root(resources, "mitten-timing-")
        marker = secrets.token_hex(6)
        receipts, release = {}, {}
        origin = serve(resources, LoopbackServer(("127.0.0.1", 0), timed_handler(receipts, release)))
        cert, key = self_signed(root, "origin", "IP:127.0.0.1", "127.0.0.1")
        tls_origin = LoopbackServer(("127.0.0.1", 0), timed_handler(receipts, release))
        tls_origin.socket = server_context(cert, key).wrap_socket(tls_origin.socket, server_side=True)
        serve(resources, tls_origin)
        port, tls_port, eager_port = (lease_port(resources) for _ in range(3))
        listener = event_listener(resources, root / "events")
        harness = write_harness(root, eager_port)
        log = root / "engine.log"
        process = spawn_engine(resources, [engine,
            "--mode", f"reverse:http://127.0.0.1:{origin.server_port}@127.0.0.1:{port}",
            "--mode", f"reverse:https://127.0.0.1:{tls_origin.server_port}@127.0.0.1:{tls_port}",
            "--mode", f"reverse:http://127.0.0.1:{origin.server_port}@127.0.0.1:{eager_port}",
            "--set", "connection_strategy=lazy", "--set", "keep_host_header=true",
            "--set", f"ssl_verify_upstream_trusted_ca={cert}", "--set", f"confdir={root / 'conf'}", "-s", harness], log)
        resources.enter_context(log_tail(log, "timing engine log"))
        connection, _ = listener.accept()
        app = EventReader(resources.enter_context(connection))
        app.wait(lambda event: event["type"] == "ready")

        for scheme, listen_port in (("http", port), ("https", tls_port)):
            ca = root / "conf/mitmproxy-ca-cert.pem" if scheme == "https" else None
            with closing(http_client(listen_port, ca, timeout=10)) as client:
                slow = f"{marker}-{scheme}-slow"
                second = f"{marker}-{scheme}-reused"
                first = exchange(client, app, receipts, release, slow, slow=True)
                verify_new(first, tls=scheme == "https")
                reused = exchange(client, app, receipts, release, second)
                assert receipts[slow]["peer"] == receipts[second]["peer"], receipts
                verify_no_setup(reused, reused=True, tls=scheme == "https")
                print(f"PASS {second}: reused actual upstream peer, no setup timestamps", flush=True)

        with closing(http_client(eager_port, timeout=10)) as client:
            client.connect()
            app.wait(lambda event: event["type"] == "fixtureDial" and event["listenPort"] == eager_port)
            time.sleep(.05)
            first = exchange(client, app, receipts, release, f"{marker}-eager-first")
            verify_no_setup(first, reused=False)
            reused = exchange(client, app, receipts, release, f"{marker}-eager-reused")
            verify_no_setup(reused, reused=True, tls=False)
            print(f"PASS {marker}-eager-first: pre-existing TCP setup omitted", flush=True)

        assert_clean_log(log, process)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("engine")
    run(parser.parse_args().engine)
