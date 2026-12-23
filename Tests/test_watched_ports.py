"""Watched localhost ports in the engine: the policy, what the extension must support, consent, rules and
what stops when a port is no longer watched. Tests/watched_port_origin.py runs the same on the pinned engine."""
import asyncio
import json
from pathlib import Path
import sys
from types import SimpleNamespace
import unittest
from unittest.mock import patch

if __package__:
    from .bridge_test_support import ROOT, load_bridge, record_sends, with_state
else:
    with patch.object(sys, "path", [str(Path(__file__).resolve().parent), *sys.path]):
        from bridge_test_support import ROOT, load_bridge, record_sends, with_state

bridge, module = load_bridge("mitten_events_watched")
VECTORS = json.loads((ROOT / "Tests/Vectors/watched-ports-policy.json").read_text())["cases"]
BUILD = VECTORS[1]["policy"]
APP = BUILD["apps"][0]
CURL = "/usr/bin/curl"
WEBKIT = "/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.Networking.xpc/Contents/MacOS/com.apple.WebKit.Networking"


def policy(ports=(3000,), revision=1, **fields):
    return bridge.Policy.parse(dict(VECTORS[0]["policy"], revision=revision, watchedPorts=list(ports), **fields))


class PolicyTests(unittest.TestCase):
    def test_shared_vectors(self):
        for case in VECTORS:
            with self.subTest(case["name"]):
                parsed = bridge.Policy.parse(case["policy"])
                self.assertEqual(parsed.watched_ports, frozenset(case["policy"]["watchedPorts"]))
                self.assertEqual(json.loads(parsed.routing()), case["routing"])

    def test_no_watched_ports_routes_as_before(self):
        plain = {key: value for key, value in VECTORS[0]["policy"].items() if key != "watchedPorts"}
        for document in (plain, dict(plain, watchedPorts=[])):
            self.assertEqual(json.loads(bridge.Policy.parse(document).routing()), VECTORS[0]["legacy"]["mittenRouting"])

    def test_refused_ports(self):
        for ports in ([0], [65536], [True], ["3000"], [3000.0], [3000, 3000], 3000, None, {"3000": True},
                      list(range(1, bridge.POLICY_WATCHED_PORTS + 2))):
            with self.subTest(ports=ports), self.assertRaises(bridge.PolicyError):
                bridge.Policy.parse(dict(VECTORS[0]["policy"], watchedPorts=ports))
        with self.assertRaises(bridge.PolicyError):
            policy(development=False)
        self.assertEqual(len(policy(range(1, bridge.POLICY_WATCHED_PORTS + 1)).watched_ports), bridge.POLICY_WATCHED_PORTS)


class Request:
    def __init__(self, scheme="http", authority="localhost:3000"):
        self.scheme, self.is_http2, self.path = scheme, False, "/orders"
        self.first_line_format, self.method, self.stream = "relative", "GET", False
        self.raw_content, self.trailers = b"", None
        self.data = SimpleNamespace(method=b"GET", path=b"/orders", authority=b"")
        self.headers = SimpleNamespace(fields=((b"host", authority.encode()),), get=lambda *_: None,
                                       get_all=lambda name: [authority] if name.lower() == "host" else [],
                                       __contains__=lambda *_: False)
        self.host_header, self.host, self.port = authority, "127.0.0.1", 3000
        self.url = self.pretty_url = f"{scheme}://{authority}/orders"


class WatchedPortTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.addon = bridge.AllAppsBridge()
        self.addon.loop = asyncio.get_running_loop()
        self.addon.policy = policy()
        self.addon.acknowledged_routing = self.addon.policy.routing_part()
        self.events = record_sends(self.addon, optional=True)
        self.closed = []
        self.addon.close_client = self.closed.append
        module.ctx.master = SimpleNamespace(addons={"proxyserver": SimpleNamespace(connections={})})

    def connect(self, ident, port=3000, path=CURL, host="127.0.0.1", grant=None, tls=False):
        client = SimpleNamespace(id=ident, sockname=(host, port), tls=tls, transport_protocol="tcp",
                                 proxy_mode=SimpleNamespace(full_spec="local", type_name="local"))
        evidence = dict(pid=42, pid_version=1, process_name=path, remote_endpoint=(host, port), granted_identity=grant)
        self.addon.connection_info(client, SimpleNamespace(get_extra_info=evidence.get))
        return client

    def target(self, client, **request):
        flow = SimpleNamespace(client_conn=client, request=Request(**request), metadata={}, error=None)
        with patch.object(type(self.addon), "development_request_eligible", staticmethod(lambda _flow: True)):
            return self.addon.any_app_rule_target(flow)

    async def test_updates_need_a_provider_that_routes_them(self):
        specs = []
        self.addon.redirector = lambda: SimpleNamespace(set_intercept=specs.append)
        update = dict(VECTORS[0]["policy"], v=1, type="setPolicy", revision=2, watchedPorts=[3000, 4000])
        with self.assertRaisesRegex(bridge.CommandError, "watchedPortsUnsupported"):
            self.addon.set_policy(dict(update, id="1"))
        self.assertEqual(specs, [])
        self.addon.watches_ports = True
        self.assertTrue(self.addon.set_policy(dict(update, id="2")))
        await asyncio.sleep(.005)
        self.assertEqual(self.addon.policy.watched_ports, {3000}, "nothing commits before the extension answers")
        self.addon.provider_waiters[2].set_result(True)
        await asyncio.sleep(.01)
        self.assertEqual(self.addon.policy.watched_ports, {3000, 4000})
        self.assertEqual(self.events[-1], ("answer", {"id": "2", "ok": True}))

    async def test_any_app_rules_reach_only_watched_localhost_connections(self):
        for host in ("127.0.0.1", "::1"):
            self.assertIsNotNone(self.target(self.connect("watched", host=host)))
            self.assertIsNone(self.target(self.connect("other", port=3001, host=host)))
        # An approved build keeps its own scoped rules, on a watched port too.
        self.assertIsNone(self.target(self.connect("build", grant=APP["app"])))
        self.assertIsNotNone(self.target(self.connect("remote", host="192.0.2.1", port=80)))

    async def test_https_needs_an_exact_host_approval(self):
        client = self.connect("tls")
        self.assertIsNone(self.addon.consent(client, "localhost"))
        self.addon.policy = policy(httpsDomains=["localhost"], localhostHTTPS=True)
        basis = self.addon.consent(client, "localhost")
        self.assertEqual(basis, ("domain", "localhost", None))
        self.assertTrue(self.addon.still_granted(basis))
        self.assertIsNone(self.addon.consent(client, "api.localhost"))
        self.assertIsNone(self.addon.consent(client, None))
        self.assertIsNone(self.addon.consent(self.connect("unwatched", port=3001), "localhost"))

    async def test_system_processes_are_admitted_only_on_the_watched_port(self):
        # Safari's connections come from WebKit's networking process.
        admitted = self.addon.simulation_system_granted
        self.assertTrue(admitted(self.connect("safari", path=WEBKIT), self.addon.policy))
        self.assertFalse(admitted(self.connect("remote", path=WEBKIT, host="192.0.2.1", port=443), self.addon.policy))
        self.assertFalse(admitted(self.connect("safari", path=WEBKIT), policy(())))

    async def test_the_route_is_rechecked_when_a_held_rule_resumes(self):
        flow = SimpleNamespace(client_conn=self.connect("held"), request=Request())
        basis = self.addon.web_rule_routing_basis(flow)
        self.assertEqual(basis, ("watchedPort", 3000, True))
        for ports, granted in (((3000,), True), ((3000, 4000), True), ((4000,), False), ((), False)):
            with self.subTest(ports=ports):
                self.assertIs(self.addon.simulation_route_granted(basis, policy(ports)), granted)
                self.assertIs(self.addon.mock_delay_granted(policy(ports), flow, None, None, None, routing_basis=basis), granted)

    async def test_a_breakpoint_hold_ends_with_the_watch(self):
        released = []
        self.addon.release = lambda ident, reason, abort=False: released.append((ident, reason, abort))
        rule = SimpleNamespace(app=None)
        for ident, client in (("watched", self.connect("a")), ("remote", self.connect("b", host="192.0.2.1", port=80))):
            flow = with_state(bridge, SimpleNamespace(id=ident, client_conn=client), breakpoint=(rule, None))
            self.addon.paused[ident] = SimpleNamespace(flow=flow, timer=SimpleNamespace(cancel=lambda: None))
        self.addon.cancel_revoked_breakpoints(policy((3000, 4000)))
        self.assertEqual(released, [])
        self.addon.cancel_revoked_breakpoints(policy(()))
        self.assertEqual(released, [("watched", "revoked", True)])
        self.addon.paused.clear()

    async def test_unwatching_closes_only_the_connections_it_routed(self):
        self.addon.policy = bridge.Policy.parse(dict(BUILD, watchedPorts=[3000, 4000]))
        self.connect("watched")
        self.connect("kept", port=4000)
        self.connect("build", port=3000, grant=APP["app"], path=APP["developmentCode"]["path"])
        self.connect("remote", host="192.0.2.1", port=3000)
        self.addon.commit_policy(bridge.Policy.parse(dict(BUILD, revision=2, watchedPorts=[4000], paused=True)))
        self.assertEqual(self.closed, ["watched"])
        self.addon.commit_policy(bridge.Policy.parse(dict(BUILD, revision=3, watchedPorts=[4000])))
        self.assertEqual(self.closed, ["watched"], "an unrelated revision closes nothing")


if __name__ == "__main__":
    unittest.main()
