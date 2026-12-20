"""Bounded HTTP body delivery for the pinned mitmproxy 12.3.2 runtime."""

import asyncio
from collections import deque
from dataclasses import dataclass

from h2 import events as h2_events
from mitmproxy import flow as mitm_flow
from mitmproxy import http
from mitmproxy.net.http import http1
from mitmproxy.proxy import commands, events
from mitmproxy.proxy.layers.http import DropStream, HttpLayer, HttpStream, SendHttp
from mitmproxy.proxy.layers.http._base import HttpEvent, ReceiveHttp
from mitmproxy.proxy.layers.http._events import (
    ErrorCode, RequestData, RequestEndOfMessage, RequestHeaders, RequestProtocolError, RequestTrailers,
    ResponseData, ResponseEndOfMessage, ResponseHeaders, ResponseProtocolError, ResponseTrailers,
)
from mitmproxy.proxy.layers.http._hooks import HttpErrorHook, HttpRequestHeadersHook, HttpRequestHook, HttpResponseHeadersHook
from mitmproxy.proxy.layers.http._http1 import Http1Client, Http1Connection, Http1Server
from mitmproxy.proxy.layers.http._http2 import Http2Client, Http2Connection, StreamState
from mitmproxy.proxy.layers.http._http_h2 import BufferedH2Connection
from mitmproxy.proxy.server import ConnectionHandler

from mitten_common import patch_once

QUANTUM = 16 * 1024
H2_WINDOW = 65_535
QUEUE_LIMIT = 1024 * 1024
QUEUE_EVENTS = 1024
POLL_INTERVAL = 0.01
PIPELINE_LIMIT = 65_535

DATA = (RequestData, ResponseData)
BODY = (RequestData, ResponseData, RequestTrailers, ResponseTrailers, RequestEndOfMessage, ResponseEndOfMessage)
ERROR = (RequestProtocolError, ResponseProtocolError)


def supports_simulation(flow):
    return (flow.client_conn.transport_protocol == "tcp"
            and flow.server_conn.transport_protocol == "tcp"
            and flow.request.http_version in ("HTTP/1.0", "HTTP/1.1", "HTTP/2.0")
            and flow.request.method.upper() != "CONNECT" and not flow.request.headers.get("upgrade")
            and flow.live and not flow.is_replay)


def attach_simulation(flow, transport):
    if not supports_simulation(flow):
        return False
    flow._mitten_simulation = transport
    return True


def abort_simulation(flow, reason):
    flow._mitten_simulation_rejected = reason


class SimulationTransport:
    def __init__(self, config, is_valid, outcome, finished):
        self.config = config
        self.is_valid = is_valid
        self.outcome = outcome
        self.finished = finished
        self.changed = asyncio.Event()
        self.stopped = asyncio.Event()
        self.cancelled = False
        self.aborted = False
        self.closed = False
        self.handler = None
        self.stream = None
        self.lanes = {}
        self.sent_request = False
        self.terminating = False

    def cancel(self, *, abort=False):
        if self.closed:
            return
        self.aborted |= abort or self.config.mode != "shape"
        if not self.cancelled:
            self.cancelled = True
            self.outcome("cancelled")
        self.changed.set()
        if self.aborted:
            if self.stream is not None and self.sent_request:
                upstream = protocol_for(self.stream, self.stream.context.server)
                if isinstance(upstream, Http2Client) and self.stream.stream_id not in upstream.our_stream_id:
                    upstream.stream_queue.pop(self.stream.stream_id, None)
            self.stopped.set()

    def authorized(self):
        if not self.cancelled and not self.is_valid():
            self.cancel(abort=True)
        return not self.cancelled

    def finish(self):
        if not self.closed:
            self.closed = True
            self.stopped.set()
            self.changed.set()
            if self.handler is not None:
                self.handler._mitten_simulations.discard(self)
            self.stream = None
            self.finished()

    async def hold(self):
        config = self.config
        delay_ms = config.timeout_ms if config.mode == "timeout" else config.latency_ms
        if self.authorized() and delay_ms:
            try:
                await asyncio.wait_for(self.changed.wait(), delay_ms / 1000)
            except TimeoutError:
                pass

    async def wait(self, delay):
        if self.changed.is_set():
            self.changed.clear()
            return
        try:
            await asyncio.wait_for(self.changed.wait(), delay)
        except TimeoutError:
            pass
        self.changed.clear()


