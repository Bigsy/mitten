import asyncio
import base64
import json
import os
from pathlib import Path
import socket
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch


if __package__:
    from .bridge_test_support import Headers, load_bridge, record_sends
else:
    with patch.object(sys, "path", [str(Path(__file__).resolve().parent), *sys.path]):
        from bridge_test_support import Headers, load_bridge, record_sends

bridge, module = load_bridge("mitten_events")


class BridgeTests(unittest.IsolatedAsyncioTestCase):
    async def test_ready_waits_for_matching_acknowledgement(self):
        addon = bridge.AllAppsBridge()
        # The provider runs as root; this test's own process stands in for it.
        addon.rules_peer_uid = lambda peer: 0
        addon.loop = asyncio.get_running_loop()
        addon.mode = "local"
        addon.policy = bridge.Policy.parse({"revision": 1, "apps": [], "httpsApps": [], "httpsDomains": [], "system": False, "paused": False})
        addon.session = "diagnostic-session"
        notices = record_sends(addon)
        server = SimpleNamespace(mode=SimpleNamespace(full_spec=addon.mode), is_running=True)
        module.ctx.master = SimpleNamespace(
            addons={"proxyserver": SimpleNamespace(servers=[server])}, shutdown=lambda: notices.append(("shutdown", {}))
        )

        for completion, expected in ((b"", ("ready", {})),
                                     (b"scoped-localhost\n", ("ready", {"scopedLocalhost": True})),
                                     (b"scoped-localhost\nwatched-ports\n",
                                      ("ready", {"scopedLocalhost": True, "watchedPorts": True})),
                                     (b"watched-ports\n", ("shutdown", {})),
                                     (b"scoped-localhost\nwatched-ports\nmore\n", ("shutdown", {})),
                                     (b"scoped-local", ("shutdown", {}))):
            with self.subTest(completion=completion), tempfile.TemporaryDirectory(prefix="mitten.", dir="/tmp") as directory:
                notices.clear()
                path = directory + "/rules"
                with socket.socket(socket.AF_UNIX) as listener, socket.socket(socket.AF_UNIX) as peer:
                    addon.rules_socket = listener
                    listener.bind(path)
                    listener.listen(1)
                    listener.setblocking(False)
                    peer.setblocking(False)
                    with patch.object(bridge.importlib.metadata, "version", return_value="0.12.16"):
                        reading = asyncio.create_task(addon.running())
                        await addon.loop.sock_connect(peer, path)
                        await addon.loop.sock_sendall(peer, b"diagnostic-")
                        self.assertFalse(reading.done())
                        self.assertEqual(notices, [])
                        await addon.loop.sock_sendall(peer, b"session\n")
                        await addon.loop.sock_sendall(peer, completion)
                        peer.shutdown(socket.SHUT_WR)
                        await asyncio.wait_for(reading, 1)
                    self.assertEqual(notices[-1], expected)

    async def test_only_a_root_process_can_acknowledge_routing(self):
        addon = bridge.AllAppsBridge()
        addon.loop = asyncio.get_running_loop()
        addon.session = "diagnostic-session"
        with tempfile.TemporaryDirectory(prefix="mitten.", dir="/tmp") as directory:
            path = directory + "/rules"
            with socket.socket(socket.AF_UNIX) as listener, socket.socket(socket.AF_UNIX) as peer:
                addon.rules_socket = listener
                listener.bind(path)
                listener.listen(1)
                listener.setblocking(False)
                peer.setblocking(False)
                # Another process of this user sends the session's correct acknowledgement first.
                waiting = asyncio.create_task(addon.wait_for_rules())
                await addon.loop.sock_connect(peer, path)
                await addon.loop.sock_sendall(peer, b"diagnostic-session\n")
                peer.shutdown(socket.SHUT_WR)
                with self.assertRaisesRegex(ValueError, "peer"):
                    await asyncio.wait_for(waiting, 1)

    def test_peer_uid_reads_the_kernel_credentials(self):
        first, second = socket.socketpair(socket.AF_UNIX)
        with first, second:
            self.assertEqual(bridge.peer_uid(first), os.getuid())
        self.assertIsNone(bridge.peer_uid(first))

    async def test_complete_url_precedes_optional_headers(self):
        original = "http://localhost/path?key=" + "x" * (bridge.FRAME_LIMIT - 200) + "%2F"
        event = {"url": original, "request": {"headers": [["X-Example", "a" * 500]]}}
        frame = bridge.encode_frame(event)
        self.assertLessEqual(len(frame), bridge.FRAME_LIMIT)
        decoded = json.loads(frame)
        self.assertEqual(decoded["url"], original)
        self.assertNotIn("urlTruncated", decoded)
        self.assertTrue(decoded["request"]["headersTruncated"])

    async def test_truncation_is_explicit_and_accounts_for_escaping(self):
        original = "http://localhost/path?key=" + ('"é' * bridge.FRAME_LIMIT)
        frame = bridge.encode_frame({"url": original})
        self.assertLessEqual(len(frame), bridge.FRAME_LIMIT)
        decoded = json.loads(frame)
        self.assertTrue(decoded["urlTruncated"])
        self.assertTrue(original.startswith(decoded["url"]))
        self.assertLess(len(decoded["url"]), len(original))


class WebSocketBridgeTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.addon = bridge.AllAppsBridge()
        self.addon.listener_only = True
        self.addon.admit_command = lambda: True
        self.events = record_sends(self.addon)
        self.optional = []
        self.addon.send_optional = lambda kind, **fields: self.optional.append((kind, fields)) or True
        self.addon.policy = self.policy(1)
        self.flow = SimpleNamespace(
            id="aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", metadata={}, live=True,
            client_conn=SimpleNamespace(id="client", connected=True),
            server_conn=SimpleNamespace(connected=True),
            websocket=SimpleNamespace(messages=[], timestamp_end=None, close_code=None, close_reason=None),
        )
        self.addon.clients["client"] = bridge.ClientState()
        module.ctx.master = SimpleNamespace(addons={})
        self.addCleanup(self.addon.release_websocket_controls)

    async def asyncSetUp(self):
        self.addon.loop = asyncio.get_running_loop()

    @staticmethod
    def policy(revision, *, paused=False, domains=()):
        return bridge.Policy.parse(dict(revision=revision, apps=[], httpsApps=[], httpsDomains=list(domains),
                                        system=False, paused=paused))

    def control(self, action, error=None, *, deferred=False, **fields):
        command = dict(v=1, id="websocket-command", type="websocketControl", flowID=self.flow.id,
                       webSocket=dict(action=action, **fields))
        self.addon.handle_command(json.dumps(command).encode())
        if deferred:
            return
        answer = dict(id=command["id"], ok=error is None)
        if error is not None:
            answer["error"] = error
        self.assertEqual(self.events[-1], ("answer", answer))

    def web_event(self, index=-1, *, optional=False):
        kind, event = (self.optional if optional else self.events)[index]
        self.assertEqual(kind, "websocket")
        self.assertEqual(event["flowID"], self.flow.id)
        return event["webSocket"]

    def message(self, content, *, from_client=True, text=True, injected=False):
        message = SimpleNamespace(content=content, from_client=from_client, is_text=text, timestamp=100,
                                  injected=injected, dropped=False)
        message.drop = lambda: setattr(message, "dropped", True)
        self.flow.websocket.messages.append(message)
        return message

    async def hold(self, content, *, text=True, from_client=True):
        message = self.message(content, text=text, from_client=from_client)
        dispatch = asyncio.create_task(self.addon.websocket_message(self.flow))
        await asyncio.sleep(0)
        kind, held = self.events[-1]
        self.assertEqual((kind, held["state"], held["flowID"]), ("websocketControl", "held", self.flow.id))
        self.assertGreater(held["expires"], held["webSocket"]["timestamp"])
        self.assertFalse(dispatch.done())
        return message, dispatch, held["webSocket"]

    async def test_lifecycle_stays_reliable_when_data_is_shed_and_keeps_only_the_latest(self):
        self.addon.websocket_start(self.flow)
        opened = self.web_event()
        self.assertEqual((opened["kind"], opened["sequence"]), ("open", 0))
        with patch.object(self.addon, "send_optional", return_value=False):
            self.message(b"shed")
            await self.addon.websocket_message(self.flow)
        raw = bytes(range(256)) * 128
        latest = self.message(raw, text=False)
        await self.addon.websocket_message(self.flow)
        recorded = self.web_event(optional=True)
        self.assertEqual((recorded["kind"], recorded["sequence"], recorded["byteCount"]), ("binary", 2, len(raw)))
        self.assertEqual(base64.b64decode(recorded["payload"]), raw[:16_384])
        self.assertEqual(self.flow.websocket.messages, [latest])
        self.flow.websocket.timestamp_end = 123
        self.flow.websocket.close_code = 1000
        self.flow.websocket.close_reason = "x" + "é" * 512
        self.addon.websocket_end(self.flow)
        self.addon.websocket_end(self.flow)
        self.assertEqual(len(self.events), 2)
        self.assertEqual(self.web_event(), dict(kind="close", sequence=3, timestamp=123, code=1000,
                                               reason="x" + "é" * 255))
        self.assertEqual(self.flow.websocket.messages, [])
        self.assertEqual(self.addon.websockets, {})
        self.assertEqual(self.addon.websocket_clients, {})
        self.control("arm", "notLive", fromClient=True)

    async def test_one_shot_hold_can_edit_only_matching_complete_messages(self):
        self.addon.websocket_start(self.flow)
        self.control("arm", fromClient=False)
        self.assertEqual(self.events[-2], ("websocketControl", dict(flowID=self.flow.id, state="armed")))
        self.message(b"wrong direction")
        await self.addon.websocket_message(self.flow)
        self.assertEqual(self.web_event(optional=True)["sequence"], 1)
        self.message(b"injected first", from_client=False, injected=True)
        await self.addon.websocket_message(self.flow)
        self.assertTrue(self.web_event()["injected"])
        original, dispatch, held = await self.hold(b"original", from_client=False)
        self.assertEqual((held["sequence"], base64.b64decode(held["payload"])), (3, b"original"))
        self.assertEqual(len(self.optional), 1)
        self.control("drop", "notHeld", sequence=2)
        self.control("resume", "invalidCommand", sequence=3, kind="binary", payload="AA==")
        self.control("resume", "invalidPayload", sequence=3, kind="text", payload="/w==")
        self.assertEqual(original.content, b"original")
        changed = "café".encode()
        self.control("resume", deferred=True, sequence=3, kind="text", payload=base64.b64encode(changed).decode())
        self.assertEqual(self.events[-1], ("websocketControl", dict(flowID=self.flow.id, state="idle")))
        await dispatch
        self.assertEqual(original.content, changed)
        edited = self.web_event(-2)
        self.assertTrue(edited["edited"])
        self.assertEqual((edited["byteCount"], edited["originalByteCount"]), (len(changed), len(b"original")))
        self.assertEqual(self.events[-1], ("answer", dict(id="websocket-command", ok=True)))
        self.assertEqual(base64.b64decode(edited["payload"]), changed)
        self.control("drop", "notHeld", sequence=3)
        self.message(b"arm consumed", from_client=False)
        await self.addon.websocket_message(self.flow)
        self.assertEqual(self.web_event(optional=True)["sequence"], 4)

    async def test_truncated_hold_can_be_dropped_but_cannot_be_replaced(self):
        self.addon.websocket_start(self.flow)
        self.control("arm", fromClient=True)
        content = b"z" * 17_000
        message, dispatch, held = await self.hold(content, text=False)
        self.assertEqual(held["byteCount"], len(content))
        self.control("resume", "bodyLocked", sequence=1, kind="binary", payload="eA==")
        self.control("drop", deferred=True, sequence=1)
        await dispatch
        self.assertTrue(message.dropped)
        self.assertEqual(message.content, content)
        dropped = self.web_event(-2)
        self.assertTrue(dropped["dropped"])
        self.assertEqual(dropped["payload"], held["payload"])

    async def test_timeout_and_disconnect_release_messages_unchanged(self):
        self.addon.websocket_start(self.flow)
        self.control("arm", fromClient=True)
        self.addon.expire_websocket_control(self.flow.id)
        self.control("cancel", "notArmed")
        self.control("arm", fromClient=True)
        message, dispatch, _ = await self.hold(b"timed out")
        self.addon.expire_websocket_control(self.flow.id)
        await dispatch
        self.assertFalse(message.dropped)
        self.assertEqual(base64.b64decode(self.web_event(optional=True)["payload"]), b"timed out")
        self.control("arm", fromClient=True)
        message, dispatch, _ = await self.hold(b"app disconnected")
        self.addon.master = SimpleNamespace(shutdown=lambda: self.fail("shutdown must allow the message to relay"))
        self.addon.disconnected = True
        self.addon.stop_without_app()
        await dispatch
        self.assertFalse(message.dropped)
        self.assertEqual(self.addon.closing_clients, {"client"})
        self.assertEqual(len(self.optional), 1)

    async def test_pause_hides_new_sockets_and_suppresses_existing_socket_payloads(self):
        self.addon.websocket_start(self.flow)
        self.control("arm", fromClient=True)
        held, dispatch, _ = await self.hold(b"before pause")
        self.addon.commit_policy(self.policy(2, paused=True))
        await dispatch
        self.assertFalse(held.dropped)
        self.control("arm", "notLive", fromClient=True)
        self.message(b"while paused")
        await self.addon.websocket_message(self.flow)
        self.assertFalse(self.optional)
        self.addon.commit_policy(self.policy(3))
        self.message(b"after resume")
        await self.addon.websocket_message(self.flow)
        self.assertEqual(self.web_event(optional=True)["sequence"], 3)
        self.addon.commit_policy(self.policy(4, paused=True))
        self.flow.websocket.close_reason = "private"
        self.addon.websocket_end(self.flow)
        self.assertEqual(self.web_event()["kind"], "close")
        self.assertNotIn("reason", self.web_event())
        self.events.clear()
        self.addon.websocket_start(self.flow)
        self.addon.commit_policy(self.policy(5))
        self.addon.clients["client"].hidden = True
        self.addon.websocket_start(self.flow)
        self.addon.clients["client"].hidden = False
        bridge.flow_state(self.flow).refused = True
        self.addon.websocket_start(self.flow)
        self.addon.websocket_end(self.flow)
        self.assertFalse(self.events)

    async def test_revocation_fences_prospective_controls_and_closes_the_session(self):
        self.addon.clients["client"].kind = "intercepted"
        self.addon.policy = self.policy(1, domains=("realm.test",))
        self.addon.intercepted["client"] = ("domain", "realm.test", None)
        self.addon.websocket_start(self.flow)
        self.control("arm", fromClient=False)
        revoked = self.policy(2)
        self.addon.installing_policy = revoked
        self.addon.fence_websocket_controls()
        self.assertEqual(self.events[-1], ("websocketControl", dict(flowID=self.flow.id, state="idle")))
        self.control("arm", "notLive", fromClient=True)
        self.addon.installing_policy = None
        self.addon.commit_policy(revoked)
        self.assertEqual(self.web_event()["kind"], "close")
        self.assertEqual(self.addon.websockets, {})

    async def test_edit_release_rechecks_visibility_before_acknowledging(self):
        self.addon.websocket_start(self.flow)
        self.control("arm", fromClient=True)
        message, dispatch, _ = await self.hold(b"original")
        self.control("resume", deferred=True, sequence=1, kind="text", payload="Y2hhbmdlZA==")
        self.addon.commit_policy(self.policy(2, paused=True))
        await dispatch
        self.assertEqual(message.content, b"original")
        self.assertEqual(self.events[-1], ("answer", dict(id="websocket-command", ok=False, error="notLive")))
        self.assertFalse(self.optional)

    async def test_injection_loses_ack_when_it_is_revoked_before_forwarding(self):
        self.addon.websocket_start(self.flow)
        message = self.message(b"injected", injected=True)
        message.mitten_injected = True
        timer = self.addon.loop.call_later(10, self.fail, "expired injection")
        send = SimpleNamespace(flow=self.flow, message=message, mitten_id="pending-send", mitten_timer=timer)
        self.addon.websocket_sends[self.flow.id] = send
        await self.addon.websocket_message(self.flow)
        self.assertEqual(len(self.events), 1)
        self.assertFalse(self.optional)

        self.addon.commit_policy(self.policy(2, paused=True))
        self.addon.commit_policy(self.policy(3))
        await self.addon.websocket_message(self.flow)
        self.addon.finish_websocket_injection(send, None)
        self.assertEqual(self.events[-1], ("answer", dict(id="pending-send", ok=False, error="notLive")))
        self.assertEqual(len(self.events), 2)
        self.assertTrue(timer.cancelled())

    async def test_failed_or_cancelled_injection_dispatch_completes_the_pending_command(self):
        self.addon.websocket_start(self.flow)
        for failure in (None, OSError, asyncio.CancelledError):
            async def dispatch(_event):
                if failure is not None:
                    raise failure()

            with self.subTest(failure=failure), patch.object(self.addon, "admit_websocket_injection", return_value=True):
                timer = self.addon.loop.call_later(10, self.fail, "expired injection")
                handler = SimpleNamespace(server_event=dispatch)
                send = SimpleNamespace(flow=self.flow, mitten_id="pending-send", mitten_timer=timer,
                                       mitten_handler=handler, mitten_routed=False)
                self.addon.websocket_sends[self.flow.id] = send
                if failure is asyncio.CancelledError:
                    with self.assertRaises(asyncio.CancelledError):
                        await self.addon.dispatch_websocket_injection(send)
                else:
                    await self.addon.dispatch_websocket_injection(send)
                self.assertEqual(self.events[-1], ("answer", dict(id="pending-send", ok=False, error="notLive")))
                self.assertFalse(self.addon.websocket_sends)
                self.assertTrue(timer.cancelled())

    async def test_cancelled_message_hook_refuses_deferred_drop(self):
        self.addon.websocket_start(self.flow)
        self.control("arm", fromClient=True)
        message, dispatch, _ = await self.hold(b"original")
        self.control("drop", deferred=True, sequence=1)
        dispatch.cancel()
        with self.assertRaises(asyncio.CancelledError):
            await dispatch
        self.assertFalse(message.dropped)
        self.assertEqual(self.events[-1], ("answer", dict(id="websocket-command", ok=False, error="notLive")))


