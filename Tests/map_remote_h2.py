"""Drive concurrent streams through the Map Remote harness using the pinned h2 library."""
from concurrent.futures import ThreadPoolExecutor
import os
import socket
import ssl

import h2.config
import h2.connection
import h2.events
from mitmproxy import ctx


def check_destination(listener):
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    cert = os.environ["MITTEN_MAP_H2_CERT"]
    context.load_cert_chain(cert + ".pem", cert + ".key")
    context.set_alpn_protocols(["h2"])
    names = []
    context.set_servername_callback(lambda _socket, name, _context: names.append(name))
    listener.settimeout(5)
    raw, _ = listener.accept()
    with raw, context.wrap_socket(raw, server_side=True) as wire:
        assert names == ["localhost"] and wire.selected_alpn_protocol() == "h2"
        origin = h2.connection.H2Connection(h2.config.H2Configuration(client_side=False))
        origin.initiate_connection()
        wire.sendall(origin.data_to_send())
        content = bytearray()
        received = False
        while True:
            data = wire.recv(65536)
            assert data, "HTTP/2 destination closed before the mapped upload completed"
            for event in origin.receive_data(data):
                if isinstance(event, h2.events.RequestReceived):
                    assert not received, "The destination received a second stream"
                    received = True
                    fields = dict(event.headers)
                    assert fields[b":method"] == b"POST"
                    assert fields[b":authority"] == f"localhost:{listener.getsockname()[1]}".encode("ascii")
                    assert fields[b":path"] == os.environ["MITTEN_MAP_H2_MAPPED_TARGET"].encode("ascii"), fields
                    marker = os.environ.get("MITTEN_MAP_H2_MARKER", "map-h2-stream")
                    assert fields[b"x-mitten-test"] == f"{marker}-1".encode("ascii")
                    assert b"x-mitten-allow-mock" not in fields
                elif isinstance(event, h2.events.DataReceived):
                    content.extend(event.data)
                    origin.acknowledge_received_data(event.flow_controlled_length, event.stream_id)
                elif isinstance(event, h2.events.TrailersReceived):
                    raise AssertionError("Source trailers reached the destination")
                elif isinstance(event, h2.events.StreamEnded):
                    assert received and content == b"x" * 100000
                    origin.send_headers(event.stream_id, [(":status", "200"), ("content-length", "11")])
                    origin.send_data(event.stream_id, b"destination", end_stream=True)
                    wire.sendall(origin.data_to_send())
                    return
            wire.sendall(origin.data_to_send())


def check_streams():
    port = int(os.environ["MITTEN_MAP_PORT"])
    authority, target = os.environ["MITTEN_MAP_AUTHORITY"], os.environ["MITTEN_MAP_TARGET"]
    reject = os.environ.get("MITTEN_MAP_H2_REJECT") == "1"
    any_app = os.environ.get("MITTEN_MAP_ANY_APP") == "1"
    marker = os.environ.get("MITTEN_MAP_H2_MARKER", "map-h2-same-socket" if reject else "map-h2-stream")
    context = ssl.create_default_context(cafile=os.environ["MITTEN_MAP_CA"])
    context.set_alpn_protocols(["h2"])
    with socket.create_connection(("127.0.0.1", port), timeout=5) as raw:
        with context.wrap_socket(raw, server_hostname="source.test") as wire:
            assert wire.selected_alpn_protocol() == "h2"
            client = h2.connection.H2Connection()
            client.initiate_connection()
            for stream, path, opt_in in [(1, target, True), (3, "/unmatched", True), (5, target, False)]:
                method = "PUT" if any_app and stream == 5 else "POST"
                fields = [(":method", method), (":scheme", "https"), (":authority", authority), (":path", path)]
                if opt_in and not any_app:
                    fields.append(("x-mitten-allow-mock", "1"))
                fields.append(("x-mitten-test", f"{marker}-{stream}"))
                client.send_headers(stream, fields, end_stream=reject or stream != 1)
            content = b"" if reject else b"x" * 100000
            replies = {1: bytearray(), 3: bytearray(), 5: bytearray()}
            ended = set()
            reset = False
            while len(ended) < 3:
                while content and (amount := min(len(content), client.local_flow_control_window(1),
                                                 client.max_outbound_frame_size)):
                    client.send_data(1, content[:amount])
                    content = content[amount:]
                    if not content:
                        client.send_headers(1, [("cookie", "trailer-secret")], end_stream=True)
                wire.sendall(client.data_to_send())
                data = wire.recv(65536)
                assert data, "HTTP/2 connection closed before all streams completed"
                for event in client.receive_data(data):
                    if isinstance(event, h2.events.ResponseReceived):
                        assert not (reject and event.stream_id == 1), event
                        assert dict(event.headers)[b":status"] == b"200", event
                    elif isinstance(event, h2.events.DataReceived):
                        replies[event.stream_id].extend(event.data)
                        client.acknowledge_received_data(event.flow_controlled_length, event.stream_id)
                    elif isinstance(event, h2.events.StreamReset):
                        assert reject and event.stream_id == 1 and not reset, event
                        reset = True
                        ended.add(event.stream_id)
                    elif isinstance(event, h2.events.StreamEnded):
                        ended.add(event.stream_id)
            assert reset == reject
            assert replies == {1: b"" if reject else b"destination", 3: b"source", 5: b"source"}, replies


def running():
    try:
        if "MITTEN_MAP_H2_SOCKET" in os.environ:
            with socket.socket(fileno=int(os.environ["MITTEN_MAP_H2_SOCKET"])) as listener, ThreadPoolExecutor(max_workers=1) as executor:
                destination = executor.submit(check_destination, listener)
                try:
                    check_streams()
                finally:
                    destination.result()
        else:
            check_streams()
    except Exception:
        import traceback
        traceback.print_exc()
        os._exit(1)
    ctx.master.shutdown()