class ReadGate:
    """One source read can produce several HTTP/1 events. Wait for that batch before reading again."""
    def __init__(self, reader):
        self.reader = reader
        self.pending = 0
        self.pipeline = False
        self.ready = asyncio.Event()
        self.ready.set()

    def check(self):
        if self.pending or self.pipeline:
            self.ready.clear()
        else:
            self.ready.set()

    def hold(self):
        self.pending += 1
        self.check()

    def release(self):
        self.pending -= 1
        self.check()

    async def read(self, amount):
        await self.ready.wait()
        return await self.reader.read(amount)


@dataclass
class Credit:
    gate: ReadGate | None = None
    protocol: Http2Connection | None = None
    wire_id: int = 0
    amount: int = 0
    claimed: bool = False
    released: bool = False

    def release(self):
        if self.released:
            return
        self.released = True
        if self.gate is not None:
            self.gate.release()
        elif self.protocol is not None:
            yield SendHttp(ReturnCredit(self.wire_id, self.amount), self.protocol.conn)


@dataclass
class ReturnCredit(HttpEvent):
    amount: int


@dataclass
class EndUpload(HttpEvent):
    pass


@dataclass
class SimulationFailure(HttpEvent):
    message: str


class CancelUpstream(RequestProtocolError):
    pass


@dataclass(eq=False)
class AdmissionHook(commands.StartHook):
    simulation: SimulationTransport


@dataclass(eq=False)
class WatchHook(commands.StartHook):
    simulation: SimulationTransport


@dataclass(eq=False)
class StepHook(commands.StartHook):
    lane: "BodyLane"
    drained: bool = False


def protocol_for(stream, conn):
    """Follow the upstream TLS/HTTP client stack to the protocol using the socket."""
    stack = stream.context.layers
    parent = stack[stack.index(stream) - 1]
    child = parent.connections.get(conn)
    while child is not None and not isinstance(child, (Http1Connection, Http2Connection)):
        child = getattr(child, "child_layer", None)
    return child


def release_credit(event):
    credit = getattr(event, "_mitten_simulation_credit", None)
    if credit is not None:
        yield from credit.release()