class ReplayBodyTests(unittest.TestCase):
    def preview(self, raw, **headers):
        return bridge.body(SimpleNamespace(raw_content=raw, headers=headers))

    def test_graphql_documents_keep_only_complete_decodable_text(self):
        headers = {"content-type": "application/graphql; charset=utf-8"}
        query = b"query Order { order { state } }"
        preview = self.preview(query, **headers)
        self.assertEqual((preview["kind"], preview["text"], preview["truncated"]), ("text", query.decode(), False))
        self.assertEqual(self.preview(b'\xff', **headers)["kind"], "binary")
        self.assertTrue(self.preview(query + b" " * bridge.BODY_LIMIT, **headers)["truncated"])

    def test_only_lossless_complete_utf8_is_attested(self):
        self.assertTrue(self.preview(b'{"quantity":0}', **{"content-type": "application/json"})["replayUTF8"])
        self.assertFalse(self.preview(b'a' * (bridge.BODY_LIMIT + 1))["replayUTF8"])
        self.assertFalse(self.preview(b'caf\xe9', **{"content-type": "text/plain; charset=latin-1"})["replayUTF8"])
        import gzip
        decoded = self.preview(gzip.compress(b'{"quantity":0}'), **{"content-type": "application/json", "content-encoding": "gzip"})
        self.assertEqual(decoded["text"], '{"quantity":0}')
        self.assertFalse(decoded["replayUTF8"])
        self.assertEqual(self.preview(None)["kind"], "unavailable")
        self.assertEqual(self.preview(b'')["kind"], "empty")
        self.assertEqual(self.preview(b'\xff')["kind"], "binary")

    def test_complete_x_gzip_preview_uses_gzip_validation(self):
        import gzip
        wire = gzip.compress(b'{"quantity":0}', mtime=0)
        headers = {"content-type": "application/json", "content-encoding": "X-GZip"}
        self.assertEqual(self.preview(wire, **headers),
                         {"kind": "text", "text": '{"quantity":0}', "mime": "application/json",
                          "byteCount": len(wire), "truncated": False, "replayUTF8": False})
        self.assertEqual(self.preview(wire + b"junk", **headers)["kind"], "unavailable")
        self.assertTrue(self.preview(wire[:-2], **headers)["truncated"])

    def test_special_targets_trailers_and_method_metadata(self):
        addon = bridge.AllAppsBridge()
        events = []
        addon.send = lambda kind, **fields: events.append(fields)
        module.ctx.master = SimpleNamespace(addons={})
        request = SimpleNamespace(first_line_format="relative", host_header="localhost", scheme="http",
                                  path="*", data=SimpleNamespace(method=b"options"), timestamp_start=1,
                                  headers=SimpleNamespace(fields=[]), trailers=None)
        flow = SimpleNamespace(id="test", request=request, client_conn=SimpleNamespace(id="client"))
        addon.requestheaders(flow)
        self.assertEqual(events[-1]["method"], "options")
        self.assertIn("Asterisk", events[-1]["request"]["replayUnsupported"])
        request.path = "/"
        request.data.method = b"X" * 129
        addon.requestheaders(flow)
        self.assertTrue(events[-1]["methodTruncated"])
        request.headers = {}
        request.raw_content = b""
        request.trailers = {"X-Trailer": "essential"}
        addon.request(flow)
        self.assertIn("trailers", events[-1]["request"]["replayUnsupported"])


