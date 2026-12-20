"""Checks for the pinned network simulation transport."""
import asyncio
from pathlib import Path
import sys
from types import SimpleNamespace
import unittest
from unittest.mock import Mock

from h2.config import H2Configuration
from h2.connection import H2Connection
from h2.events import StreamEnded, TrailersReceived, WindowUpdated
from h2.settings import SettingCodes
from h2.windows import WindowManager
from mitmproxy import connection, ctx, http
from mitmproxy.proxy import commands, events, mode_specs
from mitmproxy.proxy.context import Context
from mitmproxy.proxy.layers.http import (GetHttpConnection, GetHttpConnectionCompleted, HTTPMode, Http2Client,
                                        Http2Server, HttpLayer, HttpStream, RequestData, RequestHeaders, SendHttp)
from mitmproxy.proxy.layers.http._base import ReceiveHttp
from mitmproxy.proxy.layers.http._events import (ErrorCode, RequestEndOfMessage, RequestProtocolError, RequestTrailers,
                                               ResponseData, ResponseEndOfMessage, ResponseHeaders, ResponseTrailers)
from mitmproxy.proxy.layers.http._hooks import (HttpErrorHook, HttpRequestHeadersHook, HttpRequestHook,
                                              HttpResponseHeadersHook, HttpResponseHook)
from mitmproxy.proxy.layers.http._http1 import Http1Client, Http1Server

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Engine"))
try:
    from mitten_simulation_transport import (AdmissionHook, BodyLane, CancelUpstream, H2_WINDOW, QUANTUM, QUEUE_LIMIT,
                                             SimulationTransport, attach_simulation, install_simulation_transport)
finally:
    sys.path.pop(0)


def context():
    client = connection.Client(peername=("127.0.0.1", 40000), sockname=("127.0.0.1", 443),
                               proxy_mode=mode_specs.ProxyMode.parse("regular"))
    return Context(client, ctx.options)


def request_headers():
    return [(b":method", b"POST"), (b":scheme", b"https"), (b":authority", b"example.test"), (b":path", b"/")]


def wire(commands_out):
    return b"".join(command.data for command in commands_out if isinstance(command, commands.SendData))


