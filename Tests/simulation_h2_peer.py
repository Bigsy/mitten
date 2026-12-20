"""Exercise both TLS peers with the pinned HTTP/2 library bundled in mitmdump."""
from concurrent.futures import ThreadPoolExecutor
from hashlib import sha256
import json
import os
from pathlib import Path
import socket
import ssl
from threading import Event
from time import monotonic, sleep

import h2.config
import h2.connection
import h2.events as events
import h2.settings
from mitmproxy import ctx


class Progress:
    def __init__(self, size):
        self.size = size
        self.received = 0
        self.hash = sha256()
        self.samples = []

    def add(self, data):
        self.received += len(data)
        self.hash.update(data)
        if self.size:
            while len(self.samples) < 4:
                boundary = self.size * (len(self.samples) + 1) // 4
                if self.received < boundary:
                    break
                self.samples.append((boundary, monotonic()))

    def complete(self):
        assert self.received == self.size, (self.received, self.size)
        return dict(digest=self.hash.hexdigest(), samples=self.samples)


class Peer:
    def __init__(self, wire, client):
        assert wire.selected_alpn_protocol() == "h2", wire.selected_alpn_protocol()
        self.wire = wire
        self.h2 = h2.connection.H2Connection(h2.config.H2Configuration(client_side=client, header_encoding="ascii"))
        self.h2.initiate_connection()
        self.flush()

    def flush(self):
        if data := self.h2.data_to_send():
            self.wire.sendall(data)

    def send_body(self, stream, payload, offset, trailers=None):
        while offset < len(payload):
            count = min(self.h2.local_flow_control_window(stream), self.h2.max_outbound_frame_size, len(payload) - offset)
            if count <= 0:
                break
            next_offset = offset + count
            self.h2.send_data(stream, payload[offset:next_offset], end_stream=next_offset == len(payload) and trailers is None)
            offset = next_offset
        if offset == len(payload) and trailers:
            self.h2.send_headers(stream, trailers, end_stream=True)
        return offset


class Origin:
    def __init__(self, config, payload):
        self.config = config
        self.payload = payload
        self.requests = {}
        self.first_upload_sample = Event()
        self.limit_acknowledged = Event()
        self.slot_held = Event()
        self.release = Event()
        self.reset_received = Event()

    def serve(self, listener):
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(self.config["cert"], self.config["key"])
        context.set_alpn_protocols(["h2"])
        listener.settimeout(8)
        raw, _ = listener.accept()
        with raw, context.wrap_socket(raw, server_side=True) as wire:
            peer = Peer(wire, client=False)
            wire.settimeout(.05)
            requests, outgoing = {}, {}
            held = None
            deadline = monotonic() + 30
            while monotonic() < deadline:
                if held is not None and self.release.is_set():
                    outgoing[held] = (self.config["normal"].encode(), 0, None)
                    held = None
                for stream, (payload, offset, trailers) in list(outgoing.items()):
                    offset = peer.send_body(stream, payload, offset, trailers)
                    if offset == len(payload):
                        del outgoing[stream]
                    else:
                        outgoing[stream] = (payload, offset, trailers)
                peer.flush()
                try:
                    chunk = wire.recv(65536)
                except TimeoutError:
                    continue
                if not chunk:
                    return
                for event in peer.h2.receive_data(chunk):
                    if (isinstance(event, events.SettingsAcknowledged)
                            and h2.settings.SettingCodes.MAX_CONCURRENT_STREAMS in event.changed_settings
                            and event.changed_settings[h2.settings.SettingCodes.MAX_CONCURRENT_STREAMS].new_value == 1):
                        self.limit_acknowledged.set()
                    elif isinstance(event, events.RequestReceived):
                        fields = dict(event.headers)
                        label = fields["x-mitten-test"]
                        assert label not in self.requests, label
                        assert fields[":path"].endswith(f"?marker={label}"), fields
                        path = fields[":path"].split("?")[0]
                        receipt = dict(headers=monotonic(), stream=event.stream_id)
                        requests[event.stream_id] = (path, receipt, Progress(int(fields.get("content-length", 0))))
                        self.requests[label] = receipt
                    elif isinstance(event, events.DataReceived):
                        path, _, progress = requests[event.stream_id]
                        progress.add(event.data)
                        if path == "/duplex" and progress.samples:
                            self.first_upload_sample.set()
                        peer.h2.acknowledge_received_data(event.flow_controlled_length, event.stream_id)
                    elif isinstance(event, events.TrailersReceived):
                        requests[event.stream_id][1]["trailers"] = dict(event.headers)
                    elif isinstance(event, events.StreamEnded):
                        path, receipt, progress = requests[event.stream_id]
                        receipt.update(progress.complete())
                        large = path in ("/duplex", "/reset-transfer")
                        payload = self.payload if large else self.config["normal"].encode()
                        trailers = [("x-mitten-trailer", "download")] if path == "/duplex" else None
                        if path == "/queue-limit":
                            peer.h2.update_settings({h2.settings.SettingCodes.MAX_CONCURRENT_STREAMS: 1})
                        peer.h2.send_headers(event.stream_id, [(":status", "200"), ("content-length", str(len(payload)))])
                        if path == "/queue-hold":
                            held = event.stream_id
                            self.slot_held.set()
                        else:
                            outgoing[event.stream_id] = (payload, 0, trailers)
                    elif isinstance(event, events.StreamReset):
                        path, receipt, _ = requests[event.stream_id]
                        receipt["reset"] = int(event.error_code)
                        outgoing.pop(event.stream_id, None)
                        if path == "/reset-transfer":
                            self.reset_received.set()
            raise AssertionError("HTTP/2 client left the origin connection open")


