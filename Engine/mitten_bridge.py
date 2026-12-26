"""The mode-neutral engine (Bridge).

The app's event socket and its commands, complete bodies and their previews, and the events of the
flows a mode admits. Also what All Apps capture keeps per client connection (ClientState,
FinalTLSChecks).
"""
import base64
import collections
from dataclasses import dataclass, field
import functools
import json
import math
import os
import select
import socket
import threading
import time
from typing import Optional

from mitmproxy import ctx

from mitten_common import (BODY_LIMIT, COMMAND_ID, COMMAND_LIMIT, FRAME_LIMIT, LOCAL_PEERPID, SOL_LOCAL, CommandError,
                           CommandReader, client_transport, encode_frame, format_address, headers,
                           original_url, proxy_handler, safe_text, trailers)
from mitten_bodies import body, body_encoding, describe_body, response_stream_format
from mitten_flow_state import flow_state
from mitten_spool import (FLOW_ID, PREVIEW_DELAY_LIMIT, SPOOL_VERSION, Spool, StreamPreview, parse_spool_limits,
                          spooled_class)

# The app writes versioned, newline-delimited JSON commands on the event socket and
# the engine answers each one on the event stream. See CommandReader and Bridge.handle_command.
CONTROL_VERSION = 1
# After the app goes, flows released from a request pause get this long to finish.
CLOSE_GRACE = 1.5
# Commands framed by the reader thread but not yet handled. The thread stops reading when
# either bound is reached, and the event loop handles them in batches between other work.
PENDING_COMMANDS = 256
PENDING_BYTES = 2 * COMMAND_LIMIT
COMMAND_BATCH = 16
# At most one `stored` event of this many bodies per interval.
STORED_BATCH = 64
STORED_INTERVAL = 0.05
# How long a flush waits for the writer before it answers with the records it has.
FLUSH_LIMIT = 1.0
# How often a flush checks for responses whose hook has not run yet.
FLUSH_POLL = 0.01
# How often to look for flows that ended without a hook while a body was still open, such as an
# upload cut short after an early response, then closed or reset by the client.
FOLLOW_POLL = 1.0
# The bytes all streamed bodies' previews may hold at once.
PREVIEW_BUDGET = 8 * 1024 * 1024
# A recent window for up to 64 simultaneous event streams (2 MiB of raw bytes altogether).
# Each stream can send at most one update per interval, plus its terminal flush.
STREAM_WINDOW_LIMIT = 32 * 1024
STREAM_WINDOW_COUNT = 64
STREAM_WINDOW_INTERVAL = 0.1
# Charge raw bytes before encoding each optional update (including failed attempts). This bounds
# aggregate work even when many large, slowly changing windows retry under socket pressure.
STREAM_WINDOW_RATE = 2 * 1024 * 1024
STREAM_WINDOW_BURST = 256 * 1024
# Required frames that may wait on the loop's writer; past this, a send blocks as every send
# did before previews.
OUTGOING_LIMIT = 8 * 1024 * 1024
# Ordinary WebSocket messages can queue between bursts, leaving space for required frames.
WEBSOCKET_OUTGOING_LIMIT = 1024 * 1024
# How long the engine waits for the extension to acknowledge a routing update or a quiesce.
PROVIDER_LIMIT = 2.0


def follow_stream(message, copy_chunk):
    """Route a streamed body of `message` through `copy_chunk`. False if the class cannot change."""
    try:
        current = message.stream
        message.__class__ = spooled_class(type(message))
        message.__dict__.pop("stream", None)
        message.__dict__["_mitten_copy"] = copy_chunk
        message.__dict__["_mitten_stream"] = current
    except (TypeError, AttributeError):
        return False
    return True


def finite_timestamp(source, name):
    value = getattr(source, name, None)
    if type(value) not in (int, float):
        return None
    try:
        return value if math.isfinite(value) else None
    except OverflowError:
        return None


def synthetic_response(flow):
    state = flow_state(flow)
    return (state.refused or state.mocked
            or ((state.simulation_evidence or {}).get("mode") == "offline"
                and (state.rule_decision or {}).get("outcome") != "passedThrough"))


def observe_connection_timing(flow):
    """Observe actual upstream use at the headers hook, when the chosen server is known."""
    server = getattr(flow, "server_conn", None)
    if synthetic_response(flow) or getattr(server, "transport_protocol", None) != "tcp" or getattr(server, "via", None):
        return {}
    mapped = flow_state(flow).mapped
    if mapped is not None and server.address != (mapped.host, mapped.port):
        return {}
    start = finite_timestamp(flow.request, "timestamp_start")
    response = finite_timestamp(flow.response, "timestamp_start")
    connect = finite_timestamp(server, "timestamp_start")
    tcp = finite_timestamp(server, "timestamp_tcp_setup")
    encrypted = getattr(server, "tls", None)
    if type(encrypted) is not bool:
        return {}
    tls = finite_timestamp(server, "timestamp_tls_setup") if encrypted else None
    if (None in (start, response, connect, tcp) or not connect <= tcp <= response
            or encrypted and (tls is None or not tcp <= tls <= response) or start > response):
        return {}
    # Keep one observation on the server object for the life of that connection, scoped to the
    # actual dial. Request headers alone are not evidence of use: the flow can pick a different
    # upstream or be mocked. A hidden HTTP response can still establish that this socket was used.
    generation = (connect, tcp, tls)
    previous = getattr(server, "_mitten_first_http_response", None)
    if previous is not None and previous[0] == generation:
        if previous[1] != flow.id and previous[2] <= start:
            return {"connection": "reused", "upstreamTLS": encrypted}
        return {}
    server._mitten_first_http_response = (generation, flow.id, response)
    # Eager TCP/TLS can precede even the first HTTP request. With multiplexing, the first response
    # need not be the request that opened the shared connection. Neither proves per-request setup.
    if (connect < start or getattr(flow.request, "http_version", None) not in ("HTTP/1.0", "HTTP/1.1")
            or getattr(flow.response, "http_version", None) not in ("HTTP/1.0", "HTTP/1.1")):
        return {}
    timing = dict(connection="new", upstreamTLS=encrypted, connectStart=connect, tcpEstablished=tcp)
    if tls is not None:
        timing["tlsEstablished"] = tls
    return timing


def response_timing(flow):
    """Observed capture milestones, all in the request's wall-clock interval."""
    if synthetic_response(flow):
        return {}
    start = finite_timestamp(flow.request, "timestamp_start")
    end = finite_timestamp(flow.response, "timestamp_end")
    if start is None or end is None or start > end:
        return {}
    timing = {"responseEnd": end}
    response = finite_timestamp(flow.response, "timestamp_start")
    if response is not None and start <= response <= end:
        timing["responseStart"] = response
        timing.update(flow_state(flow).connection_timing or {})
    request = finite_timestamp(flow.request, "timestamp_end")
    # An origin can answer before a streamed upload has finished. Its request-end timestamp may
    # still be absent at this event, or later when the row is emitted again after a breakpoint.
    if request is not None and start <= request <= end:
        timing["requestEnd"] = request
    return timing