class StreamedRequestTests(unittest.TestCase):
    def test_completion_and_error_events_mark_only_a_streamed_request(self):
        addon = bridge.AllAppsBridge()
        events = record_sends(addon)
        module.ctx.master = SimpleNamespace(addons={})
        # The layer's stream value: off, switched on, or the spool's copy callable once the body is followed.
        for name, stream in (("buffered", False), ("streamed", True), ("followed", lambda chunk: chunk)):
            with self.subTest(name):
                request = SimpleNamespace(first_line_format="relative", host_header="localhost:8787", scheme="http",
                                          path="/parcels", method="POST", data=SimpleNamespace(method=b"POST"),
                                          timestamp_start=1, headers=Headers(), trailers=None, stream=stream,
                                          raw_content=b"label=Parcel" if stream is False else None)
                flow = SimpleNamespace(id=name, request=request, metadata={}, client_conn=SimpleNamespace(id="client"))
                addon.request(flow)
                flow.error = SimpleNamespace(msg="peer closed", timestamp=2)
                addon.error(flow)
                (completion, completed), (failure, failed) = events[-2:]
                self.assertEqual((completion, failure), ("request", "error"))
                for fields in (completed, failed):
                    if stream is False:
                        self.assertNotIn("requestStreamed", fields)
                    else:
                        self.assertIs(fields["requestStreamed"], True)