class H2CreditTests(unittest.TestCase):
    def setUp(self):
        self.addCleanup(install_simulation_transport())
        self.context = context()
        self.protocol = Http2Server(self.context)
        self.peer = H2Connection(H2Configuration(client_side=True))
        self.peer.initiate_connection()

    def feed(self, data):
        return self.protocol.handle_event(events.DataReceived(self.context.client, data))

    def start(self):
        self.peer.receive_data(wire(self.protocol.handle_event(events.Start())))
        self.peer.receive_data(wire(self.feed(self.peer.data_to_send())))

    def hold_data(self, stream_id):
        credits, output = [], bytearray()
        for command in self.feed(self.peer.data_to_send()):
            if isinstance(command, ReceiveHttp) and isinstance(command.event, RequestData):
                credit = command.event._mitten_simulation_credit
                credit.claimed = True
                credits.append(credit)
            elif isinstance(command, commands.SendData):
                output.extend(command.data)
        self.assertFalse(any(isinstance(event, WindowUpdated) for event in self.peer.receive_data(bytes(output))))
        self.assertEqual([credit.wire_id for credit in credits], [stream_id, stream_id])
        return credits

    def test_closed_streams_return_connection_credit(self):
        self.start()
        self.assertEqual(self.peer.remote_settings.initial_window_size, H2_WINDOW)
        # Use a small shared test window to detect a leak after two frames.
        self.protocol.h2_conn._inbound_flow_control_window_manager = WindowManager(H2_WINDOW)
        self.peer.outbound_flow_control_window = H2_WINDOW

        for ident, reset in [(1, True), (3, False)]:
            with self.subTest(reset=reset):
                self.peer.send_headers(ident, request_headers())
                self.peer.send_data(ident, b"a" * QUANTUM)
                self.peer.send_data(ident, b"b" * QUANTUM, end_stream=not reset)
                credits = self.hold_data(ident)
                if reset:
                    self.peer.reset_stream(ident)
                    list(self.feed(self.peer.data_to_send()))
                else:
                    response = ResponseHeaders(ident, http.Response.make(200, b""), end_stream=True)
                    self.peer.receive_data(wire(self.protocol.handle_event(response)))
                self.assertTrue(self.protocol.is_closed(ident))

                sent = b"".join(wire(self.protocol.handle_event(command.event))
                                for credit in credits for command in credit.release())
                updates = self.peer.receive_data(sent)
                self.assertEqual([(event.stream_id, event.delta) for event in updates], [(0, 2 * QUANTUM)])
                self.assertEqual(self.peer.outbound_flow_control_window, H2_WINDOW)
                self.assertEqual([command for credit in credits for command in credit.release()], [])

    def test_end_and_trailers_can_finish_with_zero_stream_window(self):
        self.peer.update_settings({SettingCodes.INITIAL_WINDOW_SIZE: 8})
        self.start()
        for ident, trailers in [(1, False), (3, True)]:
            with self.subTest(trailers=trailers):
                self.peer.send_headers(ident, request_headers(), end_stream=True)
                list(self.feed(self.peer.data_to_send()))
                head = ResponseHeaders(ident, http.Response.make(200, b"x" * 8))
                self.peer.receive_data(wire(self.protocol.handle_event(head)))
                self.peer.receive_data(wire(self.protocol.handle_event(ResponseData(ident, b"x" * 8))))
                self.assertEqual(self.protocol.h2_conn.local_flow_control_window(ident), 0)

                response_trailers = ResponseTrailers(ident, http.Headers([(b"etag", b"test")]))
                ending = response_trailers if trailers else ResponseEndOfMessage(ident)
                sim = SimulationTransport(SimpleNamespace(mode="shape"), lambda: True, Mock(), Mock())
                lane = BodyLane(sim, SimpleNamespace(context=self.context), False, 1024)
                lane.window = lambda: 0
                lane.writer = lambda: SimpleNamespace(is_closing=lambda: False)
                self.assertTrue(lane.push(ResponseData(ident, b"x")))
                self.assertEqual(lane.amount(), 0)
                lane.queue.clear()
                self.assertTrue(lane.push(ending))
                self.assertGreater(lane.amount(), 0)
                updates = self.peer.receive_data(wire(self.protocol.handle_event(ending)))
                self.assertEqual(any(isinstance(event, TrailersReceived) for event in updates), trailers)
                self.assertTrue(any(isinstance(event, StreamEnded) for event in updates))

    def test_cancel_unallocated_upstream_request(self):
        upstream = Http2Client(self.context)
        list(upstream.handle_event(events.Start()))
        upstream.provisional_max_concurrency = 1
        first = RequestHeaders(1, http.Request.make("GET", "https://example.test/first"), True)
        queued = RequestHeaders(3, http.Request.make("GET", "https://example.test/queued"), True)
        self.assertTrue(wire(upstream.handle_event(first)))
        self.assertFalse(wire(upstream.handle_event(queued)))
        self.assertIn(3, upstream.stream_queue)
        self.assertNotIn(3, upstream.our_stream_id)

        cancel = CancelUpstream(3, "cancelled", ErrorCode.CANCEL)
        self.assertFalse(wire(upstream.handle_event(cancel)))
        self.assertNotIn(3, upstream.stream_queue)
        self.assertNotIn(3, upstream.our_stream_id)


