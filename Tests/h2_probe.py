"""HTTP/2 refusal probe for Tests/tunnel_origin.py and native domain-only capture.

The loopback test uses the pinned mitmdump, which bundles h2. For native checks use an
independent Python with h2 outside Mitten.app, connect to the controlled origin on port 8443,
and trust only the Mitten CA. The probe also checks that the intercepted leaf names exactly
the granted SNI. Join the reported local port and granted marker to the engine and origin logs.

Set MITTEN_PROBE_CA, MITTEN_PROBE_SNI, MITTEN_PROBE_OTHER and MITTEN_PROBE_MARKER.
MITTEN_PROBE_HOST defaults to 127.0.0.1 and MITTEN_PROBE_PORT defaults to 8443.
"""
import json
import os
from pathlib import Path
import socket
import ssl
import threading
import time

import h2.config
import h2.connection
import h2.events


def check_pause(tls, sni, connection, marker, gate):
    def request(stream, label):
        connection.send_headers(stream, [(":method", "GET"), (":scheme", "https"),
                                (":authority", sni), (":path", f"/small?marker={marker}-{label}")], end_stream=True)
        tls.sendall(connection.data_to_send())

    request(1, "hold")
    deadline = time.monotonic() + 10
    while not (gate / "paused").exists() and time.monotonic() < deadline:
        time.sleep(.02)
    request(3, "hidden")
    statuses = {}
    complete = set()
    while time.monotonic() < deadline and complete != {1, 3}:
        for event in connection.receive_data(tls.recv(65536)):
            if isinstance(event, h2.events.ResponseReceived):
                statuses[str(event.stream_id)] = dict(event.headers)[b":status"].decode()
            elif isinstance(event, h2.events.DataReceived):
                connection.acknowledge_received_data(event.flow_controlled_length, event.stream_id)
            elif isinstance(event, h2.events.StreamEnded):
                complete.add(event.stream_id)
                if event.stream_id == 3:
                    assert "1" not in statuses, statuses
                    (gate / "answered").touch()
        tls.sendall(connection.data_to_send())
    assert complete == {1, 3}, complete
    return statuses


def run():
    port = int(os.environ.get("MITTEN_PROBE_PORT", "8443"))
    sni, other = os.environ["MITTEN_PROBE_SNI"], os.environ["MITTEN_PROBE_OTHER"]
    context = ssl.create_default_context(cafile=os.environ["MITTEN_PROBE_CA"])
    context.set_alpn_protocols(["h2"])
    result = {"streams": {}}
    host = os.environ.get("MITTEN_PROBE_HOST", "127.0.0.1")
    with socket.create_connection((host, port), timeout=10) as raw:
        with context.wrap_socket(raw, server_hostname=sni) as tls:
            result["alpn"] = tls.selected_alpn_protocol()
            names = tls.getpeercert().get("subjectAltName", ())
            if names != (("DNS", sni),) or result["alpn"] != "h2":
                raise ValueError(f"expected a single-name h2 interception for {sni}: {names!r}")
            result["localPort"] = tls.getsockname()[1]
            connection = h2.connection.H2Connection(h2.config.H2Configuration(client_side=True))
            connection.initiate_connection()
            marker = os.environ.get("MITTEN_PROBE_MARKER", "probe")
            if gate := os.environ.get("MITTEN_PROBE_PAUSE_DIR"):
                result["streams"] = check_pause(tls, sni, connection, marker, Path(gate))
                print(json.dumps(result), flush=True)
                os._exit(0)
            # Stream 1: another authority, HEADERS and DATA in one batch.
            connection.send_headers(1, [(":method", "POST"), (":scheme", "https"), (":authority", other),
                                        (":path", f"/batch?marker={marker}-batch"), ("content-length", "11")])
            connection.send_data(1, b"hello world", end_stream=True)
            # Stream 3: another authority, an upload over 64 KiB that the engine would stream.
            upload = 96 * 1024
            connection.send_headers(3, [(":method", "POST"), (":scheme", "https"), (":authority", other),
                                        (":path", f"/upload?marker={marker}-upload"), ("content-length", str(upload))])
            connection.send_data(3, b"u" * 16000)
            tls.sendall(connection.data_to_send())
            # Stream 5: the granted authority on the same connection, after the refusals.
            sent_rest = False
            deadline = time.monotonic() + 10
            ended = set()
            while time.monotonic() < deadline and len(ended) < 3:
                try:
                    data = tls.recv(65536)
                except socket.timeout:
                    break
                if not data:
                    result["closed"] = True
                    break
                for event in connection.receive_data(data):
                    stream = getattr(event, "stream_id", None)
                    entry = result["streams"].setdefault(str(stream), {})
                    if isinstance(event, h2.events.StreamReset):
                        entry["reset"] = int(event.error_code)
                        ended.add(stream)
                    elif isinstance(event, h2.events.ResponseReceived):
                        entry["status"] = dict(event.headers).get(b":status", b"").decode()
                    elif isinstance(event, h2.events.InformationalResponseReceived):
                        entry["informational"] = True
                    elif isinstance(event, h2.events.StreamEnded):
                        ended.add(stream)
                    elif isinstance(event, h2.events.DataReceived):
                        connection.acknowledge_received_data(event.flow_controlled_length, stream)
                if not sent_rest and {1, 3} <= ended:
                    sent_rest = True
                    connection.send_headers(5, [(":method", "GET"), (":scheme", "https"), (":authority", sni),
                                                (":path", f"/small?marker={marker}-h2-granted")], end_stream=True)
                tls.sendall(connection.data_to_send())
    streams = result["streams"]
    if (any("reset" not in streams.get(stream, {}) or streams[stream].get("informational") for stream in ("1", "3"))
            or streams.get("5", {}).get("status") != "200" or 5 not in ended):
        raise AssertionError(f"wrong-authority streams did not reset with a completed granted control: {result!r}")
    print(json.dumps(result), flush=True)
    os._exit(0)


def guarded():
    try:
        run()
    except Exception as error:
        print(json.dumps({"error": repr(error)}), flush=True)
        os._exit(1)


if __name__ == "__main__":
    guarded()
else:
    threading.Thread(target=guarded, name="h2 probe").start()