@dataclass
class StreamWindow:
    format: str
    data: bytearray = field(default_factory=bytearray)
    end: int = 0
    sent: int = 0
    timer: object = None


@dataclass(eq=False)
class ClientState:
    """What an All Apps engine knows about one client connection: what the extension verified when it was
    admitted, and what the engine has decided about it since."""
    # The process that made the connection and where it was going, as the extension verified them.
    origin: dict = field(default_factory=dict)
    destination: Optional[str] = None
    stream: object = None
    # The approved localhost port of a scoped localhost connection.
    localhost_port: Optional[int] = None
    verified_executable: Optional[str] = None
    # Started while capture was paused: it sends no events.
    hidden: bool = False
    # The upstream outcome has been reported to the extension.
    reported: bool = False
    # The first layer decision ("tls", "tcp", "stock" or "intercepted") and what a ClientHello showed.
    kind: Optional[str] = None
    sni: Optional[str] = None
    sni_sent: bool = False
    alpn: Optional[list] = None
    # The domain key of the server name or address, and the key a domain grant must name.
    key: Optional[str] = None
    consent_key: Optional[str] = None
    # An interception limited to one granted domain key, and the approved development service it serves.
    domain_only: Optional[str] = None
    development_service: Optional[dict] = None
    # The row shown while classification is pending, and the row ID a classified tunnel keeps from it.
    idle_tunnel: object = None
    tunnel_id: Optional[str] = None
    # The upstream server connection and its read error, for the flow's error event.
    upstream_error: Optional[tuple] = None

    def take_idle_tunnel(self):
        idle, self.idle_tunnel = self.idle_tunnel, None
        return idle


class FinalTLSChecks:
    def __init__(self, bridge):
        self.bridge = bridge

    def tls_clienthello(self, hello):
        # TlsConfig in 12.3.2 takes this decision from global options. For
        # this connection only, defer upstream TLS until a request passes through.
        if hello.context.options.connection_strategy == "lazy":
            hello.establish_server_tls_first = False

    def tls_start_client(self, data):
        client = data.context.client
        service = self.bridge.client_info(client.id).development_service
        if service is None:
            return
        server = data.context.server
        current = self.bridge.policy.services.get(service["domain"]) == service and not self.bridge.capture_ending()
        fingerprint = server.certificate_list[0].fingerprint().hex() if server.tls_established and server.certificate_list else None
        if not current or fingerprint != service["leafSHA256"]:
            # Clearing the context after TlsConfig makes the pinned TLS layer close
            # without completing the client handshake or reading an HTTP request.
            data.ssl_conn = None
            self.bridge.loop.call_soon(self.bridge.close_client, client.id)
            if current and fingerprint is not None:
                self.bridge.send("diagnostic", category="serviceIdentityChanged", host=service["domain"],
                                 reason=service["leafSHA256"])


class EventWriter:
    """Write ordered events to the app from the event loop."""

    def __init__(self, bridge):
        self.bridge = bridge
        # Bytes waiting for the event socket, in the order they were admitted.
        self.pending = bytearray()
        # WebSocket frame bounds relative to the beginning of this write queue. Only whole frames
        # that have not started going out can be removed under pressure from required events.
        self.websockets = collections.deque()
        self.offset = 0
        self.writing = False
        # Bytes through the last required frame, excluding later optional WebSocket messages.
        self.required_end = 0
        # While a required frame waits in `pending`: the time by which the app must have taken more.
        self.deadline = None

    def send_optional(self, encode, *, websocket):
        """Try an optional event without waiting. True means written or queued.

        Streamed HTTP previews retry if the writer is busy. Ordinary WebSocket events can queue in
        order within a smaller limit so short bursts do not needlessly lose messages.
        """
        if self.bridge.disconnected:
            return False
        if self.pending:
            self.drain()
            if self.bridge.disconnected or (self.pending and not websocket):
                return False
        frame = encode()
        if frame is None:
            return False
        data = frame + b"\n"
        if self.pending:
            return self._queue_websocket(data)
        try:
            written = self._write_now(data)
        except (BlockingIOError, InterruptedError):
            if not websocket:
                return False
            written = 0
        except OSError:
            self.bridge.disconnect()
            return False
        if written < len(data):
            if websocket:
                return self._queue_websocket(data[written:], sent=written)
            self.pending += data[written:]
            self._start_writing()
        return True

    def _queue_websocket(self, data, *, sent=0):
        if not sent and len(self.pending) + len(data) > WEBSOCKET_OUTGOING_LIMIT:
            return False
        start = self.offset + len(self.pending)
        self.websockets.append((start - sent, start + len(data)))
        self.pending += data
        self._start_writing()
        return True

    def _write_now(self, data):
        """Write what the event socket takes at once."""
        fd = self.bridge.connection.fileno()
        # A socket with a timeout is non-blocking underneath, so os.write never waits on it.
        return self.bridge.connection.send(data, socket.MSG_DONTWAIT) if os.get_blocking(fd) else os.write(fd, data)

    def drain(self):
        """The loop's writer: send more of `pending`. True once it has all gone."""
        if not self.pending:
            self._stop_writing()
            return True
        try:
            written = self._write_now(self.pending)
        except (BlockingIOError, InterruptedError):
            return False
        except OSError:
            self.bridge.disconnect()
            return False
        del self.pending[:written]
        if self.websockets:
            self.offset += written
            while self.websockets and self.websockets[0][1] <= self.offset:
                self.websockets.popleft()
            if not self.websockets:
                self.offset = 0
        if self.required_end:
            self.required_end = max(0, self.required_end - written)
            if not self.required_end:
                self._cancel_deadline()
            elif written and self.deadline is not None:
                self._arm_deadline()
        if self.pending:
            return False
        self._stop_writing()
        return True

    def _websocket_prefix(self):
        """Bytes still owed to the peer for a WebSocket frame that already started going out."""
        if self.websockets:
            start, end = self.websockets[0]
            if start < self.offset:
                return end - self.offset
        return 0

    def _drop_queued_websockets(self, prefix):
        """Remove complete waiting WebSocket frames, preserving all other bytes and their order."""
        if not self.websockets:
            return
        kept = bytearray()
        offset = 0
        for start, end in self.websockets:
            if start >= self.offset:
                kept += self.pending[offset:start - self.offset]
                offset = end - self.offset
        kept += self.pending[offset:]
        self.pending = kept
        self.websockets.clear()
        self.offset = 0
        if prefix:
            self.websockets.append((-1, prefix))
        if not self.pending:
            self._stop_writing()
            self._cancel_deadline()

    def _arm_deadline(self):
        self._cancel_deadline()
        timeout = self.bridge.connection.gettimeout() or 0.25
        self.deadline = self.bridge.loop.call_later(timeout, self._missed_deadline)

    def _cancel_deadline(self):
        if self.deadline is not None:
            self.deadline.cancel()
            self.deadline = None

    def _missed_deadline(self):
        # The loop itself may have been busy while the peer made room. Try once without waiting.
        before = self.required_end
        if before:
            self.drain()
            if self.required_end == before:
                self.bridge.disconnect()

    def _start_writing(self):
        if not self.writing:
            self.bridge.loop.add_writer(self.bridge.connection.fileno(), self.drain)
            self.writing = True

    def _stop_writing(self):
        if self.writing:
            self.writing = False
            try:
                self.bridge.loop.remove_writer(self.bridge.connection.fileno())
            except Exception:
                pass

    def send_required(self, frame):
        data = frame + b"\n"
        prefix = self._websocket_prefix()
        if self.websockets and len(self.pending) + len(data) > OUTGOING_LIMIT + prefix:
            # An ordinary WebSocket backlog must not force the synchronous overflow path.
            self._drop_queued_websockets(prefix)
        if len(self.pending) + len(data) <= OUTGOING_LIMIT + prefix:
            # Even the first frame may exceed the socket buffer. Use a progress deadline
            # instead of giving the peer one sendall timeout to read the entire frame.
            self.pending += data
            self.required_end = len(self.pending)
            self.drain()
            if self.pending:
                self._start_writing()
                if self.deadline is None:
                    self._arm_deadline()
            return
        try:
            if self.pending:
                # This send now owns the queue and applies the socket's timeout itself: the writer's
                # deadline, armed for frames that are about to go, must not outlive them.
                self._flush_blocking()
            self.bridge.connection.sendall(data)
        except OSError:
            # A partial frame cannot be retried on this stream.
            self.bridge.disconnect()

    def discard(self):
        """Stop the writer and release every queued frame."""
        self._stop_writing()
        self._cancel_deadline()
        self.pending = bytearray()
        self.required_end = 0
        self.websockets.clear()
        self.offset = 0

    def _flush_blocking(self):
        pending = self.pending
        self.discard()
        if pending:
            self.bridge.connection.sendall(bytes(pending))

    def finish(self):
        """Give frames that are still waiting the socket's timeout during shutdown."""
        try:
            self._flush_blocking()
        except OSError:
            pass