class TrailerTests(unittest.TestCase):
    def test_response_trailers_reach_the_app_bounded_like_headers(self):
        addon = bridge.AllAppsBridge()
        events = record_sends(addon)
        module.ctx.master = SimpleNamespace(addons={})
        request = SimpleNamespace(first_line_format="relative", host_header="localhost:8787", scheme="http",
                                  path="/orders.Orders/Create", data=SimpleNamespace(method=b"POST"), timestamp_start=1,
                                  headers=Headers())
        response = SimpleNamespace(status_code=200, reason="OK", timestamp_start=2, timestamp_end=3, raw_content=b"",
                                   headers=Headers({"content-type": "application/grpc"}),
                                   trailers=Headers({"grpc-status": "13", "grpc-message": "internal"}))
        flow = SimpleNamespace(id="rpc", request=request, response=response, metadata={},
                               client_conn=SimpleNamespace(id="client"))
        addon.emit_breakpoint_message(flow, "response")
        kind, fields = events[-1]
        self.assertEqual(kind, "response")
        self.assertEqual(fields["response"]["trailers"], [["grpc-status", "13"], ["grpc-message", "internal"]])
        self.assertNotIn("trailersTruncated", fields["response"])
        self.assertIn("trailers", fields["response"]["replayUnsupported"])

        response.trailers = Headers({f"x-trailer-{index}": "v" for index in range(200)})
        addon.emit_breakpoint_message(flow, "response")
        snapshot = events[-1][1]["response"]
        self.assertEqual((len(snapshot["trailers"]), snapshot["trailersTruncated"]), (128, True))

        response.trailers = None
        addon.emit_breakpoint_message(flow, "response")
        self.assertNotIn("trailers", events[-1][1]["response"])


