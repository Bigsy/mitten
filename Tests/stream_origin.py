"""Exercise live SSE and NDJSON previews through the pinned engine and a controlled Parcel origin.

Each chunk is held at the origin until the client has read its original bytes and the app's
socket has received the corresponding live preview. No timer determines whether a stream is
still open. The fixture also checks complete and interrupted bodies with the encrypted spool
reader used by the other wire tests.
"""
import argparse
import base64
import contextlib
import gzip
import http.client
import http.server
from pathlib import Path
import secrets
import socket
import subprocess
import threading

from body_origin import App, OriginServer
from origin_helpers import (DEFAULT_LIMITS, ENGINE_HOOKS, assert_clean_log, event_listener, fixture_root,
                            http_client, lease_port, log_tail, serve, spawn_engine)
from spool_reader import SpoolReader, disk_size

WINDOW = 32 * 1024
BODY_LIMIT = 64 * 1024
TIMEOUT = 10


class ParcelReply:
    def __init__(self, parts, content_type, encoding=None, *, abrupt=False, cancelled=False, tail=b""):
        self.parts = parts
        self.content_type = content_type
        self.encoding = encoding
        self.abrupt = abrupt
        self.cancelled = cancelled
        self.tail = tail
        self.gates = [threading.Event() for _ in parts]
        self.finished = threading.Event()
        self.data = b"".join(parts) + tail

    def release(self):
        for gate in self.gates:
            gate.set()