class Bridge:
    """The mode-neutral engine: the app's event socket and its commands, complete bodies and their previews,
    and the events of the flows a mode admits. AllAppsBridge and LocalProjectBridge each add their mode's
    load, running, install_tls_policy, tls_failure and connection hooks."""

    def __init__(self):
        # The app that started the engine, from the environment: its process, session and event socket.
        self.parent = None
        self.session = None
        self.connection = None
        # The running engine, from the moment the app's event socket connects. done() cleans up only then.
        self.closed = None
        self.loop = None
        self.master = None
        self.disconnected = False
        # Client connections that resumed flows still use after the app has gone.
        self.closing_clients = None
        self.pending = collections.deque()
        self.pending_bytes = 0
        self.pending_lock = threading.Lock()
        self.drain_scheduled = False
        # Set when the app is known to be gone, so commands not yet started yield to fail-open.
        self.app_gone = threading.Event()
        # One short gate for deciding that the app has gone and for letting a command start.
        self.gate = threading.Lock()
        self.watch = None
        # The reader's own non-blocking handle on the connection. The writer keeps its timeout.
        self.reading = None
        # The event loop's own view of the app's connection, polled without waiting.
        self.probe = None
        # Complete bodies: the spool, why it could not open, and the pending `stored` send.
        self.spool = None
        self.spool_problem = None
        self.stored_timer = None
        # Flows that may still have a body open in the spool or a preview under way, until they end.
        self.followed = {}
        self.follow_timer = None
        # Streamed bodies whose first chunks have arrived and whose previews may still grow, by (flow, side),
        # and the bytes they hold between them (at most PREVIEW_BUDGET).
        self.previews = {}
        self.preview_bytes = 0
        # Rolling, byte-addressed windows of SSE/NDJSON responses, separate from their raw previews.
        self.stream_windows = {}
        self.stream_window_credit = STREAM_WINDOW_BURST
        self.stream_window_credit_time = time.monotonic()
        # FIFO for windows waiting on aggregate credit. A continually active early timer cannot
        # take every refill ahead of the other streams.
        self.stream_window_waiters = {}
        # Responses under way, by flow ID, from their headers until their response or error hook.
        self.responding = {}
        self.event_writer = EventWriter(self)

    def load_identity(self):
        self.parent = int(os.environ["MITTEN_PARENT_PID"])
        self.session = os.environ["MITTEN_SESSION_ID"]
        # Files created by the session, including its acknowledgement socket, are private.
        os.umask(0o077)

    def connect_app(self, path):
        """Connect to the app's event socket at path and take the running engine's event loop, or exit."""
        if os.getppid() != self.parent or not self.connect_events(path):
            os._exit(1)
        self.closed = threading.Event()
        self.loop = ctx.master.event_loop
        self.master = ctx.master

    def start_runtime(self, spool, limits, key):
        """Watch the app, keep complete bodies in spool if given, install the TLS policy and start reading
        the app's commands."""
        # Watch the app before the engine can report ready, so a failure here never leaves an
        # engine that cannot notice the app leaving.
        try:
            self.watch = self.open_watch()
            self.probe = self.open_watch()
            self.reading = self.open_reading()
        except (OSError, ValueError):
            os._exit(1)
        self.open_spool(spool, limits, key)
        self.install_tls_policy()
        threading.Thread(target=self.watch_parent, daemon=True).start()

    def open_spool(self, directory, limits, key=None):
        """Keep complete bodies when the app passed a spool and its key. Otherwise capture keeps previews only."""
        if not directory:
            return
        try:
            self.spool = Spool(directory, parse_spool_limits(limits), self.spool_ready, key)
        except Exception:
            # Complete bodies fail open: capture keeps previews only.
            self.spool = None
            self.spool_problem = "spoolUnavailable"

    def close_spool(self):
        """Stop writing bodies. If Mitten has gone, nothing will read them, so delete the directory."""
        spool, self.spool = self.spool, None
        if spool is not None:
            spool.close(remove=os.getppid() != self.parent)

    def spool_ready(self):
        # On the writer thread: send what it has finished, from the event loop.
        try:
            self.loop.call_soon_threadsafe(self.schedule_stored)
        except RuntimeError:
            pass

    def schedule_stored(self):
        if self.stored_timer is None and not self.disconnected:
            self.stored_timer = self.loop.call_later(STORED_INTERVAL, self.send_stored)

    def send_stored(self):
        self.stored_timer = None
        spool = self.spool
        if spool is None:
            return
        records = spool.take(STORED_BATCH)
        # In the order the writer posted them: a diagnostic such as spoolDiscarded ends what came before.
        bodies = []
        for record in records:
            if "diagnostic" in record:
                if bodies:
                    self.send("stored", bodies=bodies)
                    bodies = []
                self.send("diagnostic", category=record["diagnostic"])
            else:
                bodies.append(record)
        if bodies:
            self.send("stored", bodies=bodies)
        if spool.has_records() and not self.disconnected:
            # A full batch goes at once; only a partial one waits to coalesce.
            self.stored_timer = self.loop.call_soon(self.send_stored)

    def send_all_stored(self):
        """Send every record the writer has posted, now, without waiting to coalesce."""
        while True:
            if self.stored_timer is not None:
                self.stored_timer.cancel()
            self.send_stored()
            if self.stored_timer is None:
                return

    def copy_chunk(self, key, encoding, preview, chunk):
        """The stream callable for a followed body: keep a copy, preview its start, pass the chunk on unchanged."""
        spool = self.spool
        if chunk and spool is not None:
            try:
                spool.data(key, chunk, encoding)
            except Exception:
                pass
        if chunk and not preview.finished:
            try:
                self.preview_chunk(key, preview, chunk)
            except Exception:
                pass
        if chunk and preview.stream_format is not None:
            try:
                self.stream_window_chunk(key[0], preview.stream_format, chunk)
            except Exception:
                self.end_stream_window(key[0])
        return chunk

    def stream_window_visible(self, flow):
        return flow is not None and not self.capture_ending() and not self.silent(flow)

    def stream_window_chunk(self, flow_id, format_, chunk):
        flow = self.followed.get(flow_id)
        if not self.stream_window_visible(flow) or flow_id not in self.responding:
            self.end_stream_window(flow_id)
            return
        state = flow_state(flow)
        if state.stream_end is None:
            state.stream_end = dict(format=format_, byteCount=0)
        count = state.stream_end
        start = count["byteCount"]
        count["byteCount"] += len(chunk)
        window = self.stream_windows.get(flow_id)
        if window is None:
            # A stock streamed body only needs a slot once it has bytes to show. It can claim a
            # slot later if one frees, preserving the absolute offset of the bytes it then keeps.
            if len(self.stream_windows) >= STREAM_WINDOW_COUNT:
                return
            window = self.stream_windows[flow_id] = StreamWindow(format_, end=start, sent=start)
        window.end = count["byteCount"]
        # Keep only a contiguous suffix. A large data frame must not enlarge the window even briefly.
        if len(chunk) >= STREAM_WINDOW_LIMIT:
            window.data = bytearray(chunk[-STREAM_WINDOW_LIMIT:])
        else:
            excess = len(window.data) + len(chunk) - STREAM_WINDOW_LIMIT
            if excess > 0:
                del window.data[:excess]
            window.data += chunk
        if window.timer is None:
            window.timer = self.loop.call_later(STREAM_WINDOW_INTERVAL, self.send_stream_window, flow_id)

    def take_stream_window_credit(self, flow_id, size, terminal):
        if terminal:
            # A final optional preview must not cut in front of an already waiting live stream.
            if self.stream_window_waiters:
                return False
        else:
            self.stream_window_waiters.setdefault(flow_id, None)
            if next(iter(self.stream_window_waiters)) != flow_id:
                return False
        now = time.monotonic()
        self.stream_window_credit = min(STREAM_WINDOW_BURST, self.stream_window_credit
                                        + (now - self.stream_window_credit_time) * STREAM_WINDOW_RATE)
        self.stream_window_credit_time = now
        cost = max(512, size)
        if self.stream_window_credit < cost:
            return False
        self.stream_window_credit -= cost
        self.stream_window_waiters.pop(flow_id, None)
        return True

    def report_stream_window(self, flow_id, window, prefix=None, *, terminal=False):
        """Send the latest suffix, including overlap so a dropped preview can be recovered."""
        new_window = window is not None and window.end != window.sent
        if not new_window and prefix is None:
            return True
        # Avoid rebuilding base64 for a preview when the event socket already owes earlier bytes.
        if self.event_writer.pending and not self.event_writer.drain():
            return False
        fields = {}
        if new_window and self.take_stream_window_credit(flow_id, len(window.data), terminal):
            fields["streamWindow"] = dict(format=window.format, offset=window.end - len(window.data),
                                           data=base64.b64encode(window.data).decode("ascii"))
        if prefix is not None:
            fields["response"] = {"body": prefix}
        if not fields:
            return False
        sent = self.send_optional("preview", flowID=flow_id, **fields)
        if not sent and "streamWindow" in fields and prefix is not None:
            # A combined frame gets one fallback attempt with just the recent window.
            sent = self.send_optional("preview", flowID=flow_id, streamWindow=fields["streamWindow"])
        if sent and "streamWindow" in fields:
            window.sent = window.end
            return True
        return sent and not new_window

    def send_stream_window(self, flow_id):
        window = self.stream_windows.get(flow_id)
        if window is None:
            return
        window.timer = None
        flow = self.followed.get(flow_id)
        try:
            if not self.stream_window_visible(flow):
                self.end_stream_window(flow_id)
                return
            if not getattr(flow, "live", False):
                # The follow watcher will end a stream if its normal terminal hook never runs.
                return
            if not self.report_stream_window(flow_id, window) and flow_id in self.stream_windows:
                # Retry the latest window, never queued history.
                window.timer = self.loop.call_later(STREAM_WINDOW_INTERVAL, self.send_stream_window, flow_id)
        except Exception:
            self.end_stream_window(flow_id)

    def end_stream_window(self, flow_id, *, flush=False):
        window = self.stream_windows.pop(flow_id, None)
        self.stream_window_waiters.pop(flow_id, None)
        if window is not None and window.timer is not None:
            window.timer.cancel()
            window.timer = None
        if flush:
            try:
                flow = self.followed.get(flow_id)
                if not self.stream_window_visible(flow) or flow_state(flow).stream_end is None:
                    return
                # Short event streams may end before the normal raw preview timer. Include any
                # unsent prefix in the optional final frame so they can retain their Raw pane.
                raw = self.previews.get((flow_id, "response"))
                prefix = None
                if raw is not None and len(raw.data) > raw.sent:
                    try:
                        prefix = describe_body(raw.headers, bytes(raw.data), streaming=True)
                    except Exception:
                        pass
                # One immediate optional attempt before the mandatory response/error.
                self.report_stream_window(flow_id, window, prefix, terminal=True)
                self.end_preview((flow_id, "response"))
            except Exception:
                self.end_preview((flow_id, "response"))

    @staticmethod
    def stream_end_fields(flow):
        count = flow_state(flow).stream_end
        return {"streamEnd": count} if count is not None else {}

    def clear_stream_windows(self):
        for flow_id in list(self.stream_windows):
            self.end_stream_window(flow_id)

    def preview_chunk(self, key, preview, chunk):
        """Collect the first BODY_LIMIT + 1 bytes of a streamed body. The extra byte shows the preview is cut."""
        if self.disconnected:
            return
        self.previews[key] = preview
        # The follow watcher also drops previews of flows that ended without a hook.
        self.ensure_follow_timer()
        if preview.capped:
            return
        wanted = min(len(chunk), BODY_LIMIT + 1 - len(preview.data))
        room = min(wanted, PREVIEW_BUDGET - self.preview_bytes)
        if room > 0:
            preview.data += chunk[:room]
            self.preview_bytes += room
        if room < wanted:
            # Only a contiguous start is a preview: what has been taken is all this one will show.
            preview.capped = True
        full = len(preview.data) > BODY_LIMIT or preview.capped
        if preview.timer is not None:
            if not full or preview.retrying:
                # A send is already due, or a retry while the app catches up.
                return
            # Full while its delay ran: send it now, before the body can end without it.
            preview.timer.cancel()
            preview.timer = None
        if full:
            self.send_preview(key, preview)
        else:
            preview.timer = self.loop.call_later(preview.delay, self.send_preview, key, preview)

    def send_preview(self, key, preview):
        """Send what has arrived of a streamed body, if more than last time, and finish once the preview
        is full. It never attests the body for replay, and the app applies it only while that side of
        the flow is still under way. When the app is behind, it waits and tries again: a preview never
        holds up traffic."""
        if preview.timer is not None:
            preview.timer.cancel()
            preview.timer = None
        if preview.finished:
            return
        if not self.preview_live(preview):
            # The flow ended without the hook that ends its preview: an error, or a client that left.
            self.end_preview(key)
            return
        full = len(preview.data) > BODY_LIMIT or preview.capped
        if len(preview.data) > preview.sent:
            data = bytes(preview.data)
            try:
                snapshot = describe_body(preview.headers, data, streaming=True)
            except Exception:
                # A preview is optional; the body and its events go on without it.
                self.end_preview(key)
                return
            if not self.send_optional("preview", flowID=key[0], **{key[1]: {"body": snapshot}}):
                preview.retrying = True
                preview.timer = self.loop.call_later(preview.delay, self.send_preview, key, preview)
                preview.delay = min(preview.delay * 2, PREVIEW_DELAY_LIMIT)
                return
            preview.retrying = False
            preview.sent = len(data)
            preview.delay = min(preview.delay * 2, PREVIEW_DELAY_LIMIT)
        if full:
            self.end_preview(key)

    def send_optional(self, type_, **fields):
        return self.event_writer.send_optional(lambda: encode_frame(self.envelope(type_, **fields)),
                                               websocket=type_ == "websocket")

    @staticmethod
    def preview_live(preview):
        flow = preview.flow()
        return flow is not None and getattr(flow, "live", True)

    def end_preview(self, key):
        """The body has ended or will not be previewed again: drop its chunks and any pending send."""
        preview = self.previews.pop(key, None)
        if preview is not None:
            preview.finished = True
            if preview.timer is not None:
                preview.timer.cancel()
                preview.timer = None
            self.preview_bytes -= len(preview.data)
            preview.data = bytearray()

    def follow_body(self, flow, side, message):
        """At a headers hook: route this message's body through the spool and its early preview if the
        layer streams it. Previews do not need the spool."""
        if message is None or not FLOW_ID.fullmatch(flow.id):
            return
        try:
            encoding = body_encoding(message)
            preview = StreamPreview(flow, message)
            copied = follow_stream(message, functools.partial(self.copy_chunk, (flow.id, side), encoding, preview))
            self.followed[flow.id] = flow
            self.ensure_follow_timer()
            if copied and side == "response" and self.stream_window_visible(flow):
                self.follow_stream_response(flow, message, preview)
        except Exception:
            # Never let the spool cost the flow its events or its traffic.
            pass

    def follow_stream_response(self, flow, response, preview):
        # Only actual bodies of origin responses. Preserve mocked, HEAD and other bodyless replies.
        if (response.raw_content is not None or flow_state(flow).mocked
                or flow.request.method.upper() in ("HEAD", "CONNECT")
                or response.status_code < 200 or response.status_code in (204, 205, 304)):
            return
        format_ = response_stream_format(response.headers)
        if format_ is None:
            return
        preview.stream_format = format_
        if (not response.stream and "content-length" not in response.headers
                and len(self.stream_windows) < STREAM_WINDOW_COUNT and self.stream_response_early(flow)):
            # Only reserve before data for responses we deliberately switch to streaming. Every
            # other eligible response keeps the runtime's decision and claims a slot on data.
            self.stream_windows[flow.id] = StreamWindow(format_)
            response.stream = True
            flow_state(flow).stream_end = dict(format=format_, byteCount=0)

    def stream_response_early(self, flow):
        # Local Project keeps the runtime's normal buffering/streaming decision.
        return False

    def unfollow(self, flow_id):
        """The flow has ended: any body still open was cut short."""
        self.end_stream_window(flow_id)
        self.followed.pop(flow_id, None)
        spool = self.spool
        if spool is not None:
            spool.interrupt(flow_id)

    def watch_followed(self):
        # The pinned layer runs no hook when a client resets or closes an upload after the
        # response has finished. Every way a flow ends clears its public `live` flag.
        self.follow_timer = None
        for flow_id, flow in list(self.followed.items()):
            if not getattr(flow, "live", False):
                self.finish_interrupted_stream(flow, "Response interrupted before it ended.")
                self.unfollow(flow_id)
        for key, preview in list(self.previews.items()):
            if not self.preview_live(preview):
                self.end_preview(key)
        if (self.followed or self.previews) and not self.disconnected:
            self.ensure_follow_timer()

    def ensure_follow_timer(self):
        if self.follow_timer is None:
            self.follow_timer = self.loop.call_later(FOLLOW_POLL, self.watch_followed)

    def store_body(self, flow, side, message):
        """At the request or response hook, after its event: the body is complete, so close it. Its
        event has superseded any preview still waiting to go."""
        key = (flow.id, side)
        self.end_preview(key)
        if side == "response":
            self.end_stream_window(flow.id)
        spool = self.spool
        if spool is None or not FLOW_ID.fullmatch(flow.id):
            if side == "response" and (flow.id, "request") not in self.previews:
                self.followed.pop(flow.id, None)
            return
        try:
            encoding = body_encoding(message)
            if spool.following(key):
                spool.finish(key)
            elif message.raw_content:
                spool.store(key, message.raw_content, encoding)
            elif message.raw_content is None:
                # Streamed without passing the copy callable: the pinned layer's path has changed.
                spool.unavailable(key, encoding)
            # After the response, only an upload still under way keeps the flow followed.
            if (side == "response" and not spool.following((flow.id, "request"))
                    and (flow.id, "request") not in self.previews):
                self.followed.pop(flow.id, None)
        except Exception:
            pass

    def connect_events(self, path):
        """Connect to the app's event socket. Only the parent Mitten process may hold its other end."""
        self.connection = socket.socket(socket.AF_UNIX)
        self.connection.settimeout(0.25)
        try:
            self.connection.connect(path)
            # The kernel reports the listening process, so a process of the same user that
            # replaced the socket path cannot receive events or send commands.
            peer = self.connection.getsockopt(SOL_LOCAL, LOCAL_PEERPID)
        except OSError:
            return False
        return peer == self.parent

    def open_watch(self):
        """Register for the app's commands and for its close."""
        events = select.kqueue()
        try:
            events.control([select.kevent(self.connection.fileno(), select.KQ_FILTER_READ, select.KQ_EV_ADD)], 0)
        except BaseException:
            events.close()
            raise
        return events

    def open_reading(self):
        """A separately owned, non-blocking handle for reading commands.

        A socket with a timeout makes CPython wait for readiness before any recv, even with
        MSG_DONTWAIT, so a stale readiness report would hold the gate for the whole timeout.
        This duplicate has no timeout and reads at once. The reader thread owns and closes it,
        so the writer can close the connection without the reader touching a reused descriptor.
        """
        reading = socket.socket(fileno=os.dup(self.connection.fileno()))
        try:
            reading.setblocking(False)
        except BaseException:
            reading.close()
            raise
        return reading

    def watch_parent(self):
        # Frame the app's commands on this thread and hand them to the event loop in bounded
        # batches. End of file, a read error or a new parent process means the app has gone.
        # That is handled at once, ahead of any commands still waiting to be handled.
        reader = CommandReader()
        framed = collections.deque()
        events = reading = None
        try:
            events, self.watch = self.watch or self.open_watch(), None
            reading, self.reading = self.reading or self.open_reading(), None
        except (OSError, ValueError):
            # Without the watch the engine cannot notice the app leaving, so stop as if it had.
            if events is not None:
                events.close()
            self.lose_app()
            return
        try:
            while not self.closed.is_set():
                self.admit(framed)
                try:
                    if framed:
                        # Wait for room without reading, but still notice the peer's close.
                        self.closed.wait(0.02)
                        ready = events.control(None, 1, 0)
                    else:
                        ready = events.control(None, 1, 0.2)
                except (OSError, ValueError):
                    ready = None
                data = b""
                with self.gate:
                    # Decide and publish loss in one step under the gate that command admission
                    # takes. kqueue reports the peer's close even while unread commands remain.
                    gone = (ready is None or os.getppid() != self.parent
                            or any(event.flags & select.KQ_EV_EOF for event in ready))
                    if ready and not gone and not framed:
                        try:
                            # Non-blocking with no timeout: a stale readiness report returns at once.
                            data = reading.recv(64 * 1024)
                            gone = not data
                        except BlockingIOError:
                            pass
                        except OSError:
                            gone = True
                    if gone:
                        self.app_gone.set()
                if gone:
                    self.lose_app()
                    return
                if data:
                    framed.extend(reader.feed(data))
        except RuntimeError:
            # The event loop has already closed.
            return
        finally:
            events.close()
            reading.close()

    def lose_app(self):
        """On the reader thread: the app has gone. Fail open and stop the engine."""
        # Latch first, before any cleanup, so a command that has not started yet never runs.
        # The event loop may already hold a drain ahead of the disconnect posted below.
        with self.gate:
            self.app_gone.set()
        if self.closed.is_set():
            return
        self.remove_scratch()
        try:
            self.loop.call_soon_threadsafe(self.disconnect)
        except RuntimeError:
            return
        if not self.closed.wait(2 + PROVIDER_LIMIT + CLOSE_GRACE):
            self.close_spool()
            os._exit(0)

    def admit(self, framed):
        """Move framed commands into the bounded queue that the event loop drains."""
        with self.pending_lock:
            while framed:
                size = len(framed[0] or b"") + 1
                if self.pending and (len(self.pending) >= PENDING_COMMANDS
                                     or self.pending_bytes + size > PENDING_BYTES):
                    break
                self.pending.append(framed.popleft())
                self.pending_bytes += size
            schedule = bool(self.pending) and not self.drain_scheduled
            self.drain_scheduled = self.drain_scheduled or schedule
        if schedule:
            self.loop.call_soon_threadsafe(self.drain_commands)

    def drain_commands(self):
        with self.pending_lock:
            batch = [self.pending.popleft() for _ in range(min(COMMAND_BATCH, len(self.pending)))]
            self.pending_bytes -= sum(len(line or b"") + 1 for line in batch)
            more = bool(self.pending) and not self.disconnected and not self.app_gone.is_set()
            self.drain_scheduled = more
        for line in batch:
            # handle_command checks the latch again before each command starts.
            self.handle_command(line)
        if more:
            # Let proxy traffic, timers and a disconnect run between batches.
            self.loop.call_soon(self.drain_commands)

    def envelope(self, type_, **fields):
        """An event as the app reads it from the event socket."""
        return {"v": 1, "type": type_, "sessionID": self.session, **fields}

    def send(self, type_, **fields):
        if self.disconnected:
            return
        frame = encode_frame(self.envelope(type_, **fields))
        if frame is None:
            self.send("diagnostic", category="oversizedSnapshot")
            return
        self.event_writer.send_required(frame)

    def admit_command(self):
        """On the event loop: may the next command start?

        The reader decides and publishes the app's loss under the same gate, and loss it has
        not handled yet is checked here directly, so no command starts once the app is gone.
        A command that passes may finish.
        """
        with self.gate:
            if self.disconnected or self.app_gone.is_set():
                return False
            if self.peer_alive():
                return True
            self.app_gone.set()
        self.disconnect()
        return False

    def peer_alive(self):
        """Without waiting: is the app still connected, and still this engine's parent?"""
        if os.getppid() != self.parent:
            return False
        try:
            if self.probe is None:
                self.probe = self.open_watch()
            ready = self.probe.control(None, 1, 0)
        except (OSError, ValueError):
            # The engine cannot tell, so it fails open.
            return False
        return not any(event.flags & select.KQ_EV_EOF for event in ready)

    def handle_command(self, line):
        """Answer one command from the app. Runs on the event loop, in arrival order."""
        if not self.admit_command():
            # The app has gone: work that has not started yields to the fail-open release.
            return
        if line is None:
            self.answer(None, "oversizedCommand")
            return
        try:
            message = json.loads(line.decode("utf-8"))
        except (ValueError, RecursionError):
            message = None
        ident = message.get("id") if type(message) is dict else None
        if type(ident) is not str or not COMMAND_ID.fullmatch(ident):
            self.answer(None, "malformedCommand")
            return
        if type(message.get("v")) is not int or message["v"] != CONTROL_VERSION:
            self.answer(ident, "unsupportedVersion")
            return
        kind = message.get("type")
        if kind == "setRules" and "policyRevision" in message and len(line) >= COMMAND_LIMIT:
            # Saved snapshots count the newline. Other control commands retain the
            # framer's original JSON-object limit.
            self.answer(ident, "oversizedCommand")
            return
        handlers = self.command_handlers()
        try:
            if type(kind) is not str or kind not in handlers:
                raise CommandError("unknownCommand")
            if handlers[kind](message):
                # This command answers once its work is done.
                return
        except CommandError as error:
            self.answer(ident, error.args[0])
            return
        self.answer(ident)

    def command_handlers(self):
        return {"flush": self.flush_records, "ping": self.ping}

    def answer(self, ident, error=None):
        fields = {"id": ident, "ok": error is None}
        if error is not None:
            fields["error"] = error
        self.send("answer", **fields)

    @staticmethod
    def expect(message, *fields):
        if message.keys() != {"v", "id", "type", *fields}:
            raise CommandError("invalidCommand")

    def ping(self, message):
        """The app's heartbeat: answered by this event loop, so a stalled loop misses it."""
        self.expect(message)

    def capture_ending(self):
        return self.disconnected or self.app_gone.is_set()

    def close_client(self, client_id):
        """Close a client connection the engine no longer serves."""
        handler = proxy_handler(client_id)
        transport = client_transport(handler.client, handler) if handler else None
        if transport is not None and transport.handler is not None:
            transport.handler.cancel("grant revoked")
            # A cancel that lands while the reader waits to dispatch an event leaves its socket open.
            self.close_writer_after_kill(handler.client)

    def close_writer_after_kill(self, client):
        transport = client_transport(client, self.connection_handler(client))
        if transport and transport.handler and (writer := transport.writer):
            # The pinned reader skips writer cleanup when a kill cancels it during event dispatch.
            def close_writer(_):
                if not writer.is_closing():
                    writer.close()

            transport.handler.add_done_callback(close_writer)

    def response_ending(self, flow):
        """The response has reached end of message, so its client may have all of it, but the response
        hook has not run yet. The pinned layer marks the end (timestamp_end) and then starts the hook as
        a task, so a streamed response can be complete at the client before its hook runs."""
        return (flow.id in self.responding and not self.silent(flow) and getattr(flow.response, "timestamp_end", None) is not None
                and getattr(flow, "live", False))

    def flush_records(self, message):
        """The app is ending the capture because its target exited. Every hook that has run has sent its
        event, but a response can have ended before its hook runs, and the writer posts a closed body's
        `stored` record later, which the loop holds to coalesce. Answer once those hooks have run, the
        writer has handled everything queued before them and every record it posted has been sent, or
        after FLUSH_LIMIT with what has arrived."""
        self.expect(message)
        ident = message["id"]
        state = {"waiting": True}

        def finish(error=None):
            if not state["waiting"]:
                return
            state["waiting"] = False
            limit.cancel()
            self.send_all_stored()
            self.answer(ident, error)

        def reached():
            # On the writer thread: the records it owes this command have been posted.
            try:
                self.loop.call_soon_threadsafe(finish)
            except RuntimeError:
                pass

        def hooks_done():
            if not state["waiting"]:
                return
            # A flush can beat the follow timer to a reset HTTP/2 stream. Finish the
            # observed prefix before the spool barrier and before forgetting the flow.
            for flow_id, flow in list(self.responding.items()):
                if not getattr(flow, "live", False):
                    if flow_state(flow).stream_end is not None and flow_id in self.followed:
                        self.finish_interrupted_stream(flow, "Response interrupted before it ended.")
                        self.unfollow(flow_id)
                    self.responding.pop(flow_id, None)
            if any(self.response_ending(flow) for flow in self.responding.values()):
                self.loop.call_later(FLUSH_POLL, hooks_done)
                return
            spool = self.spool
            if spool is None or not spool.barrier(reached):
                finish()

        limit = self.loop.call_later(FLUSH_LIMIT, finish, "flushTimedOut")
        hooks_done()
        return True

    def disconnect(self):
        """The app has gone: stop reporting to it, release what the mode holds for it, then stop."""
        if self.disconnected:
            return
        self.disconnected = True
        self.app_gone.set()
        self.clear_stream_windows()
        self.drop_rules()
        self.event_writer.discard()
        if self.spool is not None:
            # No record can reach the app now: open no more body files.
            self.spool.halt()
        with self.pending_lock:
            self.pending.clear()
            self.pending_bytes = 0
        self.stop_without_app()

    def drop_rules(self):
        """The app has gone: forget the rules it asked the engine to apply."""

    def stop_without_app(self):
        self.release_and_stop()

    def release_and_stop(self, open_clients=frozenset()):
        closing = set(open_clients)
        if not closing:
            self.master.shutdown()
            return
        # A response hook does not mean the client has the bytes: HTTP/2 can hold a response
        # until the client opens its window. Stop when every client connection with a resumed
        # flow (and, after a quiesce, every admitted one) has closed, or after the grace period.
        self.closing_clients = closing
        self.loop.call_later(CLOSE_GRACE, self.master.shutdown)

    def abort_start(self, category, **fields):
        """Tell the app why the engine cannot start, then stop it."""
        self.send("diagnostic", category=category, **fields)
        ctx.master.shutdown()

    def send_ready(self, **fields):
        if self.spool:
            fields["spool"] = SPOOL_VERSION
        self.send("ready", **fields)
        # After ready: the app applies events only once the capture is live.
        if self.spool_problem:
            self.send("diagnostic", category=self.spool_problem)

    def send_error(self, flow, ended, reason):
        self.send("error", **self.request_fields(flow), **self.streamed(flow), **self.stream_end_fields(flow),
                  ended=ended, reason=reason)

    def request_fields(self, flow):
        state = flow_state(flow)
        mapped = state.mapped
        url = state.original_url if mapped else original_url(flow.request)
        bounded = safe_text(url, FRAME_LIMIT)
        method = flow.request.data.method.decode("ascii", "replace")
        fields = dict(flowID=flow.id, method=safe_text(method, 128),
                      url=bounded, started=flow.request.timestamp_start)
        if fields["method"] != method or not flow.request.data.method.isascii():
            fields["methodTruncated"] = True
        if url != bounded:
            fields["urlTruncated"] = True
        server = getattr(flow, "server_conn", None)
        if mapped:
            fields["mappedOrigin"] = mapped.url
            mapped_path = state.mapped_path
            if mapped_path is not None:
                fields["mappedPath"] = mapped_path
            if server is not None and server.address != (mapped.host, mapped.port):
                server = None
        fields.update(self.connection_fields(flow.client_conn, server))
        return fields

    def connection_fields(self, client, server):
        """upstream for an event: the engine's own upstream socket once connected (for attribution)."""
        fields = {}
        local, remote = format_address(getattr(server, "sockname", None)), format_address(getattr(server, "peername", None))
        if local and remote:
            fields["upstream"] = {"local": local, "remote": remote}
        return fields

    def connection_handler(self, client):
        return proxy_handler(client.id)

    def client_disconnected(self, client):
        self.end_bodies(client)
        self.forget_closing(client)

    def finish_interrupted_stream(self, flow, reason):
        """End a known stream if the layer has closed it without an HTTP terminal hook."""
        self.end_stream_window(flow.id, flush=True)
        try:
            if (flow.id not in self.responding or flow_state(flow).stream_end is None
                    or getattr(flow.response, "timestamp_end", None) is not None
                    or not self.stream_window_visible(flow)):
                return
            self.send_error(flow, time.time(), reason)
        except Exception:
            return
        # An HTTP/2 reset or connection close may have no error hook. If one follows, keep just
        # this terminal event, and leave spool interruption to the ordinary body cleanup.
        self.responding.pop(flow.id, None)
        flow_state(flow).stream_terminated = True

    def end_bodies(self, client):
        # A body still open on a closed connection will never end, unless its response already has:
        # the response hook still to run closes that one complete, and an upload still open was cut short.
        for flow_id, flow in list(self.followed.items()):
            if flow.client_conn.id != client.id:
                continue
            if not self.response_ending(flow):
                self.finish_interrupted_stream(flow, "Client disconnected before the response ended.")
                self.unfollow(flow_id)
            else:
                self.end_stream_window(flow_id, flush=True)
                if self.spool is not None and self.spool.following((flow_id, "request")):
                    self.spool.finish((flow_id, "request"), "interrupted")

    def forget_closing(self, client):
        if self.closing_clients is not None and client.id in self.closing_clients:
            self.closing_clients.discard(client.id)
            if not self.closing_clients:
                self.master.shutdown()

    @staticmethod
    def reject_request(flow):
        # The pinned layer checks for a killed flow before 100 Continue, upstream
        # forwarding or body collection. HTTP/2 resets the stream, HTTP/1 closes.
        flow_state(flow).refused = True
        if flow.killable:
            flow.kill()

    @staticmethod
    def streamed(flow):
        """requestStreamed for a request or error event: the layer forwarded the body while it arrived, so
        breakpoints and mocks never applied and the origin may already have acted on it. A chunked body
        switches to streaming mid-body with no hook, so only the completion and error events always know."""
        return {"requestStreamed": True} if getattr(flow.request, "stream", None) else {}

    @staticmethod
    def silent(flow):
        """A refused flow, or one that started while capture was paused: no events, bodies or holds."""
        state = flow_state(flow)
        return state.refused or state.hidden

    @staticmethod
    def request_head(flow):
        """The request's start line and headers for its first event, with why it cannot be replayed."""
        snapshot = headers(flow.request)
        if flow.request.path == "*" or flow.request.first_line_format == "authority":
            snapshot["replayUnsupported"] = "Asterisk and authority request targets cannot be replayed."
        return snapshot

    @staticmethod
    def request_body(flow):
        """The complete request body for its second event, with why it cannot be replayed."""
        snapshot = {"body": body(flow.request)}
        if flow.request.trailers:
            snapshot["replayUnsupported"] = "Request trailers are not supported for replay."
        return snapshot

    def requestheaders(self, flow):
        self.follow_body(flow, "request", flow.request)
        snapshot = self.request_head(flow)
        self.send("request", **self.request_fields(flow), **self.streamed(flow), request=snapshot)

    def request(self, flow):
        self.send("request", flowID=flow.id, **self.streamed(flow), request=self.request_body(flow))
        self.store_body(flow, "request", flow.request)

    def responseheaders(self, flow):
        self.responding[flow.id] = flow
        flow_state(flow).connection_timing = observe_connection_timing(flow)
        if self.silent(flow):
            return
        self.follow_body(flow, "response", flow.response)

    def response(self, flow):
        self.responding.pop(flow.id, None)
        self.end_stream_window(flow.id, flush=True)
        if self.silent(flow) or flow_state(flow).stream_terminated:
            return
        self.send_response(flow)
        self.store_body(flow, "response", flow.response)

    def send_response(self, flow, **fields):
        self.send("response", **self.response_fields(flow), **fields)

    def response_fields(self, flow):
        response = flow.response
        snapshot = {**headers(response), **trailers(response), "body": body(response)}
        if response.trailers:
            snapshot["replayUnsupported"] = "Response trailers are not supported for mocking."
        fields = dict(self.request_fields(flow), **self.stream_end_fields(flow), status=response.status_code,
                      mocked=flow_state(flow).mocked,
                      statusReason=safe_text(response.reason, 256),
                      ended=response.timestamp_end or response.timestamp_start, response=snapshot)
        if timing := response_timing(flow):
            fields["timing"] = timing
        return fields

    def tls_failed_client(self, data):
        self.tls_failure(data, "clientTLS")

    def tls_failed_server(self, data):
        self.tls_failure(data, "serverTLS")

    def remove_scratch(self):
        """Remove what the engine keeps for a parent that died without settling the session."""

    def done(self):
        if self.closed is not None:
            self.disconnected = True
            self.clear_stream_windows()
            self.close_spool()
            if self.probe is not None:
                self.probe.close()
            self.closed.set()
            self.remove_scratch()
            self.event_writer.finish()
            self.connection.close()
