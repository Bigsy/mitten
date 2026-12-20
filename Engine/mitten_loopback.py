"""Loopback fallback: connect a captured loopback flow the way the app would have without capture."""
import asyncio
import contextvars
import errno

from mitten_common import LOOPBACK_PAIRS, loopback_address, mode_name, patch_once, proxy_handler


def loopback_destination(server):
    """The captured loopback address and port of a direct TCP server connection, or None."""
    if (server.transport_protocol != "tcp" or server.via is not None or server.sockname is not None
            or server.error):
        return None
    return loopback_address(server.address)


def self_connected(local, remote):
    """Whether a TCP socket's local address is its remote address, so it only reaches itself."""
    return bool(local and remote) and tuple(local[:2]) == tuple(remote[:2])


class DialingAsyncio:
    """The asyncio module as mitmproxy's connection handler sees it, with open_connection wrapped."""

    def __init__(self, real, dial):
        self._real = real
        self._dial = dial

    def __getattr__(self, name):
        return getattr(self._real, name)

    def open_connection(self, *args, **kwargs):
        return self._dial(*args, **kwargs)


class UpstreamReader:
    """Preserve a socket read error before the pinned connection handler turns it into EOF."""

    def __init__(self, reader, failed):
        self.reader = reader
        self.failed = failed

    async def read(self, count):
        try:
            return await self.reader.read(count)
        except OSError as error:
            self.failed(error)
            raise


