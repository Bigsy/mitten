"""Run the installed listener protocol against disposable Parcel origins on loopback."""
import argparse
import base64
from contextlib import ExitStack
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import secrets
import socket
import ssl
import subprocess
from tempfile import TemporaryFile
from threading import Event
import time
from uuid import uuid4

from control_origin import App
from origin_helpers import (assert_clean_log, connect, event_listener, fixture_root, issue_leaf,
                            lease_port, log_tail, make_ca, policy, serve, server_context, spawn_engine)
from project_wire import HOST, close_promptly, response, run_origin, send
from tunnel_origin import engine as stand_in

ROOT = Path(__file__).resolve().parents[1]


def private_json(path, value):
    with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as file:
        json.dump(value, file)
    return str(path)


def file_mock_fixture(resources, root, session, bodies):
    """Write the fixture's small encrypted mock files using the bundled engine's Python."""
    folder = root / "MockBodies"
    folder.mkdir(mode=0o700)
    directory = folder / session
    directory.mkdir(mode=0o700)
    (directory / "owner.lock").touch(mode=0o600)
    script = root / "write_mocks.py"
    script.write_text(
        "import os\nfrom pathlib import Path\n"
        "from mitten_spool import body_cipher, body_header, chunk_nonce, mock_run_key\n"
        "def load(_loader):\n"
        f"    key = mock_run_key(bytes(32), {session!r})\n"
        f"    for name, body in {list(bodies.items())!r}:\n"
        "        salt = os.urandom(32)\n"
        "        header = body_header(salt)\n"
        "        cipher = body_cipher(key, salt, name)\n"
        f"        path = Path({str(directory)!r}, name)\n"
        "        with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), 'wb') as file:\n"
        "            file.write(header + cipher.encrypt(chunk_nonce(0, True), body, header))\n"
    )
    stdin = resources.enter_context(TemporaryFile())
    stdin.write(bytes(32))
    stdin.seek(0)
    return directory, script, stdin


def launch(resources, engine, root, port, password, ca, mock_bodies=None):
    listener = event_listener(resources, root / "events", timeout=20)
    address = f"{HOST}:{port}"
    config = private_json(root / "listener.json", dict(port=port, **(
        {"authentication": "none"} if password is None else {"password": password})))
    session = str(uuid4()) if mock_bodies else "wire-listener"
    environment = dict(MITTEN_CAPTURE_SCOPE="all", MITTEN_PARENT_PID=str(os.getpid()),
                       MITTEN_SESSION_ID=session, MITTEN_EVENT_SOCKET=str(root / "events"),
                       MITTEN_POLICY=private_json(root / "policy.json", policy(development=True)),
                       MITTEN_PROXY_LISTENER=address, MITTEN_LISTENER_CONFIG=config)
    addons, options = [], {}
    if mock_bodies:
        directory, script, stdin = file_mock_fixture(resources, root, session, mock_bodies)
        environment["MITTEN_MOCK_BODIES"] = str(directory)
        addons += ["-s", script]
        options["stdin"] = stdin
    log = root / "engine.log"
    process = spawn_engine(resources, [
        engine, "-q", "--mode", f"regular@{address}", "--set", "flow_detail=0",
        "--set", "stream_large_bodies=64k", "--set", "store_streamed_bodies=false",
        "--set", "ssl_insecure=false", "--set", f"confdir={root / 'conf'}",
        "--set", f"ssl_verify_upstream_trusted_ca={ca}", "-s", ROOT / "Engine/mitten_events.py"
    ] + addons, log, env=environment, **options)
    peer = resources.enter_context(listener.accept()[0])
    app = App(peer)
    ready = app.wait(lambda event: event["type"] in ("ready", "diagnostic"))
    assert ready["type"] == "ready" and ready.get("mode") == "proxyListener", (ready.get("category"), ready.get("reason"))
    assert ready["listenerPort"] == port
    return app, process, log