class LaneTests(unittest.IsolatedAsyncioTestCase):
    async def test_hold_cancels_without_waiting_for_configured_timeout(self):
        finished, outcome = Mock(), Mock()
        config = SimpleNamespace(mode="timeout", timeout_ms=30_000)
        sim = SimulationTransport(config, lambda: True, outcome, finished)
        task = asyncio.create_task(sim.hold())
        await asyncio.sleep(0)
        self.assertFalse(task.done())
        sim.cancel()
        await asyncio.wait_for(task, 1)
        self.assertTrue(sim.aborted)
        sim.cancel(abort=True)
        outcome.assert_called_once_with("cancelled")
        sim.finish()
        sim.finish()
        finished.assert_called_once_with()

    async def test_lane_budget_and_pacing_credit(self):
        sim = SimulationTransport(SimpleNamespace(mode="shape"), lambda: True, Mock(), Mock())
        lane = BodyLane(sim, SimpleNamespace(context=context()), False, QUANTUM)
        self.assertEqual(lane.credit(100), QUANTUM)
        lane.available = 0
        self.assertEqual(lane.credit(100.25), QUANTUM // 4)
        self.assertEqual(lane.credit(110), 2 * QUANTUM)

        for _ in range(QUEUE_LIMIT // QUANTUM):
            self.assertTrue(lane.push(ResponseData(1, b"x" * QUANTUM)))
        self.assertFalse(lane.push(ResponseData(1, b"x")))
        list(lane.clear())
        self.assertEqual(lane.size, 0)
        self.assertFalse(lane.queue)


class HTTP1FramingTests(unittest.TestCase):
    def setUp(self):
        self.addCleanup(install_simulation_transport())
        self.context = context()
        self.trailers = http.Headers([(b"etag", b"proof")])

    def test_h2_request_trailers_follow_chunked_body_even_with_original_length(self):
        protocol = Http1Client(self.context)
        request = http.Request.make("POST", "https://example.test/", b"abc")
        request.http_version = "HTTP/2.0"
        request._mitten_simulation_framing = True
        header = wire(protocol.send(RequestHeaders(1, request, False))).lower()
        self.assertIn(b"transfer-encoding: chunked", header)
        self.assertNotIn(b"content-length:", header)
        self.assertEqual(request.headers["content-length"], "3")
        self.assertEqual(wire(protocol.send(RequestData(1, b"abc"))), b"3\r\nabc\r\n")
        self.assertFalse(wire(protocol.send(RequestTrailers(1, self.trailers))))
        self.assertEqual(wire(protocol.send(RequestEndOfMessage(1))), b"0\r\netag: proof\r\n\r\n")

    def test_h2_response_trailers_follow_chunked_body_even_with_original_length(self):
        protocol = Http1Server(self.context)
        protocol.request = http.Request.make("GET", "http://example.test/")
        response = http.Response.make(200, b"abc")
        response.http_version = "HTTP/2.0"
        response._mitten_simulation_framing = True
        header = wire(protocol.send(ResponseHeaders(1, response))).lower()
        self.assertIn(b"transfer-encoding: chunked", header)
        self.assertNotIn(b"content-length:", header)
        self.assertEqual(response.headers["content-length"], "3")
        self.assertEqual(wire(protocol.send(ResponseData(1, b"abc"))), b"3\r\nabc\r\n")
        self.assertFalse(wire(protocol.send(ResponseTrailers(1, self.trailers))))
        self.assertEqual(wire(protocol.send(ResponseEndOfMessage(1))), b"0\r\netag: proof\r\n\r\n")

    def test_h2_to_h10_unknown_length_uses_close_delimited_body(self):
        protocol = Http1Server(self.context)
        protocol.request = http.Request.make("GET", "http://example.test/")
        protocol.request.http_version = "HTTP/1.0"
        protocol.request_done = True
        response = http.Response.make(200, b"abc")
        response.http_version = "HTTP/2.0"
        del response.headers["content-length"]
        response._mitten_simulation_framing = True
        header = wire(protocol.send(ResponseHeaders(1, response))).lower()
        self.assertIn(b"connection: close", header)
        self.assertNotIn(b"transfer-encoding:", header)
        self.assertEqual(wire(protocol.send(ResponseData(1, b"abc"))), b"abc")
        ending = list(protocol.send(ResponseEndOfMessage(1)))
        self.assertFalse(wire(ending))
        self.assertTrue(any(isinstance(command, commands.CloseConnection) for command in ending))


class AdmissionTests(unittest.TestCase):
    def setUp(self):
        self.addCleanup(install_simulation_transport())

    def request(self, *, upload=None, download=None):
        ctx = context()
        HttpLayer(ctx, HTTPMode.regular)
        stream = HttpStream(ctx.fork(), 1)
        list(stream.handle_event(events.Start()))
        request = http.Request.make("POST", "http://example.test/", b"abc")
        hook, = stream.handle_event(RequestHeaders(1, request, False))
        self.assertIsInstance(hook, HttpRequestHeadersHook)
        outcome, finished = Mock(), Mock()
        config = SimpleNamespace(mode="shape", upload_bytes_per_second=upload, download_bytes_per_second=download)
        sim = SimulationTransport(config, lambda: True, outcome, finished)
        return stream, hook, sim, outcome, finished

    def test_revocation_while_opening_upstream_connection_fences_request(self):
        for upload in (None, 1024):
            with self.subTest(upload=upload):
                stream, headers, sim, outcome, finished = self.request(upload=upload)
                self.assertTrue(attach_simulation(stream.flow, sim))
                admission, = stream.handle_event(events.HookCompleted(headers))
                self.assertIsInstance(admission, AdmissionHook)
                opening = list(stream.handle_event(events.HookCompleted(admission)))
                if upload is None:
                    request_done, = stream.handle_event(RequestEndOfMessage(1))
                    self.assertIsInstance(request_done, HttpRequestHook)
                    opening = list(stream.handle_event(events.HookCompleted(request_done)))
                pending, = [command for command in opening if isinstance(command, GetHttpConnection)]
                sim.cancel(abort=True)
                result = list(stream.handle_event(GetHttpConnectionCompleted(pending, (context().server, None))))
                error, = result
                self.assertIsInstance(error, HttpErrorHook)
                after = list(stream.handle_event(events.HookCompleted(error)))
                self.assertFalse(any(isinstance(command, SendHttp) and isinstance(command.event, RequestHeaders)
                                     for command in after))
                finished.assert_called_once_with()
                self.assertEqual([call.args for call in outcome.call_args_list], [("simulated",), ("cancelled",)])

    def test_reset_queued_during_initial_headers_skips_admission(self):
        stream, headers, sim, outcome, finished = self.request(upload=1024)
        self.assertEqual(list(stream.handle_event(RequestProtocolError(1, "reset", ErrorCode.CANCEL))), [])
        self.assertTrue(attach_simulation(stream.flow, sim))
        error, = stream.handle_event(events.HookCompleted(headers))
        self.assertIsInstance(error, HttpErrorHook)
        self.assertFalse(any(isinstance(command, SendHttp) and isinstance(command.event, RequestHeaders)
                             for command in stream.handle_event(events.HookCompleted(error))))
        outcome.assert_called_once_with("cancelled")
        finished.assert_called_once_with()

    def test_bodyless_h2_response_never_gets_a_download_lane(self):
        for method, status in (("HEAD", 200), ("GET", 204), ("GET", 205), ("GET", 304)):
            with self.subTest(method=method, status=status):
                stream, headers, sim, _, finished = self.request(download=1024)
                stream.flow.request.method = method
                self.assertTrue(attach_simulation(stream.flow, sim))
                admission, = stream.handle_event(events.HookCompleted(headers))
                list(stream.handle_event(events.HookCompleted(admission)))
                # The request phase is complete. An H2 peer can deliver bodyless headers
                # and its END_STREAM in separate events.
                stream.client_state = stream.state_done
                response = http.Response.make(status, b"")
                response.http_version = "HTTP/2.0"
                response_head, = stream.handle_event(ResponseHeaders(1, response, end_stream=False))
                self.assertIsInstance(response_head, HttpResponseHeadersHook)
                self.assertEqual(list(stream.handle_event(events.HookCompleted(response_head))), [])
                self.assertFalse(response.stream)
                response_done, = stream.handle_event(ResponseEndOfMessage(1))
                self.assertIsInstance(response_done, HttpResponseHook)
                outgoing = list(stream.handle_event(events.HookCompleted(response_done)))
                self.assertTrue(any(isinstance(command, SendHttp) and isinstance(command.event, ResponseHeaders)
                                    for command in outgoing))
                self.assertFalse(any(isinstance(command, SendHttp) and isinstance(command.event, ResponseData)
                                     for command in outgoing))
                self.assertFalse(hasattr(response, "_mitten_simulation_framing"))
                finished.assert_called_once_with()
