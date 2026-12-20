import json
from pathlib import Path
import socket
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import Mock, patch

from project_wire import App, ProxyEngine


class ProjectWireTests(unittest.TestCase):
    def engine(self):
        parent, child = socket.socketpair()
        scratch = TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        engine = ProxyEngine(None, None, None, None, None)
        engine.app = App(parent)
        engine.process = Mock(poll=Mock(return_value=0))
        engine.spool = Path(scratch.name)
        engine.log_path = engine.spool / "engine.log"
        engine.log_path.write_text("Addon error: private log detail\n")

        def close():
            child.close()
            engine.app.thread.join(2)
            parent.close()
            self.assertFalse(engine.app.thread.is_alive())

        self.addCleanup(close)
        return engine, child

    def missing(self, engine, side):
        with self.assertRaisesRegex(AssertionError, f"missing stored {side} after HTTP 200") as failure:
            engine.stored_upload("private-flow", side)
        message = str(failure.exception)
        self.assertNotIn("private", message)
        self.assertLess(len(message), 1000)
        self.assertTrue(failure.exception.__suppress_context__)
        return message

    def test_stored_upload_reports_missing_record_after_event_socket_eof(self):
        engine, child = self.engine()
        (engine.spool / "private-flow.request").touch()
        request = {"flowID": "private-flow", "type": "request", "url": "/private-traffic-label",
                   "request": {"headers": [["Authorization", "Bearer private-token"]],
                               "body": {"text": "private event body"}}}
        record = {"flowID": "private-flow", "side": "request"}
        for event in (request, {"type": "stored", "bodies": [record]}):
            child.sendall(json.dumps(event).encode() + b"\n")
        child.shutdown(socket.SHUT_WR)
        engine.app.thread.join(2)

        self.assertEqual(engine.stored_upload("private-flow", "request"), record)
        message = self.missing(engine, "response")
        self.assertIn("'ended': True, 'termination': 'cleanEOF'", message)
        self.assertIn("'pending_bytes': 0", message)
        self.assertIn("'decoded_frames': 2", message)
        self.assertIn("child exit=0", message)
        self.assertIn("stored request/response=1/0, spool files=['request']", message)
        self.assertIn("engine exception in log tail=True", message)

    def test_missing_stored_record_distinguishes_partial_eof_and_decode_failures(self):
        for frame, expected in ((b'{"type":"stored","private":"unfinished"}', "partialFrameEOF"),
                                (b'{"type":"stored","private":"malformed",}\n', "malformedFrame"),
                                (b'{"type":"stored","private":"\xff"}\n', "decodeFailure")):
            with self.subTest(termination=expected):
                engine, child = self.engine()
                first = b'{"type":"request","flowID":"private-flow","url":"/private-label"}\n'
                child.sendall(first + frame)
                child.shutdown(socket.SHUT_WR)
                engine.app.thread.join(2)
                self.assertFalse(engine.app.thread.is_alive())
                message = self.missing(engine, "request")
                self.assertIn(f"'termination': '{expected}'", message)
                self.assertIn(f"'pending_bytes': {len(frame)}", message)
                self.assertIn("'frame_counts': {'request': 1}", message)
                self.assertIn("stored request/response=0/0", message)

    def test_missing_record_on_a_live_stalled_reader_still_fails_without_closing_it(self):
        engine, child = self.engine()
        partial = b'{"type":"stored","private":"pending bytes"}'
        child.sendall(partial)
        with engine.app.condition:
            self.assertTrue(engine.app.condition.wait_for(lambda: engine.app.pending_bytes == len(partial), timeout=2))
        # Only this test's wait has a zero deadline; the fixture retains its ten-second wait.
        with patch.object(engine.app, "stored", side_effect=lambda flow, side: App.stored(engine.app, flow, side, timeout=0)):
            message = self.missing(engine, "request")
        self.assertIn("'ended': False, 'termination': None", message)
        self.assertIn(f"'pending_bytes': {len(partial)}", message)
        self.assertTrue(engine.app.thread.is_alive())
        child.shutdown(socket.SHUT_WR)
        engine.app.thread.join(2)
        self.assertFalse(engine.app.thread.is_alive())
        self.assertEqual(engine.app.diagnostics()["termination"], "partialFrameEOF")