class BodyLane:
    """Dispatch one direction independently. Only source events and one slice are held here."""
    def __init__(self, simulation, stream, request, rate):
        self.simulation = simulation
        self.stream = stream
        self.request = request
        self.rate = rate
        self.queue = deque()
        self.size = 0
        self.offset = 0
        self.available = QUANTUM
        self.last_credit = None
        self.step = None
        self.dest = stream.context.server if request else stream.context.client

    def push(self, event):
        self.queue.append(event)
        if isinstance(event, DATA):
            self.size += len(event.data)
        return self.size <= QUEUE_LIMIT and len(self.queue) <= QUEUE_EVENTS

    def kick(self):
        if self.queue and self.step is None:
            self.step = StepHook(self)
            # HttpLayer routes the completion here. It must leave both sides of HttpStream runnable.
            self.step.blocking = self.stream
            yield self.step

    def clear(self):
        while self.queue:
            yield from release_credit(self.queue.popleft())
        self.size = 0

    def writer(self):
        transport = self.simulation.handler.transports.get(self.dest)
        return transport.writer if transport is not None else None

    def window(self):
        protocol = protocol_for(self.stream, self.dest)
        if isinstance(protocol, Http1Connection):
            return QUANTUM
        if not isinstance(protocol, Http2Connection):
            return -1
        ident = self.stream.stream_id
        if isinstance(protocol, Http2Client):
            ident = protocol.our_stream_id.get(ident)
            if ident is None:
                return 0  # the request headers are waiting for an open stream slot
        if not protocol.is_open_for_us(ident):
            return -1
        return max(0, protocol.h2_conn.local_flow_control_window(ident))

    def credit(self, now):
        if self.last_credit is not None:
            # Preserve timer overrun on later slices while keeping the initial burst to one.
            self.available = min(2 * QUANTUM, self.available + (now - self.last_credit) * self.rate)
        self.last_credit = now
        return self.available

    def amount(self):
        writer = self.writer()
        if writer is None or writer.is_closing():
            return -1
        if isinstance(writer, asyncio.StreamWriter) and writer.transport.get_write_buffer_size() > QUANTUM:
            return 0
        if not isinstance(self.queue[0], DATA):
            return 1  # END_STREAM and trailers do not consume HTTP/2 window credit.
        window = self.window()
        if window <= 0:
            return window
        wanted = min(window, QUANTUM, len(self.queue[0].data) - self.offset)
        if self.simulation.cancelled or self.credit(asyncio.get_running_loop().time()) >= wanted:
            return wanted
        return 0

    def delay(self, now):
        if self.simulation.cancelled or not isinstance(self.queue[0], DATA):
            return POLL_INTERVAL
        wanted = min(self.window(), QUANTUM, len(self.queue[0].data) - self.offset)
        deficit = wanted - self.credit(now)
        return deficit / self.rate if deficit > 0 else POLL_INTERVAL

    async def ready(self):
        sim = self.simulation
        loop = asyncio.get_running_loop()
        while self.queue and not sim.closed and not sim.aborted:
            sim.authorized()
            if sim.aborted:
                return False
            if self.stream._paused:
                await sim.wait(POLL_INTERVAL)
                continue
            amount = self.amount()
            if amount < 0:
                return False
            if amount:
                writer = self.writer()
                if not isinstance(writer, asyncio.StreamWriter):
                    # The provider writer allows one drain at a time. A reset can tear down
                    # this stream while the shared connection is still waiting for that drain.
                    async def drain():
                        async with sim.handler._drain_lock:
                            await writer.drain()

                    draining = asyncio.create_task(drain())
                    stopping = asyncio.create_task(sim.stopped.wait())
                    try:
                        done, _ = await asyncio.wait((draining, stopping), return_when=asyncio.FIRST_COMPLETED)
                        if draining not in done:
                            return False
                        await draining
                    except OSError:
                        return False
                    finally:
                        for task in (draining, stopping):
                            if not task.done():
                                task.cancel()
                        await asyncio.gather(draining, stopping, return_exceptions=True)
                return not sim.closed and not sim.aborted
            await sim.wait(self.delay(loop.time()))
        return False


