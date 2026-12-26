"""WebSocket events share the ordered socket writer with HTTP previews and required events."""

import json
import unittest
from unittest.mock import Mock

if __package__:
    from .bridge_test_support import load_bridge, patch_engine
else:
    from bridge_test_support import load_bridge, patch_engine


bridge, _mitmproxy = load_bridge("mitten_events_websocket_backlog")


class WebSocketBacklogTests(unittest.TestCase):
    def setUp(self):
        self.addon = bridge.Bridge()
        self.writer = self.addon.event_writer
        self.addon.session = "test"
        self.addon.loop = Mock()
        self.addon.connection = Mock()
        self.addon.connection.gettimeout.return_value = 0.25
        self.addon.stop_without_app = Mock()
        self.writer._write_now = self.write_now
        self.addon.connection.sendall.side_effect = self.record_bytes
        self.received = bytearray()
        self.available = 0
        self.failure = None

    def record_bytes(self, data):
        self.received += data

    def write_now(self, data):
        if self.failure is not None:
            raise self.failure
        if not self.available:
            raise BlockingIOError
        written = min(self.available, len(data))
        self.available -= written
        self.record_bytes(data[:written])
        return written

    def frame(self, kind, **fields):
        return bridge.encode_frame(self.addon.envelope(kind, **fields)) + b"\n"

    @staticmethod
    def message(sequence, payload="eA=="):
        return dict(flowID="socket", webSocket=dict(kind="text", sequence=sequence, payload=payload))

    def send_data(self, sequence, payload="eA=="):
        return self.addon.send_optional("websocket", **self.message(sequence, payload))

    def drain(self):
        self.available = len(self.writer.pending)
        self.assertTrue(self.writer.drain())
        self.assertFalse(self.writer.writing)
        self.assertIsNone(self.writer.deadline)
        self.assertFalse(self.writer.websockets)
        self.assertEqual(self.writer.offset, 0)

    def events(self):
        return [json.loads(line) for line in self.received.splitlines()]

    def test_first_required_frame_gets_a_progress_deadline_and_keeps_order(self):
        data = dict(id="first", pad="x" * 1024)
        self.available = 7
        self.addon.send("answer", **data)
        self.assertEqual(len(self.received), 7)
        self.assertTrue(self.writer.writing)
        self.assertIsNotNone(self.writer.deadline)
        self.addon.loop.call_later.assert_called_once_with(0.25, self.writer._missed_deadline)
        self.addon.send("answer", id="second")
        # Admission alone cannot extend the deadline.
        self.assertEqual(self.addon.loop.call_later.call_count, 1)
        self.available = 128
        self.writer._missed_deadline()
        self.assertEqual(self.addon.loop.call_later.call_count, 2)
        self.assertFalse(self.addon.disconnected)
        self.drain()
        self.assertEqual(self.received, self.frame("answer", **data) + self.frame("answer", id="second"))
        self.addon.connection.sendall.assert_not_called()

    def test_required_deadline_ends_even_if_optional_messages_remain(self):
        self.addon.send("answer", id="one")
        self.assertIsNotNone(self.writer.deadline)
        self.assertTrue(self.send_data(1))
        self.available = len(self.frame("answer", id="one"))
        self.assertFalse(self.writer.drain())
        self.assertIsNone(self.writer.deadline)
        self.assertEqual(self.writer.pending, self.frame("websocket", **self.message(1)))
        self.drain()

    def test_no_progress_on_the_first_required_frame_disconnects(self):
        self.addon.send("answer", id="blocked")
        self.writer._missed_deadline()
        self.assertTrue(self.addon.disconnected)
        self.assertFalse(self.writer.pending)
        self.assertIsNone(self.writer.deadline)
        self.addon.stop_without_app.assert_called_once()

    def test_partial_frame_and_eagain_preserve_order_and_preview_retry(self):
        self.available = 7
        self.assertTrue(self.send_data(1))
        self.assertTrue(self.writer.writing)
        self.assertEqual(len(self.received), 7)
        self.assertTrue(self.send_data(2))
        self.assertFalse(self.addon.send_optional("preview", flowID="http"))
        self.addon.send("answer", id="command", ok=True)
        deadline = self.writer.deadline
        self.assertIsNotNone(deadline)
        self.assertTrue(self.send_data(3))
        self.drain()
        deadline.cancel.assert_called_once()
        self.addon.connection.sendall.assert_not_called()

        self.available = 1024
        self.assertTrue(self.addon.send_optional("preview", flowID="http"))
        delivered = self.events()
        self.assertEqual([event["type"] for event in delivered], ["websocket", "websocket", "answer", "websocket", "preview"])
        self.assertEqual([event["webSocket"]["sequence"] for event in delivered if "webSocket" in event], [1, 2, 3])

    def test_backlog_has_a_byte_limit_and_required_close_can_still_queue(self):
        limit = len(self.frame("websocket", **self.message(1))) * 2
        with patch_engine(bridge, "WEBSOCKET_OUTGOING_LIMIT", limit):
            self.assertTrue(self.send_data(1))
            self.assertTrue(self.send_data(2))
            self.assertFalse(self.send_data(3))
            self.assertEqual(len(self.writer.pending), limit)
            self.assertIsNone(self.writer.deadline)
            self.addon.send("websocket", flowID="socket", webSocket=dict(kind="close", sequence=4))
        self.drain()
        self.addon.connection.sendall.assert_not_called()
        self.assertEqual([event["webSocket"]["sequence"] for event in self.events()], [1, 2, 4])

    def test_required_overflow_sheds_whole_websocket_frames_without_blocking(self):
        first = self.frame("websocket", **self.message(1))
        self.assertTrue(self.send_data(1))
        self.assertTrue(self.send_data(2))
        self.available = len(first) + 7
        small = dict(id="one", ok=True)
        large = dict(id="two", ok=True, body="x" * 1024)
        # The command reply fits once unstarted WebSocket frames are removed. The remainder of
        # frame 2 still belongs to an already started frame and also has to reach the app first.
        required_bytes = len(self.frame("answer", **small)) + len(self.frame("answer", **large))
        with patch_engine(bridge, "OUTGOING_LIMIT", required_bytes):
            self.addon.send("answer", **small)
            self.assertTrue(self.send_data(3))
            self.addon.send("answer", **large)
        self.drain()
        self.addon.connection.sendall.assert_not_called()
        delivered = self.events()
        self.assertEqual([event["type"] for event in delivered], ["websocket", "websocket", "answer", "answer"])
        self.assertEqual([event["id"] for event in delivered if "id" in event], ["one", "two"])

    def test_required_data_itself_can_still_use_existing_overflow_path(self):
        small = dict(id="one", ok=True)
        large = dict(id="two", ok=True, body="x" * 1024)
        required_bytes = len(self.frame("answer", **small)) + len(self.frame("answer", **large))
        self.assertTrue(self.send_data(1))
        with patch_engine(bridge, "OUTGOING_LIMIT", required_bytes - 1):
            self.addon.send("answer", **small)
            self.addon.send("answer", **large)
        self.assertEqual([event["id"] for event in self.events()], ["one", "two"])
        self.assertEqual(self.addon.connection.sendall.call_count, 2)
        self.assertFalse(self.writer.pending)
        self.assertFalse(self.writer.websockets)
        self.assertIsNone(self.writer.deadline)

    def test_disconnect_clears_all_waiting_frames_and_cancels_required_deadline(self):
        self.assertTrue(self.send_data(1))
        self.addon.send("answer", id="command", ok=True)
        deadline = self.writer.deadline
        self.failure = BrokenPipeError()
        self.assertFalse(self.send_data(2))
        self.assertTrue(self.addon.disconnected)
        self.assertFalse(self.writer.pending)
        self.assertFalse(self.writer.websockets)
        self.assertEqual(self.writer.offset, 0)
        self.assertFalse(self.writer.writing)
        self.assertIsNone(self.writer.deadline)
        self.assertFalse(self.send_data(3))
        self.addon.stop_without_app.assert_called_once()
        deadline.cancel.assert_called_once()

    def test_shutdown_sends_pending_events_in_order_and_cancels_required_deadline(self):
        self.addon.closed = Mock()
        self.available = 7
        self.assertTrue(self.send_data(1))
        self.addon.send("answer", id="command", ok=True)
        deadline = self.writer.deadline
        self.assertIsNotNone(deadline)

        self.addon.done()

        self.assertEqual([event["type"] for event in self.events()], ["websocket", "answer"])
        self.assertFalse(self.writer.pending)
        self.assertFalse(self.writer.writing)
        self.assertIsNone(self.writer.deadline)
        deadline.cancel.assert_called_once()
        self.addon.connection.close.assert_called_once()
