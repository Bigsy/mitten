"""Capture everything, slice (a): the classifier and the domain-only certificate against the pinned layers.

Runs inside the pinned mitmdump (Tests/run_engine_tests.py), so mitmproxy's own NextLayer, TLS and TCP
layers, TlsConfig and certificate store are the real ones.
"""
import asyncio
from hashlib import sha256
import json
from pathlib import Path
import ssl
import struct
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch
from urllib.parse import unquote
from uuid import uuid4

import idna
from mitmproxy import connection, ctx, http, websocket
from mitmproxy.addons import next_layer as stock
from mitmproxy.net.http import http1
from mitmproxy.proxy import commands, context as proxy_context, events, layer, layers, mode_specs
from mitmproxy.proxy.mode_servers import ProxyConnectionHandler
from mitmproxy.proxy.layers import modes
from mitmproxy.proxy.layers import websocket as websocket_layer
from mitmproxy import tls
from wsproto import Connection, ConnectionType
from wsproto.events import BytesMessage

from bridge_test_support import load_script, record_sends

# The real mitmproxy, not the unit tests' stub: these tests check the addon against the pinned layers.
bridge = load_script("mitten_events_engine_capture", "Engine/mitten_events.py")
from mitten_bodies import body_encoding, describe_body
from mitten_common import field_pairs, headers as captured_headers
from mitten_spool import MockBodyInput, StreamPreview
from mitten_websocket import WEBSOCKET_QUEUE_EVENTS, WebSocketQueue, install_websocket_relay


class CapturedMessageTests(unittest.TestCase):
    def test_websocket_text_fragments_use_only_real_split_points(self):
        self.addCleanup(install_websocket_relay({}))
        for lengths in ([], [1, 2]):
            for size in (0, 1, 2, 10, 3999, 4000, 4001, 4002, 8000, 8001):
                with self.subTest(size=size, original=lengths):
                    content = b"x" * size
                    parts = list(websocket_layer.Fragmentizer([bytes(n) for n in lengths], True)(content))
                    expected = [content[i:i + 4000] for i in range(0, size, 4000)] or [b""]
                    self.assertEqual([part.data.encode() for part in parts], expected)
                    self.assertEqual([part.message_finished for part in parts],
                                     [False] * (len(expected) - 1) + [True])
        # An equal-size edit may move a Unicode scalar across the old fragment boundary.
        content = b"x" * 3999 + "🚀".encode() + b"!"
        for lengths in ([], [4000, 4]):
            parts = list(websocket_layer.Fragmentizer([bytes(n) for n in lengths], True)(content))
            self.assertEqual([part.message_finished for part in parts], [False, True])
            self.assertEqual("".join(part.data for part in parts).encode(), content)

    def test_websocket_large_last_message_is_released_after_forwarding(self):
        self.addCleanup(install_websocket_relay({}))
        context = make_context()
        flow = http.HTTPFlow(context.client, context.server, live=True)
        flow.response = http.Response.make(101)
        flow.websocket = websocket.WebSocketData()
        relay = websocket_layer.WebsocketLayer(context, flow)
        started, = relay.handle_event(events.Start())
        self.assertIsInstance(started, websocket_layer.WebsocketStartHook)
        self.assertEqual(list(relay.handle_event(events.HookCompleted(started))), [])

        payload = bytes(range(256)) * 256
        client, server = Connection(ConnectionType.CLIENT), Connection(ConnectionType.SERVER)
        outgoing = client.send(BytesMessage(payload))
        message_hook, = relay.handle_event(events.DataReceived(context.client, outgoing))
        self.assertIsInstance(message_hook, websocket_layer.WebsocketMessageHook)
        self.assertEqual(flow.websocket.messages[-1].content, payload)
        forwarded, = relay.handle_event(events.HookCompleted(message_hook))
        self.assertIsInstance(forwarded, commands.SendData)
        server.receive_data(forwarded.data)
        received, = server.events()
        self.assertEqual(received.data, payload)
        self.assertEqual(flow.websocket.messages, [])

    def test_capture_header_and_trailer_limits_keep_the_ordered_prefix(self):
        cases = [
            [(b"X", b"v")] * 128,
            [(b"X", b"\xe9" * (bridge.HEADER_LIMIT - 9))],
        ]
        for exact in cases:
            with self.subTest(fields=len(exact)):
                expected = [[name.decode("latin-1"), value.decode("latin-1")] for name, value in exact]
                self.assertEqual(field_pairs(exact), (expected, False))
                self.assertEqual(field_pairs([*exact, (b"X", b"")]), (expected, True))
        self.assertEqual(field_pairs([(b"X", b"v" * (bridge.HEADER_LIMIT - 8)), (b"Y", b"v")]), ([], True))

    def test_duplicate_content_type_uses_the_last_field_for_previews_and_storage(self):
        first = "application/json; charset=us-ascii"
        last = "application/json; charset=iso-8859-1"
        text = '{"password":"DUMMY_DUPLICATE","label":"café"}'
        wire = text.encode("latin-1")
        for padding in ([], [(b"X", b"v")] * 127):
            with self.subTest(padding_count=len(padding)):
                fields = [(b"content-type", first.encode("ascii")), *padding, (b"Content-Type", last.encode("ascii"))]
                message = http.Response.make(200, wire, fields)
                captured = captured_headers(message)
                expected = [["content-type", first]]
                if padding:
                    expected.extend([["X", "v"]] * 127)
                else:
                    expected.extend([["Content-Type", last], ["content-length", str(len(wire))]])
                self.assertEqual(captured["headers"], expected)
                self.assertEqual(captured.get("headersTruncated", False), bool(padding))
                buffered = bridge.body(message)
                self.assertEqual(buffered, {"kind": "text", "text": text, "mime": "application/json", "contentType": last,
                                            "byteCount": len(wire), "truncated": False, "replayUTF8": False})
                preview = StreamPreview(SimpleNamespace(), message)
                self.assertEqual(describe_body(preview.headers, wire, streaming=True), dict(buffered, truncated=True))
                self.assertEqual(body_encoding(message), ("", last))


