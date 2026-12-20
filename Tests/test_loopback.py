"""Loopback fallback in the engine addon: which flows it applies to, and the fallback dial itself.

The dial tests use real loopback sockets on ports the kernel chooses. A self-connected socket is
made deterministically by binding its source to the free address it then connects to.
"""
import asyncio
from pathlib import Path
import socket
import sys
from types import ModuleType, SimpleNamespace
import unittest
from unittest.mock import patch


if __package__:
    from .bridge_test_support import load_bridge
else:
    with patch.object(sys, "path", [str(Path(__file__).resolve().parent), *sys.path]):
        from bridge_test_support import load_bridge

bridge, _ = load_bridge("mitten_events_loopback")


def listener(host, port=0, v6only=True):
    family = socket.AF_INET6 if ":" in host else socket.AF_INET
    sock = socket.socket(family, socket.SOCK_STREAM)
    try:
        if family == socket.AF_INET6:
            sock.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1 if v6only else 0)
        sock.bind((host, port))
        sock.listen(8)
    except BaseException:
        sock.close()
        raise
    return sock


def free_port():
    """A port that neither loopback family holds right now, from the kernel."""
    for _ in range(50):
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", 0))
            port = probe.getsockname()[1]
        try:
            with socket.socket(socket.AF_INET6) as other:
                other.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
                other.bind(("::1", port))
        except OSError:
            continue
        return port
    raise RuntimeError("No port free on both loopback families")


class Connection:
    """A stand-in connection, hashable by identity like mitmproxy's own."""

    def __init__(self, **fields):
        self.__dict__.update(fields)


def server(host, port, transport="tcp", via=None, sockname=None, error=None):
    return Connection(address=(host, port), transport_protocol=transport, via=via, sockname=sockname, error=error)


def client(mode="local", transport="tcp", intercepted=None):
    return Connection(id="client", transport_protocol=transport, proxy_mode=SimpleNamespace(type_name=mode),
                      sockname=intercepted)


def routes(via=None, known=True):
    """The engine's connection table, with the client's own server routed through via."""
    handler = SimpleNamespace(layer=SimpleNamespace(context=SimpleNamespace(server=SimpleNamespace(via=via))))
    bridge.ctx.master = SimpleNamespace(addons={"proxyserver": SimpleNamespace(connections={"client": handler} if known else {})})


def armed(modes=("local",)):
    """A LoopbackFallback that dials with the real asyncio, as if installed in the engine."""
    fallback = bridge.LoopbackFallback(modes)
    fallback.original = asyncio
    fallback.stand_in = bridge.DialingAsyncio(asyncio, fallback.dial)
    return fallback


def hook(fallback, host, port, downstream=None, **upstream):
    """Call server_connect as the engine does, for a connection the app made to host:port."""
    downstream = downstream or client(intercepted=(host, port, 0, 0) if ":" in host else (host, port))
    fallback.server_connect(SimpleNamespace(client=downstream, server=server(host, port, **upstream)))


class ScopeTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        routes()

    async def test_the_intercepted_loopback_endpoint_is_marked_for_this_task(self):
        for host, canonical in [("127.0.0.1", "127.0.0.1"), ("::1", "::1"), ("0:0:0:0:0:0:0:1", "::1")]:
            with self.subTest(host=host):
                fallback = armed()
                hook(fallback, host, 8080)
                task, requested, destination, installation = fallback.marker.get()
                self.assertIs(task, asyncio.current_task())
                self.assertIs(installation, fallback.stand_in)
                self.assertEqual((requested, destination), ((host, 8080), (canonical, 8080)))

    async def test_everything_else_is_left_alone(self):
        local = ("::1", 8080, 0, 0)
        cases = [
            (client("reverse", intercepted=local), server("::1", 8080)),
            (client("regular", intercepted=local), server("::1", 8080)),
            (client("upstream", intercepted=local), server("::1", 8080)),
            (client("local", "udp", intercepted=local), server("::1", 8080)),
            (client(intercepted=local), server("::1", 8080, transport="udp")),
            (client(intercepted=local), server("::1", 8080, via=("http", ("proxy", 3128)))),
            (client(intercepted=local), server("::1", 8080, sockname=("::1", 0))),
            (client(intercepted=local), server("::1", 8080, error="killed")),
            # An upstream proxy's own connection: its address is not the intercepted destination.
            (client(intercepted=("127.0.0.2", 9090)), server("::1", 8080)),
            (client(intercepted=("::1", 8081, 0, 0)), server("::1", 8080)),
            (client(intercepted=("127.0.0.1", 8080)), server("::1", 8080)),
            (client(intercepted=("::2", 8080, 0, 0)), server("::2", 8080)),
            (client(intercepted=None), server("::1", 8080)),
            (client(intercepted=("127.0.0.2", 8080)), server("127.0.0.2", 8080)),
            (client(intercepted=("::ffff:127.0.0.1", 8080)), server("::ffff:127.0.0.1", 8080)),
            (client(intercepted=("10.0.0.1", 8080)), server("10.0.0.1", 8080)),
            (client(intercepted=local), server("localhost", 8080)),
            (client(intercepted=local), server("::1%lo0", 8080)),
            (client(intercepted=local), server("::1", "8080")),
            (client(intercepted=("::1", 0)), server("::1", 0)),
            (client(intercepted=local), Connection(address=None, transport_protocol="tcp", via=None, sockname=None, error=None)),
        ]
        for downstream, upstream in cases:
            with self.subTest(mode=downstream.proxy_mode.type_name, address=upstream.address, intercepted=downstream.sockname):
                fallback = armed()
                before = upstream.address
                fallback.server_connect(SimpleNamespace(client=downstream, server=upstream))
                self.assertIsNone(fallback.marker.get())
                self.assertEqual(upstream.address, before)

    async def test_the_hook_never_changes_the_flow(self):
        fallback = armed()
        downstream = client(intercepted=("::1", 8080, 0, 0))
        upstream = server("::1", 8080)
        fallback.server_connect(SimpleNamespace(client=downstream, server=upstream))
        self.assertEqual(upstream.address, ("::1", 8080))
        self.assertIsNone(upstream.error)

    async def test_a_failing_hook_fails_open(self):
        fallback = armed()
        fallback.server_connect(SimpleNamespace(client=client(), server=SimpleNamespace()))
        self.assertIsNone(fallback.marker.get())

    async def test_a_connection_routed_through_a_proxy_or_unknown_to_the_engine_is_left_alone(self):
        for via, known in [(("http", ("::1", 8080)), True), (None, False)]:
            with self.subTest(via=via, known=known):
                routes(via, known)
                fallback = armed()
                hook(fallback, "::1", 8080)
                self.assertIsNone(fallback.marker.get())

    async def test_an_instance_that_did_not_install_never_marks(self):
        proxy = ModuleType("mitmproxy.proxy")
        connection_module = ModuleType("mitmproxy.proxy.server")
        connection_module.asyncio = asyncio
        proxy.server = connection_module
        with patch.dict(sys.modules, {"mitmproxy.proxy": proxy, "mitmproxy.proxy.server": connection_module}):
            installed, declined = bridge.LoopbackFallback(), bridge.LoopbackFallback(("reverse", "local"))
            self.assertTrue(installed.install())
            self.assertFalse(declined.install())
        try:
            hook(installed, "::1", 8080)
            pending = installed.marker.get()
            hook(declined, "::1", 8080)
            self.assertIsNone(declined.marker.get())
            self.assertIs(installed.marker.get(), pending)
            self.assertIsNone(declined.stand_in)
        finally:
            installed.done()

    async def test_a_stale_mark_is_cleared_by_the_next_hook_and_by_a_connect_error(self):
        fallback = armed()
        hook(fallback, "::1", 8080)
        hook(fallback, "10.0.0.1", 8080)
        self.assertIsNone(fallback.marker.get())
        hook(fallback, "::1", 8080)
        fallback.server_connect_error(SimpleNamespace(client=client(), server=server("::1", 8080)))
        self.assertIsNone(fallback.marker.get())


