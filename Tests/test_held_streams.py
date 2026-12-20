"""Paused flows whose HTTP/2 stream the client resets."""
import asyncio
import collections
from pathlib import Path
import sys
from types import SimpleNamespace
import unittest
from unittest.mock import patch


if __package__:
    from .bridge_test_support import record_sends
    from .control_test_support import bridge, module, Flow, hold
else:
    with patch.object(sys, "path", [str(Path(__file__).resolve().parent), *sys.path]):
        from bridge_test_support import record_sends
        from control_test_support import bridge, module, Flow, hold


# Classes named like the pinned runtime's, so the addon's read-only lookup finds them.
class HttpLayer:
    def __init__(self, streams):
        self.streams = streams


class RequestProtocolError:
    pass


class ResetTests(unittest.IsolatedAsyncioTestCase):
    async def test_reset_stream_is_released_promptly_and_dropped_once_errored(self):
        loop = asyncio.get_running_loop()
        addon = bridge.AllAppsBridge()
        addon.session = "resets"
        addon.loop = loop
        events = record_sends(addon)
        hold(addon, "request", "response")
        reset, sibling = Flow("reset", client="h2"), Flow("sibling", client="h2")
        streams = {1: SimpleNamespace(flow=reset, stream_id=1, client_state=None, _paused_event_queue=collections.deque()),
                   3: SimpleNamespace(flow=sibling, stream_id=3, client_state=None, _paused_event_queue=collections.deque())}
        layer = HttpLayer(streams)
        tls = SimpleNamespace(child_layer=SimpleNamespace(layer=layer))
        handler = SimpleNamespace(layer=SimpleNamespace(layer=tls))
        module.ctx.master = SimpleNamespace(addons={"proxyserver": SimpleNamespace(connections={"h2": handler})})
        self.addCleanup(delattr, module.ctx, "master")
        self.assertEqual(addon.http_stream(sibling), (layer, streams[3]))

        addon.pause(reset, "request")
        addon.pause(sibling, "response")
        await asyncio.sleep(bridge.RESET_POLL * 2)
        self.assertEqual(len(addon.paused), 2)
        # The client resets stream 1 on a connection that stays open.
        streams[1]._paused_event_queue.append(RequestProtocolError())
        await asyncio.sleep(bridge.RESET_POLL * 2)
        self.assertEqual(list(addon.paused), ["sibling"])
        self.assertIn(("released", {"flowID": "reset", "phase": "request", "reason": "clientClosed"}), events)
        self.assertEqual(reset.log, ["intercept", "resume"])
        # Once the runtime marks the stream errored, the addon drops it like DropStream.
        self.assertIn(1, streams)
        streams[1].client_state = SimpleNamespace(__name__="state_errored")
        await asyncio.sleep(0.25)
        self.assertEqual(list(streams), [3])

        # The same applies to a response pause, and to an abort.
        streams[3]._paused_event_queue.append(RequestProtocolError())
        await asyncio.sleep(bridge.RESET_POLL * 2)
        self.assertEqual(addon.paused, {})
        streams[3].client_state = SimpleNamespace(__name__="state_errored")
        await asyncio.sleep(0.25)
        self.assertEqual(streams, {})
        aborted = Flow("aborted", client="h2")
        streams[5] = SimpleNamespace(flow=aborted, stream_id=5,
                                     client_state=SimpleNamespace(__name__="state_errored"), _paused_event_queue=collections.deque())
        addon.pause(aborted, "request")
        addon.release("aborted", "abort", abort=True)
        await asyncio.sleep(0.25)
        self.assertEqual((streams, aborted.log), ({}, ["intercept", "resume", "kill"]))

    async def test_unknown_runtime_shapes_leave_pauses_to_their_timeout(self):
        loop = asyncio.get_running_loop()
        failures = []
        loop.set_exception_handler(lambda _loop, context: failures.append(context))
        self.addCleanup(loop.set_exception_handler, None)
        addon = bridge.AllAppsBridge()
        addon.loop = loop
        events = record_sends(addon)
        hold(addon, "request")
        opaque, odd, reset = Flow("opaque"), Flow("odd", client="h2"), Flow("reset", client="h2")
        # An unfamiliar queue shape sits beside a recognized reset on the same connection.
        streams = {1: SimpleNamespace(flow=odd, stream_id=1, client_state=None, _paused_event_queue=None),
                   3: SimpleNamespace(flow=reset, stream_id=3, client_state=None,
                                      _paused_event_queue=collections.deque([RequestProtocolError()]))}
        connections = {"a": object(), "h2": SimpleNamespace(layer=HttpLayer(streams))}
        module.ctx.master = SimpleNamespace(addons={"proxyserver": SimpleNamespace(connections=connections)})
        self.addCleanup(delattr, module.ctx, "master")
        for flow in (opaque, odd, reset):
            addon.pause(flow, "request")
        await asyncio.sleep(bridge.RESET_POLL * 3)
        self.assertEqual(sorted(addon.paused), ["odd", "opaque"])
        self.assertIn(("released", {"flowID": "reset", "phase": "request", "reason": "clientClosed"}), events)
        self.assertIsNotNone(addon.reset_timer, "The poll keeps running while flows stay paused")
        for shape in ([RequestProtocolError()], (RequestProtocolError(),), 7):
            streams[1]._paused_event_queue = shape
            await asyncio.sleep(bridge.RESET_POLL * 2)
            self.assertIn("odd", addon.paused)
        # Cleanup skips unfamiliar shapes too: an unhashable stream ID, a table that is not a dict.
        streams[1].client_state = SimpleNamespace(__name__="state_errored")
        streams[1].stream_id = [1]
        addon.release("odd", "abort", abort=True)
        addon.release("opaque", "abort", abort=True)
        await asyncio.sleep(0.3)
        self.assertIn(1, streams)
        connections["h2"].layer.streams = list(streams.values())
        self.assertIsNone(addon.http_stream(odd))
        self.assertEqual((opaque.log, odd.log), (["intercept", "resume", "kill"],) * 2)
        self.assertEqual(failures, [])


if __name__ == "__main__":
    unittest.main()