class WebSocketPressureTests(unittest.IsolatedAsyncioTestCase):
    async def test_cancelled_parked_reader_closes_only_its_own_transport(self):
        context = make_context()
        queues = {}
        self.addCleanup(install_websocket_relay(queues))
        for peer in (context.client, context.server):
            for replaced in (False, True):
                parked = asyncio.Event()
                command = SimpleNamespace(flow=SimpleNamespace())
                queues[context.client.id] = WebSocketQueue(command, 0, WEBSOCKET_QUEUE_EVENTS, release=parked.set)
                handler = SimpleNamespace(client=context.client, transports={})
                read = events.DataReceived(peer, b"x")
                task = asyncio.create_task(ProxyConnectionHandler.server_event(handler, read))
                transport = SimpleNamespace(handler=task, writer=Mock())
                handler.transports[peer] = transport
                await asyncio.wait_for(parked.wait(), 1)
                if replaced:
                    handler.transports[peer] = SimpleNamespace(handler=asyncio.current_task(), writer=Mock())
                task.cancel()
                with self.assertRaises(asyncio.CancelledError):
                    await task
                if replaced:
                    handler.transports[peer].writer.close.assert_not_called()
                else:
                    transport.writer.close.assert_called_once_with()
                    self.assertNotIn(peer, handler.transports)

    async def test_eof_releases_hold_without_parking_the_closing_reader(self):
        context = make_context()
        handler = SimpleNamespace(client=context.client)
        delivered = []

        async def dispatch(_handler, event):
            delivered.append(event.connection)

        queues = {}
        with patch.object(ProxyConnectionHandler, "server_event", dispatch):
            restore = install_websocket_relay(queues)
            try:
                for peer in (context.client, context.server):
                    flow = http.HTTPFlow(context.client, context.server, live=True)
                    flow.response = http.Response.make(101)
                    flow.websocket = websocket.WebSocketData()
                    relay = websocket_layer.WebsocketLayer(context, flow)
                    started, = relay.handle_event(events.Start())
                    queue = flow.mitten_websocket_queue
                    released = asyncio.Event()
                    queue.release = released.set
                    await asyncio.wait_for(ProxyConnectionHandler.server_event(
                        handler, events.ConnectionClosed(peer)), 1)
                    self.assertTrue(released.is_set())
                    self.assertFalse(queue.finished.is_set())
                    list(relay.handle_event(events.HookCompleted(started)))
            finally:
                restore()
        self.assertEqual(delivered, [context.client, context.server])

    async def test_event_limit_waits_for_hook_before_queueing_another_read(self):
        context = make_context()
        flow = http.HTTPFlow(context.client, context.server, live=True)
        flow.response = http.Response.make(101)
        flow.websocket = websocket.WebSocketData()
        relay = websocket_layer.WebsocketLayer(context, flow)
        dispatched = []

        async def dispatch(_handler, event):
            dispatched.extend(relay.handle_event(event))

        original = patch.object(ProxyConnectionHandler, "server_event", dispatch)
        original.start()
        self.addCleanup(original.stop)
        self.addCleanup(install_websocket_relay({}))

        started, = relay.handle_event(events.Start())
        self.assertEqual(list(relay.handle_event(events.HookCompleted(started))), [])
        client = Connection(ConnectionType.CLIENT)
        data = client.send(BytesMessage(b"held"))
        message_hook, = relay.handle_event(events.DataReceived(context.client, data))
        self.assertIsInstance(message_hook, websocket_layer.WebsocketMessageHook)
        queue = flow.mitten_websocket_queue
        released = asyncio.Event()
        queue.release = released.set
        handler = SimpleNamespace(client=context.client)
        read = events.DataReceived(context.client, b"")
        for _ in range(WEBSOCKET_QUEUE_EVENTS):
            await ProxyConnectionHandler.server_event(handler, read)
        self.assertEqual(len(relay._paused_event_queue), WEBSOCKET_QUEUE_EVENTS)
        self.assertFalse(released.is_set())

        pressure = asyncio.create_task(ProxyConnectionHandler.server_event(handler, read))
        await asyncio.wait_for(released.wait(), 1)
        self.assertFalse(pressure.done())
        self.assertEqual(len(relay._paused_event_queue), WEBSOCKET_QUEUE_EVENTS)
        await ProxyConnectionHandler.server_event(handler, events.HookCompleted(message_hook))
        await asyncio.wait_for(pressure, 1)
        self.assertEqual(len(dispatched), 1)
        self.assertIsInstance(dispatched[0], commands.SendData)
        self.assertFalse(relay._paused_event_queue)

    async def test_disconnect_does_not_keep_a_queue_without_hook_completion(self):
        context = make_context()
        flow = http.HTTPFlow(context.client, context.server, live=True)
        flow.response = http.Response.make(101)
        flow.websocket = websocket.WebSocketData()
        relay = websocket_layer.WebsocketLayer(context, flow)

        addon = bridge.AllAppsBridge()
        # Installing the WebSocket adapter must not displace or preempt the mock drain hook.
        previous = ProxyConnectionHandler.handle_hook
        self.addCleanup(install_websocket_relay(addon.websocket_queues))
        self.assertIs(ProxyConnectionHandler.handle_hook, previous)

        started, = relay.handle_event(events.Start())
        self.assertIsInstance(started, websocket_layer.WebsocketStartHook)
        queue = flow.mitten_websocket_queue
        addon.client_disconnected(context.client)
        self.assertFalse(addon.websocket_queues)
        self.assertTrue(queue.finished.is_set())
        self.assertFalse(hasattr(flow, "mitten_websocket_queue"))