class Client(Peer):
    def __init__(self, wire, config):
        super().__init__(wire, client=True)
        self.config = config
        self.responses = {}

    def request(self, path, label, size=0):
        stream = self.h2.get_next_available_stream_id()
        marker = f"{self.config['marker']}-{label}"
        self.responses[stream] = {}
        self.h2.send_headers(stream, [(":method", "POST"), (":scheme", "https"),
                                     (":authority", f"127.0.0.1:{self.config['port']}"),
                                     (":path", f"{path}?marker={marker}"), ("x-mitten-test", marker),
                                     ("content-length", str(size))], end_stream=size == 0)
        self.flush()
        return stream

    def read(self, deadline):
        remaining = deadline - monotonic()
        assert remaining > 0, "HTTP/2 client did not complete before its deadline"
        self.wire.settimeout(remaining)
        chunk = self.wire.recv(65536)
        assert chunk, "Proxy closed before the HTTP/2 streams completed"
        for event in self.h2.receive_data(chunk):
            if isinstance(event, events.ResponseReceived):
                headers = dict(event.headers)
                self.responses[event.stream_id].update(headers=monotonic(), status=headers[":status"],
                                                       progress=Progress(int(headers["content-length"])))
            elif isinstance(event, events.DataReceived):
                self.responses[event.stream_id]["progress"].add(event.data)
                self.h2.acknowledge_received_data(event.flow_controlled_length, event.stream_id)
            elif isinstance(event, events.TrailersReceived):
                self.responses[event.stream_id]["trailers"] = dict(event.headers)
            elif isinstance(event, events.StreamEnded):
                receipt = self.responses[event.stream_id]
                receipt.update(receipt.pop("progress").complete(), ended=monotonic())
            elif isinstance(event, events.StreamReset):
                raise AssertionError(f"Proxy reset client stream {event.stream_id}: {event.error_code!r}")
        self.flush()

    def pump(self, condition):
        deadline = monotonic() + 8
        while not condition():
            self.read(deadline)

    def complete(self, stream):
        return "ended" in self.responses[stream]

    def reset(self, stream):
        self.h2.reset_stream(stream)
        self.responses.pop(stream)
        self.flush()


def wait_for(condition, message):
    deadline = monotonic() + 8
    while not condition():
        assert monotonic() < deadline, message
        sleep(.01)


def check_streams(client, origin, payload, root):
    upload = payload[:client.config["upload"]]
    started = monotonic()
    duplex = client.request("/duplex", "duplex", len(upload))
    upload_sibling = download_sibling = None
    offset = 0
    deadline = monotonic() + 10
    while not client.complete(duplex):
        if offset < len(upload):
            offset = client.send_body(duplex, upload, offset, [("x-mitten-trailer", "upload")])
        if upload_sibling is None and origin.first_upload_sample.is_set():
            upload_sibling = client.request("/control", "upload-control")
        response = client.responses[duplex]
        if download_sibling is None and "progress" in response and response["progress"].samples:
            download_sibling = client.request("/control", "download-control")
        client.flush()
        client.read(deadline)
    assert upload_sibling and download_sibling, client.responses[duplex]
    client.pump(lambda: client.complete(upload_sibling) and client.complete(download_sibling))

    interrupted = client.request("/reset-transfer", "reset-transfer")
    client.pump(lambda: "progress" in client.responses[interrupted] and client.responses[interrupted]["progress"].received)
    client.reset(interrupted)
    after_reset = client.request("/control", "after-reset")
    client.pump(lambda: client.complete(after_reset))
    assert origin.reset_received.wait(2), "Downstream reset did not reach the origin stream"

    limit = client.request("/queue-limit", "queue-limit")
    client.pump(lambda: client.complete(limit))
    assert origin.limit_acknowledged.wait(2), "Proxy did not acknowledge the origin's concurrency limit"
    held = client.request("/queue-hold", "queue-hold")
    assert origin.slot_held.wait(2), "Origin did not receive the request that holds its concurrency slot"
    queued = client.request("/queued", "queued", len(upload))
    client.send_body(queued, upload, 0)
    client.flush()
    wait_for((root / "queued-upstream").exists, "Pinned upstream protocol did not queue the shaped request")
    client.reset(queued)
    wait_for((root / "release-slot").exists, "Bridge did not record cancellation of the queued stream")
    after_queue = client.request("/control", "after-queue")
    origin.release.set()
    client.pump(lambda: client.complete(held) and client.complete(after_queue))

    return dict(started=started, duplex=client.responses[duplex],
                controls={label: client.responses[stream] for label, stream in
                          [("upload-control", upload_sibling), ("download-control", download_sibling),
                           ("after-reset", after_reset), ("queue-limit", limit), ("queue-hold", held),
                           ("after-queue", after_queue)]})


def running():
    try:
        root = Path(os.environ["MITTEN_SIMULATION_H2_ROOT"])
        config = json.loads((root / "config.json").read_text())
        payload = (root / "payload").read_bytes()
        origin = Origin(config, payload)
        context = ssl.create_default_context(cafile=config["ca"])
        context.set_alpn_protocols(["h2"])
        with socket.socket(fileno=config["origin_socket"]) as listener, ThreadPoolExecutor(max_workers=1) as worker:
            upstream = worker.submit(origin.serve, listener)
            with socket.create_connection(("127.0.0.1", config["port"]), timeout=8) as raw:
                with context.wrap_socket(raw, server_hostname="127.0.0.1") as wire:
                    report = check_streams(Client(wire, config), origin, payload, root)
            upstream.result()
        (root / "report.json").write_text(json.dumps(dict(report, origin=origin.requests)))
    except Exception:
        import traceback
        traceback.print_exc()
        os._exit(1)
    ctx.master.shutdown()