def open_mode(engine):
    """Exercise open HTTP and CONNECT on a standalone listener and an All Apps companion."""
    with ExitStack() as resources:
        root = fixture_root(resources, "mitten-listener-open-")
        ca = make_ca(root, "ca")
        key, cert = issue_leaf(root, "open", ca, "DNS:localhost,IP:127.0.0.1")
        plain = run_origin(resources)
        secure = run_origin(resources, tls=server_context(cert, key))
        port = lease_port(resources)
        app, process, log = launch(resources, engine, root, port, None, ca[1])
        http = f"{HOST}:{plain.server_port}"
        https = f"localhost:{secure.server_port}"
        for auth in ((), ("Proxy-Authorization: Basic d3Jvbmc=",)):
            path = "/standalone-open-" + str(len(plain.requests))
            with connect(port) as client:
                send(client, "GET", f"http://{http}{path}", http, *auth)
                assert response(client) == (200, path.encode())
            with connect(port) as raw:
                send(raw, "CONNECT", https, https, *auth)
                assert response(raw, "CONNECT")[0] == 200
                with ssl.create_default_context(cafile=str(ca[1])).wrap_socket(raw, server_hostname="localhost") as tls:
                    send(tls, "GET", path, https)
                    assert response(tls) == (200, path.encode())
        assert not any(row[2] for row in plain.requests + secure.requests)
        assert len(plain.requests) == len(secure.requests) == 2
        app.connection.shutdown(socket.SHUT_WR)
        process.wait(timeout=15)
        assert_clean_log(log)
    print("PASS standalone open HTTP and CONNECT with absent and supplied Proxy-Authorization")

    with ExitStack() as resources:
        root = fixture_root(resources, "mitten-listener-open-pair-")
        ca = make_ca(root, "ca")
        key, cert = issue_leaf(root, "open", ca, "DNS:localhost,IP:127.0.0.1")
        plain = run_origin(resources)
        secure = run_origin(resources, tls=server_context(cert, key))
        port = lease_port(resources)
        password = secrets.token_hex(32)
        token = base64.b64encode(f"mitten:{password}".encode()).decode()
        http = f"{HOST}:{plain.server_port}"
        https = f"localhost:{secure.server_port}"
        with stand_in(engine, root, "open-pair", plain.server_port, policy(), upstream_ca=ca[1],
                      with_listener=True) as (base, app, process):
            assert app.command("setListener", port=port, authentication="none")["ok"]
            with connect(port) as active:
                send(active, "GET", f"http://{http}/companion-open", http,
                     "Proxy-Authorization: Basic d3Jvbmc=")
                assert response(active) == (200, b"/companion-open")
                assert app.command("setListener", port=port, password=password)["ok"]
                assert not close_promptly(active)
            with connect(port) as client:
                send(client, "GET", f"http://{http}/protected-live", http)
                assert response(client)[0] == 407
            with connect(port) as client:
                send(client, "GET", f"http://{http}/protected-live", http,
                     "Proxy-Authorization: Basic " + token)
                assert response(client) == (200, b"/protected-live")
            assert app.command("setListener", port=port, authentication="none")["ok"]
            with connect(port) as raw:
                send(raw, "CONNECT", https, https)
                assert response(raw, "CONNECT")[0] == 200
                with ssl.create_default_context(cafile=str(ca[1])).wrap_socket(raw, server_hostname="localhost") as tls:
                    send(tls, "GET", "/companion-open", https)
                    assert response(tls) == (200, b"/companion-open")
            assert not any(row[2] for row in plain.requests + secure.requests)
            assert app.command("setListener", port=None)["ok"]
            protected_port = lease_port(resources)
            restart = app.command("setListener", port=protected_port, password=password)
            assert restart["ok"], restart
            with connect(protected_port) as client:
                send(client, "GET", f"http://{http}/protected-restart", http)
                assert response(client)[0] == 407
            with connect(protected_port) as client:
                send(client, "GET", f"http://{http}/protected-restart", http,
                     "Proxy-Authorization: Basic " + token)
                assert response(client) == (200, b"/protected-restart")
            assert app.command("setListener", port=None)["ok"]
            assert process.poll() is None
        assert [row[0] for row in plain.requests] == ["/companion-open", "/protected-live", "/protected-restart"]
    print("PASS companion open HTTP and CONNECT, live credential rotation and protected re-enable")


def coexistence(engine):
    """A long-lived All Apps fixture connection must survive port conflicts and toggles."""
    with ExitStack() as resources:
        root = fixture_root(resources, "mitten-listener-pair-")
        ca = make_ca(root, "ca")
        origin = run_origin(resources)
        port = lease_port(resources)
        password = secrets.token_hex(32)
        token = base64.b64encode(f"mitten:{password}".encode()).decode()
        address = f"{HOST}:{origin.server_port}"
        with stand_in(engine, root, "pair", origin.server_port, policy(), upstream_ca=ca[1],
                      with_listener=True) as (base, app, process), connect(base) as active:
            def control(path):
                send(active, "GET", path, address)
                assert response(active) == (200, path.encode())

            control("/before")
            conflict = app.command("setListener", port=origin.server_port, password=password)
            assert not conflict["ok"] and conflict["error"] == "addressInUse"
            control("/conflict")
            enabled = app.command("setListener", port=port, password=password)
            assert enabled["ok"], enabled.get("error")
            with connect(port) as client:
                send(client, "GET", f"http://{address}/alongside", address, "Proxy-Authorization: Basic " + token)
                assert response(client) == (200, b"/alongside")
                control("/during")
                assert app.command("setListener", port=None)["ok"]
                assert not close_promptly(client)
            with socket.socket() as probe:
                assert probe.connect_ex((HOST, port)) != 0
            control("/after")
            assert process.poll() is None
            assert [r[0] for r in origin.requests] == ["/before", "/conflict", "/alongside", "/during", "/after"]
        print("PASS listener conflict, enable, active socket closure and uninterrupted stand-in provider")