def origin_handler(replies):
    class Origin(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def do_GET(self):
            marker = self.headers["X-Mitten-Test"]
            reply, expected_headers = replies[(self.path, marker)]
            assert all(self.headers[name] == value for name, value in expected_headers.items()), self.path
            self.send_response(200)
            self.send_header("Content-Type", reply.content_type)
            self.send_header("X-Mitten-Test", marker)
            if reply.encoding:
                self.send_header("Content-Encoding", reply.encoding)
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            try:
                for part, gate in zip(reply.parts, reply.gates):
                    self.wfile.write(b"%x\r\n" % len(part) + part + b"\r\n")
                    self.wfile.flush()
                    assert gate.wait(3 * TIMEOUT), f"Origin gate not released: {self.path}"
                if reply.tail:
                    self.wfile.write(b"%x\r\n" % len(reply.tail) + reply.tail + b"\r\n")
                if reply.abrupt or reply.cancelled:
                    # Missing the final zero chunk is an interrupted, rather than complete, response.
                    self.close_connection = True
                    self.connection.shutdown(socket.SHUT_WR)
                else:
                    self.wfile.write(b"0\r\n\r\n")
            except OSError:
                if not reply.cancelled:
                    raise
            finally:
                reply.finished.set()

        def log_message(self, *_):
            pass

    return Origin


def terminal(app, flow, kind):
    return app.wait(lambda event: event["type"] == kind and event.get("flowID") == flow, timeout=TIMEOUT)


def flow_events(app, flow):
    return [event for event in app.seen() if event.get("flowID") == flow]


def window_bytes(event):
    return base64.b64decode(event["streamWindow"]["data"], validate=True)


def live_window(app, flow, format_, data):
    event = app.wait(lambda e: e.get("flowID") == flow and e["type"] == "preview" and "streamWindow" in e
                     and e["streamWindow"]["offset"] + len(window_bytes(e)) == len(data), timeout=TIMEOUT)
    check_window(event, format_, data)
    return event


def check_window(event, format_, data):
    window = event["streamWindow"]
    offset = window["offset"]
    raw = window_bytes(event)
    assert event["type"] == "preview" and window["format"] == format_, event
    assert type(offset) is int and offset >= 0, offset
    end = offset + len(raw)
    assert 0 < end <= len(data), (offset, len(raw), len(data))
    assert len(raw) == min(end, WINDOW) and offset == max(0, end - WINDOW), (offset, len(raw))
    assert raw == data[offset:end], (format_, offset, end)
    return end


def check_windows(app, flow, format_, data, kind="response", visible_end=None):
    previous = 0
    count = 0
    ended = False
    terminals = []
    for event in app.seen():
        if event["type"] == "stored" and any(body["flowID"] == flow and body["side"] == "response"
                                              for body in event["bodies"]):
            ended = True
        if event.get("flowID") != flow:
            continue
        if event["type"] in ("response", "error"):
            ended = True
            terminals.append(event["type"])
            assert event.get("streamEnd") == {"format": format_, "byteCount": len(data)}, event
        else:
            assert "streamEnd" not in event, event
        if "streamWindow" in event:
            assert not ended, "A stream window arrived after its terminal event"
            end = check_window(event, format_, data)
            assert end >= previous, (previous, end)
            previous = end
            count += 1
    assert terminals == [kind], terminals
    expected_end = len(data) if visible_end is None else visible_end
    assert count and previous == expected_end, (format_, count, previous, expected_end)


def ordinary_preview(app, flow, data, minimum=1):
    event = app.wait(lambda e: e.get("flowID") == flow and e["type"] == "preview" and
                     len(e.get("response", {}).get("body", {}).get("text", "").encode()) >= minimum,
                     timeout=TIMEOUT)
    body = event["response"]["body"]
    assert body["kind"] == "text" and body["truncated"] and body.get("replayUTF8") is not True, body
    text = body["text"].encode()
    assert 0 < len(text) <= BODY_LIMIT and data.startswith(text), (len(text), len(data))
    return event


def exercise(engine, resources, root):
    replies = {}
    verified = []
    server = serve(resources, OriginServer(("127.0.0.1", 0), origin_handler(replies)))
    marker = "parcel-stream-" + secrets.token_hex(6)
    print(f"Parcel wire marker={marker}", flush=True)
    spool_key = secrets.token_bytes(32)
    spool = root / "spool"
    spool.mkdir(mode=0o700)
    reader = resources.enter_context(SpoolReader(engine))
    listener = event_listener(resources, root / "events", timeout=30)
    port = lease_port(resources)
    mode = f"reverse:http://127.0.0.1:{server.server_address[1]}@127.0.0.1:{port}"
    loss_prefix = b"id: 1\ndata: held parcel\n\n"
    loss_tail = b"id: 2\ndata: delivered despite optional loss\n\n"
    harness = root / "hooks.py"
    harness.write_text(
        "import base64, runpy, threading\n" + ENGINE_HOOKS +
        f"module, bridge = engine_hooks['make_bridge']({marker!r}, {str(root)!r})\n"
        "# Inject a busy event socket only for the marked flow after its first window.\n"
        "send_optional = bridge.send_optional\n"
        "def lose_window(kind, **fields):\n"
        "    flow = bridge.followed.get(fields.get('flowID'))\n"
        "    window = fields.get('streamWindow')\n"
        f"    if kind == 'preview' and window and flow and flow.request.headers.get('X-Mitten-Test') == {marker + '-sse-final-window-loss'!r}:\n"
        "        end = window['offset'] + len(base64.b64decode(window['data']))\n"
        f"        if end > {len(loss_prefix)}:\n"
        "            bridge.send('fixtureDroppedWindow', flowID=flow.id, byteCount=end, final=flow.id not in bridge.stream_windows)\n"
        "            return False\n"
        "    return send_optional(kind, **fields)\n"
        "bridge.send_optional = lose_window\n"
        "globals().update(engine_hooks['hooks'](bridge, 'requestheaders', 'request', 'responseheaders', "
        "'response', 'done', 'client_disconnected'))\n"
        "# Model a runtime ending a flow without calling its usual terminal error hook.\n"
        "def error(flow):\n"
        f"    if flow.request.headers.get('X-Mitten-Test') == {marker + '-ndjson-client-cancel-nohook'!r}:\n"
        "        if not flow.metadata.get('mitten_stream_terminated'):\n"
        "            return\n"
        "    bridge.error(flow)\n"
        "def running():\n"
        f"    engine_hooks['serve_events'](bridge, {str(root / 'events')!r})\n"
        f"    bridge.open_spool({str(spool)!r}, {DEFAULT_LIMITS!r}, module['read_spool_key']())\n"
        "    threading.Thread(target=bridge.watch_parent, daemon=True).start()\n"
        "    bridge.send('ready', **({'spool': module['SPOOL_VERSION']} if bridge.spool else {}))\n")
    proxy = spawn_engine(resources, [
        engine, "--mode", mode, "--set", "stream_large_bodies=64k", "--set", "store_streamed_bodies=false",
        "--set", f"confdir={root / 'conf'}", "-s", harness], root / "engine.log", stdin=subprocess.PIPE)
    proxy.stdin.write(spool_key)
    proxy.stdin.close()
    app = App(resources.enter_context(listener.accept()[0]))
    ready = app.wait(lambda e: e["type"] == "ready", timeout=30)
    assert ready.get("spool") == 2 and ready.get("sessionID") == marker, ready

    @contextlib.contextmanager
    def request(name, plan, *, same_url_as=None, **headers):
        label = f"{marker}-{name}"
        path = f"/v1/parcel/events?marker={marker}-{same_url_as or name}"
        replies[(path, label)] = plan, headers
        client = http_client(port, timeout=TIMEOUT)
        try:
            client.request("GET", path, headers={"X-Mitten-Test": label, **headers})
            event = app.wait(lambda e: e["type"] == "request" and
                             ["X-Mitten-Test", label] in e.get("request", {}).get("headers", []))
            flow = event["flowID"]
            downstream = client.sock
            with client.getresponse() as response:
                assert (response.status, response.getheader("X-Mitten-Test")) == (200, label), label
                yield response, downstream, flow
        finally:
            plan.release()
            client.close()

    def assert_held(plan, index, flow):
        assert not plan.gates[index].is_set() and not plan.finished.is_set(), "Origin ended without the handshake"
        assert not any(e["type"] in ("response", "error") for e in flow_events(app, flow)), flow

    def verify_spool(flow, expected, complete=True, encoding=None):
        record = app.stored(flow, "response")
        assert record["complete"] is complete and record.get("encoding") == encoding, record
        if not complete:
            assert record.get("reason") == "interrupted", record
        file = spool / f"{flow}.response"
        retained = reader.read(file, spool_key)
        assert record["bytes"] == len(retained) and record["diskBytes"] == disk_size(len(retained)) == file.stat().st_size, record
        if complete:
            assert retained == expected, flow
        else:
            assert retained and expected.startswith(retained), flow
        return retained

    def verify_stream(name, format_, plan, *, visible_end=None, **headers):
        with request(name, plan, **headers) as (response, _, flow):
            received = b""
            for index, part in enumerate(plan.parts):
                # Read exactly the bytes in the currently released chunk. If the addon
                # buffered a small indefinite response, this read or getresponse() times out.
                actual = response.read(len(part))
                assert actual == part, (name, index, len(actual), len(part))
                received += actual
                live_window(app, flow, format_, received)
                if index == 0:
                    # Existing body preview still appears separately or alongside the new window.
                    # Its text can be lossy on a split UTF-8 sequence, so the byte proof is above.
                    if received.isascii():
                        ordinary_preview(app, flow, received)
                if index > 0 and len(received) >= BODY_LIMIT:
                    ordinary_preview(app, flow, received, minimum=BODY_LIMIT)
                assert_held(plan, index, flow)
                plan.gates[index].set()
            # A tail sent directly before chunked EOF exercises the pending final preview.
            tail = response.read()
            assert tail == plan.tail, name
            received += tail
            assert received == plan.data, name
        final = terminal(app, flow, "response")
        assert "streamWindow" not in final and final["response"]["body"]["kind"] == "unavailable", name
        # Both kinds of evidence share one terminal frame, even after the last optional update is lost.
        assert final["timing"]["responseEnd"] == final["ended"], final
        assert final["started"] <= final["timing"]["responseStart"] <= final["ended"], final
        assert final["response"]["body"].get("replayUTF8") is not True, name
        verify_spool(flow, plan.data, encoding=plan.encoding)
        check_windows(app, flow, format_, plan.data, visible_end=visible_end)
        verified.append((flow, format_, plan.data, "response", visible_end))
        print(f"PASS {marker}-{name}: {len(received)} original bytes, live {format_} window at every held chunk, complete spool", flush=True)
        return flow

    sse = "id: 1\r\nevent: parcel\r\ndata: delivered 📦\r\n\r\n".encode()
    ndjson = '{"id":1,"state":"delivered 📦"}\n'.encode()
    formats = (("sse", "Text/Event-Stream; charset=UTF-8", sse),
               ("ndjson", "application/x-ndjson", ndjson))
    for format_, content_type, document in formats:
        split = document.index("📦".encode()) + 2
        verify_stream(f"{format_}-split", format_, ParcelReply([document[:split], document[split:]], content_type))
        # Keep the window advancing after the ordinary 64 KiB preview has filled.
        # Distinct record numbers distinguish the newest bytes from any earlier prefix.
        if format_ == "sse":
            bulk = b"".join(f"id: {i}\ndata: {'x' * 91}\n\n".encode() for i in range(2, 1550))
        else:
            bulk = b"".join(f'{{"id":{i},"note":"{"x" * 91}"}}\n'.encode() for i in range(2, 1550))
        first = b"id: 1\ndata: parcel\n\n" if format_ == "sse" else b'{"id":1,"note":"parcel"}\n'
        verify_stream(f"{format_}-rolling", format_,
                      ParcelReply([first, bulk[:90 * 1024], bulk[90 * 1024:]], content_type))

    # Abrupt origin EOF leaves an interrupted spool and an error, with no synthetic event bytes.
    partial = sse + b"data: unfinished " + "📦".encode()[:2]
    plan = ParcelReply([partial], "text/event-stream", abrupt=True)
    with request("sse-origin-eof", plan) as (response, _, old_flow):
        assert response.read(len(partial)) == partial
        live_window(app, old_flow, "sse", partial)
        assert_held(plan, 0, old_flow)
        plan.gates[0].set()
        try:
            assert response.read() == b""
        except (http.client.IncompleteRead, ConnectionResetError) as error:
            assert not getattr(error, "partial", b""), error
    terminal(app, old_flow, "error")
    assert verify_spool(old_flow, partial, complete=False) == partial
    check_windows(app, old_flow, "sse", partial, kind="error")
    verified.append((old_flow, "sse", partial, "error", None))
    print(f"PASS {marker}-sse-origin-eof: interrupted origin, held prefix retained", flush=True)

    # Reconnect to the same URL with the SSE resume header, a fresh flow and independent byte offsets.
    new_event = b"id: 2\ndata: next parcel\n\n"
    new_flow = verify_stream("sse-reconnect", "sse",
                             ParcelReply([new_event], "text/event-stream", tail=b"id: 3\ndata: received\n\n"),
                             same_url_as="sse-origin-eof", **{"Last-Event-ID": "1"})
    assert new_flow != old_flow, (new_flow, old_flow)

    # Simulate optional final window loss on the event socket; the mandatory terminal
    # frame must still certify the observed byte count, including bytes the app never saw.
    flow = verify_stream("sse-final-window-loss", "sse",
                         ParcelReply([loss_prefix], "text/event-stream", tail=loss_tail),
                         visible_end=len(loss_prefix))
    dropped = app.wait(lambda e: e["type"] == "fixtureDroppedWindow" and e.get("flowID") == flow and e["final"])
    assert dropped["byteCount"] == len(loss_prefix + loss_tail), dropped
    print(f"PASS {marker}-sse-final-window-loss: mandatory streamEnd reports {dropped['byteCount']} bytes with "
          f"only {len(loss_prefix)} live bytes received", flush=True)

    # Client leaves a held stream without receiving further bytes. Keep the upstream open until
    # the engine marks the spool interrupted, then close the disposable test origin connection.
    for name in ("ndjson-client-cancel", "ndjson-client-cancel-nohook"):
        plan = ParcelReply([ndjson], "application/ndjson", cancelled=True)
        with request(name, plan) as (response, downstream, flow):
            assert response.read(len(ndjson)) == ndjson
            live_window(app, flow, "ndjson", ndjson)
            assert_held(plan, 0, flow)
            downstream.shutdown(socket.SHUT_RDWR)
            response.close()
            final = terminal(app, flow, "error")
            assert not plan.gates[0].is_set() and not plan.finished.is_set(), "Terminal error waited for the origin"
            if name.endswith("-nohook"):
                assert final["reason"] in ("Client disconnected before the response ended.",
                                           "Response interrupted before it ended."), final
            assert verify_spool(flow, ndjson, complete=False) == ndjson
            assert not plan.finished.is_set(), "Client cancellation was only noticed when the origin ended"
        check_windows(app, flow, "ndjson", ndjson, kind="error")
        verified.append((flow, "ndjson", ndjson, "error", None))
        print(f"PASS {marker}-{name}: terminal error while origin held, prefix retained", flush=True)

    # An ordinary small response still uses the existing buffered body event and complete spool.
    buffered = b'{"state":"ordinary parcel"}'
    plan = ParcelReply([buffered], "application/json")
    plan.release()
    with request("ordinary-buffered", plan) as (response, _, flow):
        assert response.read() == buffered
    final = terminal(app, flow, "response")
    snapshot = final["response"]["body"]
    assert snapshot["kind"] == "text" and snapshot["text"].encode() == buffered and snapshot["replayUTF8"], snapshot
    verify_spool(flow, buffered)
    assert not any(e["type"] == "preview" or "streamWindow" in e or "streamEnd" in e
                   for e in flow_events(app, flow)), flow
    print(f"PASS {marker}-ordinary-buffered: complete replayable body and spool, no previews", flush=True)

    # Both controls take the ordinary streamed body path, so the absence of a live event
    # window cannot be explained by the body having stayed below the streaming threshold.
    unrelated = (b'{"state":"ordinary parcel"}\n' * 4000)
    compressed_plain = b"data: " + base64.b64encode(secrets.token_bytes(110 * 1024)) + b"\n\n"
    compressed = gzip.compress(compressed_plain)
    for name, body, plain, content_type, encoding in (
        ("ordinary-json", unrelated, unrelated, "application/json", None),
        ("gzip-sse", compressed, compressed_plain, "text/event-stream", "gzip"),
    ):
        assert len(body) > BODY_LIMIT, name
        # Hold after enough has arrived to trigger the standard mitmproxy streaming path.
        plan = ParcelReply([body], content_type, encoding)
        with request(name, plan) as (response, _, flow):
            assert response.read(len(body)) == body, name
            ordinary_preview(app, flow, plain, minimum=BODY_LIMIT)
            assert_held(plan, 0, flow)
            plan.gates[0].set()
            assert response.read() == b""
        terminal(app, flow, "response")
        verify_spool(flow, body, encoding=encoding)
        assert not any("streamWindow" in e or "streamEnd" in e for e in flow_events(app, flow)), name
        print(f"PASS {marker}-{name}: ordinary preview and spool unchanged, no stream windows", flush=True)

    # Flush acts as an ordering barrier for the event socket before checking the stopped flow.
    app.send_command(marker, "flush")
    answer = app.wait(lambda e: e["type"] == "answer" and e.get("id") == marker, timeout=TIMEOUT)
    assert answer["ok"], answer
    for flow, format_, data, kind, visible_end in verified:
        check_windows(app, flow, format_, data, kind, visible_end)
    events = app.seen()
    expected_flows = {flow for flow, *_ in verified}
    for field in ("streamWindow", "streamEnd"):
        published = [event for event in events if field in event]
        assert {event.get("flowID") for event in published} == expected_flows, field
        assert all(event.get("sessionID") == marker and event.get("v") == 1 for event in published), field
    assert_clean_log(root / "engine.log", proxy)


def run(engine):
    with contextlib.ExitStack() as resources:
        root = fixture_root(resources, "mitten-stream-")
        with log_tail(root / "engine.log", "stream engine log tail"):
            exercise(engine, resources, root)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("engine", type=Path)
    run(parser.parse_args().engine.resolve())
