"""The bridge's use of the spool: followed bodies, previews, stored records and cleanup."""
import asyncio
import base64
from contextlib import contextmanager
import json
import os
from pathlib import Path
import socket
import sys
import tempfile
import threading
import time
import traceback
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch
import uuid
import zlib


if __package__:
    from .bridge_test_support import drain_socket, patch_engine, record_sends, with_state
    from .origin_helpers import async_poll_until, limits, poll_until
    from .spool_test_support import bridge, module, LIMITS, KEY, Message, layer_streams, SpoolCase
else:
    with patch.object(sys, "path", [str(Path(__file__).resolve().parent), *sys.path]):
        from bridge_test_support import drain_socket, patch_engine, record_sends, with_state
        from origin_helpers import async_poll_until, limits, poll_until
        from spool_test_support import bridge, module, LIMITS, KEY, Message, layer_streams, SpoolCase


class BridgeSpoolTests(SpoolCase, unittest.IsolatedAsyncioTestCase):
    def make_bridge(self, **limits):
        addon = bridge.AllAppsBridge()
        addon.loop = asyncio.get_running_loop()
        addon.parent = os.getppid()
        addon.session = "spool-session"
        self.sent = record_sends(addon, optional=True)
        addon.spool = bridge.Spool(self.directory, dict(LIMITS, **limits), addon.spool_ready, KEY)
        self.addCleanup(lambda: addon.spool and addon.spool.close())
        return addon

    @staticmethod
    def flow(request=None, response=None):
        request = request or Message(b"", {})
        request.first_line_format = "relative"
        request.host_header = "localhost:8787"
        request.scheme = "http"
        request.path = "/v1/orders"
        request.method = "POST"
        request.data = SimpleNamespace(method=b"POST")
        request.timestamp_start = 1
        return SimpleNamespace(id=str(uuid.uuid4()), request=request, response=response,
                               client_conn=SimpleNamespace(id="client"), metadata={}, live=True,
                               error=SimpleNamespace(timestamp=2, msg="Client disconnected"))

    def early_response(self, addon):
        """An upload streams past 64 KiB, then the origin answers 413 before it ends."""
        flow = self.flow(Message(None, {}))
        addon.requestheaders(flow)
        flow.request.stream = True
        flow.request.stream(b"u" * 100)
        response = Message(b"denied", {})
        response.status_code, response.reason, response.timestamp_start, response.timestamp_end = 413, "Too Large", 1, 2
        flow.response = response
        addon.responseheaders(flow)
        addon.response(flow)
        return flow

    async def stored(self, count, timeout=3):
        def bodies():
            found = [body for kind, fields in self.sent if kind == "stored" for body in fields["bodies"]]
            return found if len(found) >= count else None

        if found := await async_poll_until(bodies, timeout):
            return found
        self.fail(f"Expected {count} stored bodies; sent {self.sent}")

    async def test_stored_follows_the_flow_event_and_coalesces(self):
        addon = self.make_bridge()
        flows = [self.flow(Message(json.dumps({"n": index}).encode(), {"content-type": "application/json"}))
                 for index in range(100)]
        for flow in flows:
            addon.requestheaders(flow)
            addon.request(flow)
        # Hold the event loop until the writer thread has posted every record, so the coalescing timer cannot
        # fire on a partial set on a busy machine; the batches then depend only on STORED_BATCH.
        def posted():
            with addon.spool.lock:
                return len(addon.spool.records) == len(flows)

        poll_until(posted, interval=0.005)
        bodies = await self.stored(100)
        stored_events = [index for index, (kind, _) in enumerate(self.sent) if kind == "stored"]
        self.assertEqual(len(stored_events), 2)
        self.assertEqual([len(self.sent[index][1]["bodies"]) for index in stored_events], [64, 36])
        last_request = max(index for index, (kind, _) in enumerate(self.sent) if kind == "request")
        self.assertLess(last_request, stored_events[0])
        self.assertEqual({body["flowID"] for body in bodies}, {flow.id for flow in flows})
        self.assertTrue(all(body["complete"] and body["side"] == "request" for body in bodies))

    async def test_streamed_response_is_closed_at_the_response_hook(self):
        addon = self.make_bridge()
        response = Message(None, {"content-encoding": "br"})
        response.status_code, response.reason, response.timestamp_start, response.timestamp_end = 200, "OK", 1, 2
        flow = self.flow(response=response)
        addon.responseheaders(flow)
        chunks = [os.urandom(50_000) for _ in range(4)]
        layer_streams(response, chunks)
        addon.response(flow)
        [body] = await self.stored(1)
        self.assertEqual(body, {"flowID": flow.id, "side": "response", "bytes": 200_000,
                                "diskBytes": bridge.disk_size(200_000), "complete": True, "encoding": "br"})
        self.assertEqual(self.contents((flow.id, "response")), b"".join(chunks))
        kinds = [kind for kind, _ in self.sent]
        self.assertLess(kinds.index("response"), kinds.index("stored"))

    async def test_a_stream_the_copy_never_saw_is_reported_unavailable(self):
        addon = self.make_bridge()
        response = Message(None, {})
        response.status_code, response.reason, response.timestamp_start, response.timestamp_end = 200, "OK", 1, 2
        flow = self.flow(response=response)
        # A future runtime streams without going through the descriptor.
        with patch_engine(bridge, "follow_stream", lambda message, copy: False):
            addon.responseheaders(flow)
        self.assertEqual(layer_streams(response, [b"x" * 70_000]), [b"x" * 70_000])
        addon.response(flow)
        [body] = await self.stored(1)
        self.assertEqual((body["bytes"], body["complete"], body["reason"]), (0, False, "streamUnavailable"))

    async def test_an_error_mid_stream_keeps_the_prefix_as_interrupted(self):
        addon = self.make_bridge()
        response = Message(None, {})
        flow = self.flow(response=response)
        addon.responseheaders(flow)
        response.stream = True
        response.stream(b"partial")
        addon.error(flow)
        [body] = await self.stored(1)
        self.assertEqual((body["bytes"], body["reason"]), (7, "interrupted"))
        self.assertEqual(self.contents((flow.id, "response")), b"partial")

    async def test_an_upload_left_open_by_a_closed_client_is_interrupted(self):
        addon = self.make_bridge()
        flow = self.early_response(addon)
        [response] = await self.stored(1)
        self.assertEqual((response["side"], response["complete"]), ("response", True))
        self.assertTrue(addon.spool.following((flow.id, "request")))
        addon.client_disconnected(SimpleNamespace(id="client"))
        bodies = await self.stored(2)
        request = next(body for body in bodies if body["side"] == "request")
        self.assertEqual((request["bytes"], request["complete"], request["reason"]), (100, False, "interrupted"))
        self.assertNotIn(flow.id, addon.followed)

    async def test_an_upload_left_open_by_a_reset_stream_is_interrupted_when_the_flow_ends(self):
        addon = self.make_bridge()
        with patch_engine(bridge, "FOLLOW_POLL", 0.05):
            flow = self.early_response(addon)
            await self.stored(1)
            await asyncio.sleep(0.2)
            # A live flow keeps its upload open: the client may still be sending.
            self.assertTrue(addon.spool.following((flow.id, "request")))
            # An HTTP/2 reset ends the flow without a hook; the connection stays open.
            flow.live = False
            bodies = await self.stored(2)
        request = next(body for body in bodies if body["side"] == "request")
        self.assertEqual((request["bytes"], request["reason"]), (100, "interrupted"))
        self.assertEqual(addon.followed, {})
        self.assertFalse(addon.spool.following((flow.id, "request")))

    async def test_completed_flows_are_not_followed(self):
        addon = self.make_bridge()
        flow = self.flow(Message(b"body"))
        response = Message(b"reply", {})
        response.status_code, response.reason, response.timestamp_start, response.timestamp_end = 200, "OK", 1, 2
        flow.response = response
        addon.requestheaders(flow)
        addon.request(flow)
        addon.responseheaders(flow)
        addon.response(flow)
        await self.stored(2)
        self.assertEqual(addon.followed, {})

    async def test_full_batches_of_records_drain_without_waiting(self):
        addon = self.make_bridge()
        loop = addon.loop = Mock(spec=asyncio.AbstractEventLoop)
        batch = bridge.STORED_BATCH
        keys = [self.key("request") for _ in range(2 * batch + 1)]

        # Build the backlog during the first record's coalescing window. Post completed records
        # directly so file creation and sealing cannot affect the delivery checks.
        addon.spool.report(keys[0], 1, None, bridge.NO_ENCODING, bridge.disk_size(1))
        loop.call_soon_threadsafe.assert_called_once_with(addon.schedule_stored)
        loop.call_soon_threadsafe.call_args.args[0]()
        loop.call_later.assert_called_once_with(bridge.STORED_INTERVAL, addon.send_stored)
        for key in keys[1:]:
            addon.spool.report(key, 1, None, bridge.NO_ENCODING, bridge.disk_size(1))
        loop.call_later.call_args.args[1]()

        loop.call_soon.assert_called_once_with(addon.send_stored)
        self.assertEqual(len(self.sent), 1)
        loop.call_soon.call_args.args[0]()
        self.assertEqual(loop.call_soon.call_count, 2)
        loop.call_soon.assert_called_with(addon.send_stored)
        self.assertEqual(len(self.sent), 2)
        loop.call_soon.call_args.args[0]()

        loop.call_later.assert_called_once_with(bridge.STORED_INTERVAL, addon.send_stored)
        self.assertEqual(loop.call_soon.call_count, 2)
        self.assertIsNone(addon.stored_timer)
        self.assertFalse(addon.spool.has_records())
        self.assertEqual([kind for kind, _ in self.sent], ["stored"] * 3)
        self.assertEqual([len(fields["bodies"]) for _, fields in self.sent], [batch, batch, 1])
        self.assertEqual([body["flowID"] for _, fields in self.sent for body in fields["bodies"]],
                         [flow_id for flow_id, _ in keys])

    async def test_partial_batch_waits_to_coalesce(self):
        addon = self.make_bridge()
        loop = addon.loop = Mock(spec=asyncio.AbstractEventLoop)
        first, second = self.key("request"), self.key("request")
        addon.spool.report(first, 1, None, bridge.NO_ENCODING, bridge.disk_size(1))

        loop.call_soon_threadsafe.assert_called_once_with(addon.schedule_stored)
        loop.call_soon_threadsafe.call_args.args[0]()
        loop.call_later.assert_called_once_with(bridge.STORED_INTERVAL, addon.send_stored)
        addon.spool.report(second, 1, None, bridge.NO_ENCODING, bridge.disk_size(1))
        loop.call_soon_threadsafe.assert_called_once_with(addon.schedule_stored)
        loop.call_soon.assert_not_called()
        self.assertEqual(self.sent, [])

        loop.call_later.call_args.args[1]()
        [(kind, fields)] = self.sent
        self.assertEqual(kind, "stored")
        self.assertEqual([body["flowID"] for body in fields["bodies"]], [first[0], second[0]])
        loop.call_later.assert_called_once_with(bridge.STORED_INTERVAL, addon.send_stored)
        loop.call_soon.assert_not_called()
        self.assertIsNone(addon.stored_timer)

    async def test_disconnect_halts_the_spool(self):
        addon = self.make_bridge()
        addon.master = SimpleNamespace(shutdown=lambda: None)
        addon.disconnect()
        key = self.key()
        addon.spool.store(key, b"after the app has gone")
        await asyncio.sleep(0.2)
        self.assertFalse(Path(self.directory, bridge.body_file(key)).exists())

    async def test_done_removes_the_directory_when_mitten_has_gone(self):
        addon = self.make_bridge()
        flow = self.flow(Message(b"kept"))
        addon.request(flow)
        await self.stored(1)
        addon.closed = threading.Event()
        addon.master = SimpleNamespace(addons=[], shutdown=lambda: None)
        addon.connection = socket.socket(socket.AF_UNIX)
        addon.rules_socket = socket.socket(socket.AF_UNIX)
        addon.rules_path = os.path.join(tempfile.gettempdir(), f"mitten-rules-{uuid.uuid4()}")
        addon.parent = os.getppid() + 1_000_000
        addon.done()
        self.assertIsNone(addon.spool)
        self.assertFalse(os.path.exists(self.directory))

    async def test_a_failing_follow_never_costs_the_flow_its_events(self):
        addon = self.make_bridge()
        flow = self.flow(Message(b"body"))
        with patch_engine(bridge, "follow_stream", side_effect=RuntimeError("unexpected")):
            addon.requestheaders(flow)
        self.assertEqual([kind for kind, _ in self.sent], ["request"])

    async def test_a_spool_that_cannot_start_fails_open(self):
        addon = bridge.AllAppsBridge()
        addon.loop = asyncio.get_running_loop()
        with patch.object(bridge.threading.Thread, "start", side_effect=RuntimeError("can't start new thread")):
            addon.open_spool(self.directory, limits(floor=0), KEY)
        self.assertIsNone(addon.spool)
        self.assertEqual(addon.spool_problem, "spoolUnavailable")

    async def test_flows_without_a_uuid_are_not_kept(self):
        addon = self.make_bridge()
        flow = self.flow(Message(b"body"))
        flow.id = "../../escape"
        addon.requestheaders(flow)
        addon.request(flow)
        await asyncio.sleep(0.2)
        self.assertNotIn("stored", [kind for kind, _ in self.sent])
        self.assertEqual(os.listdir(self.directory), [])

    async def test_parent_gone_removes_the_directory_but_stop_keeps_it(self):
        addon = self.make_bridge()
        flow = self.flow(Message(b"kept"))
        addon.request(flow)
        await self.stored(1)
        addon.close_spool()
        self.assertTrue(Path(self.directory, bridge.body_file((flow.id, "request"))).exists())
        addon.spool = bridge.Spool(self.directory, LIMITS, addon.spool_ready, KEY)
        addon.parent = os.getppid() + 1_000_000
        addon.close_spool()
        self.assertFalse(os.path.exists(self.directory))

    async def test_stored_records_and_diagnostics_go_out_in_order(self):
        addon = self.make_bridge()
        first, second = {"flowID": "a"}, {"flowID": "b"}
        with addon.spool.lock:
            addon.spool.records.extend([first, {"diagnostic": "spoolDiscarded"}, second])
        addon.send_stored()
        self.assertEqual(self.sent, [("stored", {"bodies": [first]}), ("diagnostic", {"category": "spoolDiscarded"}),
                                     ("stored", {"bodies": [second]})])

    async def test_ready_announces_the_spool_or_its_problem(self):
        addon = bridge.AllAppsBridge()
        addon.loop = asyncio.get_running_loop()
        addon.policy = bridge.Policy.parse({"revision": 1, "apps": [], "httpsApps": [], "httpsDomains": [], "system": False, "paused": False})
        addon.open_spool(self.directory, "body=1,ceiling=0,floor=0,queue=0", KEY)
        self.assertIsNone(addon.spool)
        self.assertEqual(addon.spool_problem, "spoolUnavailable")
        # The diagnostic follows ready, so the app, which applies events once live, receives it.
        problem_sent = record_sends(addon)
        addon.mode = "local"
        server = SimpleNamespace(mode=SimpleNamespace(full_spec="local"), is_running=True)
        module.ctx.master = SimpleNamespace(addons={"proxyserver": SimpleNamespace(servers=[server])},
                                            shutdown=lambda: None)

        async def acknowledged_first():
            return None

        addon.wait_for_rules = acknowledged_first
        with patch.object(bridge.importlib.metadata, "version", return_value="0.12.16"):
            await addon.running()
        self.assertEqual(problem_sent, [("ready", {}), ("diagnostic", {"category": "spoolUnavailable"})])
        addon.open_spool("", "")
        addon.spool_problem = None
        addon.open_spool(self.directory, limits(floor=0), KEY)
        self.addCleanup(addon.spool.close)
        self.assertIsNone(addon.spool_problem)
        sent = record_sends(addon)
        addon.mode = "local"
        server = SimpleNamespace(mode=SimpleNamespace(full_spec="local"), is_running=True)
        module.ctx.master = SimpleNamespace(addons={"proxyserver": SimpleNamespace(servers=[server])},
                                            shutdown=lambda: None)

        async def acknowledged():
            return None

        addon.wait_for_rules = acknowledged
        with patch.object(bridge.importlib.metadata, "version", return_value="0.12.16"):
            await addon.running()
        self.assertEqual(sent, [("ready", {"spool": 2})])
        module.ctx.master = SimpleNamespace(addons={})

    # Early previews of streamed bodies (complete bodies slice 3).

    def streamed_response(self, headers=None):
        response = Message(None, headers or {"content-type": "application/json"})
        response.status_code, response.reason, response.timestamp_start, response.timestamp_end = 200, "OK", 1, 2
        return response

    def previews(self):
        return [fields for kind, fields in self.sent if kind == "preview"]

    async def test_a_streamed_body_is_previewed_from_its_first_chunks_before_its_response(self):
        addon = self.make_bridge()
        response = self.streamed_response({"content-type": "application/json", "content-length": "200000"})
        flow = self.flow(response=response)
        addon.responseheaders(flow)
        document = json.dumps({"items": ["x" * 100] * 1000}).encode()
        response.stream = True
        response.stream(document[:70_000])
        [preview] = self.previews()
        body = preview["response"]["body"]
        self.assertEqual((preview["flowID"], body["kind"], body["truncated"], body["mime"], body["byteCount"]),
                         (flow.id, "text", True, "application/json", 200_000))
        self.assertEqual(body["text"], document[:bridge.BODY_LIMIT].decode())
        self.assertFalse(body["replayUTF8"])
        self.assertNotIn("request", preview)
        # The preview is full: later chunks send no more, and the response event follows it.
        response.stream(document[70_000:])
        response.stream(b"")
        addon.response(flow)
        kinds = [kind for kind, _ in self.sent]
        self.assertEqual(kinds.count("preview"), 1)
        self.assertLess(kinds.index("preview"), kinds.index("response"))
        self.assertEqual(addon.previews, {})

    async def test_a_body_of_unknown_length_that_switches_to_streaming_is_previewed_at_once(self):
        addon = self.make_bridge()
        response = self.streamed_response({"content-type": "text/plain"})
        flow = self.flow(response=response)
        addon.responseheaders(flow)
        chunks = [b"a" * 70_000, b"b" * 10]
        self.assertEqual(layer_streams(response, chunks), chunks)
        [preview] = self.previews()
        body = preview["response"]["body"]
        self.assertEqual((body["kind"], len(body["text"]), body["truncated"]), ("text", bridge.BODY_LIMIT, True))
        self.assertNotIn("byteCount", body)
        self.assertFalse(body["replayUTF8"])

    async def test_a_stream_held_open_is_previewed_after_a_short_delay_and_grows(self):
        addon = self.make_bridge()
        response = self.streamed_response()
        flow = self.flow(response=response)
        # Check the scheduled intervals, not how soon a loaded test runner resumes after sleep.
        loop = addon.loop = Mock(spec=asyncio.AbstractEventLoop)
        loop.call_later.side_effect = lambda *_: Mock()
        key = (flow.id, "response")

        def scheduled(delay):
            preview = addon.previews[key]
            loop.call_later.assert_called_with(delay, addon.send_preview, key, preview)
            return preview.timer

        with patch_engine(bridge, "PREVIEW_DELAY", 0.05):
            addon.responseheaders(flow)
            response.stream = True
            response.stream(b'{"first":')
            self.assertEqual(self.previews(), [])
            scheduled(0.05)
            addon.send_preview(key, addon.previews[key])
            self.assertEqual([p["response"]["body"]["text"] for p in self.previews()], ['{"first":'])
            self.assertIsNone(addon.previews[key].timer)

            response.stream(b' "second"')
            scheduled(0.1)
            self.assertEqual(len(self.previews()), 1)
            addon.send_preview(key, addon.previews[key])
            self.assertEqual([p["response"]["body"]["text"] for p in self.previews()], ['{"first":', '{"first": "second"'])
            self.assertTrue(all(p["response"]["body"]["truncated"] and not p["response"]["body"]["replayUTF8"]
                                for p in self.previews()))
            # The response event supersedes a preview still waiting.
            response.stream(b"}")
            pending = scheduled(0.2)
            addon.response(flow)
            pending.cancel.assert_called_once_with()
        self.assertEqual(len(self.previews()), 2)
        self.assertEqual(addon.previews, {})

    async def test_a_gzip_stream_is_previewed_decoded(self):
        import gzip
        addon = self.make_bridge()
        response = self.streamed_response({"content-type": "application/json", "content-encoding": "gzip"})
        flow = self.flow(response=response)
        addon.responseheaders(flow)
        document = json.dumps([{"id": index, "note": os.urandom(8).hex()} for index in range(20_000)]).encode()
        wire = gzip.compress(document)
        response.stream = True
        response.stream(wire[:bridge.BODY_LIMIT + 1])
        [preview] = self.previews()
        text = preview["response"]["body"]["text"]
        self.assertTrue(document.decode().startswith(text) and 0 < len(text) <= bridge.BODY_LIMIT)

    @staticmethod
    def coded(document, encoding):
        import brotli, gzip
        from compression import zstd
        def raw_deflate(data):
            coder = zlib.compressobj(6, zlib.DEFLATED, -15)
            return coder.compress(data) + coder.flush()
        single = {"gzip": gzip.compress, "br": lambda data: brotli.compress(data, quality=5),
                  "zstd": zstd.compress, "deflate": raw_deflate}
        for coding in [token.strip() for token in encoding.split(",")]:
            document = single[coding](document)
        return document

    def test_streamed_zstd_preview_bounds_and_frame_boundaries(self):
        from compression import zstd
        first = zstd.compress(b"first")
        self.assertEqual(bridge.decode_prefix("zstd", first + zstd.compress(b"second"), 8), b"firstsec")
        self.assertEqual(bridge.decode_prefix("zstd", first + b"invalid", 32), b"first")
        self.assertEqual(bridge.decode_prefix("zstd", zstd.compress(bytes(1 << 20)), 32), bytes(32))
        wide = zstd.ZstdCompressor(options={zstd.CompressionParameter.window_log: 27,
                                           zstd.CompressionParameter.content_size_flag: 0})
        wire = wide.compress(b"first") + wide.flush()
        self.assertEqual(bridge.decode_prefix("zstd", wire, 32), b"")

    async def test_every_supported_coding_is_previewed_decoded(self):
        document = json.dumps([{"id": index, "note": os.urandom(8).hex()} for index in range(20_000)]).encode()
        for encoding in ("br", "zstd", "deflate", "gzip, br", "br, zstd"):
            with self.subTest(encoding=encoding):
                addon = self.make_bridge()
                response = self.streamed_response({"content-type": "application/json", "content-encoding": encoding})
                flow = self.flow(response=response)
                addon.responseheaders(flow)
                response.stream = True
                response.stream(self.coded(document, encoding)[:bridge.BODY_LIMIT + 1])
                body = self.previews()[-1]["response"]["body"]
                self.assertEqual(body["kind"], "text", body)
                self.assertTrue(document.decode().startswith(body["text"]) and 0 < len(body["text"]) <= bridge.BODY_LIMIT)
        # Bytes that do not decode stay unavailable (zstd and gzip check their first bytes; br has no
        # magic number, so random bytes can decode a little), and so do more than two codings.
        for encoding, wire in (("zstd", os.urandom(bridge.BODY_LIMIT + 1)), ("gzip", b"\x00" * (bridge.BODY_LIMIT + 1)),
                               ("gzip, br, zstd", self.coded(document, "gzip, br, zstd"))):
            addon = self.make_bridge()
            response = self.streamed_response({"content-type": "application/json", "content-encoding": encoding})
            flow = self.flow(response=response)
            addon.responseheaders(flow)
            response.stream = True
            response.stream(wire[:bridge.BODY_LIMIT + 1])
            self.assertEqual(self.previews()[-1]["response"]["body"]["kind"], "unavailable", encoding)

    async def test_a_second_gzip_member_that_has_only_begun_keeps_the_first(self):
        import gzip
        addon = self.make_bridge()
        response = self.streamed_response({"content-type": "text/plain", "content-encoding": "gzip"})
        flow = self.flow(response=response)
        first, second = b"first member " * 300, b"second member " * 20_000
        with patch_engine(bridge, "PREVIEW_DELAY", 0.02):
            addon.responseheaders(flow)
            response.stream = True
            response.stream(gzip.compress(first))
            await asyncio.sleep(0.05)
            response.stream(gzip.compress(second)[:5])
            await asyncio.sleep(0.1)
        texts = [preview["response"]["body"].get("text") for preview in self.previews()]
        self.assertEqual(texts, [first.decode(), first.decode()])

    async def test_a_preview_of_a_bomb_costs_its_cap(self):
        import gzip, brotli
        zeros = bytes(256 << 20)
        for encoding, wire in (("gzip", gzip.compress(zeros, 9)), ("gzip, br", brotli.compress(gzip.compress(zeros, 9), quality=5))):
            addon = self.make_bridge()
            response = self.streamed_response({"content-type": "application/octet-stream", "content-encoding": encoding})
            flow = self.flow(response=response)
            addon.responseheaders(flow)
            response.stream = True
            with patch_engine(bridge, "PREVIEW_DELAY", 0.01):
                started = time.monotonic()
                response.stream(wire[:bridge.BODY_LIMIT + 1])
                # A small coded body is previewed after the delay, a full one at once.
                await asyncio.sleep(0.25)
                self.assertLess(time.monotonic() - started, 0.5, encoding)
            body = self.previews()[-1]["response"]["body"]
            self.assertEqual((body["kind"], body.get("text")), ("binary", None), encoding)

    async def test_previews_share_a_memory_budget(self):
        addon = self.make_bridge()
        with patch_engine(bridge, "PREVIEW_BUDGET", 100_000), patch_engine(bridge, "PREVIEW_DELAY", 10):
            responses = []
            for _ in range(3):
                response = self.streamed_response()
                flow = self.flow(response=response)
                addon.responseheaders(flow)
                response.stream = True
                response.stream(b"x" * 40_000)
                responses.append((flow, response))
            # The third took what was left, 20,000 bytes, and was sent and ended at once: it cannot grow.
            self.assertEqual([len(p["response"]["body"]["text"]) for p in self.previews()], [20_000])
            self.assertEqual(addon.preview_bytes, 80_000)
            self.assertEqual(sum(len(preview.data) for preview in addon.previews.values()), 80_000)
            # Ending one frees its share.
            addon.response(responses[0][0])
            self.assertEqual(addon.preview_bytes, 40_000)
            for flow, _ in responses[1:]:
                addon.response(flow)
            self.assertEqual((addon.preview_bytes, addon.previews), (0, {}))

    async def test_a_full_event_socket_never_holds_up_the_body(self):
        addon, app = self.socket_bridge()
        # The app is not reading. Fill the socket using nonblocking writes.
        with self.assertRaises(BlockingIOError):
            while True:
                os.write(addon.connection.fileno(), b"x" * 4096)
        response = self.streamed_response()
        flow = self.flow(response=response)
        with patch_engine(bridge, "PREVIEW_DELAY", 0.05):
            addon.responseheaders(flow)
            response.stream = True
            with self.without_socket_waits(addon):
                self.assertEqual(response.stream(b"y" * 70_000), b"y" * 70_000)
            self.assertTrue(addon.previews[(flow.id, "response")].retrying)
            self.assertEqual(addon.event_writer.pending, b"")
            self.assertFalse(addon.disconnected)
            # The app catches up, reading as the app does, on its own thread: the preview goes on a later try, whole.
            received = bytearray()
            app.settimeout(0.5)

            reader = drain_socket(app, received)
            await async_poll_until(lambda: not (addon.previews or addon.event_writer.pending), interval=0.02)
            reader.join(2)
        drained = bytes(received)
        frame = drained[drained.index(b'{"v":1,"type":"preview"'):].split(b"\n", 1)[0]
        self.assertEqual(json.loads(frame)["response"]["body"]["text"], "y" * bridge.BODY_LIMIT)
        self.assertEqual(addon.previews, {})

    async def test_a_socket_with_little_room_never_holds_up_the_body_and_frames_stay_whole(self):
        addon, app = self.socket_bridge()
        response = self.streamed_response()
        flow = self.flow(response=response)
        addon.responseheaders(flow)
        response.stream = True
        with self.without_socket_waits(addon):
            self.assertEqual(response.stream(b"z" * 70_000), b"z" * 70_000)
            # Another preview is dropped while the first is still going out.
            self.assertFalse(addon.send_optional("preview", flowID="other", response={"body": {"kind": "unavailable"}}))
        self.assertFalse(addon.disconnected)
        self.assertTrue(addon.event_writer.pending)
        prefix = app.recv(bridge.BODY_LIMIT, socket.MSG_PEEK | socket.MSG_DONTWAIT)
        self.assertTrue(prefix)
        self.assertNotIn(b"\n", prefix)
        received = bytearray()
        app.settimeout(0.5)

        reader = drain_socket(app, received)
        await async_poll_until(lambda: not addon.event_writer.pending, interval=0.02)
        self.assertEqual(addon.event_writer.pending, b"")
        # A regular event goes after it, whole.
        addon.send("diagnostic", category="after")
        reader.join(2)
        self.assertTrue(received.startswith(prefix))
        lines = bytes(received).split(b"\n")
        frames = [json.loads(line) for line in lines if line]
        self.assertEqual([frame["type"] for frame in frames], ["preview", "diagnostic"])
        self.assertEqual(frames[0]["response"]["body"]["text"], "z" * bridge.BODY_LIMIT)

    def socket_bridge(self):
        addon = self.make_bridge()
        del addon.send_optional
        del addon.send
        addon.session = "s"
        addon.master = SimpleNamespace(shutdown=lambda: None)
        app, engine = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
        self.addCleanup(app.close)
        self.addCleanup(engine.close)
        # A full preview should be larger than the socket's send buffer.
        engine.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 8192)
        engine.settimeout(0.25)
        addon.connection = engine
        return addon, app

    @contextmanager
    def without_socket_waits(self, addon):
        engine = addon.connection
        event_fd = engine.fileno()
        self.assertGreater(engine.gettimeout(), 0)
        self.assertFalse(os.get_blocking(event_fd))
        attempts = []
        real_select = bridge.select.select
        real_write = os.write

        def reject(operation):
            attempts.append(f"Attempted a blocking event socket operation: {operation}\n"
                            + "".join(traceback.format_stack(limit=12)[:-1]))
            self.fail(attempts[-1])

        def select_ready(read, write, errors, timeout=None):
            watched = (event_fd, engine, connection)
            if timeout != 0 and any(item in watched for group in (read, write, errors) for item in group):
                reject("timed select")
            return real_select(read, write, errors, timeout)

        def write_now(fd, data):
            if fd == event_fd and os.get_blocking(fd):
                reject("write on a blocking descriptor")
            return real_write(fd, data)

        # Keep the real fd so nonblocking writes still hit kernel backpressure.
        connection = Mock(spec=socket.socket, wraps=engine)
        connection.send.side_effect = lambda *args: reject("timed send")
        connection.sendall.side_effect = lambda *args: reject("timed sendall")
        with patch.object(addon, "connection", connection), patch.object(bridge.select, "select", select_ready), \
                patch.object(os, "write", write_now):
            try:
                yield
            finally:
                # The body copier can swallow exceptions to keep traffic moving.
                if attempts:
                    self.fail(attempts[0])

    async def test_large_required_frame_on_an_idle_socket_does_not_block_the_loop(self):
        addon, app = self.socket_bridge()
        with self.without_socket_waits(addon):
            addon.send("response", flowID="large", response={"body": {"text": "x" * bridge.BODY_LIMIT}})
            self.assertTrue(addon.event_writer.pending)
            addon.send("diagnostic", category="after")
        app.setblocking(False)
        received = bytearray()
        while received.count(b"\n") < 2:
            chunk = await asyncio.wait_for(addon.loop.sock_recv(app, 8192), 2)
            self.assertTrue(chunk)
            received.extend(chunk)
        frames = [json.loads(line) for line in received.splitlines()]
        self.assertEqual([frame["type"] for frame in frames], ["response", "diagnostic"])
        self.assertEqual(frames[0]["response"]["body"]["text"], "x" * bridge.BODY_LIMIT)
        self.assertFalse(addon.disconnected)
        self.assertIsNone(addon.event_writer.deadline)

    async def test_required_events_behind_a_partial_preview_wait_on_the_writer_in_order(self):
        addon, app = self.socket_bridge()
        response = self.streamed_response()
        flow = self.flow(response=response)
        addon.responseheaders(flow)
        response.stream = True
        with self.without_socket_waits(addon):
            response.stream(b"z" * 70_000)
            self.assertTrue(addon.event_writer.pending)
            # The app has not read yet. New required events queue behind the preview.
            other = self.flow()
            addon.requestheaders(other)
            addon.send("diagnostic", category="after")
        self.assertFalse(addon.disconnected)
        received = bytearray()
        app.settimeout(0.5)

        reader = drain_socket(app, received)
        await async_poll_until(lambda: not addon.event_writer.pending, interval=0.02)
        reader.join(2)
        frames = [json.loads(line) for line in bytes(received).split(b"\n") if line]
        self.assertEqual([(frame["type"], frame.get("flowID")) for frame in frames],
                         [("preview", flow.id), ("request", other.id), ("diagnostic", None)])
        self.assertFalse(addon.disconnected)

    async def test_an_app_that_takes_nothing_behind_a_preview_is_treated_as_gone(self):
        addon, _ = self.socket_bridge()
        response = self.streamed_response()
        flow = self.flow(response=response)
        addon.responseheaders(flow)
        response.stream = True
        response.stream(b"z" * 70_000)
        addon.send("diagnostic", category="required")
        self.assertFalse(addon.disconnected)
        await asyncio.sleep(0.4)
        # As a blocking send would after its timeout.
        self.assertTrue(addon.disconnected)
        self.assertEqual(addon.event_writer.pending, b"")

    async def test_a_queue_drained_by_a_blocking_send_leaves_no_deadline_behind(self):
        addon, app = self.socket_bridge()
        received = bytearray()
        reading = threading.Event()
        stop = threading.Event()
        app.settimeout(0.02)

        def read():
            while not stop.is_set():
                if not reading.is_set():
                    time.sleep(0.005)
                    continue
                try:
                    chunk = app.recv(1 << 20)
                except (TimeoutError, socket.timeout, BlockingIOError):
                    continue
                except OSError:
                    return
                if not chunk:
                    return
                received.extend(chunk)

        reader = threading.Thread(target=read, daemon=True)
        reader.start()
        self.addCleanup(stop.set)
        first, second = self.streamed_response(), self.streamed_response()
        flows = (self.flow(response=first), self.flow(response=second))
        with patch_engine(bridge, "OUTGOING_LIMIT", 100_000):
            addon.responseheaders(flows[0])
            first.stream = True
            first.stream(b"a" * 70_000)
            self.assertTrue(addon.event_writer.pending)
            # Required frames queue behind it and arm the deadline; the app then reads, and the frame that
            # crosses the cap drains everything with a blocking send.
            addon.send("diagnostic", category="queued")
            self.assertIsNotNone(addon.event_writer.deadline)
            reading.set()
            # Cross the cap with one frame so no later nonblocking writes can still be pending.
            addon.send("diagnostic", category="overflow", pad="p" * 90_000)
            self.assertEqual((addon.event_writer.pending, addon.event_writer.deadline), (b"", None))
            # The app pauses again; a second preview goes in part, past where the old deadline would fire.
            await asyncio.sleep(0.1)
            reading.clear()
            await asyncio.sleep(0.05)
            addon.responseheaders(flows[1])
            second.stream = True
            second.stream(b"b" * 70_000)
            await asyncio.sleep(0.4)
            self.assertFalse(addon.disconnected, "A stale deadline ended the capture")
            # The app reads again: the second preview arrives whole.
            reading.set()
            await async_poll_until(lambda: not addon.event_writer.pending, interval=0.02)
            await asyncio.sleep(0.1)
            frames = [json.loads(line) for line in bytes(received).split(b"\n") if line]
            previews = [frame for frame in frames if frame["type"] == "preview"]
            self.assertEqual([frame["flowID"] for frame in previews], [flows[0].id, flows[1].id])
            self.assertEqual(previews[1]["response"]["body"]["text"], "b" * bridge.BODY_LIMIT)
            self.assertEqual([frame["category"] for frame in frames if frame["type"] == "diagnostic"],
                             ["queued", "overflow"])
            # The opposite still holds: a peer that stops reading for good is disconnected by a deadline
            # armed after the fallback.
            reading.clear()
            await asyncio.sleep(0.05)
            third = self.streamed_response()
            addon.responseheaders(self.flow(response=third))
            third.stream = True
            third.stream(b"c" * 70_000)
            addon.send("diagnostic", category="required")
            await asyncio.sleep(0.5)
            self.assertTrue(addon.disconnected)

    async def test_a_preview_that_fills_while_its_delay_runs_goes_at_once(self):
        for budget, chunks in ((3, [b"0", b"1234"]), (bridge.PREVIEW_BUDGET, [b"0", b"x" * 70_000])):
            addon = self.make_bridge()
            with patch_engine(bridge, "PREVIEW_BUDGET", budget), patch_engine(bridge, "PREVIEW_DELAY", 30):
                response = self.streamed_response({"content-type": "text/plain"})
                flow = self.flow(response=response)
                addon.responseheaders(flow)
                response.stream = True
                for chunk in chunks:
                    response.stream(chunk)
                # The response ends before the long delay would have run: the full preview went already.
                addon.response(flow)
            texts = [p["response"]["body"]["text"] for p in self.previews()]
            self.assertEqual(len(texts), 1, budget)
            self.assertTrue(texts[0].startswith("0") and len(texts[0]) == min(3, budget) if budget == 3
                            else len(texts[0]) == bridge.BODY_LIMIT, texts[0][:10])

    async def test_a_preview_cut_short_by_the_budget_never_skips_bytes(self):
        addon = self.make_bridge()
        with patch_engine(bridge, "PREVIEW_BUDGET", 3), patch_engine(bridge, "PREVIEW_DELAY", 0.02):
            response = self.streamed_response({"content-type": "text/plain"})
            flow = self.flow(response=response)
            addon.responseheaders(flow)
            response.stream = True
            response.stream(b"01234")
            await asyncio.sleep(0.05)
            response.stream(b"56")
            await asyncio.sleep(0.05)
        self.assertEqual([p["response"]["body"]["text"] for p in self.previews()], ["012"])
        self.assertEqual((addon.previews, addon.preview_bytes), ({}, 0))

    async def test_newline_delimited_json_streams_are_previewed_as_text(self):
        addon = self.make_bridge()
        for mime in ("application/x-ndjson", "application/ndjson", "application/jsonl"):
            with self.subTest(mime=mime):
                self.check_json_lines_preview(addon, mime)

    def check_json_lines_preview(self, addon, mime):
        content_type = f"{mime}; charset=utf-8"
        line = '{"item":"café"}\n'.encode()
        prefix = line * 3 + b'{"item":"'
        prefix += b"x" * (bridge.BODY_LIMIT - len(prefix) - 1)
        wire = prefix + 'é"}\n'.encode()  # The preview limit falls inside the final é.
        response = self.streamed_response({"content-type": content_type, "content-length": str(len(wire))})
        flow = self.flow(response=response)
        addon.responseheaders(flow)
        response.stream = True
        self.assertEqual(response.stream(wire), wire)
        [preview] = [event for event in self.previews() if event["flowID"] == flow.id]
        addon.unfollow(flow.id)
        self.assertEqual(preview["response"]["body"], {
            "kind": "text", "mime": mime, "contentType": content_type,
            "byteCount": len(wire), "text": prefix.decode(),
            "truncated": True, "replayUTF8": False,
        })
        # The engine still describes a buffered NDJSON body as binary in its event snapshot.
        self.assertEqual(bridge.body(Message(line, {"content-type": content_type})), {
            "kind": "binary", "mime": mime, "byteCount": len(line),
        })

    # Live event-stream windows are independent of the fixed raw preview.

    def windows(self):
        return [(fields["flowID"], fields["streamWindow"]) for kind, fields in self.sent
                if kind == "preview" and "streamWindow" in fields]

    def event_stream(self, addon, headers=None, *, flow_options=None, state=None):
        response = self.streamed_response(headers or {"content-type": "text/event-stream"})
        response.timestamp_end = None
        flow = self.flow(response=response)
        with_state(bridge, flow, **(state or {}))
        for name, value in (flow_options or {}).items():
            setattr(flow.request, name, value)
        addon.responseheaders(flow)
        return flow

    async def test_exhausted_simulation_still_allows_real_origin_streams(self):
        addon = self.make_bridge()
        flow = self.event_stream(addon, state={
            "simulation_winner": True, "simulation_evidence": {"mode": "offline", "attemptLimit": 2},
            "rule_decision": {"outcome": "passedThrough"}})
        raw = b"data: healthy\n\n"
        self.assertTrue(callable(flow.response.stream))
        self.assertEqual(flow.response.stream(raw), raw)
        flow.response.timestamp_end = 2
        addon.response(flow)
        self.assertEqual(self.sent[-1][1]["streamEnd"]["byteCount"], len(raw))
        self.assertEqual(self.sent[-1][1]["timing"]["responseEnd"], 2)
        self.assertEqual(base64.b64decode(self.windows()[-1][1]["data"]), raw)

    async def test_small_split_event_and_rolling_tail_stay_live_and_spool_exact_bytes(self):
        addon = self.make_bridge()
        with patch_engine(bridge, "STREAM_WINDOW_INTERVAL", 0.02):
            flow = self.event_stream(addon)
            response = flow.response
            self.assertTrue(callable(response.stream))
            first = b"data: caf\xc3"
            second = b"\xa9\n\n"
            self.assertEqual(response.stream(first), first)
            self.assertIsNotNone(await async_poll_until(self.windows, timeout=1))
            self.assertEqual(self.windows(), [(flow.id, dict(format="sse", offset=0,
                             data=base64.b64encode(first).decode("ascii")))])
            self.assertEqual(response.stream(second), second)
            self.assertIsNotNone(await async_poll_until(lambda: len(self.windows()) == 2, timeout=1))
            self.assertEqual(base64.b64decode(self.windows()[-1][1]["data"]), first + second)
            self.assertNotIn("response", [kind for kind, _ in self.sent])

            large = b"data: next\n\n" * 8000
            self.assertEqual(response.stream(large), large)
            self.assertIsNotNone(await async_poll_until(lambda: len(self.windows()) == 3, timeout=1))
            window = self.windows()[-1][1]
            limit = bridge.BODY_LIMIT // 2
            self.assertEqual(window["offset"], len(first + second + large) - limit)
            self.assertEqual(base64.b64decode(window["data"]), large[-limit:])
            raw = [fields["response"]["body"] for fields in self.previews() if "response" in fields][-1]
            self.assertEqual(raw["text"], (first + second + large)[:bridge.BODY_LIMIT].decode())

            last = b"data: final\n\n"
            self.assertEqual(response.stream(last), last)
            self.assertEqual(response.stream(b""), b"")
            addon.response(flow)
            window = self.windows()[-1][1]
            whole = first + second + large + last
            self.assertEqual(window["offset"], len(whole) - limit)
            self.assertEqual(base64.b64decode(window["data"]), whole[-limit:])
            self.assertEqual([kind for kind, _ in self.sent][-2:], ["preview", "response"])
            self.assertEqual(self.sent[-1][1]["streamEnd"], dict(format="sse", byteCount=len(whole)))
            await asyncio.sleep(0.06)
            self.assertEqual(len(self.windows()), 4)
            self.assertEqual(addon.stream_windows, {})
            [stored] = await self.stored(1)
            self.assertEqual((stored["bytes"], stored["complete"]), (len(whole), True))
            self.assertEqual(self.contents((flow.id, "response")), whole)

    async def test_event_stream_media_and_forced_streaming_eligibility(self):
        addon = self.make_bridge()
        for mime, format_ in (("text/event-stream", "sse"), ("application/x-ndjson", "ndjson"),
                              ("application/ndjson", "ndjson"), ("application/jsonl", "ndjson")):
            flow = self.event_stream(addon, {"content-type": mime + '; charset="UTF-8"',
                                             "content-encoding": "Identity"})
            self.assertTrue(callable(flow.response.stream))
            self.assertEqual(addon.stream_windows[flow.id].format, format_)
            addon.unfollow(flow.id)
        for headers in (
            {"content-type": "text/event-stream; charset=iso-8859-1"},
            {"content-type": "application/x-ndjson", "content-encoding": "gzip"},
            {"content-type": "application/json"},
        ):
            flow = self.event_stream(addon, headers)
            self.assertFalse(flow.response.stream)
            # Stock large-body streaming still provides its ordinary raw preview, no event window.
            flow.response.stream = True
            self.assertEqual(flow.response.stream(b"item"), b"item")
            self.assertNotIn(flow.id, addon.stream_windows)
        known = self.event_stream(addon, {"content-type": "application/ndjson", "content-length": "7"})
        self.assertFalse(known.response.stream)
        self.assertNotIn(known.id, addon.stream_windows)
        known.response.stream = True
        known.response.stream(b'{"a":1}')
        addon.response(known)
        self.assertEqual(self.windows()[-1], (known.id, dict(format="ndjson", offset=0,
                         data=base64.b64encode(b'{"a":1}').decode("ascii"))))

    async def test_event_stream_preserves_rules_silent_bodyless_and_local_project_flows(self):
        addon = self.make_bridge()
        for state in (
            {"response_rewrite": object()},
            {"early_response_rule": object()},
            {"breakpoint": (SimpleNamespace(phases={"response"}), None)},
            {"simulation_winner": True},
            {"mocked": True}, {"hidden": True}, {"refused": True},
        ):
            flow = self.event_stream(addon, state=state)
            self.assertFalse(flow.response.stream, state)
            self.assertNotIn(flow.id, addon.stream_windows)
            addon.unfollow(flow.id)
        for method in ("HEAD", "CONNECT"):
            flow = self.event_stream(addon, flow_options={"method": method})
            self.assertFalse(flow.response.stream)
            self.assertNotIn(flow.id, addon.stream_windows)
        for status in (101, 204, 205, 304):
            response = self.streamed_response({"content-type": "text/event-stream"})
            response.status_code = status
            flow = self.flow(response=response)
            addon.responseheaders(flow)
            self.assertFalse(response.stream)
            self.assertNotIn(flow.id, addon.stream_windows)

        local = bridge.LocalProjectBridge()
        local.loop = asyncio.get_running_loop()
        self.sent = record_sends(local, optional=True)
        flow = self.event_stream(local, state={"project_admitted": True})
        self.assertFalse(flow.response.stream)
        flow.response.stream = True
        self.assertEqual(flow.response.stream(b"data: local\n\n"), b"data: local\n\n")
        local.response(flow)
        self.assertEqual(self.windows()[-1][0], flow.id)
        self.assertEqual(local.stream_windows, {})

    async def test_event_stream_count_size_coalescing_and_retry_limits(self):
        addon = self.make_bridge()
        with (patch_engine(bridge, "STREAM_WINDOW_COUNT", 2),
              patch_engine(bridge, "STREAM_WINDOW_LIMIT", 8),
              patch_engine(bridge, "STREAM_WINDOW_INTERVAL", 0.02)):
            # Buffered responses don't reserve capacity, even with an eligible content type.
            buffered = [self.event_stream(addon, {"content-type": "text/event-stream", "content-length": "100"})
                        for _ in range(3)]
            self.assertEqual(addon.stream_windows, {})
            flows = [self.event_stream(addon) for _ in range(3)]
            self.assertEqual(set(addon.stream_windows), {flow.id for flow in flows[:2]})
            self.assertFalse(flows[2].response.stream)
            # A response the runtime streams can still pass every byte when the budget is full.
            flows[2].response.stream = True
            # The writer is busy for the first interval. All chunks reach the client even then.
            send_optional = addon.send_optional
            addon.send_optional = Mock(return_value=False)
            for flow in flows:
                self.assertEqual(flow.response.stream(b"0123456789"), b"0123456789")
            timer = addon.stream_windows[flows[0].id].timer
            for piece in (b"a", b"b", b"c"):
                self.assertEqual(flows[0].response.stream(piece), piece)
            self.assertIs(addon.stream_windows[flows[0].id].timer, timer)
            self.assertEqual([len(window.data) for window in addon.stream_windows.values()], [8, 8])
            self.assertIsNotNone(await async_poll_until(lambda: addon.send_optional.call_count >= 2, timeout=1))
            self.assertEqual(self.windows(), [])

            addon.send_optional = send_optional
            self.assertIsNotNone(await async_poll_until(lambda: len(self.windows()) == 2, timeout=1))
            by_flow = dict(self.windows())
            self.assertEqual(by_flow[flows[0].id]["offset"], 5)
            self.assertEqual(base64.b64decode(by_flow[flows[0].id]["data"]), b"56789abc")
            self.assertEqual(base64.b64decode(by_flow[flows[1].id]["data"]), b"23456789")
            await asyncio.sleep(0.08)
            self.assertEqual(len(self.windows()), 2)
            addon.error(flows[0])
            flows[2].response.stream(b"next")
            self.assertIsNotNone(await async_poll_until(lambda: len(self.windows()) == 3, timeout=1))
            self.assertEqual(self.windows()[-1], (flows[2].id, dict(format="sse", offset=10,
                             data=base64.b64encode(b"next").decode("ascii"))))
            for flow in flows[1:] + buffered:
                addon.error(flow)
            self.assertEqual(addon.stream_windows, {})

    async def test_event_stream_error_flush_and_unavailable_optional_frame(self):
        addon = self.make_bridge()
        flow = self.event_stream(addon)
        flow.response.stream(b"data: partial")
        timer = addon.stream_windows[flow.id].timer
        addon.error(flow)
        self.assertEqual([kind for kind, _ in self.sent][-2:], ["preview", "error"])
        self.assertEqual(base64.b64decode(self.windows()[-1][1]["data"]), b"data: partial")
        self.assertEqual(self.sent[-2][1]["response"]["body"]["text"], "data: partial")
        self.assertEqual(self.sent[-1][1]["streamEnd"], dict(format="sse", byteCount=len(b"data: partial")))
        self.assertTrue(timer.cancelled())
        [stored] = await self.stored(1)
        self.assertEqual((stored["complete"], stored["bytes"]), (False, len(b"data: partial")))

        flow = self.event_stream(addon)
        flow.response.stream(b"data: last")
        addon.send_optional = Mock(return_value=False)
        addon.error(flow)
        self.assertEqual(self.sent[-1][0], "error")
        self.assertEqual(self.sent[-1][1]["streamEnd"], dict(format="sse", byteCount=len(b"data: last")))
        self.assertEqual(addon.stream_windows, {})
        self.assertEqual(addon.send_optional.call_count, 2)
        self.assertIn("response", addon.send_optional.call_args_list[0].kwargs)
        self.assertNotIn("response", addon.send_optional.call_args_list[1].kwargs)
        self.assertIn("streamWindow", addon.send_optional.call_args_list[1].kwargs)

    async def test_terminal_window_falls_back_when_the_combined_preview_is_busy(self):
        addon = self.make_bridge()
        flow = self.event_stream(addon)
        flow.response.stream(b"data: final")
        original_optional = addon.send_optional

        def optional(kind, **fields):
            if "response" in fields:
                return False
            return original_optional(kind, **fields)

        addon.send_optional = optional
        addon.response(flow)
        self.assertEqual(base64.b64decode(self.windows()[-1][1]["data"]), b"data: final")
        self.assertEqual(self.sent[-1][1]["streamEnd"], dict(format="sse", byteCount=len(b"data: final")))

    async def test_event_stream_rate_limit_reports_terminal_count_when_a_window_is_omitted(self):
        addon = self.make_bridge()
        with (patch_engine(bridge, "STREAM_WINDOW_RATE", 0),
              patch_engine(bridge, "STREAM_WINDOW_BURST", 512),
              patch_engine(bridge, "STREAM_WINDOW_INTERVAL", 0.02)):
            first = self.event_stream(addon)
            first.response.stream(b"data: first\n\n")
            self.assertIsNotNone(await async_poll_until(lambda: len(self.windows()) == 1, timeout=1))
            next_flow = self.event_stream(addon)
            next_flow.response.stream(b"data: next\n\n")
            # Rate-limited previews cannot consume the available credit or erase the byte count.
            await asyncio.sleep(0.06)
            self.assertEqual(len(self.windows()), 1)
            next_flow.response.stream(b"data: final")
            addon.response(next_flow)
            self.assertEqual(len(self.windows()), 1)
            self.assertEqual(self.sent[-1][1]["streamEnd"],
                             dict(format="sse", byteCount=len(b"data: next\n\ndata: final")))
            addon.response(first)

    async def test_event_stream_rate_refill_serves_waiters_before_continually_active_streams(self):
        addon = self.make_bridge()
        with (patch_engine(bridge, "STREAM_WINDOW_RATE", 0),
              patch_engine(bridge, "STREAM_WINDOW_BURST", 512)):
            flows = [self.event_stream(addon) for _ in range(3)]
            for _ in flows:
                # Enough credit for one frame per interval. Every stream has new data and attempts
                # its update in the same order. Each must nevertheless get a turn.
                addon.stream_window_credit = 512
                for flow in flows:
                    flow.response.stream(b"more")
                    addon.report_stream_window(flow.id, addon.stream_windows[flow.id])
            self.assertEqual([flow_id for flow_id, _ in self.windows()], [flow.id for flow in flows])
            addon.clear_stream_windows()
            self.assertEqual(addon.stream_window_waiters, {})

    async def test_event_stream_window_lifetime_on_reset_revocation_and_disconnect(self):
        addon = self.make_bridge()
        addon.master = SimpleNamespace(shutdown=lambda: None)
        with patch_engine(bridge, "FOLLOW_POLL", 0.02), patch_engine(bridge, "STREAM_WINDOW_INTERVAL", 0.04):
            flow = self.event_stream(addon)
            flow.response.stream(b"data: reset")
            timer = addon.stream_windows[flow.id].timer
            flow.live = False
            self.assertIsNotNone(await async_poll_until(lambda: not addon.stream_windows, timeout=1))
            self.assertTrue(timer.cancelled())
            self.assertEqual(self.sent[-1][0], "error")
            self.assertEqual(self.sent[-1][1]["streamEnd"], dict(format="sse", byteCount=len(b"data: reset")))
            reset_windows = self.windows()
            self.assertEqual(len(reset_windows), 1)
            addon.error(flow)
            self.assertEqual(len([kind for kind, _ in self.sent if kind == "error"]), 1)

            addon.policy = SimpleNamespace(https_domains={"approved.test"}, paused=False)
            addon.intercepted["client"] = ("domain", "approved.test", None)
            flow = self.event_stream(addon)
            flow.response.stream(b"data: revoked")
            timer = addon.stream_windows[flow.id].timer
            addon.installing_policy = SimpleNamespace(https_domains=set(), paused=False)
            self.assertEqual(flow.response.stream(b"\n\n"), b"\n\n")
            self.assertEqual(addon.stream_windows, {})
            self.assertTrue(timer.cancelled())
            addon.installing_policy = None

            flow = self.event_stream(addon)
            flow.response.stream(b"data: gone")
            timer = addon.stream_windows[flow.id].timer
            addon.disconnect()
            self.assertTrue(timer.cancelled())
            self.assertEqual(addon.stream_windows, {})
            await asyncio.sleep(0.08)
            self.assertEqual(self.windows(), reset_windows)

    async def test_client_cancellation_without_http_hook_ends_only_observed_stream_once(self):
        addon = self.make_bridge()
        flow = self.event_stream(addon)
        flow.response.stream(b"data: partial")
        addon.client_disconnected(flow.client_conn)
        terminal = [fields for kind, fields in self.sent if kind == "error"]
        self.assertEqual(len(terminal), 1)
        self.assertEqual(terminal[0]["reason"], "Client disconnected before the response ended.")
        self.assertEqual(terminal[0]["streamEnd"], dict(format="sse", byteCount=len(b"data: partial")))
        self.assertEqual(self.windows()[-1][0], flow.id)
        addon.error(flow)
        addon.response(flow)
        self.assertEqual([kind for kind, _ in self.sent if kind in ("error", "response")], ["error"])
        [record] = await self.stored(1)
        self.assertFalse(record["complete"])
        self.assertEqual(record["bytes"], len(b"data: partial"))

        ordinary = self.event_stream(addon, {"content-type": "application/json"})
        ordinary.response.stream = True
        ordinary.response.stream(b"{")
        addon.client_disconnected(ordinary.client_conn)
        self.assertEqual([kind for kind, _ in self.sent if kind == "error"], ["error"])

    async def test_flush_closes_a_reset_stream_before_forgetting_its_terminal_evidence(self):
        addon = self.make_bridge()
        flow = self.event_stream(addon)
        raw = b"data: one\n\ndata: partial"
        flow.response.stream(raw)
        flow.live = False
        self.assertTrue(addon.flush_records({"v": 1, "id": "reset-stream", "type": "flush"}))
        self.assertTrue(await async_poll_until(lambda: any(kind == "answer" for kind, _ in self.sent)))
        self.assertNotIn(flow.id, addon.responding)
        self.assertNotIn(flow.id, addon.followed)
        self.assertNotIn(flow.id, addon.stream_windows)
        [terminal] = [fields for kind, fields in self.sent if kind == "error"]
        self.assertEqual(terminal["streamEnd"], {"format": "sse", "byteCount": len(raw)})
        self.assertEqual(self.sent[-1], ("answer", {"id": "reset-stream", "ok": True}))
        [record] = await self.stored(1)
        self.assertFalse(record["complete"])
        self.assertEqual(record["bytes"], len(raw))
        addon.error(flow)
        self.assertEqual([kind for kind, _ in self.sent if kind == "error"], ["error"])

    async def test_revoked_client_with_no_hook_does_not_flush_or_synthesize_stream_event(self):
        addon = self.make_bridge()
        addon.policy = SimpleNamespace(https_domains={"approved.test"}, paused=False)
        addon.intercepted["client"] = ("domain", "approved.test", None)
        flow = self.event_stream(addon)
        flow.response.stream(b"data: pending")
        addon.close_client(flow.client_conn.id)
        addon.client_disconnected(flow.client_conn)
        self.assertEqual(self.windows(), [])
        self.assertNotIn("error", [kind for kind, _ in self.sent])
        self.assertEqual(addon.stream_windows, {})

    async def test_buffered_br_and_zstd_bodies_are_previewed_decoded(self):
        from compression import zstd
        small = json.dumps({"error": "quantity must be positive"}).encode()
        large = json.dumps([{"id": index, "note": os.urandom(8).hex()} for index in range(20_000)]).encode()
        for encoding in ("br", "zstd"):
            with self.subTest(encoding=encoding):
                preview = lambda wire: bridge.body(Message(wire, {"content-type": "application/json",
                                                                   "content-encoding": encoding}))
                whole = preview(self.coded(small, encoding))
                self.assertEqual((whole["kind"], whole["text"], whole["truncated"], whole["replayUTF8"]),
                                 ("text", small.decode(), False, False))
                self.assertEqual(whole["byteCount"], len(self.coded(small, encoding)))
                # Longer than the preview: its start, marked truncated.
                cut = preview(self.coded(large, encoding))
                self.assertEqual(cut["kind"], "text")
                self.assertTrue(cut["truncated"] and large.decode().startswith(cut["text"]))
                self.assertEqual(len(cut["text"]), bridge.BODY_LIMIT)
                # Coded data that ends early keeps what decoded, marked truncated, as gzip does.
                coded = self.coded(large, encoding)
                early = preview(coded[:len(coded) // 3])
                self.assertTrue(early["kind"] == "unavailable" or (early["truncated"] and large.decode().startswith(early["text"])))
                # Bytes after the coded data, or bytes that never decode, give no preview.
                self.assertEqual(preview(self.coded(small, encoding) + b"trailing")["kind"], "unavailable")
                self.assertEqual(preview(b"\x00" * 100)["kind"], "unavailable")
        # Several zstd frames read as one body; an empty coded body is empty text.
        frames = zstd.compress(b'{"a":') + zstd.compress(b'1}')
        self.assertEqual(bridge.body(Message(frames, {"content-type": "application/json", "content-encoding": "zstd"}))["text"], '{"a":1}')
        self.assertEqual(bridge.decode_whole("br", self.coded(b"", "br"), 10), (b"", True))
        self.assertIsNone(bridge.decode_whole("gzip", b"", 10))

    async def test_a_buffered_br_or_zstd_bomb_costs_its_cap(self):
        import brotli
        from compression import zstd
        zeros = bytes(256 << 20)
        for encoding, wire in (("br", brotli.compress(zeros, quality=5)), ("zstd", zstd.compress(zeros))):
            with self.subTest(encoding=encoding):
                started = time.monotonic()
                body = bridge.body(Message(wire, {"content-type": "application/octet-stream", "content-encoding": encoding}))
                self.assertLess(time.monotonic() - started, 0.5)
                self.assertEqual(body["kind"], "binary")
                decoded, complete = bridge.decode_whole(encoding, wire, bridge.BODY_LIMIT + 1)
                self.assertEqual((len(decoded), complete), (bridge.BODY_LIMIT + 1, False))

    async def test_many_gzip_members_cost_little(self):
        import gzip
        members = gzip.compress(b"") * 3_000 + gzip.compress(b"text after the empty members")
        started = time.monotonic()
        self.assertEqual(bridge.decode_prefix("gzip", members[:bridge.BODY_LIMIT + 1], bridge.BODY_LIMIT + 1), b"")
        few = gzip.compress(b"") * 100 + gzip.compress(b"text after the empty members")
        self.assertEqual(bridge.decode_prefix("gzip", few, 1000), b"text after the empty members")
        self.assertLess(time.monotonic() - started, 0.2)

    async def test_a_stream_preview_carries_the_full_content_type(self):
        addon = self.make_bridge()
        response = self.streamed_response({"content-type": "text/plain; charset=ISO-8859-1"})
        flow = self.flow(response=response)
        addon.responseheaders(flow)
        response.stream = True
        response.stream("caf\xe9 ".encode("latin-1") * 20_000)
        body = self.previews()[-1]["response"]["body"]
        self.assertEqual((body["contentType"], body["mime"]), ("text/plain; charset=ISO-8859-1", "text/plain"))
        self.assertTrue(body["text"].startswith("caf\xe9 "))
        # Buffered bodies' previews are unchanged.
        self.assertNotIn("contentType", bridge.body(Message(b"x", {"content-type": "text/plain"})))

    async def test_stored_records_carry_the_content_type(self):
        addon = self.make_bridge()
        buffered = self.flow(Message(b"caf\xe9", {"content-type": "text/plain; charset=ISO-8859-1"}))
        addon.request(buffered)
        response = self.streamed_response({"content-type": "application/json; charset=utf-8"})
        streamed = self.flow(response=response)
        addon.responseheaders(streamed)
        response.stream = True
        response.stream(b"[1," * 30_000)
        addon.error(streamed)
        tabbed = self.flow(Message(b"caf\xe9", {"content-type": "text/plain;\tcharset=ISO-8859-1"}))
        addon.request(tabbed)
        unusual = self.flow(Message(b"x", {"content-type": "text/plain; name=" + "y" * 300}))
        addon.request(unusual)
        bodies = {body["flowID"]: body for body in await self.stored(4)}
        self.assertEqual(bodies[tabbed.id]["contentType"], "text/plain; charset=ISO-8859-1")
        self.assertEqual(bodies[buffered.id]["contentType"], "text/plain; charset=ISO-8859-1")
        self.assertEqual((bodies[streamed.id]["contentType"], bodies[streamed.id]["reason"]), ("application/json; charset=utf-8", "interrupted"))
        self.assertNotIn("contentType", bodies[unusual.id])

    async def test_an_over_long_coding_list_is_unrecognized_not_cut(self):
        addon = self.make_bridge()
        e_acute = bytes([0xC3, 0xA9]).decode("utf-8")
        no_break = bytes([0xC2, 0xA0]).decode("utf-8")
        for header in ("gzip" + " " * 124 + ", gzip", "gzip," + " " * 119 + "gzip" + e_acute + ", br", "gzip" + no_break):
            flow = self.flow(Message(b"body", {"content-encoding": header}))
            addon.request(flow)
        bodies = await self.stored(3)
        self.assertEqual([body["encoding"] for body in bodies], ["unrecognized"] * 3)
        # Ordinary spaces and tabs around a list are trimmed as before.
        self.assertEqual(bridge.coding_list(" \tgzip, br\t "), "gzip, br")

    async def test_a_streamed_upload_is_previewed_on_its_request_side(self):
        addon = self.make_bridge()
        flow = self.flow(Message(None, {"content-type": "text/plain"}))
        addon.requestheaders(flow)
        flow.request.stream = True
        flow.request.stream(b"u" * 70_000)
        preview = self.previews()[-1]
        self.assertEqual(len(preview["request"]["body"]["text"]), bridge.BODY_LIMIT)
        self.assertNotIn("response", preview)
        kinds = [kind for kind, _ in self.sent]
        self.assertLess(kinds.index("request"), kinds.index("preview"))

    async def test_previews_need_no_spool(self):
        addon = self.make_bridge()
        addon.spool.close()
        addon.spool = None
        response = self.streamed_response()
        flow = self.flow(response=response)
        addon.responseheaders(flow)
        response.stream = True
        response.stream(b"[" + b"1," * 40_000)
        self.assertEqual(len(self.previews()), 1)
        addon.response(flow)
        self.assertEqual((addon.previews, addon.followed), ({}, {}))

    async def test_an_error_mid_stream_ends_the_preview(self):
        addon = self.make_bridge()
        response = self.streamed_response()
        flow = self.flow(response=response)
        with patch_engine(bridge, "PREVIEW_DELAY", 0.05):
            addon.responseheaders(flow)
            response.stream = True
            response.stream(b"partial")
            addon.error(flow)
            # mitmproxy clears `live` as the flow ends.
            flow.live = False
            await asyncio.sleep(0.15)
        self.assertEqual(self.previews(), [])
        self.assertEqual(addon.previews, {})

    async def test_a_client_that_leaves_ends_the_preview(self):
        addon = self.make_bridge()
        response = self.streamed_response()
        # Still arriving: a response that has ended keeps its body for the response hook (small fixes).
        response.timestamp_end = None
        flow = self.flow(response=response)
        with patch_engine(bridge, "PREVIEW_DELAY", 0.05):
            addon.responseheaders(flow)
            response.stream = True
            response.stream(b"partial")
            addon.client_disconnected(SimpleNamespace(id="client"))
            flow.live = False
            await asyncio.sleep(0.15)
        self.assertEqual((self.previews(), addon.previews, addon.followed), ([], {}, {}))

    async def test_a_preview_of_a_flow_that_ended_without_a_hook_is_dropped(self):
        addon = self.make_bridge()
        addon.spool.close()
        addon.spool = None
        response = self.streamed_response()
        flow = self.flow(response=response)
        with patch_engine(bridge, "PREVIEW_DELAY", 0.02), patch_engine(bridge, "FOLLOW_POLL", 0.05):
            addon.responseheaders(flow)
            response.stream = True
            response.stream(b"partial")
            await asyncio.sleep(0.1)
            self.assertEqual(len(self.previews()), 1)
            self.assertIn((flow.id, "response"), addon.previews)
            # An HTTP/2 reset ends the flow and runs no hook: the watcher drops what the preview held.
            flow.live = False
            await asyncio.sleep(0.2)
        self.assertEqual((addon.previews, addon.followed), ({}, {}))

    async def test_no_preview_once_the_app_has_gone(self):
        addon = self.make_bridge()
        response = self.streamed_response()
        flow = self.flow(response=response)
        addon.responseheaders(flow)
        addon.disconnected = True
        response.stream = True
        response.stream(b"x" * 70_000)
        self.assertEqual((self.previews(), addon.previews), ([], {}))

    async def test_a_failing_preview_never_costs_the_chunk(self):
        addon = self.make_bridge()
        response = self.streamed_response()
        flow = self.flow(response=response)
        addon.responseheaders(flow)
        response.stream = True
        with patch_engine(bridge, "describe_body", side_effect=RuntimeError("unexpected")):
            self.assertEqual(response.stream(b"y" * 70_000), b"y" * 70_000)
        self.assertEqual(self.previews(), [])
        response.stream(b"")
        addon.response(flow)
        [body] = await self.stored(1)
        self.assertEqual((body["bytes"], body["complete"]), (70_000, True))


if __name__ == "__main__":
    unittest.main()