class OriginalURLTests(unittest.TestCase):
    """The URL in request events and Map Local keys. Without a Host header it comes from the address
    the client connected to, where the pinned engine leaves an IPv6 address unbracketed."""

    @staticmethod
    def request(host, port, path="/headerless?q=1", scheme="http", host_header=None, form="relative"):
        # request.url as the pinned engine builds it (url.unparse), with no brackets around IPv6.
        authority = host if port == {"http": 80, "https": 443}[scheme] else f"{host}:{port}"
        url = f"{host}:{port}" if form == "authority" else f"{scheme}://{authority}{path}"
        return SimpleNamespace(first_line_format=form, host_header=host_header, scheme=scheme, host=host,
                               port=port, path=path, url=url, data=SimpleNamespace(method=b"GET"), timestamp_start=1)

    def test_an_ipv6_address_without_a_host_header_is_bracketed(self):
        cases = [
            (self.request("::1", 8080), "http://[::1]:8080/headerless?q=1"),
            (self.request("::1", 80, "/"), "http://[::1]/"),
            (self.request("::1", 8443, scheme="https"), "https://[::1]:8443/headerless?q=1"),
            (self.request("fe80::1", 8080, "/a/b?c=%2F"), "http://[fe80::1]:8080/a/b?c=%2F"),
        ]
        for request, expected in cases:
            with self.subTest(url=request.url):
                self.assertEqual(bridge.original_url(request), expected)

    def test_every_other_request_keeps_its_url(self):
        cases = [
            (self.request("127.0.0.1", 8080), "http://127.0.0.1:8080/headerless?q=1"),
            (self.request("localhost", 443, "/x", scheme="https"), "https://localhost/x"),
            (self.request("127.0.0.1", 8443, form="authority"), "127.0.0.1:8443"),
            # An authority-form target keeps the form it has always had, with or without Host.
            (self.request("::1", 8443, form="authority"), "::1:8443"),
            (self.request("::1", 8443, form="authority", host_header="[::1]:8443"), "::1:8443"),
            # A Host header names the origin as the client wrote it, brackets and all.
            (self.request("::1", 8080, host_header="[::1]:8080"), "http://[::1]:8080/headerless?q=1"),
            (self.request("::1", 8080, host_header="localhost:8080"), "http://localhost:8080/headerless?q=1"),
            (self.request("::1", 8080, "*", host_header="localhost:8080"), "http://localhost:8080"),
        ]
        for request, expected in cases:
            with self.subTest(url=request.url, host=request.host_header):
                self.assertEqual(bridge.original_url(request), expected)

    def test_the_event_uses_the_bracketed_url(self):
        addon = bridge.AllAppsBridge()
        module.ctx.master = SimpleNamespace(addons={})
        flow = SimpleNamespace(id="one", request=self.request("::1", 8080), client_conn=SimpleNamespace(id="a"))
        fields = addon.request_fields(flow)
        # Tests/FlowTests.swift checks the row the app shows for this URL.
        self.assertEqual(fields["url"], "http://[::1]:8080/headerless?q=1")