class FileRuleAdmissionTests(unittest.IsolatedAsyncioTestCase):
    async def test_eager_admission_accepts_successive_file_rule_sets(self):
        addon = bridge.AllAppsBridge()
        addon.policy = bridge.Policy.parse(dict(revision=1, apps=[], httpsApps=[], httpsDomains=[],
                                                system=False, paused=False))
        addon.admit_command = lambda: True
        answers = record_sends(addon)
        loop = addon.loop = asyncio.get_running_loop()
        previous_factory = loop.get_task_factory()
        loop.set_task_factory(asyncio.eager_task_factory)
        self.addCleanup(loop.set_task_factory, previous_factory)

        # Make the fast executor completion deterministic under the pinned engine's eager tasks.
        def complete(_executor, verify, *args):
            future = loop.create_future()
            future.set_result(verify(*args))
            return future

        with TemporaryDirectory() as root, patch.object(loop, "run_in_executor", side_effect=complete):
            run = Path(root, str(uuid4()))
            run.mkdir(mode=0o700)
            (run / bridge.OWNER_LOCK).touch(mode=0o600)
            source = addon.mock_body_input = MockBodyInput(str(run), run.name, bytes(32))
            self.addCleanup(source.close)
            rules, bodies = [], []
            for count in range(1, 4):
                body = f"mock {count}".encode()
                name = str(uuid4())
                salt = bytes(32)
                header = bridge.body_header(salt)
                cipher = bridge.body_cipher(source.key, salt, name)
                path = run / name
                path.touch(mode=0o600)
                path.write_bytes(header + cipher.encrypt(bridge.chunk_nonce(0, True), body, header))
                reference = dict(name=name, bytes=len(body), sha256=sha256(body).hexdigest(), mode="editable")
                rules.append(dict(id=str(uuid4()), scope="anyApp", enabled=True,
                                  match=dict(kind="exact", method="GET", url=f"http://fixture.test/orders/{count}"),
                                  action=dict(mock=dict(status=200, headers=[], bodyFile=reference))))
                bodies.append(body)
                command = dict(id=f"rules-{count}", v=1, type="setRules", policyRevision=1, rules=rules)
                addon.handle_command(json.dumps(command).encode())
                self.assertEqual(answers.pop(), ("answer", {"id": command["id"], "ok": True}))
                self.assertEqual([rule.mock.body for rule in addon.saved_rules], bodies)
            self.assertIsNone(addon.rule_candidate)