class LoopbackFallback:
    """Connect a captured loopback flow the way the app would have without capture.

    Local capture accepts the app's connection to 127.0.0.1 or ::1 before the engine tries the
    origin, so an app that opened localhost never sees [::1] refused and never tries 127.0.0.1
    itself. For the intercepted destination of those flows only, the engine's own connect tries
    the address the app chose and, if that is refused or reaches itself, the same port on the
    other loopback family. The flow keeps the address the app chose, so connection reuse, TLS
    identity, request URLs and Map Local routes are unchanged. Anything unexpected leaves the
    engine connecting exactly as before.
    """

    def __init__(self, modes=("local",), bridge=None):
        self.modes = modes
        self.bridge = bridge
        self.original = None
        self.stand_in = None
        self.restore = None
        # This instance's mark for the dial that follows server_connect in the same task.
        self.marker = contextvars.ContextVar(f"mitten_loopback_dial_{id(self)}", default=None)
        # And its deadline mark, for every dial of a routed connection's own destination.
        self.deadline = contextvars.ContextVar(f"mitten_dial_deadline_{id(self)}", default=None)
        self.transport_errors = contextvars.ContextVar(f"mitten_dial_transport_{id(self)}", default=None)

    def load(self, _loader):
        self.install()

    def install(self):
        try:
            from mitmproxy.proxy import server as connection_module
        except ImportError:
            return False
        real = getattr(connection_module, "asyncio", None)
        if real is not asyncio or not callable(getattr(real, "open_connection", None)):
            return False
        self.original = real
        self.stand_in = DialingAsyncio(real, self.dial)
        self.restore = patch_once(connection_module, "asyncio", self.stand_in)
        return True

    def done(self):
        # Restore only our own stand-in, so a later wrapper by someone else stays in place. That
        # wrapper may still call through our stand-in, so keep forwarding to the real module, but
        # mark nothing more.
        if self.restore is not None:
            self.restore()
        self.restore = self.stand_in = None

    @staticmethod
    def proxied(client):
        """Whether this client's connection is routed through an upstream proxy, or that is unknown.

        A flow sent through a proxy keeps its destination on the connection's own server and dials
        a separate server for the proxy, which can have the destination's address. Leave every dial
        of such a connection alone.
        """
        handler = proxy_handler(client.id)
        return handler is None or handler.layer.context.server.via is not None

    def server_connect(self, data):
        # Runs in the task that dials straight after this hook. Fail open on any error.
        try:
            self.marker.set(None)
            self.transport_errors.set(None)
            if self.stand_in is None:
                return
            client, server = data.client, data.server
            if (client.transport_protocol != "tcp"
                    or mode_name(client) not in self.modes):
                return
            self.deadline.set(None)
            if self.proxied(client) or server.transport_protocol != "tcp" or server.via is not None or not server.address:
                return
            # Every dial of a routed connection's own destination has a deadline (capture everything).
            self.deadline.set((asyncio.current_task(), tuple(server.address[:2]), self.stand_in))
            if self.bridge is not None:
                self.transport_errors.set((client, server))
            destination = loopback_destination(server)
            # Only the endpoint the app connected to (the destination the redirector intercepted), never
            # another dial such as an upstream proxy.
            if destination is None or destination != loopback_address(client.sockname):
                return
            self.marker.set((asyncio.current_task(), tuple(server.address[:2]), destination, self.stand_in))
        except Exception:
            pass

    def server_connect_error(self, _data):
        try:
            self.marker.set(None)
            self.deadline.set(None)
            self.transport_errors.set(None)
        except Exception:
            pass

    async def dial(self, *args, **kwargs):
        plan, deadline = self.marker.get(), self.deadline.get()
        transport = self.transport_errors.get()
        if transport is not None:
            self.transport_errors.set(None)
        if plan is not None:
            self.marker.set(None)
        if deadline is not None:
            self.deadline.set(None)
        requested = tuple(args[:2])
        unusual = len(args) != 2 or set(kwargs) - {"local_addr"}
        plain = unusual or kwargs.get("local_addr") is not None
        # Use only a mark from this task, made by the installation that is still active.
        if (plan is None or plan[0] is not asyncio.current_task() or plan[1] != requested
                or plan[3] is None or plan[3] is not self.stand_in or plain):
            plan = None
        if deadline is not None and (deadline[0] is not asyncio.current_task() or deadline[1] != requested
                                     or deadline[2] is not self.stand_in or unusual):
            deadline = None
        if plan is None and deadline is None:
            return await self.original.open_connection(*args, **kwargs)
        try:
            if plan is None:
                # A bound dial keeps its source address and gets the deadline, without the other family.
                reader, writer = await asyncio.wait_for(self.original.open_connection(*args, **kwargs), DIAL_LIMIT)
            else:
                reader, writer = await asyncio.wait_for(self.fallback(requested, plan[2]), DIAL_LIMIT)
        except asyncio.TimeoutError:
            # The extension hears timedOut; the app's connect fails as an unanswered one would.
            raise TimeoutError(errno.ETIMEDOUT, f"Connection to {requested[0]} port {requested[1]} timed out") from None
        if transport is not None:
            reader = UpstreamReader(reader, lambda error: self.bridge.upstream_failed(*transport, error))
        return reader, writer

    async def fallback(self, requested, destination):
        host, port = requested
        if destination is None:
            return await self.original.open_connection(host, port)
        canonical = destination[0]
        try:
            return await self.attempt(host, port)
        except ConnectionRefusedError as refused:
            first = refused
        try:
            return await self.attempt(LOOPBACK_PAIRS[canonical], port)
        except OSError:
            # The app chose the first address; report its refusal, not the other family's error.
            raise first from None

    async def attempt(self, host, port):
        reader, writer = await self.original.open_connection(host, port)
        if self_connected(writer.get_extra_info("sockname"), writer.get_extra_info("peername")):
            # A port nothing listens on, handed to this socket by the sequential ephemeral
            # allocator: the connect reached itself. Close it before anyone writes to it.
            writer.transport.abort()
            raise ConnectionRefusedError(errno.ECONNREFUSED, f"Connection to {host} port {port} reached itself")
        return reader, writer


# The engine's own deadline for an upstream dial, after which the extension hears timedOut.
DIAL_LIMIT = 10.0
