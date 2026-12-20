"""Fixture-only Local Project ingress experiment for Mitten's pinned engine.

Append this fragment immediately before the bridge instantiation in a scratch
copy of mitten_events.py. MITTEN_FIXTURE_UPLOAD_LIMIT and
MITTEN_FIXTURE_UPLOAD_TRACE are explicit opt-ins to the experimental bridge.
"""

import weakref


class UploadSizeFixtureBridge(LocalProjectBridge):
    REQUEST_BODY_LIMIT = int(os.environ.get("MITTEN_FIXTURE_UPLOAD_LIMIT", "65536"))
    SLOT_LIMIT = 8
    BYTE_LIMIT = 8 * 1024 * 1024
    IDLE = 10.0
    ELAPSED = 30.0
    FORWARD = 10.0

    def __init__(self):
        super().__init__()
        self.claims = {}
        self.streams = weakref.WeakValueDictionary()
        self.reserved = 0
        self.meter = None
        self.trace = open(os.environ["MITTEN_FIXTURE_UPLOAD_TRACE"], "a", buffering=1)

    def record(self, phase, claim=None, **fields):
        record = {"phase": phase, "t": time.monotonic(), "slots": len(self.claims),
                  "reserved": self.reserved, **fields}
        if self.spool is not None:
            record["spool_queued"] = self.spool.queued
        if claim is not None:
            record.update(marker=claim.marker, bytes=claim.length, connection=claim.client.id)
        self.trace.write(json.dumps(record) + "\n")

    def install_tls_policy(self):
        from mitmproxy.proxy.layers.http import HttpStream, RequestEndOfMessage

        super().install_tls_policy()
        stock_size = HttpStream.check_body_size
        stock_protocol_error = HttpStream.handle_protocol_error
        stock_consume = HttpStream.state_consume_request_body

        def size(stream, request):
            if request:
                flow = stream.flow
                # The early size check runs before requestheaders. The only
                # project request collector is a validated fixed-length read.
                # Keep the stock response generator on both early and late calls.
                self.streams[flow.id] = stream
                claim = self.claims.get(flow.id)
                if claim is not None and stream.request_body_buf:
                    claim.activity = time.monotonic()
                return False
            return (yield from stock_size(stream, request))

        def protocol_error(stream, event):
            yield from stock_protocol_error(stream, event)
            if hasattr(stream, "flow"):
                claim = self.claims.get(stream.flow.id)
                if claim is not None and claim.forward_since is None:
                    self.handoff(stream, claim, "protocol-error")

        def consume(stream, event):
            yield from stock_consume(stream, event)
            if isinstance(event, RequestEndOfMessage):
                claim = self.claims.get(stream.flow.id)
                if claim is not None:
                    # The original generator has returned. Its GetHttpConnection,
                    # RequestData and RequestEndOfMessage commands either ran or
                    # failed, and its local content reference is no longer live.
                    self.handoff(stream, claim, "request-generator-returned")

        HttpStream.check_body_size = size
        HttpStream.handle_protocol_error = protocol_error
        HttpStream.state_consume_request_body = consume

    def requestheaders(self, flow):
        from types import SimpleNamespace

        admitted = self.check_headers(flow)
        if flow.error:
            return
        length = self.validated_length(flow)
        if length:
            now = time.monotonic()
            claim = SimpleNamespace(length=length, client=flow.client_conn,
                                    marker=flow.request.headers.get("x-request-marker", ""),
                                    handler=self.connection_handler(flow.client_conn),
                                    began=now, activity=now, forward_since=None, handed_off=False,
                                    writers=set(), detached=False, expired=False)
            # Convert a valid framed request to the same terminal refusal as
            # other local framing refusals before any body data is collected.
            if len(self.claims) >= self.SLOT_LIMIT or self.reserved + length > self.BYTE_LIMIT:
                self.reject_request(flow)
                self.record("saturated", claim)
                return
            self.reserved += length
            self.claims[flow.id] = claim
            self.record("reserve", claim, denied=admitted is None)
        if admitted is not None:
            flow.metadata["mitten_project_provisional"] = admitted

    def request(self, flow):
        claim = self.claims.get(flow.id)
        if claim is not None:
            claim.forward_since = time.monotonic()
            self.record("received", claim)
        super().request(flow)

    def server_connected(self, data):
        super().server_connected(data)
        if os.environ.get("MITTEN_FIXTURE_SMALL_SEND_BUFFER") != "1":
            return
        handler = self.connection_handler(data.client)
        transport = handler.transports.get(data.server) if handler else None
        if transport and transport.writer:
            transport.writer.get_extra_info("socket").setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 16384)

    def handoff(self, stream, claim, reason):
        stream.request_body_buf.clear()
        stream.flow.request.data.content = None
        claim.handed_off = True
        self.remember_writers(claim)
        self.record(reason, claim, writer_bytes=self.writer_bytes(claim))

    @staticmethod
    def remember_writers(claim):
        if claim.handler is None:
            return
        for conn, transport in claim.handler.transports.items():
            if conn != claim.client and transport.writer is not None:
                claim.writers.add(transport.writer)

    @staticmethod
    def writer_bytes(claim):
        return sum(writer.transport.get_write_buffer_size() for writer in claim.writers)

    def abort_transport(self, claim):
        if claim.handler is not None:
            for transport in claim.handler.transports.values():
                if transport.writer is not None:
                    transport.writer.transport.abort()
        self.close_client(claim.client.id)

    def client_disconnected(self, client):
        super().client_disconnected(client)
        for claim in self.claims.values():
            if claim.client == client:
                # The pinned handler still has to cancel and join the upstream
                # tasks after this hook. The next tick rechecks those writers.
                self.remember_writers(claim)
                claim.detached = True
                pending = self.writer_bytes(claim)
                self.record("client-disconnected", claim, writer_bytes=pending)
                if pending:
                    # Stock writer.close() can wait for the unread origin to
                    # drain. Discard the outstanding userspace writes when the
                    # client connection has already terminated.
                    for writer in claim.writers:
                        writer.transport.abort()

    def reap(self):
        if not self.is_accepting():
            return
        now = time.monotonic()
        for flow_id, claim in list(self.claims.items()):
            if claim.handed_off or claim.detached:
                self.remember_writers(claim)
                upstream_pending = self.writer_bytes(claim)
                transports_left = claim.handler and claim.handler.transports
                if not upstream_pending and not (claim.detached and transports_left):
                    stream = self.streams.get(flow_id)
                    if claim.handed_off or stream is None:
                        del self.claims[flow_id]
                        self.reserved -= claim.length
                        self.record("release", claim, detached=claim.detached)
                        continue
            if claim.expired or claim.detached:
                continue
            client_io = claim.handler.transports.get(claim.client) if claim.handler else None
            # A client read task can be suspended draining the upstream
            # writer. A TCP reset reaches the asyncio reader even while that
            # task cannot resume to dispatch ConnectionClosed.
            if client_io is not None and client_io.reader is not None and client_io.reader.exception() is not None:
                claim.expired = True
                self.record("client-reset", claim, writer_bytes=self.writer_bytes(claim))
                self.abort_transport(claim)
                continue
            if claim.forward_since is None:
                expired = now - claim.began >= self.ELAPSED or now - claim.activity >= self.IDLE
                reason = "receive"
            else:
                expired = now - claim.forward_since >= self.FORWARD
                reason = "forward"
            if expired:
                claim.expired = True
                self.record("timeout", claim, elapsed=now - claim.began, reason=reason)
                self.abort_transport(claim)
        self.meter = self.loop.call_later(0.020, self.reap)

    async def running(self):
        await super().running()
        if self.is_accepting():
            if self.spool is not None:
                if forced_free := os.environ.get("MITTEN_FIXTURE_FREE_BYTES"):
                    self.spool.free_space = lambda: int(forced_free)
                if forced_ceiling := os.environ.get("MITTEN_FIXTURE_CEILING_BYTES"):
                    self.spool.ceiling = int(forced_ceiling)
            self.meter = self.loop.call_later(0.020, self.reap)

    def done(self):
        if self.meter is not None:
            self.meter.cancel()
        self.record("stop")
        super().done()
        self.trace.close()