class InstallTests(unittest.TestCase):
    def connection_module(self, value):
        proxy = ModuleType("mitmproxy.proxy")
        connection_module = ModuleType("mitmproxy.proxy.server")
        connection_module.asyncio = value
        proxy.server = connection_module
        return proxy, connection_module

    def test_wraps_only_the_connection_modules_open_connection_and_restores_it(self):
        proxy, connection_module = self.connection_module(asyncio)
        with patch.dict(sys.modules, {"mitmproxy.proxy": proxy, "mitmproxy.proxy.server": connection_module}):
            fallback = bridge.LoopbackFallback()
            self.assertTrue(fallback.install())
        wrapped = connection_module.asyncio
        self.assertIsInstance(wrapped, bridge.DialingAsyncio)
        self.assertIs(wrapped.sleep, asyncio.sleep)
        self.assertIs(wrapped.CancelledError, asyncio.CancelledError)
        fallback.done()
        self.assertIs(connection_module.asyncio, asyncio)

    def setUp(self):
        routes()

    def test_unload_leaves_someone_elses_wrapper_in_place_and_still_forwards(self):
        proxy, connection_module = self.connection_module(asyncio)
        with patch.dict(sys.modules, {"mitmproxy.proxy": proxy, "mitmproxy.proxy.server": connection_module}):
            fallback = bridge.LoopbackFallback()
            self.assertTrue(fallback.install())
        ours = connection_module.asyncio
        # Another add-on wraps on top of ours and keeps calling through it.
        other = bridge.DialingAsyncio(ours, lambda *args, **kwargs: ours.open_connection(*args, **kwargs))
        connection_module.asyncio = other
        fallback.done()
        self.assertIs(connection_module.asyncio, other)

        async def later(*args, **kwargs):
            return "real open"

        async def dial_after_unload():
            # A mark left from before unload is not honoured, and nothing new is marked.
            hook(fallback, "::1", 8080)
            self.assertIsNone(fallback.marker.get())
            return await other.open_connection("::1", 8080)

        with patch.object(asyncio, "open_connection", later):
            self.assertEqual(asyncio.run(dial_after_unload()), "real open")

    def test_an_unexpected_engine_shape_installs_nothing(self):
        proxy, connection_module = self.connection_module(SimpleNamespace(open_connection=asyncio.open_connection))
        with patch.dict(sys.modules, {"mitmproxy.proxy": proxy, "mitmproxy.proxy.server": connection_module}):
            self.assertFalse(bridge.LoopbackFallback().install())
        self.assertNotIsInstance(connection_module.asyncio, bridge.DialingAsyncio)
        self.assertFalse(bridge.LoopbackFallback().install())  # no mitmproxy.proxy at all


class DialTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        routes()
        self.fallback = armed()
        self.opened = []

    async def dial(self, host, port, plan=True, **kwargs):
        if plan:
            hook(self.fallback, host, port)
        reader, writer = await self.fallback.dial(host, port, **kwargs)
        self.opened.append(writer)
        return writer

    async def asyncTearDown(self):
        for writer in self.opened:
            writer.close()

    def opener(self, function):
        """Route the fallback's dials through function, as another add-on's patch of asyncio would."""
        self.fallback.original = SimpleNamespace(open_connection=function)

    async def test_an_ipv4_only_origin_is_reached_from_ipv6(self):
        with listener("127.0.0.1") as origin:
            port = origin.getsockname()[1]
            writer = await self.dial("::1", port)
            self.assertEqual(writer.get_extra_info("peername")[:2], ("127.0.0.1", port))

    async def test_an_ipv6_only_origin_is_reached_from_ipv4(self):
        with listener("::1") as origin:
            port = origin.getsockname()[1]
            writer = await self.dial("127.0.0.1", port)
            self.assertEqual(writer.get_extra_info("peername")[:2], ("::1", port))

    async def test_the_chosen_family_is_kept_when_it_answers(self):
        for host in ("127.0.0.1", "::1"):
            with self.subTest(host=host), listener("127.0.0.1") as v4:
                port = v4.getsockname()[1]
                with listener("::1", port):
                    writer = await self.dial(host, port)
                    self.assertEqual(writer.get_extra_info("peername")[:2], (host, port))
        with listener("::", v6only=False) as dual:
            port = dual.getsockname()[1]
            writer = await self.dial("127.0.0.1", port)
            self.assertEqual(writer.get_extra_info("peername")[:2], ("127.0.0.1", port))

    async def test_nothing_listening_raises_the_original_refusal(self):
        port = free_port()
        for host in ("::1", "127.0.0.1"):
            with self.subTest(host=host):
                with self.assertRaises(ConnectionRefusedError) as raised:
                    await self.dial(host, port)
                self.assertIn(repr(host), str(raised.exception))

    async def test_another_error_on_the_other_family_still_reports_the_original_refusal(self):
        calls = []
        original = ConnectionRefusedError(61, "Connect call failed ('::1', 8080)")

        async def opener(host, port, **kwargs):
            calls.append(host)
            if host == "::1":
                raise original
            raise OSError(49, "Can't assign requested address")

        self.opener(opener)
        with self.assertRaises(ConnectionRefusedError) as raised:
            await self.dial("::1", 8080)
        self.assertIs(raised.exception, original)
        self.assertEqual(calls, ["::1", "127.0.0.1"])

    async def test_cancelling_the_second_attempt_cancels_the_dial(self):
        started = asyncio.Event()

        async def opener(host, port, **kwargs):
            if host == "::1":
                raise ConnectionRefusedError(61, "refused")
            started.set()
            await asyncio.Event().wait()

        self.opener(opener)

        async def marked_dial():
            hook(self.fallback, "::1", 8080)
            return await self.fallback.dial("::1", 8080)

        dialing = asyncio.ensure_future(marked_dial())
        await asyncio.wait_for(started.wait(), 2)
        dialing.cancel()
        with self.assertRaises(asyncio.CancelledError):
            await dialing

    async def test_a_mark_made_before_unload_is_not_used_after_it(self):
        calls = []

        async def refusing(host, port, **kwargs):
            calls.append(host)
            raise ConnectionRefusedError(61, "refused")

        self.opener(refusing)
        ours = self.fallback.stand_in
        # Another add-on wraps on top of ours and keeps calling through it.
        outer = bridge.DialingAsyncio(ours, lambda *args, **kwargs: ours.open_connection(*args, **kwargs))
        hook(self.fallback, "::1", 8080)
        self.assertIsNotNone(self.fallback.marker.get())

        async def unload():
            self.fallback.done()

        await asyncio.ensure_future(unload())
        with self.assertRaises(ConnectionRefusedError):
            await outer.open_connection("::1", 8080)
        self.assertEqual(calls, ["::1"])

    async def test_an_unrelated_socket_holding_the_address_does_not_stop_the_fallback(self):
        # An outbound connection whose source is ::1:port holds that address without listening.
        with listener("127.0.0.1") as origin, listener("::1") as other:
            port = origin.getsockname()[1]
            holder = socket.socket(socket.AF_INET6)
            try:
                holder.bind(("::1", port))
            except OSError:
                holder.close()
                self.skipTest("::1 port taken")
            with holder:
                holder.connect(("::1", other.getsockname()[1]))
                writer = await self.dial("::1", port)
                self.assertEqual(writer.get_extra_info("peername")[:2], ("127.0.0.1", port))

    async def self_connecting_open(self, host, port, **kwargs):
        """open_connection, except that ::1 connects from the very address it targets."""
        if host != "::1":
            return await asyncio.open_connection(host, port, **kwargs)
        sock = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
        sock.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
        sock.bind(("::1", port))
        sock.connect(("::1", port))
        self.assertEqual(sock.getsockname()[:2], sock.getpeername()[:2], "The test socket did not reach itself")
        self.self_sockets.append(sock)
        return await asyncio.open_connection(sock=sock)

    async def test_a_self_connect_on_the_other_family_is_treated_as_refused(self):
        self.self_sockets = []
        original = ConnectionRefusedError(61, "Connect call failed ('127.0.0.1', port)")

        async def opener(host, port, **kwargs):
            if host == "127.0.0.1":
                raise original
            return await self.self_connecting_open(host, port, **kwargs)

        self.opener(opener)
        port = free_port()
        with self.assertRaises(ConnectionRefusedError) as raised:
            await self.dial("127.0.0.1", port)
        self.assertIs(raised.exception, original)
        self.assertEqual(len(self.self_sockets), 1)
        await asyncio.sleep(0)
        self.assertEqual(self.self_sockets[0].fileno(), -1, "The self-connected socket was left open")

    async def test_a_self_connect_is_treated_as_refused(self):
        self.self_sockets = []
        self.opener(self.self_connecting_open)
        with listener("127.0.0.1") as origin:
            port = origin.getsockname()[1]
            writer = await self.dial("::1", port)
            self.assertEqual(writer.get_extra_info("peername")[:2], ("127.0.0.1", port))
        self.assertEqual(len(self.self_sockets), 1)
        await asyncio.sleep(0)
        self.assertEqual(self.self_sockets[0].fileno(), -1, "The self-connected socket was left open")

        self.self_sockets = []
        port = free_port()
        with self.assertRaises(ConnectionRefusedError) as raised:
            await self.dial("::1", port)
        self.assertIn("reached itself", str(raised.exception))
        await asyncio.sleep(0)
        self.assertEqual(self.self_sockets[0].fileno(), -1)

    async def test_without_a_mark_the_engine_dials_exactly_as_before(self):
        calls = []

        async def recording(*args, **kwargs):
            calls.append((args, kwargs))
            raise ConnectionRefusedError(61, "refused")

        self.opener(recording)
        port = free_port()
        for plan, kwargs in [(False, {}), (True, {"local_addr": ("::1", 0)})]:
            calls.clear()
            with self.subTest(plan=plan, **kwargs), self.assertRaises(ConnectionRefusedError):
                await self.dial("::1", port, plan=plan, **kwargs)
            self.assertEqual(calls, [(("::1", port), kwargs)])
        # A mark for another address is consumed without being used.
        calls.clear()
        hook(self.fallback, "::1", port + 1)
        with self.assertRaises(ConnectionRefusedError):
            await self.fallback.dial("::1", port)
        self.assertEqual(len(calls), 1)
        self.assertIsNone(self.fallback.marker.get())

    async def test_unmarked_dials_use_whatever_open_connection_is_current(self):
        async def later(*args, **kwargs):
            return "later open"

        with patch.object(asyncio, "open_connection", later):
            self.assertEqual(await self.fallback.dial("127.0.0.2", 8080), "later open")

    async def test_a_mark_is_used_for_one_dial_only(self):
        with listener("127.0.0.1") as origin:
            port = origin.getsockname()[1]
            await self.dial("::1", port)
            self.assertIsNone(self.fallback.marker.get())
            with self.assertRaises(ConnectionRefusedError):
                await self.dial("::1", port, plan=False)

    async def test_a_child_task_does_not_inherit_the_mark(self):
        with listener("127.0.0.1") as origin:
            port = origin.getsockname()[1]
            hook(self.fallback, "::1", port)
            # A task created now copies the context, mark included, but is not the dialing task.
            child = asyncio.ensure_future(self.fallback.dial("::1", port))
            with self.assertRaises(ConnectionRefusedError):
                await child
            # The dialing task still has its mark.
            writer = await self.fallback.dial("::1", port)
            self.opened.append(writer[1])
            self.assertEqual(writer[1].get_extra_info("peername")[:2], ("127.0.0.1", port))

    async def test_other_failures_do_not_fall_back(self):
        calls = []

        async def unreachable(host, port, **kwargs):
            calls.append(host)
            raise OSError(65, "No route to host")

        self.opener(unreachable)
        with self.assertRaises(OSError) as raised:
            await self.dial("::1", 8080)
        self.assertNotIsInstance(raised.exception, ConnectionRefusedError)
        self.assertEqual(calls, ["::1"])


if __name__ == "__main__":
    unittest.main()
