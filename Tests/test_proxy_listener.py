"""The listener's admission and policy boundary, without opening an upstream socket."""
import asyncio
import errno
import json
from pathlib import Path
import socket
import stat
import sys
import tempfile
from types import ModuleType, SimpleNamespace
import unittest
from unittest.mock import patch

if __package__:
    from .bridge_test_support import load_bridge, record_sends
else:
    with patch.object(sys, "path", [str(Path(__file__).resolve().parent), *sys.path]):
        from bridge_test_support import load_bridge, record_sends

bridge, module = load_bridge("mitten_events_listener")


def policy(revision=1, domains=()):
    return bridge.Policy.parse({"revision": revision, "apps": [], "httpsApps": [],
                                "httpsDomains": list(domains), "system": False, "paused": False})


class Headers:
    def __init__(self, **values):
        self.values = {name.replace("_", "-"): [value] for name, value in values.items()}

    def get_all(self, name):
        return self.values.get(name, [])

    def pop(self, name, default=None):
        return self.values.pop(name, default)


class ListenerTests(unittest.TestCase):
    def setUp(self):
        self.addon = bridge.AllAppsBridge()
        self.addon.listener_port = 9191
        self.addon.listener_specs.add("regular@127.0.0.1:9191")
        self.addon.listener_credentials = self.addon.listener_credential("a" * 64)
        self.addon.policy = policy(domains=("approved.test",))
        self.addon.acknowledged_routing = self.addon.policy.routing_part()
        self.client = SimpleNamespace(id="client", transport_protocol="tcp", proxy_mode=SimpleNamespace(
            full_spec="regular@127.0.0.1:9191", type_name="regular"), peername=("127.0.0.1", 40000))
        self.addon.connection_info(self.client, None)
        self.sent = record_sends(self.addon)
        self.response = patch.object(module.http, "Response", SimpleNamespace(
            make=lambda status, body, headers: (status, headers)), create=True)
        self.response.start()
        self.addCleanup(self.response.stop)

    def flow(self, *, host="approved.test", port=443, connect=True, credential=True, header=None):
        auth = "Basic " + self.addon.listener_credential("a" * 64).decode("ascii") if credential else None
        headers = Headers(host=header or f"{host}:{port}", **({"proxy_authorization": auth} if credential else {}))
        request = SimpleNamespace(host=host, port=port, headers=headers, is_http2=False,
                                  data=SimpleNamespace(authority=b""),
                                  mitten_target=(b"", f"{host}:{port}".encode(), b"") if connect else
                                                (b"http", f"{host}:{port}".encode(), b"/marker"))
        return SimpleNamespace(client_conn=self.client, request=request, metadata={}, response=None)

    def test_missing_and_wrong_credentials_refuse_before_destination_is_set(self):
        for connect in (True, False):
            for credential in (False, True):
                with self.subTest(connect=connect, credential=credential):
                    self.addon.listener_clients["client"]["target"] = None
                    flow = self.flow(connect=connect, credential=credential)
                    if credential:
                        flow.request.headers.values["proxy-authorization"] = ["Basic wrong"]
                    self.assertFalse(self.addon.listener_admit(flow, connect=connect))
                    self.assertEqual(flow.response[0], 407)
                    self.assertNotIn("proxy-authorization", flow.request.headers.values)
                    self.assertIsNone(self.addon.listener_clients["client"]["target"])

    def test_open_listener_admits_http_and_connect_and_strips_any_proxy_authorization(self):
        self.addon.listener_credentials = self.addon.listener_auth({"authentication": "none"})
        for connect in (False, True):
            for supplied in (0, 1, 2):
                with self.subTest(connect=connect, supplied=supplied):
                    self.addon.listener_clients["client"].update(target=None, tunnel=None, key=None)
                    flow = self.flow(connect=connect, credential=bool(supplied))
                    if supplied == 2:
                        flow.request.headers.values["proxy-authorization"] *= 2
                    self.assertTrue(self.addon.listener_admit(flow, connect=connect))
                    self.assertNotIn("proxy-authorization", flow.request.headers.values)

    def test_open_listener_keeps_self_target_and_tls_consent_checks(self):
        self.addon.listener_credentials = self.addon.listener_auth({"authentication": "none"})
        self.assertTrue(self.addon.listener_admit(self.flow(), connect=True))
        self.addon.client_info("client").sni = "approved.test"
        self.assertIsNotNone(self.addon.consent(self.client, "approved.test"))
        self.assertIsNone(self.addon.consent(self.client, "other.test"))
        self.addon.listener_clients["client"].update(target=None, tunnel=None, key=None)
        loop = self.flow(host="127.0.0.1", port=9191, credential=False)
        self.assertFalse(self.addon.listener_admit(loop, connect=True))
        self.assertEqual(loop.response[0], 403)

    def test_open_listener_strips_proxy_authorization_inside_tunnel(self):
        self.addon.listener_credentials = self.addon.listener_auth({"authentication": "none"})
        self.assertTrue(self.addon.listener_admit(self.flow(credential=False), connect=True))
        flow = self.flow(connect=False, credential=True)
        flow.request.mitten_target = (b"", b"", b"/inside")
        self.assertTrue(self.addon.listener_admit(flow))
        self.assertNotIn("proxy-authorization", flow.request.headers.values)

    def test_inactive_listener_does_not_use_open_mode(self):
        self.addon.listener_credentials = None
        flow = self.flow(credential=False)
        self.assertFalse(self.addon.listener_admit(flow, connect=True))
        self.assertEqual(flow.response[0], 407)

    def test_private_listener_config_requires_exact_open_or_password_shape(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "listener.json"
            for value, expected in (({"port": 9191, "authentication": "none"}, True),
                                    ({"port": 9191, "password": "a" * 64}, True),
                                    ({"port": 9191}, False),
                                    ({"port": 9191, "authentication": "basic"}, False),
                                    ({"port": 9191, "authentication": None}, False),
                                    ({"port": 9191, "authentication": "none", "password": "a" * 64}, False),
                                    ({"port": 9191, "password": "A" * 64}, False),
                                    ({"port": True, "authentication": "none"}, False)):
                with self.subTest(value=value):
                    path.write_text(json.dumps(value))
                    path.chmod(stat.S_IRUSR | stat.S_IWUSR)
                    self.assertEqual(self.addon.read_listener_config(path) == value, expected)
            path.write_text(json.dumps({"port": 9191, "authentication": "none"}))
            path.chmod(0o644)
            self.assertIsNone(self.addon.read_listener_config(path))

    def test_mismatched_host_and_self_loop_refuse(self):
        for host, port, header in (("approved.test", 443, "other.test:443"),
                                   ("localhost", 9191, None), ("127.1", 9191, None)):
            with self.subTest(host=host):
                flow = self.flow(host=host, port=port, header=header)
                self.assertFalse(self.addon.listener_admit(flow, connect=True))
                self.assertEqual(flow.response[0], 403)

    def test_approved_and_opaque_connects_share_admission_but_only_exact_domain_inspects(self):
        for host, approved in (("approved.test", True), ("opaque.test", False)):
            with self.subTest(host=host):
                self.addon.listener_clients["client"].update(target=None, tunnel=None, key=None)
                flow = self.flow(host=host)
                self.assertTrue(self.addon.listener_admit(flow, connect=True))
                self.assertNotIn("proxy-authorization", flow.request.headers.values)
                self.addon.client_info("client").sni = host
                self.assertEqual(self.addon.consent(self.client, host) is not None, approved)
                self.assertIsNone(self.addon.consent(self.client, "other.test"))
                dial = SimpleNamespace(client=self.client, server=SimpleNamespace(
                    address=(host, 443), via=None, error=None))
                asyncio.run(self.addon.server_connect(dial))
                self.assertIsNone(dial.server.error)
                dial.server.address = ("other.test", 443)
                asyncio.run(self.addon.server_connect(dial))
                self.assertIsNotNone(dial.server.error)

    def test_approved_connect_without_matching_sni_stays_opaque(self):
        self.assertTrue(self.addon.listener_admit(self.flow(), connect=True))
        info = self.addon.client_info("client")
        info.sni = None
        self.assertIsNone(self.addon.consent(self.client, "approved.test"))
        info.sni = "other.test"
        self.assertIsNone(self.addon.consent(self.client, "approved.test"))
        info.sni = "approved.test"
        self.assertIsNotNone(self.addon.consent(self.client, "approved.test"))

    def test_policy_revocation_closes_inspected_connection(self):
        flow = self.flow()
        self.assertTrue(self.addon.listener_admit(flow, connect=True))
        self.addon.client_info("client").sni = "approved.test"
        basis = self.addon.consent(self.client, "approved.test")
        self.addon.intercepted[self.client.id] = basis
        closed = []
        self.addon.close_client = lambda ident: closed.append(ident)
        self.addon.commit_policy(policy(2))
        self.assertEqual(closed, [self.client.id])

    def test_http2_inside_approved_tunnel_uses_authority_without_http1_target(self):
        self.assertTrue(self.addon.listener_admit(self.flow(), connect=True))
        flow = self.flow(connect=False, credential=False)
        del flow.request.mitten_target
        flow.request.is_http2 = True
        flow.request.data.authority = b"approved.test:443"
        flow.request.data.path = b"/h2"
        flow.request.headers.pop("host")
        self.assertTrue(self.addon.listener_admit(flow))
        flow.request.data.authority = b"other.test:443"
        self.assertFalse(self.addon.listener_admit(flow))
        self.assertEqual(flow.response[0], 403)

    def test_stopping_listener_refuses_existing_tunnel_even_before_client_close(self):
        self.assertTrue(self.addon.listener_admit(self.flow(), connect=True))
        self.addon.listener_port = None
        self.addon.listener_credentials = None
        self.assertIsNone(self.addon.consent(self.client, "approved.test"))
        flow = self.flow(connect=False, credential=False)
        self.assertFalse(self.addon.listener_admit(flow))
        self.assertEqual(flow.response[0], 403)
        dial = SimpleNamespace(client=self.client, server=SimpleNamespace(
            address=("approved.test", 443), via=None, error=None))
        asyncio.run(self.addon.server_connect(dial))
        self.assertIsNotNone(dial.server.error)

    def test_dns_alias_to_listener_is_refused_before_dial(self):
        alias = "loopback-alias.test"
        flow = self.flow(host=alias, port=9191)
        self.assertTrue(self.addon.listener_admit(flow, connect=True))

        async def resolve(host, port, **_options):
            self.assertEqual((host, port), (alias, 9191))
            return [(None, None, None, None, ("127.0.0.1", port))]

        self.addon.loop = SimpleNamespace(getaddrinfo=resolve)
        dial = SimpleNamespace(client=self.client, server=SimpleNamespace(
            address=(alias, 9191), via=None, tls=False, sni=None, error=None))
        asyncio.run(self.addon.server_connect(dial))
        self.assertEqual(dial.server.error, "Proxy listener destination refused")
        self.assertEqual(dial.server.address, (alias, 9191))

        async def remote(_host, port, **_options):
            return [(None, None, None, None, ("203.0.113.5", port))]

        self.addon.loop.getaddrinfo = remote
        dial.server.error = None
        dial.server.tls = True
        asyncio.run(self.addon.server_connect(dial))
        self.assertIsNone(dial.server.error)
        self.assertEqual(dial.server.address, ("203.0.113.5", 9191))
        self.assertEqual(dial.server.sni, alias)

    def test_stop_or_rotation_during_resolution_cancels_the_dial(self):
        alias = "remote-alias.test"
        for action in ("stop", "rotate"):
            with self.subTest(action=action):
                self.addon.listener_port = 9191
                self.addon.listener_generation = 0
                self.addon.listener_clients["client"].update(target=None, tunnel=None, key=None)
                self.assertTrue(self.addon.listener_admit(self.flow(host=alias, port=9191), connect=True))

                async def check():
                    started, resume = asyncio.Event(), asyncio.Event()

                    async def resolve(_host, port, **_options):
                        started.set()
                        await resume.wait()
                        return [(None, None, None, None, ("203.0.113.5", port))]

                    self.addon.loop = SimpleNamespace(getaddrinfo=resolve)
                    dial = SimpleNamespace(client=self.client, server=SimpleNamespace(
                        address=(alias, 9191), via=None, tls=False, sni=None, error=None))
                    pending = asyncio.create_task(self.addon.server_connect(dial))
                    await started.wait()
                    self.addon.listener_generation += 1
                    if action == "stop":
                        self.addon.listener_port = None
                    else:
                        self.addon.listener_credentials = self.addon.listener_credential("c" * 64)
                    resume.set()
                    await pending
                    self.assertEqual(dial.server.error, "Proxy listener destination refused")
                    self.assertEqual(dial.server.address, (alias, 9191))

                asyncio.run(check())

    def test_old_client_cannot_dial_if_rotation_precedes_hook(self):
        flow = self.flow(connect=True)
        self.assertTrue(self.addon.listener_admit(flow, connect=True))
        self.addon.close_client = lambda ident: None  # Model asynchronous socket closure.
        self.assertFalse(self.addon.set_listener({"v": 1, "id": "rotate", "type": "setListener",
                                                  "port": 9191, "password": "b" * 64}))
        dial = SimpleNamespace(client=self.client, server=SimpleNamespace(
            address=("approved.test", 443), via=None, error=None))
        asyncio.run(self.addon.server_connect(dial))
        self.assertEqual(dial.server.error, "Proxy listener destination refused")
        self.addon.client_info("client").sni = "approved.test"
        self.assertIsNone(self.addon.consent(self.client, "approved.test"))
        self.assertFalse(self.addon.listener_admit(self.flow(credential=False), connect=True))

    def test_control_contract_rejects_port_change_and_invalid_password(self):
        for port, password, error in ((9192, "b" * 64, "invalidCommand"),
                                      (9191, "bad", "invalidCommand"),
                                      (1023, "b" * 64, "invalidCommand")):
            with self.subTest(port=port):
                with self.assertRaises(bridge.CommandError) as caught:
                    self.addon.set_listener({"v": 1, "id": "1", "type": "setListener",
                                             "port": port, "password": password})
                self.assertEqual(str(caught.exception), error)

    def test_control_contract_requires_exact_open_or_password_shape(self):
        base = {"v": 1, "id": "open", "type": "setListener", "port": 9191}
        self.addon.close_client = lambda _ident: None
        for fields in ({}, {"authentication": "basic"}, {"authentication": None},
                       {"password": "b" * 64, "authentication": "none"}, {"password": "B" * 64}):
            with self.subTest(fields=fields), self.assertRaises(bridge.CommandError) as caught:
                self.addon.set_listener(dict(base, **fields))
            self.assertEqual(str(caught.exception), "invalidCommand")
        self.assertFalse(self.addon.set_listener(dict(base, authentication="none")))
        self.assertIs(self.addon.listener_credentials, self.addon.listener_auth({"authentication": "none"}))
        self.assertFalse(self.addon.set_listener(dict(base, password="b" * 64)))
        self.assertEqual(self.addon.listener_credentials, self.addon.listener_credential("b" * 64))
        with self.assertRaises(bridge.CommandError):
            self.addon.set_listener(dict(base, port=None, authentication="none"))

    def test_completed_enable_task_does_not_keep_listener_busy(self):
        self.addon.listener_task = SimpleNamespace(done=lambda: True)
        self.addon.close_client = lambda ident: None
        self.assertFalse(self.addon.set_listener({"v": 1, "id": "again", "type": "setListener",
                                                  "port": 9191, "password": "b" * 64}))
        self.assertEqual(self.addon.listener_credentials, self.addon.listener_credential("b" * 64))


class ControlTests(unittest.IsolatedAsyncioTestCase):
    async def test_port_probe_reports_only_address_in_use_as_conflict(self):
        modes = ModuleType("mitmproxy.proxy")
        modes.mode_specs = SimpleNamespace(ProxyMode=SimpleNamespace(parse=lambda spec: SimpleNamespace(full_spec=spec)))
        proxy = SimpleNamespace(servers=SimpleNamespace())
        master = SimpleNamespace(addons={"proxyserver": proxy})
        for code, expected in ((errno.EADDRINUSE, "addressInUse"),
                               (errno.EACCES, "listenerUnavailable"),
                               (errno.EADDRNOTAVAIL, "listenerUnavailable")):
            with self.subTest(code=code):
                addon = bridge.AllAppsBridge()
                addon.mode = "local"
                sent = record_sends(addon)

                class Socket:
                    def __enter__(self):
                        return self

                    def __exit__(self, *_args):
                        return False

                    def bind(self, _address):
                        raise OSError(code, "probe failed")

                with patch.dict(sys.modules, {"mitmproxy.proxy": modes}), \
                        patch.object(module.ctx, "master", master, create=True), \
                        patch.object(socket, "socket", return_value=Socket()):
                    await addon.change_listener("probe", 9191, b"candidate")
                self.assertEqual(sent[-1][1]["error"], expected)
                self.assertIsNone(addon.listener_port)
                self.assertIsNone(addon.listener_credentials)

    async def test_failed_changes_restore_options_servers_and_listener_clients(self):
        base = "local"
        listener = "regular@127.0.0.1:9191"
        modes = ModuleType("mitmproxy.proxy")
        modes.mode_specs = SimpleNamespace(ProxyMode=SimpleNamespace(parse=lambda spec: SimpleNamespace(full_spec=spec)))
        for prior_port, fault, open_mode in ((None, "options", False), (None, "servers", False),
                                             (None, "bind", False), (9191, "options", False),
                                             (9191, "servers", False), (9191, "servers", True)):
            with self.subTest(prior_port=prior_port, fault=fault, open_mode=open_mode):
                addon = bridge.AllAppsBridge()
                addon.mode = base
                addon.listener_port = prior_port
                prior_credentials = (addon.listener_auth({"authentication": "none"}) if open_mode else
                                     b"prior" if prior_port else None)
                addon.listener_credentials = prior_credentials
                addon.listener_port_available = lambda port: True
                addon.listener_clients["old"] = {}
                closed = []
                addon.close_client = lambda ident: closed.append(ident)
                sent = record_sends(addon)
                prior_modes = [base] + ([listener] if prior_port else [])
                options = SimpleNamespace(mode=prior_modes.copy())
                calls = 0

                def update_options(**fields):
                    nonlocal calls
                    calls += 1
                    options.mode = fields["mode"]
                    if fault == "options" and calls == 1:
                        raise RuntimeError("options failed after mutation")

                options.update = update_options

                class Servers:
                    def __init__(self):
                        self.instances = [SimpleNamespace(mode=SimpleNamespace(full_spec=spec), is_running=True)
                                          for spec in prior_modes]
                        self.calls = 0

                    def __iter__(self):
                        return iter(self.instances)

                    async def update(self, requested):
                        self.calls += 1
                        self.instances = [SimpleNamespace(mode=mode, is_running=True) for mode in requested]
                        if fault == "servers" and self.calls == 1:
                            raise RuntimeError("servers failed after mutation")
                        if fault == "bind" and self.calls == 1:
                            raise OSError(errno.EADDRINUSE, "listener port in use")
                        return True

                servers = Servers()
                stopped = []
                master = SimpleNamespace(addons={"proxyserver": SimpleNamespace(servers=servers)},
                                         shutdown=lambda: stopped.append(True))
                with patch.dict(sys.modules, {"mitmproxy.proxy": modes}), \
                        patch.object(module.ctx, "master", master, create=True), \
                        patch.object(module.ctx, "options", options, create=True):
                    await addon.change_listener("failed", None if prior_port else 9191,
                                                None if prior_port else b"candidate")
                self.assertEqual(options.mode, prior_modes)
                self.assertEqual([server.mode.full_spec for server in servers], prior_modes)
                self.assertEqual(addon.listener_port, prior_port)
                self.assertIs(addon.listener_credentials, prior_credentials)
                self.assertEqual(closed, ["old"])
                self.assertEqual(sent[-1][1]["error"], "addressInUse" if fault == "bind" else "listenerUnavailable")
                self.assertEqual(stopped, [])

    async def test_listener_stays_fenced_while_failed_server_update_is_pending(self):
        addon = bridge.AllAppsBridge()
        addon.mode = "local"
        addon.listener_port_available = lambda port: True
        closed = []
        addon.close_client = lambda ident: closed.append(ident)
        sent = record_sends(addon)
        options = SimpleNamespace(mode=["local"])
        options.update = lambda **fields: setattr(options, "mode", fields["mode"])
        modes = ModuleType("mitmproxy.proxy")
        modes.mode_specs = SimpleNamespace(ProxyMode=SimpleNamespace(parse=lambda spec: SimpleNamespace(full_spec=spec)))
        bound, resume = asyncio.Event(), asyncio.Event()

        class Servers:
            def __init__(self):
                self.instances = [SimpleNamespace(mode=SimpleNamespace(full_spec="local"), is_running=True)]
                self.calls = 0

            def __iter__(self):
                return iter(self.instances)

            async def update(self, requested):
                self.calls += 1
                self.instances = [SimpleNamespace(mode=mode, is_running=True) for mode in requested]
                if self.calls == 1:
                    bound.set()
                    await resume.wait()
                    return False
                return True

        servers = Servers()
        client = SimpleNamespace(id="new", proxy_mode=SimpleNamespace(full_spec="regular@127.0.0.1:9191"))
        master = SimpleNamespace(addons={"proxyserver": SimpleNamespace(servers=servers)})
        response = patch.object(module.http, "Response", SimpleNamespace(
            make=lambda status, body, headers: (status, headers)), create=True)
        with patch.dict(sys.modules, {"mitmproxy.proxy": modes}), \
                patch.object(module.ctx, "master", master, create=True), \
                patch.object(module.ctx, "options", options, create=True), response:
            pending = asyncio.create_task(addon.change_listener("failed", 9191, b"candidate"))
            await bound.wait()
            addon.listener_clients["new"] = {"generation": addon.listener_generation}
            flow = SimpleNamespace(client_conn=client, request=SimpleNamespace(), metadata={}, response=None)
            self.assertFalse(addon.listener_admit(flow, connect=True))
            self.assertEqual(flow.response[0], 403)
            self.assertEqual((addon.listener_port, addon.listener_credentials), (None, None))
            resume.set()
            await pending
        self.assertEqual(options.mode, ["local"])
        self.assertEqual(servers.calls, 2)
        self.assertEqual(closed, ["new"])
        self.assertEqual(sent[-1][1]["error"], "listenerUnavailable")

    async def test_failed_restoration_stops_capture_without_answer(self):
        base = "local"
        listener = "regular@127.0.0.1:9191"
        modes = ModuleType("mitmproxy.proxy")
        modes.mode_specs = SimpleNamespace(ProxyMode=SimpleNamespace(parse=lambda spec: SimpleNamespace(full_spec=spec)))
        for prior_port, rollback_fault in ((None, "false"), (9191, "false"),
                                           (None, "server_exception"), (9191, "server_exception"),
                                           (None, "options_exception"), (9191, "options_exception")):
            with self.subTest(prior_port=prior_port, rollback_fault=rollback_fault):
                addon = bridge.AllAppsBridge()
                addon.mode = base
                addon.listener_port = prior_port
                addon.listener_credentials = b"prior" if prior_port else None
                addon.listener_port_available = lambda port: True
                addon.listener_clients["old"] = {}
                closed = []
                addon.close_client = lambda ident: closed.append(ident)
                sent = record_sends(addon)
                prior_modes = [base] + ([listener] if prior_port else [])
                options = SimpleNamespace(mode=prior_modes.copy())
                option_calls = 0

                def update_options(**fields):
                    nonlocal option_calls
                    option_calls += 1
                    options.mode = fields["mode"]
                    if option_calls == 2 and rollback_fault == "options_exception":
                        raise RuntimeError("restoration failed after options mutation")

                options.update = update_options

                class Servers:
                    def __init__(self):
                        self.instances = [SimpleNamespace(mode=SimpleNamespace(full_spec=spec), is_running=True)
                                          for spec in prior_modes]
                        self.calls = 0

                    def __iter__(self):
                        return iter(self.instances)

                    async def update(self, requested):
                        self.calls += 1
                        self.instances = [SimpleNamespace(mode=mode, is_running=True) for mode in requested]
                        if self.calls == 2 and rollback_fault == "server_exception":
                            raise RuntimeError("restoration failed after mutation")
                        return False

                servers = Servers()
                stopped = []
                master = SimpleNamespace(addons={"proxyserver": SimpleNamespace(servers=servers)},
                                         shutdown=lambda: stopped.append(True))
                with patch.dict(sys.modules, {"mitmproxy.proxy": modes}), \
                        patch.object(module.ctx, "master", master, create=True), \
                        patch.object(module.ctx, "options", options, create=True):
                    await addon.change_listener("failed", None if prior_port else 9191,
                                                None if prior_port else b"candidate")
                self.assertEqual(servers.calls, 1 if rollback_fault == "options_exception" else 2)
                self.assertEqual((addon.listener_port, addon.listener_credentials), (None, None))
                self.assertEqual(closed, ["old"])
                self.assertEqual(stopped, [True])
                self.assertEqual([kind for kind, _ in sent], ["diagnostic"])
                self.assertEqual(sent[0][1]["category"], "listenerUnavailable")

    async def test_enable_disable_keeps_base_server_and_rejects_failed_bind(self):
        base = "reverse:tcp://127.0.0.1:20000@127.0.0.1:0"
        addon = bridge.AllAppsBridge()
        addon.mode = base
        addon.listener_port_available = lambda port: True
        sent = record_sends(addon)
        closed = []
        addon.close_client = lambda ident: closed.append(ident)

        class Servers:
            def __init__(self):
                self.instances = [SimpleNamespace(mode=SimpleNamespace(full_spec=base), is_running=True)]
                self.fail = False

            def __iter__(self):
                return iter(self.instances)

            async def update(self, modes):
                self.instances = [SimpleNamespace(mode=mode, is_running=True) for mode in modes]
                if self.fail:
                    self.fail = False
                    self.instances[-1].is_running = False
                    self.instances[-1].last_exception = OSError(errno.EADDRINUSE, "listener port in use")
                    return False
                return True

        servers = Servers()
        proxy = SimpleNamespace(servers=servers)
        options = SimpleNamespace(mode=[base])
        options.update = lambda **fields: vars(options).update(fields)
        modes = ModuleType("mitmproxy.proxy")
        modes.mode_specs = SimpleNamespace(ProxyMode=SimpleNamespace(parse=lambda spec: SimpleNamespace(full_spec=spec)))
        with patch.dict(sys.modules, {"mitmproxy.proxy": modes}), \
                patch.object(module.ctx, "master", SimpleNamespace(addons={"proxyserver": proxy}), create=True), \
                patch.object(module.ctx, "options", options, create=True):
            await addon.change_listener("enable", 9191, addon.listener_credential("b" * 64))
            self.assertEqual(options.mode, [base, "regular@127.0.0.1:9191"])
            self.assertEqual(addon.listener_port, 9191)
            self.assertEqual(sent[-1][1]["ok"], True)
            addon.listener_clients["one"] = {}
            await addon.change_listener("disable", None, None)
            self.assertEqual(options.mode, [base])
            self.assertEqual(closed, ["one"])
            self.assertIsNone(addon.listener_port)
            self.assertEqual(sent[-1][1]["ok"], True)
            servers.fail = True
            await addon.change_listener("conflict", 9191, addon.listener_credential("c" * 64))
            self.assertEqual(options.mode, [base])
            self.assertIsNone(addon.listener_port)
            self.assertEqual(sent[-1][1]["error"], "addressInUse")


if __name__ == "__main__":
    unittest.main()