class MockFramingTests(unittest.TestCase):
    def test_remote_delayed_mocks_with_real_flow_framing_and_kill_semantics(self):
        for scheme in ("http", "https"):
            for scope in ("anyApp", "appPath"):
                for pattern in (False, True):
                    for cancelled in (False, True):
                        with self.subTest(scheme=scheme, scope=scope, pattern=pattern, cancelled=cancelled):
                            addon = bridge.AllAppsBridge()
                            addon.policy = bridge.Policy.parse(dict(revision=1, apps=[], httpsApps=[],
                                                                    httpsDomains=["api.example.test"],
                                                                    system=False, paused=False))
                            timers = []
                            def schedule(delay, callback, *args):
                                timer = SimpleNamespace(delay=delay, callback=callback, args=args,
                                                        cancel=lambda: None)
                                timers.append(timer)
                                return timer
                            addon.loop = SimpleNamespace(call_later=schedule)
                            addon.stream_reset = lambda flow: False
                            addon.close_writer_after_kill = lambda client: None
                            record_sends(addon)
                            client = connection.Client(peername=("127.0.0.1", 12345), sockname=("127.0.0.1", 8787))
                            client.state = connection.ConnectionState.OPEN
                            client.tls = scheme == "https"
                            flow = http.HTTPFlow(client, connection.Server(address=("127.0.0.1", 8787)), live=True)
                            flow.request = http.Request.make("POST", f"{scheme}://api.example.test/orders", b"saved")
                            addon.clients[client.id] = bridge.ClientState(verified_executable="/opt/parcel")
                            addon.intercepted[client.id] = ("domain", "api.example.test", None)
                            match = dict(kind="exact", method="POST", url=flow.request.url)
                            if pattern:
                                match = dict(kind="pattern", method="POST", scheme=scheme,
                                             host="*.example.test", path="/orders*")
                            fields = dict(id="0DEFF370-5525-4FB7-BE29-9F4298DE7678", scope=scope, enabled=True,
                                          match=match, action={"mock": dict(status=569, headers=[], body="saved", delayMs=100)})
                            if scope == "appPath":
                                fields["executablePath"] = "/opt/parcel"
                            rule = bridge.SavedRule.parse(fields, addon.policy)
                            addon.install_rules(1, (rule,))
                            addon.apply_saved_mock(flow, rule)
                            self.assertTrue(flow.intercepted)
                            self.assertIsNone(flow.response)
                            self.assertEqual(timers[0].delay, .1)
                            if cancelled:
                                addon.install_rules(1, ())
                            timers[0].callback(*timers[0].args)
                            self.assertFalse(flow.intercepted)
                            self.assertEqual(addon.mock_delays, {})
                            if cancelled:
                                self.assertIsNotNone(flow.error)
                                self.assertIsNone(flow.response)
                                self.assertEqual(addon.rule_decision_fields(flow), {})
                            else:
                                self.assertIsNone(flow.error)
                                self.assertEqual(flow.response.status_code, 569)
                                self.assertEqual(flow.response.raw_content, b"saved")
                                self.assertEqual(flow.response.headers["content-length"], "5")
                                self.assertEqual(addon.rule_decision_fields(flow)["ruleDecision"]["outcome"], "prepared")

    def test_empty_saved_mocks_have_unambiguous_http1_framing(self):
        addon = bridge.AllAppsBridge()
        for method, status, length in ((b"GET", 204, None), (b"GET", 205, b"0"), (b"GET", 304, None),
                                       (b"HEAD", 205, None)):
            with self.subTest(method=method, status=status):
                request = http.Request.make(method.decode(), "http://fixture.test/orders")
                flow = SimpleNamespace(request=request, metadata={})
                rule = bridge.SavedRule.parse({
                    "id": "0DEFF370-5525-4FB7-BE29-9F4298DE7678", "scope": "anyApp", "enabled": True,
                    "match": {"kind": "exact", "method": method.decode(), "url": request.url},
                    "action": {"mock": {"status": status, "headers": [], "body": ""}},
                }, None)
                addon.apply_rule_mock(flow, rule)
                self.assertEqual(addon.rule_decision_fields(flow)["ruleDecision"], {
                    "id": rule.id, "scope": "anyApp", "match": "exactURL",
                    "action": "mock", "phase": "request", "outcome": "prepared",
                })
                response = flow.response
                self.assertEqual(response.raw_content, b"")
                self.assertEqual(http1.expected_http_body_size(request, response), 0)
                head, body = http1.assemble_response(response).split(b"\r\n\r\n", 1)
                lengths = [line.split(b": ", 1)[1] for line in head.split(b"\r\n")
                           if line.lower().startswith(b"content-length: ")]
                self.assertEqual(lengths, [] if length is None else [length])
                self.assertNotIn(b"transfer-encoding:", head.lower())
                self.assertEqual(body, b"")
                self.assertTrue(flow.metadata["mitten_mocked"])

        with self.assertRaisesRegex(bridge.CommandError, "invalidRules"):
            bridge.RuleMock.parse({"status": 205, "headers": [], "body": "invalid"}, b"GET")


class SharedDomainKeyTests(unittest.TestCase):
    """The shared vectors again in the pinned runtime, whose ipaddress formatting the engine ships with."""

    def test_shared_vectors(self):
        vectors = json.loads((Path(__file__).resolve().parents[1] / "Tests/Vectors/domain-keys.json").read_text())["keys"]
        for vector in vectors:
            with self.subTest(host=vector["host"]):
                self.assertEqual(bridge.domain_key(vector["host"]), vector["key"])

    def test_endpoints_and_addresses_write_ipv6_as_the_app_does(self):
        self.assertEqual(bridge.canonical_endpoint("[::ffff:192.0.2.1]:443"), "[::ffff:c000:201]:443")
        self.assertEqual(bridge.format_address(("::ffff:192.0.2.1", 443, 0, 0)), "[::ffff:c000:201]:443")


class SharedExactRuleURLTests(unittest.TestCase):
    """The joiner cases of the shared exact rule URL vectors, which need the pinned runtime's idna."""

    def test_joiner_vectors(self):
        vectors = json.loads((Path(__file__).resolve().parents[1] / "Tests/Vectors/exact-rule-urls.json").read_text())
        for key, expected in (("accepted", True), ("rejected", False)):
            for url in vectors["joiners"][key]:
                with self.subTest(url=url):
                    self.assertIs(bridge.valid_exact_rule_url(url), expected)


class LocalProjectAuthorityTests(unittest.TestCase):
    def test_default_port_omission_is_only_allowed_for_the_matching_scheme(self):
        matches = bridge.LocalProjectBridge.authority_matches
        self.assertTrue(matches("127.0.0.1", "http", 80, host="127.0.0.1"))
        self.assertTrue(matches("127.0.0.1", "https", 443, host="127.0.0.1"))
        self.assertTrue(matches("127.0.0.1:443", "https", 443, host="127.0.0.1", explicit=True))
        self.assertFalse(matches("127.0.0.1", "https", 443, host="127.0.0.1", explicit=True))
        self.assertFalse(matches("127.0.0.1", "http", 443, host="127.0.0.1"))
        self.assertFalse(matches("127.0.0.1", "https", 8443, host="127.0.0.1"))
        self.assertFalse(matches("127.0.0.1:0443", "https", 443, host="127.0.0.1"))

    def test_named_project_authority_is_exact_and_uses_its_configured_port(self):
        matches = bridge.LocalProjectBridge.authority_matches
        self.assertTrue(matches("orders", "https", 443, host="orders"))
        self.assertTrue(matches("orders:8443", "https", 8443, host="orders", explicit=True))
        self.assertFalse(matches("orders", "https", 8443, host="orders"))
        self.assertFalse(matches("elsewhere:8443", "https", 8443, host="orders"))