CONTINUATION, TEXT, BINARY, CLOSE, PING, PONG = 0, 1, 2, 8, 9, 10
WEB_SOCKET_PREVIEW = 16 * 1024


class WebSocketPeer:
    """The fixture's HTTP/1.1 WebSocket endpoints, with explicit control over fragmentation."""

    def __init__(self, connection, reader, client=False):
        self.connection, self.reader, self.client = connection, reader, client

    @staticmethod
    def masked(payload, mask):
        return bytes(byte ^ mask[index % 4] for index, byte in enumerate(payload))

    def encode_frame(self, opcode, payload, final=True):
        length = len(payload)
        if length >= 65536:
            length_code, extension = 127, length.to_bytes(8, 'big')
        elif length >= 126:
            length_code, extension = 126, length.to_bytes(2, 'big')
        else:
            length_code, extension = length, b''
        head = bytes([opcode | (0x80 if final else 0), length_code | (0x80 if self.client else 0)]) + extension
        if self.client:
            mask = os.urandom(4)
            head += mask
            payload = self.masked(payload, mask)
        return head + payload

    def send(self, opcode, payload, final=True):
        self.connection.sendall(self.encode_frame(opcode, payload, final))

    def read(self, count):
        data = self.reader.read(count)
        assert len(data) == count, (count, len(data))
        return data

    def frame(self):
        head = self.reader.read(2)
        if not head:
            raise EOFError("WebSocket peer disconnected")
        assert len(head) == 2, head
        flags, length = head
        assert flags & 0x70 == 0 and bool(length & 0x80) != self.client
        length &= 0x7f
        if length == 126:
            length = int.from_bytes(self.read(2), 'big')
        elif length == 127:
            length = int.from_bytes(self.read(8), 'big')
        mask = b'' if self.client else self.read(4)
        payload = self.read(length)
        return flags & 0x0f, self.masked(payload, mask) if mask else payload, bool(flags & 0x80)

    def message_frames(self):
        frames = [self.frame()]
        while not frames[-1][2]:
            frame = self.frame()
            assert frame[0] == CONTINUATION, frame[0]
            frames.append(frame)
        return frames

    def receive(self):
        frames = self.message_frames()
        return frames[0][0], b''.join(payload for _, payload, _ in frames)


