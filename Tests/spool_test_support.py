"""Shared fixtures for the engine's spool tests: the engine loaded once, its limits and key,
stand-ins for mitmproxy messages, and SpoolCase."""
import os
from pathlib import Path
import shutil
import sys
import tempfile
import threading
from types import SimpleNamespace
import unittest
from unittest.mock import patch
import uuid


if __package__:
    from .bridge_test_support import Headers, load_bridge
    from .origin_helpers import poll_until
else:
    with patch.object(sys, "path", [str(Path(__file__).resolve().parent), *sys.path]):
        from bridge_test_support import Headers, load_bridge
        from origin_helpers import poll_until

bridge, module = load_bridge("mitten_events_spool", master=SimpleNamespace(addons={}))

LIMITS = {"body": 64 * 1024 * 1024, "ceiling": 1024 * 1024 * 1024, "floor": 0, "queue": 32 * 1024 * 1024}

KEY = bytes(range(32))


class Message:
    """A stand-in for mitmproxy's http.Message: `stream` is a plain class attribute defaulting to False."""
    stream = False

    def __init__(self, raw=None, headers=None):
        self.raw_content = raw
        self.headers = Headers(headers or {})
        self.trailers = None


class SlottedMessage:
    __slots__ = ("stream", "raw_content", "headers")

    def __init__(self):
        self.stream = False
        self.raw_content = None
        self.headers = Headers()


def layer_streams(message, chunks):
    """What the pinned HTTP layer does when a buffered body passes the threshold mid-transfer."""
    message.stream = True
    passed = []
    for chunk in chunks:
        stream = message.stream
        passed.append(stream(chunk) if callable(stream) else chunk)
    stream = message.stream
    if callable(stream):
        stream(b"")
    return passed


class SpoolCase(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.mkdtemp(prefix="mitten-spool-")
        self.addCleanup(shutil.rmtree, self.directory, ignore_errors=True)
        self.ready = threading.Event()
        self.now = [100.0]

    def spool(self, **limits):
        spool = bridge.Spool(self.directory, dict(LIMITS, **limits), self.ready.set, KEY, clock=lambda: self.now[0])
        self.addCleanup(spool.close)
        return spool

    def records(self, spool, count, timeout=3):
        found = []

        def taken():
            found.extend(spool.take(64))
            return len(found) >= count

        poll_until(taken, timeout, 0.005)
        self.assertEqual(len(found), count, found)
        return found

    def contents(self, key, secret=KEY):
        """The plaintext of a body, decrypted and verified with the engine's own reader."""
        fd = os.open(self.directory, os.O_RDONLY | os.O_DIRECTORY)
        try:
            return bridge.read_body(fd, bridge.body_file(key), secret)
        finally:
            os.close(fd)

    def raw(self, key):
        return Path(self.directory, bridge.body_file(key)).read_bytes()

    @staticmethod
    def key(side="response"):
        return (str(uuid.uuid4()), side)