def install_simulation_transport():
    """Install before the first accepted connection so every H2 peer gets the bounded window."""
    handle_connection = ConnectionHandler.handle_connection
    handle_client = ConnectionHandler.handle_client
    hook_task = ConnectionHandler.hook_task
    http1_event = Http1Connection._handle_event
    h2_init = BufferedH2Connection.__init__
    h2_event = Http2Connection.handle_h2_event
    h2_dispatch = Http2Connection._handle_event
    h2_client_dispatch = Http2Client._handle_event
    stream_dispatch = HttpStream.handle_event
    stream_event = HttpStream._handle_event
    http1_request = Http1Client.send
    http1_response = Http1Server.send

    async def gated_reads(handler, connection):
        io = handler.transports[connection]
        if connection.transport_protocol == "tcp":
            io.reader = gate = ReadGate(io.reader)
            connection._mitten_simulation_read_gate = gate
        try:
            await handle_connection(handler, connection)
        finally:
            if connection.transport_protocol == "tcp":
                del connection._mitten_simulation_read_gate

    async def release_client(handler):
        handler._mitten_simulations = set()
        try:
            await handle_client(handler)
        finally:
            for sim in tuple(handler._mitten_simulations):
                stream = sim.stream
                for lane in sim.lanes.values():
                    lane.queue.clear()
                sim.lanes.clear()
                if getattr(stream.flow, "_mitten_simulation", None) is sim:
                    del stream.flow._mitten_simulation
                sim.finish()

    async def hook(handler, command):
        if isinstance(command, AdmissionHook):
            command.simulation.handler = handler
            handler._mitten_simulations.add(command.simulation)
            await command.simulation.hold()
            await handler.server_event(events.HookCompleted(command))
        elif isinstance(command, WatchHook):
            await command.simulation.stopped.wait()
            await handler.server_event(events.HookCompleted(command))
        elif isinstance(command, StepHook):
            command.drained = await command.lane.ready()
            await handler.server_event(events.HookCompleted(command))
        else:
            await hook_task(handler, command)

    def h1_input(protocol, event):
        gate = getattr(protocol.conn, "_mitten_simulation_read_gate", None)
        if gate is None:
            yield from http1_event(protocol, event)
            return
        stack = protocol.context.layers
        parent = next((item for item in reversed(stack) if isinstance(item, HttpLayer)), None)

        def simulation(ident):
            stream = parent.streams.get(ident) if parent is not None else None
            return getattr(getattr(stream, "flow", None), "_mitten_simulation", None)

        for command in http1_event(protocol, event):
            if (isinstance(command, ReceiveHttp) and isinstance(command.event, (ResponseHeaders, *BODY))
                    and simulation(command.event.stream_id) is not None):
                gate.hold()
                credit = Credit(gate=gate)
                command.event._mitten_simulation_credit = credit
                yield command
                if not credit.claimed:
                    yield from credit.release()
            else:
                yield command
        gate.pipeline = (protocol.state == protocol.wait and len(protocol.buf) >= PIPELINE_LIMIT
                         and simulation(protocol.stream_id) is not None)
        gate.check()

    def h2_window(conn, config):
        h2_init(conn, config)
        conn.local_settings.initial_window_size = H2_WINDOW
        conn.local_settings.acknowledge()

    def h2_input(protocol, event):
        if (not isinstance(event, h2_events.DataReceived)
                or protocol.streams.get(event.stream_id) is not StreamState.HEADERS_RECEIVED
                or not event.data):
            # Empty DATA has no body work. Return padding credit immediately without queueing empty events.
            if isinstance(event, h2_events.DataReceived) and not event.data:
                if protocol.streams.get(event.stream_id) is StreamState.HEADERS_RECEIVED:
                    protocol.h2_conn.acknowledge_received_data(event.flow_controlled_length, event.stream_id)
                    return False
            return (yield from h2_event(protocol, event))
        credit = Credit(protocol=protocol, wire_id=event.stream_id, amount=event.flow_controlled_length)
        body_event = protocol.ReceiveData(event.stream_id, event.data)
        body_event._mitten_simulation_credit = credit
        yield ReceiveHttp(body_event)
        if not credit.claimed:
            protocol.h2_conn.acknowledge_received_data(credit.amount, credit.wire_id)
        return False

    def h2_ack(protocol, event):
        # Connection credit is owed even when this stream has been reset or ended.
        protocol.h2_conn.acknowledge_received_data(event.amount, event.stream_id)
        data = protocol.h2_conn.data_to_send()
        if data:
            yield commands.SendData(protocol.conn, data)

    def h2_send(protocol, event):
        if isinstance(event, ReturnCredit):
            yield from h2_ack(protocol, event)
        elif isinstance(event, EndUpload):
            if not protocol.is_closed(event.stream_id):
                # Finish the offline reply before asking the sender to stop its upload.
                protocol.h2_conn.reset_stream(event.stream_id, error_code=0)
                yield commands.SendData(protocol.conn, protocol.h2_conn.data_to_send())
        else:
            yield from h2_dispatch(protocol, event)

    def h2_client_send(protocol, event):
        if isinstance(event, ReturnCredit):
            yield from h2_ack(protocol, event)
        elif isinstance(event, CancelUpstream) and event.stream_id not in protocol.our_stream_id:
            # Headers waiting for a concurrency slot have not reached the origin.
            protocol.stream_queue.pop(event.stream_id, None)
        else:
            yield from h2_client_dispatch(protocol, event)

    def follow_stream(stream, event):
        credit = getattr(event, "_mitten_simulation_credit", None)
        if credit is not None:
            credit.claimed = True
        sim = getattr(getattr(stream, "flow", None), "_mitten_simulation", None)
        if isinstance(event, events.HookCompleted):
            if isinstance(event.command, StepHook):
                yield from advance(stream, event.command)
                return
            if isinstance(event.command, WatchHook):
                if sim is not None and sim.aborted and not sim.terminating and stream.flow.live:
                    yield from follow_stream(stream, SimulationFailure(stream.stream_id, "Network simulation cancelled"))
                return
        if sim is not None and isinstance(event, ERROR):
            if not sim.closed:
                sim.cancel(abort=True)
            for lane in sim.lanes.values():
                yield from lane.clear()
        elif (sim is not None and stream._paused and isinstance(event, BODY)
              and len(stream._paused_event_queue) >= QUEUE_EVENTS):
            sim.outcome("unavailable")
            sim.cancel(abort=True)
            yield from release_credit(event)
            return
        yield from stream_dispatch(stream, event)
        # CONNECT and upgrades replace the handler with passthrough and don't enter process().
        if credit is not None and getattr(stream._handle_event, "__func__", None) is not process:
            yield from credit.release()
        flow = getattr(stream, "flow", None)
        sim = getattr(flow, "_mitten_simulation", None)
        if sim is not None and not flow.live:
            yield from discard(stream, sim)

    def discard(stream, sim):
        for queued in stream._paused_event_queue:
            yield from release_credit(queued)
        for lane in sim.lanes.values():
            yield from lane.clear()
        sim.lanes.clear()
        sim.finish()
        del stream.flow._mitten_simulation

    def halt(stream, message):
        sim = getattr(stream.flow, "_mitten_simulation", None)
        if sim is not None:
            if sim.terminating:
                return
            sim.terminating = True
            if sim.sent_request:
                yield SendHttp(CancelUpstream(stream.stream_id, message, ErrorCode.CANCEL), stream.context.server)
        stream.flow.error = mitm_flow.Error(message)
        yield HttpErrorHook(stream.flow)
        yield SendHttp(ResponseProtocolError(stream.stream_id, message, ErrorCode.CANCEL), stream.context.client)
        stream.flow.live = False
        stream.client_state = stream.server_state = stream.state_errored
        yield DropStream(stream.stream_id)

    def offline(stream, *, at_headers, end_stream):
        flow = stream.flow
        if at_headers:
            flow.request.timestamp_end = flow.request.timestamp_start
            if end_stream:
                flow.request.raw_content = b""
        content = b"Mitten is simulating an offline connection.\n"
        headers = {"content-type": "text/plain; charset=utf-8"}
        if flow.request.is_http2 and not end_stream:
            # Stop the upload even if the peer has granted no response DATA credit.
            content = b""
            headers["mitten-network-simulation"] = "offline"
        flow.response = http.Response.make(503, content, headers)
        if flow.request.method.upper() == "HEAD":
            flow.response.raw_content = b""
        if not flow.request.is_http2:
            flow.response.headers["connection"] = "close"
        stream.client_state = stream.state_done
        yield HttpResponseHeadersHook(flow)
        yield from stream.send_response()
        # The parser can already have queued DATA and request EOM during the headers hook.
        stream.client_state = stream.state_errored
        if not end_stream:
            if flow.request.is_http2:
                yield SendHttp(EndUpload(stream.stream_id), stream.context.client)
            else:
                yield commands.CloseConnection(stream.context.client)

    def activate(stream, sim, *, at_headers, end_stream):
        config = sim.config
        if any(isinstance(queued, ERROR) for queued in stream._paused_event_queue):
            sim.cancel(abort=True)
        if sim.authorized():
            sim.stream = stream
            yield AdmissionHook(sim)
        if not sim.authorized():
            if sim.aborted:
                yield from halt(stream, "Network simulation cancelled")
                return False
            return True
        if config.mode == "offline":
            sim.outcome("offline")
            yield from offline(stream, at_headers=at_headers, end_stream=end_stream)
            return False
        if config.mode in ("drop", "timeout"):
            sim.outcome("dropped" if config.mode == "drop" else "timedOut")
            message = "Simulated connection drop" if config.mode == "drop" else "Simulated network timeout"
            yield from halt(stream, message)
            return False
        if config.upload_bytes_per_second and not end_stream:
            stream.flow.request.stream = True
            stream.flow.request._mitten_simulation_framing = True
        sim.outcome("simulated")
        watch = WatchHook(sim)
        watch.blocking = stream
        yield watch
        return True

    def process(stream, event):
        sim = getattr(getattr(stream, "flow", None), "_mitten_simulation", None)
        if isinstance(event, SimulationFailure):
            yield from halt(stream, event.message)
            return
        if sim is not None and isinstance(event, BODY) and not getattr(event, "_mitten_simulation_slice", False):
            request = isinstance(event, (RequestData, RequestTrailers, RequestEndOfMessage))
            lane = sim.lanes.get(request)
            if lane is not None:
                if not lane.push(event):
                    sim.outcome("unavailable")
                    yield from halt(stream, "Network simulation buffer limit reached")
                else:
                    yield from lane.kick()
                return
        yield from process_stock(stream, event, sim)
        yield from release_credit(event)

    def process_stock(stream, event, sim):
        source = stream_event(stream, event)
        reply = None
        while True:
            try:
                command = source.send(reply)
            except StopIteration:
                return
            if sim is not None and isinstance(command, SendHttp):
                if isinstance(command.event, (RequestHeaders, ResponseHeaders, *BODY)):
                    sim.authorized()
                    if sim.aborted:
                        yield from halt(stream, "Network simulation cancelled")
                        return
                    if isinstance(command.event, ResponseTrailers) and stream.flow.request.http_version == "HTTP/1.0":
                        sim.outcome("unavailable")
                        yield from halt(stream, "HTTP/1.0 cannot carry response trailers")
                        return
                elif isinstance(command.event, RequestProtocolError):
                    event = command.event
                    command = SendHttp(CancelUpstream(event.stream_id, event.message, event.code), command.connection)
            reply = yield command
            if isinstance(command, (HttpRequestHeadersHook, HttpRequestHook)):
                rejected = getattr(stream.flow, "_mitten_simulation_rejected", None)
                if rejected is not None:
                    del stream.flow._mitten_simulation_rejected
                    yield from halt(stream, rejected)
                    return
                attached = getattr(stream.flow, "_mitten_simulation", None)
                # The buffered hook can select a simulation after complete original JSON
                # evidence exists. Do not re-admit an existing header-time simulation.
                at_headers = isinstance(command, HttpRequestHeadersHook)
                if attached is not None and (at_headers or attached is not sim):
                    sim = attached
                    if not (yield from activate(stream, sim, at_headers=at_headers,
                                                end_stream=event.end_stream if at_headers else True)):
                        return
            elif isinstance(command, HttpResponseHeadersHook) and sim is not None and sim.authorized():
                if (isinstance(event, ResponseHeaders) and sim.config.download_bytes_per_second
                        and not event.end_stream and event.response.status_code >= 200
                        and event.response.status_code not in (204, 205, 304)
                        and stream.flow.request.method.upper() != "HEAD"):
                    stream.flow.response.stream = True
                    stream.flow.response._mitten_simulation_framing = True
            elif isinstance(command, SendHttp) and sim is not None:
                if isinstance(command.event, RequestHeaders):
                    sim.sent_request = True
                    if (sim.config.upload_bytes_per_second and stream.flow.request.stream
                            and not command.event.end_stream):
                        sim.lanes[True] = BodyLane(sim, stream, True, sim.config.upload_bytes_per_second)
                elif (isinstance(command.event, ResponseHeaders) and sim.config.download_bytes_per_second
                        and not command.event.end_stream and command.event.response.stream
                        and command.event.response.status_code not in (100, 101)):
                    sim.lanes[False] = BodyLane(sim, stream, False, sim.config.download_bytes_per_second)

    def advance(stream, step):
        lane = step.lane
        sim = lane.simulation
        lane.step = None
        if sim.closed or not lane.queue:
            return
        if sim.aborted:
            # The cancellation watcher delivers a failure or the peer error has already done so.
            return
        if stream._paused:
            yield from lane.kick()
            return
        if not step.drained:
            sim.outcome("unavailable")
            yield from stream_dispatch(stream, SimulationFailure(stream.stream_id, "Network simulation transfer ended"))
        else:
            event = lane.queue[0]
            if isinstance(event, DATA):
                amount = lane.amount()
                if amount < 0:
                    sim.outcome("unavailable")
                    yield from stream_dispatch(stream, SimulationFailure(stream.stream_id, "Network simulation peer closed"))
                elif amount:
                    start = lane.offset
                    lane.offset += amount
                    if not sim.cancelled:
                        lane.available -= amount
                    piece = type(event)(event.stream_id, event.data[start:lane.offset])
                    piece._mitten_simulation_slice = True
                    yield from stream_dispatch(stream, piece)
                    if lane.offset == len(event.data):
                        lane.queue.popleft()
                        lane.size -= len(event.data)
                        lane.offset = 0
                        yield from release_credit(event)
            else:
                lane.queue.popleft()
                event._mitten_simulation_slice = True
                yield from stream_dispatch(stream, event)
            if stream.flow.live:
                yield from lane.kick()
                return
        if not stream.flow.live:
            yield from discard(stream, sim)

    def h1_framed_request(protocol, event):
        if (isinstance(event, RequestHeaders) and event.request.is_http2 and not event.end_stream
                and getattr(event.request, "_mitten_simulation_framing", False)):
            request = event.request.copy()
            # HTTP/2 trailing HEADERS do not require a preceding Trailer field.
            request.headers.pop("content-length", None)
            request.headers["transfer-encoding"] = "chunked"
            request._mitten_simulation_framing = True
            event = RequestHeaders(event.stream_id, request, event.end_stream)
        if (isinstance(event, (RequestTrailers, RequestEndOfMessage))
                and getattr(protocol.request, "_mitten_simulation_framing", False)):
            yield from h1_finish_chunks(protocol, event, request=True)
        else:
            yield from http1_request(protocol, event)

    def h1_framed_response(protocol, event):
        if (isinstance(event, ResponseHeaders) and event.response.is_http2 and not event.end_stream
                and getattr(event.response, "_mitten_simulation_framing", False)):
            response = event.response.copy()
            if protocol.request.http_version != "HTTP/1.0":
                response.headers.pop("content-length", None)
                response.headers["transfer-encoding"] = "chunked"
            elif "content-length" not in response.headers:
                response.headers["connection"] = "close"
            response._mitten_simulation_framing = True
            event = ResponseHeaders(event.stream_id, response)
        if (isinstance(event, (ResponseTrailers, ResponseEndOfMessage))
                and getattr(protocol.response, "_mitten_simulation_framing", False)):
            yield from h1_finish_chunks(protocol, event, request=False)
        else:
            yield from http1_response(protocol, event)

    def h1_finish_chunks(protocol, event, *, request):
        if isinstance(event, (RequestTrailers, ResponseTrailers)):
            protocol._mitten_simulation_trailers = event.trailers
            return
        message = protocol.request if request else protocol.response
        trailers = getattr(protocol, "_mitten_simulation_trailers", None)
        protocol._mitten_simulation_trailers = None
        if not request and http1.expected_http_body_size(protocol.request, message) == 0:
            yield from protocol.mark_done(response=True)
        elif "chunked" in message.headers.get("transfer-encoding", "").lower():
            for data in http1.assemble_body(message.headers, (), trailers):
                yield commands.SendData(protocol.conn, data)
            yield from protocol.mark_done(request=request, response=not request)
        else:
            # Fixed-length and HTTP/1.0 framing have no trailer section.
            yield from (http1_request if request else http1_response)(protocol, event)

    restorers = [
        patch_once(ConnectionHandler, "handle_client", release_client),
        patch_once(ConnectionHandler, "handle_connection", gated_reads),
        patch_once(ConnectionHandler, "hook_task", hook),
        patch_once(Http1Connection, "_handle_event", h1_input),
        patch_once(BufferedH2Connection, "__init__", h2_window),
        patch_once(Http2Connection, "handle_h2_event", h2_input),
        patch_once(Http2Connection, "_handle_event", h2_send),
        patch_once(Http2Client, "_handle_event", h2_client_send),
        patch_once(HttpStream, "handle_event", follow_stream),
        patch_once(HttpStream, "_handle_event", process),
        patch_once(Http1Client, "send", h1_framed_request),
        patch_once(Http1Server, "send", h1_framed_response),
    ]

    def restore():
        for unpatch in reversed(restorers):
            if unpatch is not None:
                unpatch()

    return restore