def websocket(resources, port, auth, marker, app, tls, proxy_ca):
    """Join transcript and control events to plain WS and approved WSS Parcel upgrades."""
    received = {marker + suffix: [] for suffix in ('-a', '-b', '-pressure', '-peer-close', '-bursts')}
    first_socket_frames = []
    close_payload = (1000).to_bytes(2, 'big') + b'parcel pickup closed'
    disconnect_pending = b'parcel held at disconnect'
    disconnect_received = Event()
    origin_eof = Event()
    origin_close_trigger = b'close from the origin'
    origin_close_pending = b'parcel held at origin disconnect'
    origin_close_ready = Event()
    origin_close_eof = Event()

    class Echo(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *args):
            pass

        def do_GET(self):
            if self.path not in received or "Proxy-Authorization" in self.headers:
                self.send_error(400)
                return
            self.connection.settimeout(12)
            key = self.headers["Sec-WebSocket-Key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
            self.send_response(101)
            self.send_header("Connection", "Upgrade")
            self.send_header("Upgrade", "websocket")
            self.send_header("Sec-WebSocket-Accept", base64.b64encode(hashlib.sha1(key.encode()).digest()).decode())
            self.end_headers()
            self.close_connection = True
            peer = WebSocketPeer(self.connection, self.rfile)
            while True:
                try:
                    frames = peer.message_frames()
                except (EOFError, ConnectionResetError):
                    return
                opcode, payload = frames[0][0], b''.join(part for _, part, _ in frames)
                if opcode == CLOSE:
                    if self.path == marker + '-pressure':
                        # The relay has already sent Close to both peers. Verify it also
                        # closes this transport without a further write from the origin.
                        assert payload == close_payload
                        assert peer.reader.read(1) == b''
                        origin_eof.set()
                    else:
                        peer.send(CLOSE, payload)
                    return
                if opcode == PING:
                    peer.send(PONG, payload)
                    continue
                assert opcode in (TEXT, BINARY), opcode
                if opcode == TEXT:
                    payload.decode('utf-8')
                    if self.path == marker + '-a':
                        first_socket_frames.append(frames)
                received[self.path].append((opcode, payload))
                if payload == disconnect_pending:
                    disconnect_received.set()
                    continue
                if payload == origin_close_trigger:
                    peer.send(TEXT, origin_close_pending)
                    assert origin_close_ready.wait(6), 'Client did not confirm the origin message hold'
                    peer.send(CLOSE, close_payload)
                    self.connection.shutdown(socket.SHUT_WR)
                    assert peer.receive() == (CLOSE, close_payload)
                    assert peer.reader.read(1) == b''
                    origin_close_eof.set()
                    return
                peer.send(opcode, payload)

    plain = serve(resources, ThreadingHTTPServer((HOST, 0), Echo))
    secure = ThreadingHTTPServer((HOST, 0), Echo)
    secure.socket = tls.wrap_socket(secure.socket, server_side=True)
    serve(resources, secure)

    def transcript(flow_id):
        return [event['webSocket'] for event in app.seen()
                if event['type'] == 'websocket' and event.get('flowID') == flow_id]

    def event(flow_id, kind, sequence=None):
        return app.wait(lambda item: item['type'] == 'websocket' and item.get('flowID') == flow_id
                        and item['webSocket']['kind'] == kind
                        and (sequence is None or item['webSocket']['sequence'] == sequence))['webSocket']

    def upgrade(suffix, encrypted=False):
        client = resources.enter_context(connect(port, timeout=8))
        path = marker + suffix
        if encrypted:
            address = f"localhost:{secure.server_port}"
            send(client, "CONNECT", address, address, auth)
            assert response(client, "CONNECT")[0] == 200
            context = ssl.create_default_context(cafile=str(proxy_ca))
            client = resources.enter_context(context.wrap_socket(client, server_hostname="localhost"))
            url, target, headers = f"https://{address}{path}", path, ()
        else:
            address = f"{HOST}:{plain.server_port}"
            url = target = f"http://{address}{path}"
            headers = (auth,)
        send(client, "GET", target, address, *headers, "Connection: Upgrade", "Upgrade: websocket",
             "Sec-WebSocket-Version: 13", "Sec-WebSocket-Key: " + base64.b64encode(os.urandom(16)).decode())
        assert response(client)[0] == 101
        request = app.wait(lambda item: item['type'] == 'request' and item.get('url') == url)
        flow_id = request['flowID']
        reply = app.wait(lambda item: item['type'] == 'response' and item.get('flowID') == flow_id)
        assert reply['status'] == 101, reply['status']
        assert event(flow_id, 'open')['sequence'] == 0
        reader = resources.enter_context(client.makefile('rb'))
        return WebSocketPeer(client, reader, client=True), flow_id

    def control(flow_id, action, **fields):
        return app.ok('websocketControl', flowID=flow_id, webSocket=dict(action=action, **fields))

    def state(flow_id, name):
        return app.expect(lambda item: item['type'] == 'websocketControl' and item.get('flowID') == flow_id
                          and item['state'] == name)

    def encoded(payload):
        return base64.b64encode(payload).decode('ascii')

    def check_message(message, kind, from_client, payload, **flags):
        assert message['kind'] == kind and message['fromClient'] is from_client, message
        assert message['byteCount'] == len(payload)
        assert message['payload'] == encoded(payload[:WEB_SOCKET_PREVIEW])
        for flag in ('injected', 'edited', 'dropped'):
            assert message.get(flag, False) is flags.get(flag, False), (flag, message)

    def check_text_frames(frames, payload, count):
        assert len(frames) == count, [(opcode, len(chunk), final) for opcode, chunk, final in frames]
        for index, (opcode, chunk, final) in enumerate(frames):
            assert opcode == (TEXT if index == 0 else CONTINUATION) and chunk
            assert final == (index == count - 1)
        assert b''.join(chunk for _, chunk, _ in frames) == payload

    def check_hold(flow_id, payload, sequence, from_client):
        held = state(flow_id, 'held')
        assert held['expires'] > time.time(), held
        original = held['webSocket']
        assert original['sequence'] == sequence, original
        check_message(original, 'text', from_client, payload)
        assert all(row['sequence'] < sequence for row in transcript(flow_id))

    def hold(peer, flow_id, payload, sequence):
        control(flow_id, 'arm', fromClient=True)
        state(flow_id, 'armed')
        peer.send(TEXT, payload)
        check_hold(flow_id, payload, sequence, from_client=True)

    def close(peer, flow_id, code, reason):
        body = code.to_bytes(2, 'big') + reason.encode('utf-8')
        peer.send(CLOSE, body)
        assert peer.receive() == (CLOSE, body)
        finished = event(flow_id, 'close')
        assert (finished['code'], finished['reason']) == (code, reason), finished

    def check_transcript(flow_id, messages):
        rows = transcript(flow_id)
        assert [row['sequence'] for row in rows] == list(range(len(messages) + 2)), [
            (row['sequence'], row['kind']) for row in rows]
        assert rows[0]['kind'] == 'open' and rows[-1]['kind'] == 'close'
        assert all(row['timestamp'] > 0 for row in rows)
        for row, (kind, from_client, payload, flags) in zip(rows[1:-1], messages):
            check_message(row, kind, from_client, payload, **flags)

    first, first_id = upgrade('-a')
    second, second_id = upgrade('-b', encrypted=True)
    assert first_id != second_id

    # Leave an incomplete character after the first 4000 bytes. A pong proves the proxy
    # processed that unfinished message before the control injects traffic in the same direction.
    text = b'x' * 3999 + f"🛰 {marker}".encode('utf-8')
    first.send(TEXT, text[:4000], final=False)
    first.send(PING, b'before-continuation')
    pong = first.frame()
    assert pong == (PONG, b'before-continuation', True), pong
    assert len(transcript(first_id)) == 1
    injected = b'ping'
    # Arm before sending to provoke and inspect the echo on the same connection.
    control(first_id, 'arm', fromClient=False)
    state(first_id, 'armed')
    control(first_id, 'send', fromClient=True, kind='text', payload=encoded(injected))
    check_hold(first_id, injected, sequence=2, from_client=False)
    control(first_id, 'resume', sequence=2)
    state(first_id, 'idle')
    assert first.receive() == (TEXT, injected)
    check_text_frames(first_socket_frames[0], injected, 1)
    first.send(CONTINUATION, text[4000:])
    assert first.receive() == (TEXT, text)

    # Holding one socket leaves the other live. This binary payload is larger than the wire preview.
    original = b'original parcel update'
    replacement = b'y' * 3999 + '🛰 edited parcel'.encode('utf-8')
    hold(first, first_id, original, sequence=5)
    large = bytes(range(256)) * 64 + b'after preview limit'
    second.send(BINARY, large)
    assert second.receive() == (BINARY, large)
    assert received[marker + '-a'] == [(TEXT, injected), (TEXT, text)]
    assert app.refused('websocketControl', flowID=first_id, webSocket={
        'action': 'resume', 'sequence': 4, 'kind': 'text', 'payload': encoded(replacement),
    }) == 'notHeld'
    control(first_id, 'resume', sequence=5, kind='text', payload=encoded(replacement))
    state(first_id, 'idle')
    assert first.receive() == (TEXT, replacement)
    check_text_frames(first_socket_frames[2], replacement, 2)
    edited = event(first_id, 'text', sequence=5)
    assert edited['originalByteCount'] == len(original) and edited['byteCount'] == len(replacement)

    removed = b'drop this parcel update'
    hold(first, first_id, removed, sequence=7)
    control(first_id, 'drop', sequence=7)
    state(first_id, 'idle')
    following = b'parcel after drop'
    first.send(TEXT, following)
    assert first.receive() == (TEXT, following)
    assert received[marker + '-a'] == [(TEXT, injected), (TEXT, text), (TEXT, replacement), (TEXT, following)]

    close(first, first_id, 4000, 'parcel delivered')
    assert app.refused('websocketControl', flowID=first_id, webSocket={
        'action': 'send', 'fromClient': False, 'kind': 'text', 'payload': encoded(following),
    }) == 'notLive'
    binary_notice = b'\0parcel injection\xff'
    control(second_id, 'send', fromClient=False, kind='binary', payload=encoded(binary_notice))
    assert second.receive() == (BINARY, binary_notice)
    for copies in (1, 2):
        client_only = b'ping' * (1000 * copies)
        control(second_id, 'send', fromClient=False, kind='text', payload=encoded(client_only))
        frames = second.message_frames()
        check_text_frames(frames, client_only, copies)
        assert [chunk for _, chunk, _ in frames] == [b'ping' * 1000] * copies
    assert received[marker + '-b'] == [(BINARY, large)]
    close(second, second_id, 1000, 'parcel complete')

    check_transcript(first_id, [
        ('text', True, injected, {'injected': True}), ('text', False, injected, {}),
        ('text', True, text, {}), ('text', False, text, {}),
        ('text', True, replacement, {'edited': True}), ('text', False, replacement, {}),
        ('text', True, removed, {'dropped': True}),
        ('text', True, following, {}), ('text', False, following, {}),
    ])
    check_transcript(second_id, [
        ('binary', True, large, {}), ('binary', False, large, {}),
        ('binary', False, binary_notice, {'injected': True}),
        ('text', False, b'ping' * 1000, {'injected': True}),
        ('text', False, b'ping' * 2000, {'injected': True}),
    ])

    pressured, pressure_id = upgrade('-pressure')
    pending = b'parcel held under pressure'
    hold(pressured, pressure_id, pending, sequence=1)
    # Cross the 256 KiB transport budget with one message after the hold is acknowledged.
    backlog = bytes(range(256)) * 1536
    pressured.send(BINARY, backlog)
    state(pressure_id, 'idle')
    assert [pressured.receive(), pressured.receive()] == [(TEXT, pending), (BINARY, backlog)]
    assert received[marker + '-pressure'] == [(TEXT, pending), (BINARY, backlog)]
    check_message(event(pressure_id, 'text', sequence=1), 'text', True, pending)

    hold(pressured, pressure_id, disconnect_pending, sequence=5)
    pressured.send(CLOSE, close_payload)
    pressured.connection.shutdown(socket.SHUT_WR)
    state(pressure_id, 'idle')
    assert event(pressure_id, 'close')['sequence'] == 6
    assert pressured.receive() == (CLOSE, close_payload)
    assert pressured.reader.read(1) == b'', 'Client did not receive EOF after Close'
    assert origin_eof.wait(6), 'Origin did not receive EOF after Close'
    assert disconnect_received.wait(6), 'Origin did not receive the held message after transport EOF'
    assert received[marker + '-pressure'][-1] == (TEXT, disconnect_pending)
    check_message(event(pressure_id, 'text', sequence=5), 'text', True, disconnect_pending)

    peer_close, peer_close_id = upgrade('-peer-close')
    control(peer_close_id, 'arm', fromClient=False)
    state(peer_close_id, 'armed')
    peer_close.send(TEXT, origin_close_trigger)
    check_hold(peer_close_id, origin_close_pending, sequence=2, from_client=False)
    origin_close_ready.set()
    state(peer_close_id, 'idle')
    assert peer_close.receive() == (TEXT, origin_close_pending)
    assert peer_close.receive() == (CLOSE, close_payload)
    assert peer_close.reader.read(1) == b'', 'Client did not receive EOF after the origin initiated Close'
    assert origin_close_eof.wait(6), 'Origin did not receive both the Close reply and EOF'
    assert event(peer_close_id, 'close')['sequence'] == 3

    burst, burst_id = upgrade('-bursts')
    all_payloads = []
    for count, size in ((40, 4000), (20, 12000), (200, 32)):
        payloads = [f'{size}/{index} '.encode('ascii').ljust(size, b'x') for index in range(count)]
        all_payloads.extend(payloads)
        # Pause event reads while the complete burst and its echoes cross the live socket.
        with app.condition:
            burst.connection.sendall(b''.join(burst.encode_frame(TEXT, payload) for payload in payloads))
            for payload in payloads:
                assert burst.receive() == (TEXT, payload)
        event(burst_id, 'text', sequence=len(all_payloads) * 2)
    close(burst, burst_id, 1000, 'parcel bursts complete')
    assert received[marker + '-bursts'] == [(TEXT, payload) for payload in all_payloads]
    rows = transcript(burst_id)
    assert [row['sequence'] for row in rows] == list(range(len(all_payloads) * 2 + 2)), len(rows)
    assert rows[0]['kind'] == 'open' and rows[-1]['kind'] == 'close'
    for from_client in (True, False):
        direction = [row for row in rows[1:-1] if row['fromClient'] is from_client]
        assert len(direction) == len(all_payloads)
        for row, payload in zip(direction, all_payloads):
            check_message(row, 'text', from_client, payload)
    print(f"PASS {marker} WS and approved WSS, text frame boundaries, ordered bursts, bounded previews, controls, "
          "and release under same-socket pressure and disconnect")


def websocket_only(engine):
    with ExitStack() as resources:
        root = fixture_root(resources, "mitten-listener-ws-")
        with log_tail(root / "engine.log", "engine log tail (WebSocket listener)"):
            port = lease_port(resources)
            ca = make_ca(root, "parcel-ca")
            key, cert = issue_leaf(root, "parcel", ca, "DNS:localhost,IP:127.0.0.1")
            password = secrets.token_hex(32)
            auth = "Proxy-Authorization: Basic " + base64.b64encode(f"mitten:{password}".encode()).decode()
            app, process, log = launch(resources, engine, root, port, password, ca[1])
            app.ok("setPolicy", **policy(development=True, domains=["localhost"], revision=2))
            websocket(resources, port, auth, f"/parcel-{secrets.token_hex(6)}-ws", app, server_context(cert, key),
                      root / "conf/mitmproxy-ca-cert.pem")
            app.connection.shutdown(socket.SHUT_WR)
            process.wait(timeout=15)
            assert_clean_log(log)


def client_checks(root, port, password, https, marker, app, orbstack):
    """Opt-in client checks. Trust only the disposable proxy CA in each client."""
    ca = root / "conf/mitmproxy-ca-cert.pem"
    route = f'proxy-user = "mitten:{password}"\n'
    args = ["curl", "-q", "--config", "-", "--noproxy", "", "--max-time", "10", "-fsS"]
    paths = []
    for name in ["curl", "curl-h2", "jvm"] + (["orb"] if orbstack else []):
        path = marker + "-" + name
        url = f"https://{https}{path}"
        if name == "jvm":
            home = subprocess.check_output(["/usr/libexec/java_home", "-v", "21"], text=True).strip()
            trust = root / "parcel.p12"
            subprocess.run([Path(home) / "bin/keytool", "-importcert", "-noprompt", "-storetype", "PKCS12",
                            "-alias", "parcel", "-keystore", trust, "-storepass", "parcel-test", "-file", ca],
                           capture_output=True, check=True, timeout=15)
            repl = ROOT / "Fixtures/listener_client.clj"
            forms = (f"(load-file {json.dumps(str(repl))})\n(parcel-repl/install-authenticator)\n"
                     f'(parcel-repl/install-localhost-sni)\n(parcel-repl/fetch "{name}" "{url}")\n(shutdown-agents)\n')
            result = subprocess.run([
                "clojure", "-Srepro", f"-J-Dhttp.proxyHost={HOST}", f"-J-Dhttp.proxyPort={port}",
                f"-J-Dhttps.proxyHost={HOST}", f"-J-Dhttps.proxyPort={port}", "-J-Dhttp.nonProxyHosts=",
                "-J-Djdk.http.auth.tunneling.disabledSchemes=", f"-J-Djavax.net.ssl.trustStore={trust}",
                "-J-Djavax.net.ssl.trustStorePassword=parcel-test", "-M", "-r"
            ], input=forms, text=True, env=dict(os.environ, JAVA_HOME=home, PARCEL_PROXY_PASSWORD=password),
               cwd=root, capture_output=True, timeout=35, check=True)
            assert "parcel-repl jvm 200 " in result.stdout, "JDK 21 REPL did not return 200"
        else:
            if name == "orb":
                command = ["docker", "--context", "orbstack", "run", "--rm", "-i", "--pull=never", "--read-only",
                           "--mount", f"type=bind,src={ca},dst=/parcel-ca.pem,readonly", "--entrypoint", "curl",
                           "nginx:latest", *args[1:], "--proxy", f"http://host.docker.internal:{port}",
                           "--cacert", "/parcel-ca.pem", url]
            else:
                protocol = ["--http2", "-w", " %{http_version}"] if name == "curl-h2" else ["--http1.1"]
                command = [*args, *protocol, "--proxy", f"http://{HOST}:{port}", "--cacert", ca, url]
            result = subprocess.run(command, input=route, text=True, capture_output=True, timeout=25, check=True)
            assert result.stdout == (path + " 2" if name == "curl-h2" else path), result.stdout
        app.wait(lambda event: event["type"] == "request" and event.get("url") == url)
        paths.append(path)
        print(f"PASS explicit HTTPS client {path}")
    return paths


def exercise(engine, clients=False, orbstack=False):
    with ExitStack() as resources:
        root = fixture_root(resources, "mitten-listener-")
        port = lease_port(resources)
        ca = make_ca(root, "parcel-ca")
        key, cert = issue_leaf(root, "parcel", ca, "DNS:localhost,IP:127.0.0.1")
        plain = run_origin(resources)
        secure = run_origin(resources, tls=server_context(cert, key))
        password = secrets.token_hex(32)
        token = base64.b64encode(f"mitten:{password}".encode()).decode()
        auth = "Proxy-Authorization: Basic " + token
        file_mocks = {str(uuid4()): b"first file mock", str(uuid4()): b"second file mock"}
        app, process, log = launch(resources, engine, root, port, password, ca[1], mock_bodies=file_mocks)
        marker = f"/parcel-{secrets.token_hex(6)}"
        http = f"{HOST}:{plain.server_port}"
        https = f"localhost:{secure.server_port}"

        for fields in ((), ("Proxy-Authorization: Basic d3Jvbmc=",)):
            for method, target, host in (("GET", f"http://{http}/denied", http), ("CONNECT", https, https)):
                with connect(port) as client:
                    send(client, method, target, host, *fields)
                    assert response(client, method)[0] == 407
        assert not plain.peers and not secure.peers, "Rejected client reached an origin"
        with connect(port) as client:
            send(client, "GET", f"http://{http}/mismatch", https, auth)
            assert response(client)[0] == 403
        with connect(port) as client:
            send(client, "CONNECT", f"{HOST}:{port}", f"{HOST}:{port}", auth)
            assert response(client, "CONNECT")[0] == 403
        assert not plain.peers and not secure.peers

        path = marker + "-http"
        url = f"http://{http}{path}"
        with connect(port) as client:
            send(client, "GET", url, http, auth)
            assert response(client) == (200, path.encode())
        row = app.wait(lambda e: e["type"] == "request" and e.get("url") == url)
        assert row.get("destination") == http and not row.get("origin")
        rule = dict(id="listener-mock", scope="anyApp", enabled=True,
                    match=dict(kind="exact", method="GET", url=url),
                    action=dict(mock=dict(status=503, headers=[], body="unavailable")))
        app.ok("setRules", policyRevision=1, rules=[rule])
        with connect(port) as client:
            send(client, "GET", url, http, auth)
            assert response(client) == (503, b"unavailable")
        app.wait(lambda e: e.get("mocked") and e.get("url") == url)
        assert [r[0] for r in plain.requests] == [path]
        mapped = run_origin(resources)
        rewrite = dict(mapRemote=f"http://{HOST}:{mapped.server_port}", destinationPath=marker + "-mapped")
        app.ok("setRules", policyRevision=1, rules=[dict(rule, id="listener-map", action=rewrite)])
        with connect(port) as client:
            send(client, "GET", url, http, auth)
            assert response(client) == (200, (marker + "-mapped").encode())
        assert [r[0] for r in mapped.requests] == [marker + "-mapped"]
        hold = dict(rule, id="listener-hold", action={"break": ["request"]})
        app.ok("setRules", policyRevision=1, rules=[hold])
        with connect(port) as client:
            send(client, "GET", url, http, auth)
            paused = app.expect(lambda e: e["type"] == "paused" and e["phase"] == "request")
            assert [r[0] for r in plain.requests] == [path]
            app.ok("resume", flowID=paused["flowID"], phase="request")
            app.released(paused["flowID"], "resume")
            assert response(client) == (200, path.encode())
        app.ok("setRules", policyRevision=1, rules=[])
        upload = b"Parcel upload" * 8192
        with connect(port) as client:
            send(client, "POST", url, http, auth, f"Content-Length: {len(upload)}", body=upload)
            assert response(client, "POST") == (200, upload)
        assert [r[3] for r in plain.requests] == ["GET", "GET", "POST"]
        def tunnel(trust, suffix, server_name="localhost", status=200, payload=None):
            raw = resources.enter_context(connect(port))
            send(raw, "CONNECT", https, https, auth)
            assert response(raw, "CONNECT")[0] == 200
            context = ssl.create_default_context(cafile=str(trust))
            client = resources.enter_context(context.wrap_socket(raw, server_hostname=server_name))
            path = marker + suffix
            send(client, "GET", path, https)
            assert response(client) == (status, path.encode() if payload is None else payload)
            return client

        # A client trusting only the origin must work before approval and again after revocation.
        tunnel(ca[1], "-opaque").close()
        app.ok("setPolicy", **policy(development=True, domains=["localhost"], revision=2))
        # An IP SAN allows certificate verification without sending a DNS name in ClientHello.
        tunnel(ca[1], "-no-sni", HOST).close()
        proxy_ca = root / "conf/mitmproxy-ca-cert.pem"
        inspected = tunnel(proxy_ca, "-approved")
        app.wait(lambda e: e["type"] == "request" and e.get("url") == f"https://{https}{marker}-approved")
        websocket(resources, port, auth, marker + "-ws", app, server_context(cert, key), proxy_ca)
        extra = client_checks(root, port, password, https, marker, app, orbstack) if clients else []
        http_mock = f"http://{http}{marker}-file-http"
        https_mock = f"https://{https}{marker}-file-https"
        rules = []
        for (target, method, status), (name, payload) in zip(
                [(http_mock, "POST", 201), (https_mock, "GET", 202)], file_mocks.items()):
            reference = dict(name=name, bytes=len(payload), sha256=hashlib.sha256(payload).hexdigest(), mode="editable")
            rules.append(dict(rule, id=str(uuid4()), match=dict(kind="exact", method=method, url=target),
                              action=dict(mock=dict(status=status, headers=[], bodyFile=reference))))
        app.ok("setRules", policyRevision=2, rules=rules)
        first, second = file_mocks.values()
        with connect(port) as client:
            send(client, "POST", http_mock, http, auth, "Content-Length: 1", body=b"x")
            assert response(client, "POST") == (201, first)
        tunnel(root / "conf/mitmproxy-ca-cert.pem", "-file-https", status=202, payload=second).close()
        for saved in rules:
            row = app.wait(lambda e: e.get("mocked") and e.get("url") == saved["match"]["url"])
            assert row["ruleDecision"]["id"] == saved["id"] and row["ruleDecision"]["outcome"] == "prepared"
        assert [r[0] for r in plain.requests] == [path, path, path]
        app.ok("setPolicy", **policy(development=True, revision=3))
        assert not close_promptly(inspected)
        tunnel(ca[1], "-revoked").close()
        assert [r[0] for r in secure.requests] == [
            marker + "-opaque", marker + "-no-sni", marker + "-approved", *extra, marker + "-revoked"]
        assert not any(r[2] for r in plain.requests + mapped.requests + secure.requests), "Proxy credentials reached origin"
        app.connection.shutdown(socket.SHUT_WR)
        process.wait(timeout=15)
        output = assert_clean_log(log)
        events = json.dumps(app.seen())
        assert all(secret not in events and secret not in output for secret in (token, password))
        assert all(path not in events for path in (
            marker + "-opaque", marker + "-no-sni", marker + "-revoked", "/denied", "/mismatch"))
        print(f"PASS {marker} auth, inline and file mocks, map, breakpoint, streamed POST, opaque TLS, approved HTTPS and revocation")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("engine")
    parser.add_argument("--clients", action="store_true", help="also run host curl and JDK 21 Clojure")
    parser.add_argument("--orbstack", action="store_true", help="also run clients and container curl in OrbStack")
    parser.add_argument("--websocket-only", action="store_true", help="run only the Parcel WebSocket transcript and controls")
    args = parser.parse_args()
    if args.websocket_only:
        websocket_only(args.engine)
    else:
        open_mode(args.engine)
        exercise(args.engine, args.clients or args.orbstack, args.orbstack)
        coexistence(args.engine)