class BreakpointEditTests(unittest.TestCase):
    def setUp(self):
        self.request = http.Request.make("POST", "https://parcel.test/orders", b'{"quantity":0}',
                                         {"Content-Type": "application/json"})
        self.flow = SimpleNamespace(request=self.request, response=http.Response.make(422, b"\xff", {
            "Content-Type": "application/octet-stream", "Connection": "X-Transport", "X-Transport": "keep",
        }))

    def pause(self, phase):
        return bridge.Pause(self.flow, phase, None, bridge.breakpoint_snapshot(self.flow, phase))

    def testOpaqueBodyAndConnectionHeadersStayIntactWhenEditingResponse(self):
        hold = self.pause("response")
        self.assertNotIn("body", hold.snapshot)
        self.assertIn("bodyProblem", hold.snapshot)
        self.assertNotIn(["X-Transport", "keep"], hold.snapshot["headers"])
        edits = {"status": 500, "headers": [["Set-Cookie", "a=1"], ["Set-Cookie", "b=2"]]}
        with self.assertRaisesRegex(bridge.CommandError, "bodyLocked"):
            bridge.breakpoint_edits(hold, dict(edits, body=""))
        with self.assertRaisesRegex(bridge.CommandError, "invalidHeaders"):
            bridge.breakpoint_edits(hold, dict(edits, headers=[["X-Transport", "changed"]]))
        response = bridge.breakpoint_edits(hold, edits)
        self.assertEqual(response.raw_content, b"\xff")
        self.assertEqual(response.headers["x-transport"], "keep")
        self.assertEqual(response.headers["content-length"], "1")
        self.assertEqual(response.headers.get_all("set-cookie"), ["a=1", "b=2"])
        self.assertEqual(self.flow.response.status_code, 422)

    def testEditLimitAndCharsetUseFullUTF8Bytes(self):
        hold = self.pause("request")
        body = "é" * (bridge.BODY_LIMIT // 2)
        edits = {"method": "POST", "url": hold.snapshot["url"],
                 "headers": [["Content-Type", "text/plain; charset=utf-8"]], "body": body}
        self.assertEqual(bridge.breakpoint_edits(hold, edits).raw_content, body.encode())
        with self.assertRaisesRegex(bridge.CommandError, "tooLarge"):
            bridge.breakpoint_edits(hold, dict(edits, body=body + "x"))
        with self.assertRaisesRegex(bridge.CommandError, "invalidCharset"):
            bridge.breakpoint_edits(hold, dict(edits, headers=[["Content-Type", "text/plain; charset=ascii"]]))
        self.request.raw_content = body.encode() + b"x"
        self.assertIn("bodyProblem", self.pause("request").snapshot)

    def testUtf8EditingDoesNotDependOnThePreviewMediaType(self):
        for phase, message in (("request", self.request), ("response", self.flow.response)):
            with self.subTest(phase=phase):
                message.headers["content-type"] = "application/x-ndjson; charset=utf-8"
                message.raw_content = b'{"order":"caf\xc3\xa9"}\n'
                snapshot = self.pause(phase).snapshot
                self.assertEqual(snapshot["body"], '{"order":"café"}\n')
                message.headers["content-type"] = "application/x-ndjson; charset=ascii"
                self.assertIn("charset", self.pause(phase).snapshot["bodyProblem"])
                message.headers["content-type"] = "application/x-ndjson; charset=utf-8"
                message.raw_content = b"\xff\n"
                self.assertIn("bodyProblem", self.pause(phase).snapshot)

    def testEmptyStatusAndBodyEditsAdjustFraming(self):
        self.flow.response = http.Response.make(200, b"old", {"Content-Type": "text/plain"})
        hold = self.pause("response")
        for status in (204, 205, 304):
            with self.subTest(status=status):
                response = bridge.breakpoint_edits(hold, {"status": status, "headers": [], "body": ""})
                self.assertEqual(response.raw_content, b"")
                self.assertEqual(response.headers.get("content-length"), "0" if status == 205 else None)
        self.request.method = "HEAD"
        self.flow.response = http.Response.make(200, b"", {"Content-Length": "9"})
        hold = self.pause("response")
        with self.assertRaisesRegex(bridge.CommandError, "bodyNotAllowed"):
            bridge.breakpoint_edits(hold, {"status": 200, "headers": [], "body": "unexpected"})

    def testAnyAppResponseBypassesRepliesWithTrailers(self):
        addon = bridge.AllAppsBridge()
        self.flow.client_conn = SimpleNamespace(tls=False)
        self.request.scheme = "http"
        self.flow.metadata = {}
        self.assertTrue(addon.any_app_hold_eligible(self.flow, "response"))
        self.flow.response.trailers = http.Headers([(b"Content-Digest", b"sha-256=:AA==:")])
        self.assertFalse(addon.any_app_hold_eligible(self.flow, "response"))


class SavedRuleURLTests(unittest.TestCase):
    app, binding = "bundle:com.example.Parcel", "unsigned"

    def setUp(self):
        self.addon = bridge.AllAppsBridge()
        self.addon.policy = bridge.Policy.parse({
            "revision": 7, "apps": [{"app": self.app, "binding": self.binding, "roots": ["/Applications/Parcel.app"]}],
            "httpsApps": [self.app], "httpsDomains": [], "system": False, "paused": False,
        })
        self.addon.admit_command = lambda: True
        self.answers = record_sends(self.addon)

    def install_exact(self, request):
        rule = {"id": "captured", "app": self.app, "enabled": True, "action": {"break": ["request"]},
                "match": {"kind": "exact", "method": request.method, "url": bridge.original_url(request)}}
        command = {"id": "scope", "v": 1, "type": "setRules", "policyRevision": 7, "rules": [rule]}
        line, = bridge.CommandReader().feed(json.dumps(command).encode() + b"\n")
        self.addon.handle_command(line)
        return self.answers.pop()

    def select(self, request, url):
        return bridge.select_saved_rule(self.addon.saved_rules, self.addon.policy, self.app, self.binding,
                                        method=request.data.method, scheme=request.scheme, host=request.host,
                                        port=request.port, path=request.data.path, url=url)

    def test_exact_rule_matches_headerless_scoped_ipv6_capture(self):
        request = http.Request.make("GET", "http://127.0.0.1:8080/orders")
        request.host = "fe80::1%en0"
        request.headers.pop("host", None)
        captured = bridge.original_url(request)
        self.assertEqual(captured, "http://[fe80::1%en0]:8080/orders")
        self.assertEqual(self.install_exact(request), ("answer", {"id": "scope", "ok": True}))
        self.assertEqual(self.select(request, captured).id, "captured")
        self.assertIsNone(self.select(request, captured.replace("%en0", "%25en0")))

    def test_exact_rule_preserves_contextual_joiner_in_captured_host(self):
        request = http.Request.make("GET", "http://127.0.0.1/orders")
        for host in ("نامه\u200cای.example", "क्\u200dष.example", "क्\u200dष%2Dक.example", "نامه\u200cای%2Eexample"):
            with self.subTest(host=host):
                request.headers["host"] = host
                captured = bridge.original_url(request)
                self.assertEqual(captured, f"http://{host}/orders")
                self.assertEqual(self.install_exact(request), ("answer", {"id": "scope", "ok": True}))
                self.assertEqual(self.select(request, captured).id, "captured")
                decoded = unquote(host)
                alabel = idna.encode(decoded).decode("ascii")
                self.assertIsNone(self.select(request, f"http://{alabel}/orders"))
                if decoded != host:
                    self.assertIsNone(self.select(request, f"http://{decoded}/orders"))
        before = self.addon.saved_rules
        for host in ("api\u200c.example", "api\u200d.example"):
            with self.subTest(host=host):
                request.headers["host"] = host
                self.assertEqual(self.install_exact(request),
                                 ("answer", {"id": "scope", "ok": False, "error": "invalidRules"}))
                self.assertIs(self.addon.saved_rules, before)

    def test_oversized_joiner_label_is_refused_before_encoding_and_ping_can_run(self):
        request = http.Request.make("GET", "http://127.0.0.1/orders")
        self.assertEqual(self.install_exact(request), ("answer", {"id": "scope", "ok": True}))
        before = self.addon.saved_rules
        request.headers["host"] = "क्\u200dष" + "क" * (bridge.RULE_JOINER_LABEL_LIMIT + 1) + ".example"

        async def replace_and_ping():
            loop = asyncio.get_running_loop()
            replacement = loop.create_future()
            started = loop.time()
            loop.call_soon(lambda: replacement.set_result(self.install_exact(request)))
            loop.call_soon(self.addon.handle_command, b'{"id":"ping","v":1,"type":"ping"}')
            refusal = await replacement
            return refusal, loop.time() - started

        with patch("idna.encode", side_effect=idna.IDNAError("unexpected IDNA validation")) as encode:
            refusal, elapsed = asyncio.run(replace_and_ping())
        encode.assert_not_called()
        self.assertEqual(refusal, ("answer", {"id": "scope", "ok": False, "error": "invalidRules"}))
        self.assertEqual(self.answers, [("answer", {"id": "ping", "ok": True})])
        self.assertLess(elapsed, 1)
        self.assertIs(self.addon.saved_rules, before)


def client_hello(sni="origin.example", alpn=("h2", "http/1.1")):
    """A real ClientHello from the runtime's own TLS stack, as one record."""
    context = ssl.create_default_context()
    context.set_alpn_protocols(list(alpn))
    incoming, outgoing = ssl.MemoryBIO(), ssl.MemoryBIO()
    tls_object = context.wrap_bio(incoming, outgoing, server_hostname=sni)
    try:
        tls_object.do_handshake()
    except ssl.SSLWantReadError:
        pass
    return outgoing.read()


def split_records(record, at):
    """The same handshake message carried in two TLS records."""
    header, body = record[:5], record[5:]
    first, second = body[:at], body[at:]
    return (header[:3] + struct.pack("!H", len(first)) + first
            + header[:3] + struct.pack("!H", len(second)) + second)


def make_context(spec="local"):
    client = connection.Client(peername=("127.0.0.1", 50000), sockname=("192.0.2.1", 443),
                               proxy_mode=mode_specs.ProxyMode.parse(spec))
    context = proxy_context.Context(client, ctx.options)
    context.server.address = ("192.0.2.1", 443)
    top = modes.TransparentProxy(context) if spec == "local" else modes.ReverseProxy(context)
    context.layers = [top]
    return context


class ClassifierTests(unittest.TestCase):
    def setUp(self):
        self.loop = asyncio.new_event_loop()
        self.addon = bridge.AllAppsBridge()
        self.addon.loop = self.loop
        self.addon.policy = bridge.Policy.parse({"revision": 1, "apps": [], "httpsApps": [],
                                                 "httpsDomains": ["granted.example"], "system": False, "paused": False})
        self.addon.send = lambda *args, **kwargs: None
        self.classifier = self.addon.classifier
        self.woken = []

        async def server_event(event):
            self.woken.append(event)

        self.addon.connection_handler = lambda client: SimpleNamespace(server_event=server_event)
        self.assertTrue(self.classifier.install())
        self.stock = ctx.master.addons.get("nextlayer")

    def tearDown(self):
        self.classifier.done()
        self.loop.run_until_complete(asyncio.sleep(0))
        self.loop.close()

    def decide(self, context, client=b"", server=b""):
        return self.stock._next_layer(context, client, server)

    def waits(self, context, client=b"", server=b""):
        with self.assertRaises(stock.NeedsMoreData):
            self.decide(context, client, server)

    def test_installed_and_restored(self):
        self.assertEqual(self.stock.__dict__.get("_next_layer"), self.classifier.decide)
        self.classifier.done()
        self.assertNotIn("_next_layer", self.stock.__dict__)
        self.assertTrue(self.classifier.install())

    def test_one_and_two_tls_prefix_bytes_then_silence_become_a_raw_tunnel_at_the_deadline(self):
        for prefix in (b"\x16", b"\x16\x03"):
            with self.subTest(prefix=prefix):
                context = make_context()
                self.waits(context, prefix)
                self.waits(context, prefix)
                # The 2 s timer fires: it marks the connection expired and asks NextLayer again.
                state = self.classifier.pending[context.client.id]
                self.assertTrue(state["timer"].when() > self.loop.time())
                self.classifier.expire(context.client.id)
                layer = self.decide(context, prefix)
                self.assertIsInstance(layer, layers.TCPLayer)
                self.assertIsNotNone(layer.flow)
                self.assertNotIn(context.client.id, self.classifier.pending)
                self.assertEqual(self.addon.clients[context.client.id].kind, "tcp")

    def test_transparent_start_arms_the_timer_without_data(self):
        context = make_context()
        mode = context.layers[0]
        self.addon.connection_info(context.client, None)
        (dial,) = mode.handle_event(events.Start())
        self.assertIsInstance(dial, commands.OpenConnection)
        self.assertNotIn(context.client.id, self.classifier.pending)
        (ask,) = mode.handle_event(events.OpenConnectionCompleted(dial, None))
        self.assertIsInstance(ask, layer.NextLayerHook)
        self.stock.next_layer(ask.data)
        self.assertIn(context.client.id, self.classifier.pending)
        woken = []

        async def server_event(event):
            woken.append(event)

        self.addon.connection_handler = lambda client: SimpleNamespace(server_event=server_event)
        self.classifier.expire(context.client.id)
        self.loop.run_until_complete(asyncio.sleep(0))
        self.assertEqual(len(woken), 1)
        self.assertEqual((woken[0].connection, woken[0].data), (context.client, b""))
        self.waits(context)
        self.assertIsNotNone(self.addon.clients[context.client.id].idle_tunnel)
        self.waits(context, b"\x16")
        self.assertFalse(self.classifier.pending[context.client.id]["expired"])
        self.assertTrue(self.classifier.pending[context.client.id]["prefix"])

    def test_a_server_greeting_is_a_raw_tunnel(self):
        layer = self.decide(make_context(), b"", b"220 smtp.example ESMTP\r\n")
        self.assertIsInstance(layer, layers.TCPLayer)
        self.assertIsNotNone(layer.flow)

    def test_a_complete_client_hello_is_tunnelled_without_a_grant(self):
        context = make_context()
        layer = self.decide(context, client_hello())
        self.assertIsInstance(layer, layers.TCPLayer)
        info = self.addon.clients[context.client.id]
        self.assertEqual((info.kind, info.sni, info.key, info.alpn),
                         ("tls", "origin.example", "origin.example", ["h2", "http/1.1"]))
        self.assertNotIn(context.client.id, self.addon.intercepted)

    def test_a_multi_record_client_hello_waits_for_its_second_record(self):
        record = client_hello("granted.example")
        both = split_records(record, 40)
        context = make_context()
        self.waits(context, both[:5 + 40])
        layer = self.decide(context, both)
        # The domain is granted: intercepted with a certificate for that key alone.
        self.assertIsInstance(layer, layers.ServerTLSLayer)
        self.assertIsInstance(layer.child_layer, layers.ClientTLSLayer)
        self.assertEqual(self.addon.clients[context.client.id].domain_only, "granted.example")
        self.assertEqual(self.addon.intercepted[context.client.id], ("domain", "granted.example", None))

    def test_an_incomplete_client_hello_at_the_byte_limit_is_relayed_raw(self):
        record = client_hello()
        header = record[:3] + struct.pack("!H", 0x4000)
        partial = header + record[5:] + b"\0" * (bridge.CLASSIFY_BYTES - len(record))
        context = make_context()
        self.waits(context, partial[:100])
        self.assertIsInstance(self.decide(context, partial), layers.TCPLayer)

    def test_an_unparseable_client_hello_is_relayed_raw(self):
        garbage = b"\x16\x03\x01\x00\x05" + b"\x01\x00\x00\x01\x00"
        self.assertIsInstance(self.decide(make_context(), garbage), layers.TCPLayer)

    def test_anything_else_gets_the_stock_decision(self):
        self.assertIsInstance(self.decide(make_context(), b"GET / HTTP/1.1\r\nHost: a.example\r\n\r\n"), layers.HttpLayer)
        raw = self.decide(make_context(), b"SSH-2.0-OpenSSH_9.6\r\n")
        self.assertIsInstance(raw, layers.TCPLayer)
        self.assertIsNotNone(raw.flow)
        # 0x16 0x03 0x05 cannot start a TLS record.
        self.assertIsInstance(self.decide(make_context(), b"\x16\x03\x05abc def\n"), layers.TCPLayer)

    def test_only_the_first_decision_of_a_routed_connection(self):
        context = make_context()
        context.layers.append(layers.ServerTLSLayer(context))
        # Inside TLS the stock decision runs, which never consults the consent.
        self.assertIsInstance(self.decide(context, b"GET / HTTP/1.1\r\n\r\n"), layers.HttpLayer)
        other_mode = make_context("reverse:http://127.0.0.1:1")
        self.assertNotIsInstance(self.decide(other_mode, b"\x16"), layers.TCPLayer)

    def test_another_shape_is_not_installed(self):
        self.classifier.done()
        self.stock._next_layer = lambda context, data: None
        try:
            self.assertFalse(bridge.Classifier(self.addon).install())
        finally:
            del self.stock._next_layer
        self.assertTrue(self.classifier.install())


class DomainOnlyCertificateTests(unittest.TestCase):
    def test_the_client_certificate_names_only_the_granted_key(self):
        addon = bridge.AllAppsBridge()
        context = make_context()
        context.client.sni = "granted.example"
        addon.clients[context.client.id] = bridge.ClientState(domain_only="granted.example")
        data = tls.TlsData(context.client, context)
        addon.tls_start_client(data)
        self.assertIsNotNone(data.ssl_conn)
        certificate = data.ssl_conn.get_certificate().to_cryptography()
        from cryptography import x509
        names = certificate.extensions.get_extension_for_class(x509.SubjectAlternativeName).value
        self.assertEqual([str(name.value) for name in names], ["granted.example"])
        # TlsConfig leaves the context alone, and the stock certificate for the next connection is unchanged.
        tlsconfig = ctx.master.addons.get("tlsconfig")
        tlsconfig.tls_start_client(data)
        self.assertNotIn("get_cert", tlsconfig.__dict__)

    def test_an_address_key(self):
        addon = bridge.AllAppsBridge()
        context = make_context()
        addon.clients[context.client.id] = bridge.ClientState(domain_only="[2001:db8::1]")
        data = tls.TlsData(context.client, context)
        addon.tls_start_client(data)
        from cryptography import x509
        names = data.ssl_conn.get_certificate().to_cryptography().extensions.get_extension_for_class(
            x509.SubjectAlternativeName).value
        self.assertEqual([str(name.value) for name in names], ["2001:db8::1"])

    def test_other_connections_keep_the_stock_certificate(self):
        addon = bridge.AllAppsBridge()
        context = make_context()
        data = tls.TlsData(context.client, context)
        addon.tls_start_client(data)
        self.assertIsNone(data.ssl_conn)


class CaptureRegressionTests(unittest.TestCase):
    def test_a_configured_wider_certificate_never_reaches_a_domain_only_client(self):
        from cryptography import x509
        from mitmproxy import certs
        store = ctx.master.addons.get("tlsconfig").certstore
        wide = certs.dummy_cert(store.default_privatekey, store.default_ca._cert, "granted.example",
                                [x509.DNSName("granted.example"), x509.DNSName("other.example")], None)
        entry = certs.CertStoreEntry(cert=wide, privatekey=store.default_privatekey,
                                     chain_file=store.default_chain_file, chain_certs=store.default_chain_certs)
        saved = dict(store.certs)
        store.add_cert(entry, "*")
        try:
            addon = bridge.AllAppsBridge()
            context = make_context()
            context.client.sni = "granted.example"
            addon.clients[context.client.id] = bridge.ClientState(domain_only="granted.example")
            data = tls.TlsData(context.client, context)
            addon.tls_start_client(data)
            names = data.ssl_conn.get_certificate().to_cryptography().extensions.get_extension_for_class(
                x509.SubjectAlternativeName).value
            self.assertEqual([str(name.value) for name in names], ["granted.example"])
        finally:
            store.certs.clear()
            store.certs.update(saved)

    def test_a_complete_client_hello_beyond_the_byte_limit_is_relayed_raw(self):
        loop = asyncio.new_event_loop()
        try:
            addon = bridge.AllAppsBridge()
            addon.loop = loop
            addon.policy = bridge.Policy.parse({"revision": 1, "apps": [], "httpsApps": [],
                                                "httpsDomains": ["granted.example"], "system": False, "paused": False})
            addon.send = lambda *args, **kwargs: None
            self.assertTrue(addon.classifier.install())
            try:
                record = client_hello("granted.example", alpn=tuple("protocol-%04d" % index for index in range(250)))
                header, body = record[:5], record[5:]
                # The same handshake in one-byte records: complete, but only past 16 KiB.
                fragmented = b"".join(header[:3] + struct.pack("!H", 1) + body[index:index + 1] for index in range(len(body)))
                self.assertGreater(len(fragmented), bridge.CLASSIFY_BYTES)
                stock_addon = ctx.master.addons.get("nextlayer")
                self.assertIsInstance(stock_addon._next_layer(make_context(), record, b""), layers.ServerTLSLayer)
                self.assertIsInstance(stock_addon._next_layer(make_context(), fragmented, b""), layers.TCPLayer)
            finally:
                addon.classifier.done()
        finally:
            loop.close()
