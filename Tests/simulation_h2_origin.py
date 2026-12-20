"""Verify network simulation through a shared HTTP/2 connection on each side of Mitten."""
import argparse
from contextlib import ExitStack
from hashlib import sha256
import json
import os
from pathlib import Path
import secrets

from control_origin import App
from network_simulation_origin import (DOWNLOAD_SIZE, NORMAL, SHAPE, UPLOAD_SIZE, blocks, check_progress, digest_of,
                                       evidence, publish, rule, seen_request, write_harness)
from origin_helpers import (assert_clean_log, bound_socket, event_listener, fixture_root, lease_port, log_tail, policy,
                            self_signed, spawn_engine)


def observe_queue(harness):
    # Gate the downstream reset on actual queue admission by the upstream protocol.
    with harness.open("a") as script:
        script.write("""
start_bridge = running

def running():
    from mitmproxy.proxy.layers.http._events import RequestHeaders
    from mitmproxy.proxy.layers.http._http2 import Http2Client

    start_bridge()
    dispatch = Http2Client._handle_event

    def observe(protocol, event):
        yield from dispatch(protocol, event)
        if (isinstance(event, RequestHeaders) and event.request.path.startswith('/queued?')
                and event.stream_id in protocol.stream_queue):
            (root / 'queued-upstream').touch()

    Http2Client._handle_event = observe
""")


def verify(report, marker):
    origin, response, controls = report["origin"], report["duplex"], report["controls"]
    assert set(origin) == {f"{marker}-{label}" for label in ("duplex", "reset-transfer", *controls)}, origin
    upload = origin[f"{marker}-duplex"]
    assert upload["digest"] == digest_of(UPLOAD_SIZE)
    assert response["status"] == "200" and response["digest"] == digest_of(DOWNLOAD_SIZE)
    assert upload["trailers"] == {"x-mitten-trailer": "upload"}
    assert response["trailers"] == {"x-mitten-trailer": "download"}
    latency = upload["headers"] - report["started"]
    assert latency >= SHAPE["latencyMs"] / 1000 - .1, latency
    up = check_progress(upload["samples"], upload["headers"], SHAPE["uploadBytesPerSecond"])
    down = check_progress(response["samples"], response["headers"], SHAPE["downloadBytesPerSecond"])
    assert upload["samples"][0][1] < controls["upload-control"]["ended"] < upload["samples"][-1][1], report
    assert response["samples"][0][1] < controls["download-control"]["ended"] < response["samples"][-1][1], report
    assert "reset" in origin[f"{marker}-reset-transfer"], origin
    assert all(control["status"] == "200" and control["digest"] == sha256(NORMAL).hexdigest()
               for control in controls.values()), controls
    assert origin[f"{marker}-after-queue"]["stream"] == origin[f"{marker}-queue-hold"]["stream"] + 2, origin
    print(f"PASS {marker} HTTP/2 on both TLS legs. Admission {latency:.3f}s, "
          f"upload intervals {[round(value, 3) for value in up]}, download intervals {[round(value, 3) for value in down]}. "
          "Both sibling controls completed during transfer, the origin received the active reset, "
          "and the cancelled queued request never reached the origin.", flush=True)


def verify_timing(app, marker):
    replies = {}
    for label in ("duplex", "upload-control", "download-control", "after-reset", "queue-limit", "queue-hold", "after-queue"):
        request = seen_request(app, f"{marker}-{label}")
        response = app.wait(lambda event: event["type"] == "response" and event.get("flowID") == request["flowID"])
        timing = response["timing"]
        assert response["started"] <= timing["responseStart"] <= timing["responseEnd"] == response["ended"], response
        assert set(timing).isdisjoint({"connectStart", "tcpEstablished", "tlsEstablished"}), response
        if label in ("duplex", "upload-control"):
            # Both streams started before the first response on this shared HTTP/2 connection.
            assert "connection" not in timing and "upstreamTLS" not in timing, response
        else:
            assert timing["connection"] == "reused" and timing["upstreamTLS"] is True, response
        replies[label] = response["upstream"]
    assert all(peer == replies["duplex"] for peer in replies.values()), replies
    print(f"PASS {marker} shared HTTP/2 connection timing: ambiguous overlapping initial streams, verified later TLS reuse", flush=True)


def run(engine):
    with ExitStack() as resources:
        root = fixture_root(resources, "mitten-simulation-h2-")
        log, peer_log = root / "engine.log", root / "peer.log"
        resources.enter_context(log_tail(log, "HTTP/2 simulation engine log"))
        resources.enter_context(log_tail(peer_log, "HTTP/2 simulation peer log"))
        origin = bound_socket(resources)
        origin.listen()
        origin_port = origin.getsockname()[1]
        cert, key = self_signed(root, "origin", "IP:127.0.0.1", "127.0.0.1")
        port = lease_port(resources)
        listener = event_listener(resources, root / "events", timeout=30)
        harness = write_harness(root, policy(domains=["127.0.0.1"]))
        observe_queue(harness)
        proxy = spawn_engine(resources, [engine, "--mode", f"reverse:https://127.0.0.1:{origin_port}@127.0.0.1:{port}",
                                         "--set", "flow_detail=0", "--set", "connection_strategy=lazy",
                                         "--set", "keep_host_header=true", "--set", f"ssl_verify_upstream_trusted_ca={cert}",
                                         "--set", "stream_large_bodies=64k",
                                         "--set", f"confdir={root / 'conf'}", "-s", harness], log)
        app = App(resources.enter_context(listener.accept()[0]))
        app.expect(lambda event: event["type"] == "ready", timeout=30)
        shape = rule(port, "/duplex", SHAPE)
        interrupted = rule(port, "/reset-transfer", dict(mode="shape", downloadBytesPerSecond=SHAPE["downloadBytesPerSecond"]))
        queued = rule(port, "/queued", dict(mode="shape", uploadBytesPerSecond=SHAPE["uploadBytesPerSecond"]))
        publish(app, shape, interrupted, queued)
        marker = secrets.token_hex(6)
        (root / "config.json").write_text(json.dumps(dict(
            marker=marker, origin_socket=origin.fileno(), cert=str(cert), key=str(key), port=port,
            ca=str(root / "conf/mitmproxy-ca-cert.pem"), upload=UPLOAD_SIZE, normal=NORMAL.decode(),
        )))
        (root / "payload").write_bytes(b"".join(blocks(DOWNLOAD_SIZE)))
        peer = spawn_engine(resources, [engine, "-q", "--listen-host", "127.0.0.1", "--listen-port", "0",
                                        "--set", f"confdir={root / 'peer-conf'}",
                                        "-s", Path(__file__).resolve().with_name("simulation_h2_peer.py")], peer_log,
                            env=dict(os.environ, MITTEN_SIMULATION_H2_ROOT=str(root)), pass_fds=(origin.fileno(),))
        admitted = evidence(app, f"{marker}-queued", queued, "simulated")
        app.wait(lambda event: event["type"] == "error" and event.get("flowID") == admitted["flowID"])
        (root / "release-slot").touch()
        assert peer.wait(timeout=15) == 0
        verify(json.loads((root / "report.json").read_text()), marker)
        verify_timing(app, marker)
        evidence(app, f"{marker}-duplex", shape, "simulated")
        evidence(app, f"{marker}-reset-transfer", interrupted, "cancelled")
        app.close()
        assert proxy.wait(timeout=6) == 0
        assert_clean_log(log)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("engine")
    run(parser.parse_args().engine)
