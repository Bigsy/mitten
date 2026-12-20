"""Capture everything, slice (a): the engine's policy, consent, flow reports, refusal, pause, tunnel rows
and quiesce, with stand-ins for the pinned runtime."""
import asyncio
from contextlib import ExitStack
import ctypes
import json
import os
from pathlib import Path
import sys
import subprocess
import tempfile
import time
from types import ModuleType, SimpleNamespace
import unittest
from unittest.mock import patch


if __package__:
    from .bridge_test_support import load_bridge, patch_engine, record_sends
else:
    with patch.object(sys, "path", [str(Path(__file__).resolve().parent), *sys.path]):
        from bridge_test_support import load_bridge, patch_engine, record_sends

ROOT = Path(__file__).resolve().parents[1]
SCOPED = json.loads((ROOT / "Tests/Vectors/scoped-localhost-policy.json").read_text())
bridge, module = load_bridge("mitten_events_capture")


def grant(app="bundle:com.example.App", binding="ABCDE12345"):
    if app.startswith("bundle:"):
        return {"app": app, "roots": ["/Applications/Example.app"], "binding": binding}
    return {"app": app, "executable": app[len("path:"):], "binding": binding}


def document(revision=1, apps=(), https=(), domains=(), system=False, paused=False):
    return {"revision": revision, "apps": list(apps), "httpsApps": list(https), "httpsDomains": list(domains),
            "system": system, "paused": paused}


class DomainKeyTests(unittest.TestCase):
    def test_shared_vectors(self):
        vectors = json.loads((ROOT / "Tests/Vectors/domain-keys.json").read_text())["keys"]
        for vector in vectors:
            with self.subTest(host=vector["host"]):
                self.assertEqual(bridge.domain_key(vector["host"]), vector["key"])

    def test_endpoints_and_addresses_write_ipv6_as_the_app_does(self):
        # Python 3.13 and later write IPv4-mapped addresses in dotted form; the app's keys and endpoints use hex.
        self.assertEqual(bridge.canonical_endpoint("[::ffff:192.0.2.1]:443"), "[::ffff:c000:201]:443")
        self.assertEqual(bridge.canonical_endpoint("[::ffff:c000:201]:443"), "[::ffff:c000:201]:443")
        self.assertEqual(bridge.canonical_endpoint("[2001:DB8::1]:443"), "[2001:db8::1]:443")
        self.assertEqual(bridge.format_address(("::ffff:192.0.2.1", 443, 0, 0)), "[::ffff:c000:201]:443")
        self.assertEqual(bridge.format_address(("fe80::1%en0", 8443)), "[fe80::1%en0]:8443")
        self.assertEqual(bridge.format_address(("192.0.2.1", 80)), "192.0.2.1:80")
        self.assertIsNone(bridge.format_address((None, 80)))


@unittest.skipUnless(sys.platform == "darwin", "the capture provider runs on macOS")
class RunningCodeTests(unittest.TestCase):
    def test_reads_live_kernel_code_only_for_the_provider_process_version(self):
        process = subprocess.Popen(["/bin/sleep", "5"])
        try:
            # Let exec install the sleep binary's CodeDirectory before sampling.
            signature = subprocess.run(["codesign", "--arch", os.uname().machine, "-dvvvv", "/bin/sleep"],
                                       check=True, capture_output=True, text=True).stderr
            expected = next(line.removeprefix("CDHash=") for line in signature.splitlines() if line.startswith("CDHash="))
            pidinfo, _ = bridge.process_signature_calls()
            words = (ctypes.c_uint64 * 7)()
            deadline = time.monotonic() + 2
            while True:
                self.assertEqual(pidinfo(process.pid, 17, 0, words, ctypes.sizeof(words)), ctypes.sizeof(words))
                version = ctypes.c_uint32.from_buffer(words, 32).value
                actual = bridge.running_code_hash(process.pid, version)
                if actual == expected or time.monotonic() >= deadline:
                    break
                time.sleep(.01)
            self.assertEqual(actual, expected)
            self.assertIsNone(bridge.running_code_hash(process.pid, version ^ 1))
        finally:
            process.terminate()
            process.wait()


class PolicyTests(unittest.TestCase):
    def test_scoped_localhost_projection_and_validation(self):
        document_ = SCOPED["policy"]
        policy = bridge.Policy.parse(document_)
        self.assertEqual(json.loads(policy.routing()), SCOPED["routing"])
        self.assertEqual(json.loads(bridge.Policy.parse(dict(document_, localhostPorts={})).routing()), SCOPED["legacy"])
        for app, port in (("unknown", 31005), ("bundle:com.example.Parcel", 0),
                          ("bundle:com.example.Parcel", 65536), ("bundle:com.example.Parcel", True)):
            with self.subTest(app=app, port=port), self.assertRaises(bridge.PolicyError):
                bridge.Policy.parse(dict(document_, localhostPorts={app: port}))
        with self.assertRaises(bridge.PolicyError):
            bridge.Policy.parse(dict(document_, apps=[dict(document_["apps"][0], binding="unsigned")]))

    def test_valid_policy_and_routing_document(self):
        policy = bridge.Policy.parse(document(7, [grant(), grant("path:/opt/homebrew/bin/node", "unsigned")],
                                              ["bundle:com.example.App"], ["api.example.com", "[2001:db8::1]"]))
        self.assertEqual(policy.revision, 7)
        self.assertEqual(policy.binding("bundle:com.example.App"), "ABCDE12345")
        self.assertIsNone(policy.binding("path:/opt/homebrew/bin/node"))
        routing = json.loads(policy.routing())
        # Exactly what the extension's RoutingTable accepts: only granted identities with their evidence.
        self.assertEqual(routing, {"v": 1, "revision": 7, "system": False, "grants": [grant()]})

    def test_refused_documents(self):
        cases = {
            "unknown key": dict(document(), extra=1),
            "revision zero": document(0),
            "boolean revision": document(True),
            "binding": document(apps=[grant(binding="abc")]),
            "relative root": document(apps=[dict(grant(), roots=["Applications/Example.app"])]),
            "root not a bundle": document(apps=[dict(grant(), roots=["/Applications/Example"])]),
            "dot dot": document(apps=[dict(grant(), roots=["/Applications/../Example.app"])]),
            "executable mismatch": document(apps=[dict(grant("path:/opt/x"), executable="/opt/y")]),
            "process identity": document(apps=[{"app": "process:12:x", "binding": "unsigned"}]),
            "duplicate identity": document(apps=[grant(), grant()]),
            "grant without evidence": document(apps=[], https=["bundle:com.example.App"]),
            "duplicate grant": document(apps=[grant()], https=["bundle:com.example.App"] * 2),
            "key not normalised": document(domains=["API.example.com"]),
            "port in key": document(domains=["api.example.com:443"]),
            "system not boolean": document(system=1),
            "too many identities": document(apps=[grant(f"path:/opt/x{i}", "unsigned") for i in range(bridge.POLICY_IDENTITIES + 1)]),
            "too many roots": document(apps=[dict(grant(), roots=[f"/Apps/E{i}.app" for i in range(bridge.POLICY_ROOTS + 1)])]),
            "too many domains": document(domains=[f"d{i}.example" for i in range(bridge.POLICY_DOMAINS + 1)]),
        }
        for name, value in cases.items():
            with self.subTest(name):
                with self.assertRaises(bridge.PolicyError):
                    bridge.Policy.parse(value)

    def test_routing_over_64_kib_is_refused(self):
        apps = [dict(grant(f"bundle:com.example.app{i}", "unsigned"),
                     roots=[f"/Applications/A very long application folder name {i} {j}.app" for j in range(5)])
                for i in range(250)]
        with self.assertRaises(bridge.PolicyError):
            bridge.Policy.parse(document(apps=apps, https=[app["app"] for app in apps]))
        # The same identities without HTTPS enabled route nothing, so they fit.
        self.assertEqual(len(bridge.Policy.parse(document(apps=apps)).apps), 250)

    def test_routing_actions_are_comma_free_tokens(self):
        policy = bridge.Policy.parse(document(3, [grant("path:/opt/bin/a,b c!", "unsigned")], ["path:/opt/bin/a,b c!"]))
        actions = bridge.routing_actions(812, policy).split(",")
        self.assertEqual(actions[:2], ["!812", "mitten:rev=3"])
        self.assertEqual(len(actions), 3)
        self.assertFalse(any(" " in action for action in actions))
        from urllib.parse import unquote
        self.assertEqual(json.loads(unquote(actions[2][len("mitten:routing="):])), json.loads(policy.routing()))


class StartupTests(unittest.TestCase):
    def test_the_retired_pid_scope_exits_before_connecting(self):
        env = {"MITTEN_LOCAL_MODE": "local:123", "MITTEN_PARENT_PID": str(os.getppid()), "MITTEN_SESSION_ID": "startup",
               "MITTEN_RULES_SOCKET": "/tmp/mitten-unused/rules", "MITTEN_EVENT_SOCKET": "events"}
        for scope in (None, "pids", "all"):
            with self.subTest(scope=scope):
                addon = bridge.AllAppsBridge()
                with ExitStack() as fixtures:
                    fixtures.enter_context(patch.dict(os.environ, env if scope is None else dict(env, MITTEN_CAPTURE_SCOPE=scope),
                                                      clear=True))
                    fixtures.enter_context(patch.object(bridge.os, "_exit", side_effect=SystemExit))
                    fixtures.enter_context(patch.object(bridge.os, "umask"))
                    connect = fixtures.enter_context(patch.object(addon, "connect_events", return_value=True))
                    with self.assertRaises(SystemExit):
                        addon.load(None)
                connect.assert_not_called()
                self.assertIsNone(addon.policy)

    def test_refusal_precedes_routing_and_channel_watches(self):
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="mitten-start-") as scratch:
            root = Path(scratch)
            policy = root / "policy"
            rules = root / "rules"
            env = {"MITTEN_CAPTURE_SCOPE": "all", "MITTEN_LOCAL_MODE": "local",
                   "MITTEN_PARENT_PID": str(os.getppid()), "MITTEN_SESSION_ID": "startup",
                   "MITTEN_POLICY": str(policy), "MITTEN_RULES_SOCKET": str(rules), "MITTEN_EVENT_SOCKET": "events"}
            for scope, data, capable, expected in (
                ("wrong", b"", False, None),
                ("all", b"x" * (bridge.COMMAND_LIMIT + 1), False, None),
                ("all", json.dumps(document()).encode(), False, "versionMismatch"),
                ("all", json.dumps(document()).encode(), True, "classifierUnavailable"),
            ):
                with self.subTest(scope=scope, document_size=len(data), capable=capable):
                    policy.write_bytes(data)
                    policy.chmod(0o600)
                    addon = bridge.AllAppsBridge()
                    with ExitStack() as fixtures:
                        fixtures.enter_context(patch.dict(os.environ, dict(env, MITTEN_CAPTURE_SCOPE=scope), clear=True))
                        fixtures.enter_context(patch.object(bridge.os, "_exit", side_effect=SystemExit))
                        fixtures.enter_context(patch.object(bridge.os, "umask"))
                        fixtures.enter_context(patch.object(module.ctx, "master", SimpleNamespace(event_loop=None), create=True))
                        fixtures.enter_context(patch.object(addon, "capable", return_value=capable))
                        connect = fixtures.enter_context(patch.object(addon, "connect_events", return_value=True))
                        classifier = fixtures.enter_context(patch.object(addon.classifier, "install", return_value=False))
                        watch = fixtures.enter_context(patch.object(addon, "open_watch"))
                        send = fixtures.enter_context(patch.object(addon, "send"))
                        with self.assertRaises(SystemExit):
                            addon.load(None)
                    watch.assert_not_called()
                    if expected:
                        connect.assert_called_once_with("events")
                        send.assert_called_once_with("diagnostic", category=expected)
                        self.assertEqual(addon.policy.revision, 1)
                        addon.rules_socket.close()
                        rules.unlink()
                    else:
                        connect.assert_not_called()
                        send.assert_not_called()
                    self.assertEqual(classifier.called, capable)


class FakeRedirector:
    def __init__(self):
        self.specs = []

    def set_intercept(self, spec):
        self.specs.append(spec)


class Harness(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.addon = bridge.AllAppsBridge()
        self.addon.loop = asyncio.get_running_loop()
        self.addon.policy = bridge.Policy.parse(document(1, [grant()]))
        self.addon.acknowledged_routing = self.addon.policy.routing_part()
        self.events = record_sends(self.addon, optional=True)
        self.shutdowns = []
        self.addon.master = SimpleNamespace(shutdown=lambda: self.shutdowns.append(True))
        self.redirector = FakeRedirector()
        self.addon.redirector = lambda: self.redirector
        self.connections = {}
        module.ctx.master = SimpleNamespace(addons={"proxyserver": SimpleNamespace(connections=self.connections)})

    def answers(self):
        return [fields for kind, fields in self.events if kind == "answer"]

    def command(self, **fields):
        message = {"v": 1, "id": str(len(self.events) + 1), "type": "setPolicy", **fields}
        try:
            waiting = self.addon.set_policy(message)
        except bridge.CommandError as error:
            self.addon.answer(message["id"], error.args[0])
            return message["id"]
        if not waiting:
            self.addon.answer(message["id"])
        return message["id"]

    async def acknowledge(self, revision, quiesced=False):
        # The extension answers after it has read the update the engine sent.
        await asyncio.sleep(0.005)
        waiter = self.addon.provider_waiters.get("quiesce" if quiesced else revision)
        if waiter is not None and not waiter.done():
            waiter.set_result(True)


class SetPolicyTests(Harness):
    async def test_mock_bindings_are_retired_by_scope_instead_of_cached_destination(self):
        scoped = SCOPED["policy"]
        app = scoped["apps"][0]["app"]
        approved = dict(scoped, httpsApps=[app], localhostHTTPS=True)
        self.addon.policy = bridge.Policy.parse(approved)
        local = {"id": "local", "app": app, "enabled": True, "localhostPort": 31005,
                 "match": {"kind": "pattern", "scheme": "http", "host": "127.0.0.1", "port": 31005, "path": "/new*"},
                 "action": {"mock": {"status": 503, "headers": [], "body": "local"}}}
        remote = {key: value for key, value in local.items() if key != "localhostPort"}
        remote.update(id="remote", match={"kind": "exact", "method": "GET", "url": "https://example.com/example"})
        rules = {"v": 1, "id": "test-rules", "type": "setRules", "rules": [local, remote]}
        self.addon.set_rules(dict(rules, policyRevision=1))
        self.assertEqual(self.addon.saved_rule_bindings.keys(), {(app, 31005), (app, None)})

        # An edited rule has no addresses. Reapproving its port cannot revive the old engine snapshot.
        self.addon.commit_policy(bridge.Policy.parse(dict(approved, revision=2, localhostPorts={})))
        self.assertEqual(self.addon.saved_rule_bindings.keys(), {(app, None)})
        self.addon.commit_policy(bridge.Policy.parse(dict(approved, revision=3)))
        self.assertEqual(self.addon.saved_rule_bindings.keys(), {(app, None)})
        self.addon.set_rules(dict(rules, policyRevision=3))
        self.addon.commit_policy(bridge.Policy.parse(dict(approved, revision=4, httpsApps=[])))
        self.assertEqual(self.addon.saved_rule_bindings.keys(), {(app, 31005)})
        self.addon.commit_policy(bridge.Policy.parse(dict(approved, revision=5, httpsApps=[], localhostHTTPS=False)))
        self.assertEqual(self.addon.saved_rule_bindings.keys(), {(app, 31005)})

    async def test_scoped_localhost_update_requires_support_and_acknowledgement(self):
        scoped = SCOPED["policy"]
        self.addon.policy = bridge.Policy.parse(dict(scoped, localhostPorts={}))
        self.addon.acknowledged_routing = self.addon.policy.routing_part()
        self.command(**dict(scoped, revision=2))
        self.assertEqual(self.answers()[-1]["error"], "localhostUnsupported")
        self.assertEqual(self.redirector.specs, [])
        self.addon.scoped_localhost = True
        ident = self.command(**dict(scoped, revision=2))
        await self.acknowledge(2)
        await asyncio.sleep(.01)
        self.assertEqual(self.answers()[-1], {"id": ident, "ok": True})
        self.assertEqual(self.addon.policy.localhost_ports, scoped["localhostPorts"])
        ident = self.command(**dict(scoped, localhostPorts={}, revision=3))
        await self.acknowledge(3)
        await asyncio.sleep(.01)
        self.assertEqual(self.answers()[-1], {"id": ident, "ok": True})
        self.assertEqual(self.addon.policy.localhost_ports, {})

    async def test_development_grants_never_update_provider_routes(self):
        self.addon.policy = bridge.Policy.parse(dict(document(), development=True))
        self.addon.acknowledged_routing = self.addon.policy.routing_part()
        app = grant()
        app["developmentCode"] = {"path": "/Applications/Example.app/Contents/MacOS/Example", "cdHash": "a" * 40}
        for revision, granted in ((2, [app["app"]]), (3, []), (4, [app["app"]])):
            ident = self.command(**dict(document(revision, [app], granted), development=True))
            self.assertEqual(self.answers()[-1], {"id": ident, "ok": True})
            self.assertEqual(self.addon.policy.revision, revision)
            self.assertEqual(json.loads(self.addon.policy.routing())["grants"], [])
            self.assertEqual(self.addon.policy.https_apps, tuple(granted))
        self.assertEqual(self.redirector.specs, [])

        recovered = bridge.Policy.parse(dict(document(1, [app], [app["app"]]), development=True))
        self.assertEqual(recovered.routing_part(), self.addon.acknowledged_routing)

    async def test_unchanged_routing_is_answered_at_once(self):
        self.command(**document(2, [grant()], paused=True, domains=["api.example.com"]))
        self.assertEqual(self.answers()[-1]["ok"], True)
        self.assertEqual(self.addon.policy.revision, 2)
        self.assertEqual(self.redirector.specs, [])

    async def test_answered_only_after_the_extension_installs_it(self):
        ident = self.command(**document(2, [grant()], ["bundle:com.example.App"]))
        await asyncio.sleep(0.05)
        self.assertEqual(self.answers(), [])
        self.assertEqual(self.addon.policy.revision, 1)
        self.assertTrue(self.redirector.specs[-1].startswith(f"!{bridge.os.getpid()},mitten:rev=2,mitten:routing="))
        await self.acknowledge(2)
        await asyncio.sleep(0.01)
        self.assertEqual(self.answers()[-1], {"id": ident, "ok": True})
        self.assertEqual(self.addon.policy.revision, 2)

    async def test_overlapping_policy_is_busy_and_stale_revisions_are_refused(self):
        self.command(**document(2, [grant()], ["bundle:com.example.App"]))
        self.command(**document(3, [grant()]))
        self.assertEqual(self.answers()[-1]["error"], "busy")
        await self.acknowledge(2)
        await asyncio.sleep(0.01)
        self.command(**document(2, [grant()]))
        self.assertEqual(self.answers()[-1]["error"], "invalidPolicy")

    async def test_over_a_limit_keeps_the_previous_revision(self):
        self.command(**document(2, domains=["Not A Key"]))
        self.assertEqual(self.answers()[-1]["error"], "invalidPolicy")
        self.assertEqual(self.addon.policy.revision, 1)

    async def test_no_acknowledgement_stops_capture(self):
        with patch_engine(bridge, "PROVIDER_LIMIT", 0.05):
            ident = self.command(**document(2, [grant()], ["bundle:com.example.App"]))
            await asyncio.sleep(0.15)
        self.assertEqual(self.answers()[-1], {"id": ident, "ok": False, "error": "providerTimeout"})
        self.assertIn(("diagnostic", {"category": "providerTimeout"}), self.events)
        self.assertEqual(self.shutdowns, [True])
        self.assertEqual(self.addon.policy.revision, 1)

    async def test_three_delayed_revisions_commit_in_order_and_agree_with_the_next_connection(self):
        # Acknowledgements delayed 1 s each, well inside the 2 s limit, so a busy machine's late wakeups cannot
        # reach it. Each answer comes only after its own acknowledgement; until then the next connection is
        # decided by the previous revision.
        delay = 1.0
        for revision, granted in ((2, True), (3, False), (4, True)):
            answer_count = len(self.answers())
            ident = self.command(**document(revision, [grant()], ["bundle:com.example.App"] if granted else []))
            # Check both sides of the acknowledgement using one current app binding.
            client = SimpleNamespace(id=f"c{revision}")
            self.addon.clients[client.id] = bridge.ClientState(origin={"grant": "bundle:com.example.App", "team": "ABCDE12345"})
            await asyncio.sleep(delay)
            self.assertEqual(len(self.answers()), answer_count)
            self.assertEqual(self.addon.policy.revision, revision - 1)
            self.assertEqual(self.addon.consent(client, "example.com") is not None, not granted)
            await self.acknowledge(revision)
            await asyncio.sleep(0.005)
            self.assertEqual(self.answers()[-1], {"id": ident, "ok": True})
            self.assertEqual(self.addon.policy.revision, revision)
            self.assertEqual(self.addon.consent(client, "example.com") is not None, granted)
        self.assertEqual(self.shutdowns, [])


class ConsentTests(Harness):
    async def test_user_inspection_uses_exact_domain_and_verified_app_and_can_be_revoked(self):
        identity = grant("path:/opt/bin/ordinary-client", "unsigned")
        policy = dict(document(domains=["api.example.com"]), development=True, inspectionApps=[identity])
        self.addon.policy = bridge.Policy.parse(policy)
        self.assertEqual(json.loads(self.addon.policy.routing())["v"], 3)
        self.assertIsNone(self.addon.policy.binding(identity["app"]), "inspection never authorizes development rules")
        client = self.client("manual", identity["app"], identity["binding"])
        origin = self.addon.clients["manual"].origin
        origin["path"] = identity["executable"] + "-different"
        self.assertIsNone(self.addon.consent(client, "other.example.com"))
        domain = self.addon.consent(client, "api.example.com")
        self.assertEqual(domain, ("domain", "api.example.com", None))
        self.assertIsNone(self.addon.consent(client, "sub.api.example.com"))
        origin["path"] = identity["executable"]
        app = self.addon.consent(client, "other.example.com")
        self.assertEqual(app, ("inspectionApp", identity["app"], identity))
        self.addon.clients["manual"].localhost_port = 443
        self.assertIsNone(self.addon.consent(client, "api.example.com"))
        self.addon.commit_policy(bridge.Policy.parse(dict(policy, revision=2, inspectionApps=[])))
        self.assertFalse(self.addon.still_granted(app))
        self.assertTrue(self.addon.still_granted(domain))

    async def test_localhost_consent_uses_the_captured_endpoint_and_identity(self):
        scoped = SCOPED["policy"]
        approved = scoped["apps"][0]
        app = approved["app"]
        code = approved["developmentCode"]
        self.addon.policy = bridge.Policy.parse(dict(scoped, localhostHTTPS=True))
        client = SimpleNamespace(id="local", sockname=("127.0.0.1", 31005))
        self.addon.client_code_hash = lambda *_: code["cdHash"]
        for host in ("127.0.0.1", "::1"):
            for stamp, team, path, port, approved_flow in (
                (app, approved["binding"], code["path"], 31005, True),
                (app, approved["binding"], code["path"], 31006, False),
                (None, approved["binding"], code["path"], 31005, False),
                (app, approved["binding"], None, 31005, False),
                (app, "QWERT12345", code["path"], 31005, False),
            ):
                stream = Stream(granted_identity=stamp, team_id=team, process_name=path, remote_endpoint=(host, port))
                self.addon.connection_info(client, stream)
                basis = self.addon.consent(client, None)
                self.assertEqual(basis is not None, approved_flow)
                if basis:
                    self.assertTrue(self.addon.still_granted(basis))
            self.addon.connection_info(client, Stream(granted_identity=app, team_id=approved["binding"],
                                                      process_name=code["path"], remote_endpoint=(host, 31005)))
            with patch.object(self.addon, "client_code_hash", return_value="b" * 40):
                self.assertIsNone(self.addon.consent(client, None))
        self.addon.connection_info(client, Stream(process_name=code["path"], remote_endpoint=("192.0.2.1", 443)))
        self.assertIsNone(self.addon.consent(client, None))
        self.addon.connection_info(client, Stream(granted_identity=app, team_id=approved["binding"],
                                                  process_name=code["path"], remote_endpoint=("::1", 31005)))
        basis = self.addon.consent(client, None)
        self.addon.commit_policy(bridge.Policy.parse(dict(scoped, revision=2)))
        self.assertIsNone(self.addon.consent(client, None))
        self.assertEqual(self.addon.development_app(client), app)
        self.assertFalse(self.addon.still_granted(basis))
        self.addon.commit_policy(bridge.Policy.parse(dict(scoped, localhostHTTPS=True, httpsApps=[app],
                                                          localhostPorts={}, revision=3)))
        self.assertFalse(self.addon.still_granted(basis))
        self.assertIsNone(self.addon.consent(client, None))

    def client(self, ident, grant_=None, team=None):
        client = SimpleNamespace(id=ident)
        origin = {key: value for key, value in (("grant", grant_), ("team", team)) if value}
        self.addon.clients[ident] = bridge.ClientState(origin=origin)
        return client

    async def test_the_stamp_counts_only_with_the_same_binding_in_the_current_revision(self):
        self.addon.policy = bridge.Policy.parse(document(2, [grant()], ["bundle:com.example.App"], ["api.example.com"]))
        self.assertEqual(self.addon.consent(self.client("a", "bundle:com.example.App", "ABCDE12345"), "x.example"),
                         ("app", "bundle:com.example.App", "ABCDE12345"))
        # Re-bound, or stamped by another revision's grant: tunnelled unless the domain is granted.
        self.assertIsNone(self.addon.consent(self.client("b", "bundle:com.example.App", "ZZZZZ99999"), "x.example"))
        self.assertIsNone(self.addon.consent(self.client("c", "bundle:com.other.App", "ABCDE12345"), "x.example"))
        self.assertIsNone(self.addon.consent(self.client("d"), "x.example"))
        self.assertEqual(self.addon.consent(self.client("e"), "api.example.com"), ("domain", "api.example.com", None))
        self.addon.policy = bridge.Policy.parse(document(3, [grant()]))
        self.assertIsNone(self.addon.consent(self.client("f", "bundle:com.example.App", "ABCDE12345"), "api.example.com"))

    async def test_revoking_closes_only_what_that_grant_allowed(self):
        cancelled, finished, closed = [], [], []

        def handler(ident):
            task = SimpleNamespace(cancel=lambda reason: cancelled.append((ident, reason)),
                                   add_done_callback=finished.append)
            writer = SimpleNamespace(is_closing=lambda: False, close=lambda: closed.append(ident))
            client = Client(ident)
            self.connections[ident] = SimpleNamespace(client=client, transports={client: SimpleNamespace(handler=task, writer=writer)})

        for ident in ("app", "domain", "other"):
            handler(ident)
        self.addon.policy = bridge.Policy.parse(document(2, [grant()], ["bundle:com.example.App"], ["api.example.com", "b.example"]))
        self.addon.intercepted = {"app": ("app", "bundle:com.example.App", "ABCDE12345"),
                                  "domain": ("domain", "api.example.com", None), "other": ("domain", "b.example", None)}
        self.addon.commit_policy(bridge.Policy.parse(document(3, [grant()], [], ["b.example"])))
        self.assertEqual(sorted(cancelled), [("app", "grant revoked"), ("domain", "grant revoked")])
        self.assertEqual(list(self.addon.intercepted), ["other"])
        # The pinned reader leaves its socket open when the cancel lands while it waits to dispatch an
        # event, so each revoked connection's socket closes once its handler has finished.
        for done in finished:
            done(None)
        self.assertEqual(sorted(closed), ["app", "domain"])


class Client:
    def __init__(self, ident, **fields):
        self.id = ident
        self.__dict__.update(fields)

    def __hash__(self):
        return hash(self.id)


class Stream:
    def __init__(self, **extra):
        self.extra = extra
        self.reports = []

    def get_extra_info(self, name, default=None):
        return self.extra.get(name, default)

    def report_admitted(self):
        self.reports.append("admitted")

    def report_connected(self, status, message=None):
        self.reports.append((status, message))


class ReportTests(Harness):
    def connect(self, ident="c", **extra):
        stream = Stream(pid=42, process_name="/usr/bin/curl", pid_version=7, signing_identifier="com.apple.curl",
                        policy_revision=1, granted_identity="", flow_id="f-1", remote_endpoint=("192.0.2.1", 443), **extra)
        client = Client(ident, transport_protocol="tcp", sockname=("0.0.0.0", 0))
        server = SimpleNamespace(address=("192.0.2.1", 443), error=None)
        context = SimpleNamespace(server=server, options=SimpleNamespace(connection_strategy="eager"))
        self.connections[ident] = SimpleNamespace(transports={client: SimpleNamespace(writer=stream)},
                                                  layer=SimpleNamespace(context=context))
        self.addon.client_connected(client)
        return client, server, stream

    async def test_origin_and_admission_at_client_connected(self):
        client, _server, stream = self.connect()
        self.assertEqual(stream.reports, ["admitted"])
        info = self.addon.clients[client.id]
        self.assertEqual(info.origin, {"pid": 42, "pidVersion": 7, "path": "/usr/bin/curl", "signingID": "com.apple.curl",
                                       "policyRevision": 1, "flowID": "f-1"})
        self.assertEqual(info.destination, "192.0.2.1:443")

    async def test_eager_dial_reports_connected_once(self):
        client, server, stream = self.connect()
        self.addon.server_connected(SimpleNamespace(client=client, server=server))
        self.addon.server_connect_error(SimpleNamespace(client=client, server=server))
        self.assertEqual(stream.reports, ["admitted", ("connected", None)])

    async def test_other_server_connections_report_nothing(self):
        client, _server, stream = self.connect()
        self.addon.server_connected(SimpleNamespace(client=client, server=SimpleNamespace(address=("10.0.0.1", 8080))))
        self.assertEqual(stream.reports, ["admitted"])

    async def test_failed_dials_report_their_category(self):
        for message, status in (("[Errno 61] Connect call failed ('::1', 9)", "refused"),
                                ("Multiple exceptions: [Errno 65] Connect call failed, [Errno 65] x", "unreachable"),
                                ("[Errno 60] Connection to 192.0.2.1 port 443 timed out", "timedOut"),
                                ("[Errno 8] nodename nor servname provided, or not known", "unreachable"),
                                ("connection cancelled", "error")):
            with self.subTest(message):
                client, server, stream = self.connect(message)
                server.error = message
                self.addon.server_connect_error(SimpleNamespace(client=client, server=server))
                self.assertEqual(stream.reports[-1][0], status)
        self.assertEqual(bridge.dial_status("[Errno 8] nodename nor servname provided, or not known"), "unreachable")

    async def test_capability_needs_the_flow_handshake(self):
        rs = ModuleType("mitmproxy_rs")
        rs.local = ModuleType("mitmproxy_rs.local")
        rs.Stream = type("Stream", (), {"report_admitted": lambda self: None})
        rs.local.LocalRedirector = type("LocalRedirector", (), {"provider_message": lambda self: None})
        with patch.dict(sys.modules, {"mitmproxy_rs": rs, "mitmproxy_rs.local": rs.local}):
            self.assertFalse(bridge.AllAppsBridge.capable())
            rs.Stream.report_connected = lambda self, status, message=None: None
            self.assertFalse(bridge.AllAppsBridge.capable())
            rs.Stream.report_stream_error = lambda self: None
            self.assertTrue(bridge.AllAppsBridge.capable())


class Headers(dict):
    def get_all(self, name):
        return [value for key, value in self.items() if key.lower() == name.lower()]


class Request:
    def __init__(self, host_header, authority=b"", **extra):
        self.host_header = host_header
        self.headers = Headers({"Host": host_header} if host_header else {})
        self.data = SimpleNamespace(authority=authority)
        self.trailers = None
        self.raw_content = b""
        self.stream = None
        self.path = "/"
        self.scheme = "https"
        self.first_line_format = "relative"
        self.method = "GET"
        self.__dict__.update(extra)


class Flow:
    def __init__(self, client_id, host_header, authority=b""):
        self.id = "00000000-0000-4000-8000-000000000001"
        self.client_conn = SimpleNamespace(id=client_id)
        self.request = Request(host_header, authority)
        self.metadata = {}
        self.killed = False
        self.killable = True

    def kill(self):
        self.killed = True
        self.killable = False


class RefusalTests(Harness):
    async def test_another_authority_is_killed_before_any_event_or_body(self):
        self.addon.clients["c"] = bridge.ClientState(domain_only="api.example.com")
        followed = []
        self.addon.follow_body = lambda *args: followed.append(args)
        for host in ("other.example", "other.example:443", "[2001:db8::1]:443", "API.example.com.evil"):
            with self.subTest(host):
                flow = Flow("c", host)
                self.addon.requestheaders(flow)
                self.assertTrue(flow.killed)
                self.assertTrue(flow.metadata["mitten_refused"])
                # The kill's error hook, and every later hook, keep quiet.
                self.addon.error(flow)
                self.addon.request(flow)
                self.addon.response(flow)
                self.addon.pause(flow, "request")
        self.assertEqual(self.events, [])
        self.assertEqual(followed, [])

    async def test_the_granted_authority_passes(self):
        self.addon.clients["c"] = bridge.ClientState(domain_only="api.example.com")
        for host, authority in (("api.example.com", b""), ("API.Example.com:8443", b""), (None, b"api.example.com:443"),
                                ("api.example.com", b"api.example.com")):
            flow = Flow("c", host, authority)
            self.assertFalse(self.addon.refuse(flow), (host, authority))
            self.assertFalse(flow.killed)

    async def test_every_authority_form_must_name_the_grant(self):
        # An absolute-form target or :authority is forwarded too, whatever Host says; no authority at all,
        # or one that does not parse, establishes no scope.
        self.addon.clients["c"] = bridge.ClientState(domain_only="api.example.com")
        for host, authority in ((None, b"other.example"), ("api.example.com", b"other.example:443"),
                                ("other.example", b"api.example.com"), (None, b""), ("api.example.com:99999", b""),
                                ("api.example.com@other.example", b""), ("[2001:db8::1", b"")):
            flow = Flow("c", host, authority)
            self.assertTrue(self.addon.refuse(flow), (host, authority))
            self.assertTrue(flow.killed)
        flow = Flow("c", "api.example.com")
        flow.request.headers = Headers()
        flow.request.headers["Host"] = "api.example.com"
        flow.request.headers["host"] = "other.example"
        self.assertTrue(self.addon.refuse(flow), "a second Host field")


class PauseTests(Harness):
    async def test_hidden_close_delimited_response_still_reports_reset(self):
        self.addon.policy = bridge.Policy.parse(document(2, paused=True))
        for finish in (self.addon.response, self.addon.error):
            flow = Flow("c", "api.example.com")
            reports = []
            writer = SimpleNamespace(report_stream_error=lambda: reports.append("reset"))
            self.addon.clients["c"] = bridge.ClientState(kind="intercepted", stream=writer)
            flow.server_conn = object()
            self.addon.requestheaders(flow)
            self.addon.responseheaders(flow)
            self.addon.upstream_failed(flow.client_conn, flow.server_conn, ConnectionResetError("origin reset"))
            self.assertEqual(reports, ["reset"])
            self.assertEqual(self.addon.upstream_error(flow), "origin reset")
            finish(flow)
            self.assertEqual(self.addon.responding, {})
            self.addon.upstream_failed(flow.client_conn, flow.server_conn, ConnectionResetError("idle reset"))
            self.assertEqual(reports, ["reset"])
            self.assertEqual(self.events, [])

    async def test_flows_that_start_while_paused_are_silent_and_never_held(self):
        self.addon.policy = bridge.Policy.parse(document(2, [grant()], paused=True))
        flow = Flow("c", "api.example.com")
        self.addon.requestheaders(flow)
        self.assertTrue(flow.metadata["mitten_hidden"])
        self.assertTrue(self.addon.silent(flow))
        # Even a flow its rule would hold.
        self.addon.hold_phases = lambda flow: frozenset(["request", "response"])
        self.addon.pause(flow, "request")
        self.assertEqual(self.addon.paused, {})
        self.assertEqual(self.events, [])

    async def test_a_stream_started_before_pause_keeps_reporting(self):
        # An HTTP/2 connection: one stream before Pause, a new one after it on the same connection.
        before = Flow("h2", "api.example.com")
        self.addon.requestheaders = bridge.AllAppsBridge.requestheaders.__get__(self.addon)
        with patch.object(self.addon, "request_fields", lambda flow: {"flowID": flow.id}), \
             patch.object(self.addon, "follow_body", lambda *args: None), patch_engine(bridge, "headers", lambda message: {}):
            self.addon.requestheaders(before)
            self.addon.policy = bridge.Policy.parse(document(2, [grant()], paused=True))
            after = Flow("h2", "api.example.com")
            after.id = "00000000-0000-4000-8000-000000000002"
            self.addon.requestheaders(after)
        self.assertEqual([fields["flowID"] for kind, fields in self.events if kind == "request"], [before.id])
        self.assertFalse(self.addon.silent(before))
        self.assertTrue(self.addon.silent(after))


class AnyAppResponseTests(Harness):
    async def test_a_mapped_response_offers_no_breakpoint(self):
        # Map Remote rewrote the scheme, so the transport check alone would still pass.
        for mapped in (False, True):
            with self.subTest(mapped=mapped):
                flow = Flow("c", "api.example.com")
                flow.client_conn.tls = False
                flow.request.scheme = "http"
                flow.response = SimpleNamespace(stream=None, raw_content=b"ok", trailers=None)
                flow.metadata["mitten_any_app_target"] = True
                if mapped:
                    flow.metadata["mitten_mapped"] = SimpleNamespace(url="http://127.0.0.1:8080")
                sent = []
                with patch.object(self.addon, "send_response", lambda flow, **fields: sent.append(fields)), \
                     patch.object(self.addon, "pause", lambda flow, phase: True):
                    self.addon.response(flow)
                self.assertEqual(sent, [{}] if mapped else [{"anyAppResponseBreakpointEligible": True}])


class TCPMessage:
    def __init__(self, from_client, content):
        self.from_client = from_client
        self.content = content


class TunnelTests(Harness):
    def flow(self, ident="t1", hidden=False):
        self.addon.clients["c"] = bridge.ClientState(origin={"pid": 42, "path": "/usr/bin/curl"}, destination="192.0.2.1:8443",
                                                     kind="tls", key="origin.example", sni="origin.example", alpn=["h2"],
                                                     hidden=hidden)
        return SimpleNamespace(id=ident, messages=[], client_conn=SimpleNamespace(id="c", timestamp_start=10.0),
                               server_conn=SimpleNamespace(address=("192.0.2.1", 8443), sockname=("10.0.0.2", 50000),
                                                           peername=("192.0.2.1", 8443)),
                               timestamp_created=10.0, error=None)

    def tunnels(self):
        return [fields for kind, fields in self.events if kind == "tunnel"]

    async def test_counters_and_clearing(self):
        flow = self.flow()
        self.addon.tcp_start(flow)
        for index in range(5):
            flow.messages.append(TCPMessage(index % 2 == 0, b"x" * 1000))
            self.addon.tcp_message(flow)
            self.assertEqual(flow.messages, [])
        self.addon.tcp_end(flow)
        events = self.tunnels()
        self.assertEqual([event["state"] for event in events], ["open", "closed"])
        opened, closed = events
        self.assertEqual(opened, {"flowID": "t1", "state": "open", "protocol": "tls", "key": "origin.example", "port": 8443,
                                  "sni": "origin.example", "alpn": ["h2"], "started": 10.0, "sent": 0, "received": 0,
                                  "origin": {"pid": 42, "path": "/usr/bin/curl"}, "destination": "192.0.2.1:8443",
                                  "upstream": {"local": "10.0.0.2:50000", "remote": "192.0.2.1:8443"}})
        self.assertEqual((closed["sent"], closed["received"]), (3000, 2000))
        self.assertIn("ended", closed)
        self.assertEqual(self.addon.tunnels, {})

    async def test_at_most_one_update_a_second(self):
        flow = self.flow()
        clock = [100.0]
        with patch.object(bridge.time, "monotonic", lambda: clock[0]):
            self.addon.tcp_start(flow)
            for step in (0.2, 0.5, 1.1, 1.5, 2.2):
                clock[0] = 100.0 + step
                flow.messages.append(TCPMessage(False, b"y" * 10))
                self.addon.tcp_message(flow)
        self.assertEqual([event["state"] for event in self.tunnels()], ["open", "update", "update"])

    async def test_errors_carry_the_reason(self):
        flow = self.flow()
        self.addon.tcp_start(flow)
        flow.error = SimpleNamespace(msg="Connection reset by peer", timestamp=12.5)
        self.addon.tcp_error(flow)
        self.assertEqual(self.tunnels()[-1]["state"], "error")
        self.assertEqual(self.tunnels()[-1]["reason"], "Connection reset by peer")
        self.assertEqual(self.tunnels()[-1]["ended"], 12.5)

    async def test_a_read_error_is_reported_before_the_tunnel_closes(self):
        flow = self.flow()
        reports = []
        self.addon.clients[flow.client_conn.id].stream = SimpleNamespace(report_stream_error=lambda: reports.append("reset"))
        self.addon.tcp_start(flow)

        async def broken_read(_count):
            raise ConnectionResetError("origin reset")

        reader = bridge.UpstreamReader(SimpleNamespace(read=broken_read),
                                       lambda error: self.addon.upstream_failed(flow.client_conn, flow.server_conn, error))
        with self.assertRaises(ConnectionResetError):
            await reader.read(4096)
        self.assertEqual(reports, ["reset"])
        self.addon.tcp_end(flow)
        self.assertEqual(self.tunnels()[-1]["state"], "error")
        self.assertEqual(self.tunnels()[-1]["reason"], "origin reset")

    async def test_a_reset_before_classification_is_reported_but_an_idle_http_reset_is_not(self):
        flow = self.flow()
        reports = []
        info = self.addon.clients[flow.client_conn.id]
        info.kind, info.stream = None, SimpleNamespace(report_stream_error=lambda: reports.append("reset"))
        self.addon.upstream_failed(flow.client_conn, flow.server_conn, ConnectionResetError("origin reset"))
        self.assertEqual(reports, ["reset"])
        info.kind = "stock"
        self.addon.upstream_failed(flow.client_conn, flow.server_conn, ConnectionResetError("idle reset"))
        self.assertEqual(reports, ["reset"])

    async def test_a_tunnel_opened_while_paused_sends_nothing_ever(self):
        self.addon.policy = bridge.Policy.parse(document(2, [grant()], paused=True))
        flow = self.flow(hidden=True)
        self.addon.tcp_start(flow)
        self.addon.policy = bridge.Policy.parse(document(3, [grant()]))
        flow.messages.append(TCPMessage(True, b"z"))
        self.addon.tcp_message(flow)
        self.addon.tcp_end(flow)
        self.assertEqual(self.tunnels(), [])
        self.assertEqual(flow.messages, [])

    async def test_a_connection_from_before_pause_keeps_its_tunnel_row(self):
        # Pause hides flows by when their connection started, like every other event.
        flow = self.flow(hidden=False)
        self.addon.policy = bridge.Policy.parse(document(2, [grant()], paused=True))
        self.addon.tcp_start(flow)
        self.assertEqual([event["state"] for event in self.tunnels()], ["open"])


class QuiesceHarness(Harness):
    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.released = []
        self.addon.release = lambda flow_id, reason, abort=False: self.released.append((flow_id, reason)) or SimpleNamespace(
            flow=SimpleNamespace(client_conn=SimpleNamespace(id="c")))
        self.timer = SimpleNamespace(cancelled=False)
        self.timer.cancel = lambda: setattr(self.timer, "cancelled", True)
        self.addon.paused = {"held": SimpleNamespace(timer=self.timer)}
        self.addon.spool = None


class QuiesceTests(QuiesceHarness):
    async def test_held_flows_wait_for_the_acknowledgement(self):
        self.addon.disconnect()
        await asyncio.sleep(0.05)
        self.assertEqual(self.redirector.specs, [f"!{bridge.os.getpid()},mitten:quiesce"])
        self.assertEqual(self.released, [])
        await self.acknowledge(0, quiesced=True)
        await asyncio.sleep(0.01)
        self.assertEqual(self.released, [("held", "closed")])
        self.assertEqual(self.addon.closing_clients, {"c"})

    async def test_without_an_acknowledgement_the_engine_stops_at_once(self):
        with patch_engine(bridge, "PROVIDER_LIMIT", 0.05):
            self.addon.disconnect()
            await asyncio.sleep(0.15)
        self.assertEqual(self.released, [])
        self.assertEqual(self.shutdowns, [True])

    async def test_the_reader_resolves_waiters_and_fails_them_when_the_channel_closes(self):
        messages = asyncio.Queue()

        class Redirector:
            async def provider_message(self):
                return await messages.get()

        reader = asyncio.ensure_future(self.addon.read_provider(Redirector()))
        acknowledged = asyncio.ensure_future(self.addon.provider_update(5, lambda: None))
        orphan = asyncio.ensure_future(self.addon.provider_update(6, lambda: None))
        await asyncio.sleep(0)
        await messages.put((5, False))
        self.assertTrue(await acknowledged)
        await messages.put(None)
        self.assertFalse(await orphan)
        await reader


class PingTests(Harness):
    async def test_ping_is_answered(self):
        self.addon.admit_command = lambda: True
        self.addon.handle_command(b'{"v":1,"id":"p1","type":"ping"}')
        self.assertEqual(self.answers()[-1], {"id": "p1", "ok": True})


class RegressionTests(Harness):
    async def test_a_policy_never_commits_or_sends_after_the_app_has_gone(self):
        ident = self.command(**document(2, [grant()], ["bundle:com.example.App"]))
        await asyncio.sleep(0.01)
        self.addon.app_gone.set()
        await self.acknowledge(2)
        await asyncio.sleep(0.01)
        self.assertEqual(self.addon.policy.revision, 1)
        self.assertFalse(any(answer.get("ok") for answer in self.answers()))
        # Gone before the install sends: no routing change leaves the engine at all.
        self.addon.app_gone.clear()
        sent = len(self.redirector.specs)
        self.addon.app_gone.set()
        self.addon.policy_busy = False
        with patch_engine(bridge, "PROVIDER_LIMIT", 0.05):
            waiting = self.addon.set_policy({"v": 1, "id": "x", "type": "setPolicy", **document(3, [grant()], ["bundle:com.example.App"])})
            await asyncio.sleep(0.1)
        self.assertTrue(waiting)
        self.assertEqual(len(self.redirector.specs), sent)
        self.assertEqual(self.addon.policy.revision, 1)

    async def test_eager_dials_are_enforced_for_routed_connections(self):
        stream = Stream(pid=42, remote_endpoint=("192.0.2.1", 443))
        client = Client("lazy-global", transport_protocol="tcp", sockname=("0.0.0.0", 0),
                        proxy_mode=SimpleNamespace(type_name="local"))
        context = SimpleNamespace(server=SimpleNamespace(address=("192.0.2.1", 443), error=None),
                                  options=SimpleNamespace(connection_strategy="lazy"))
        self.connections[client.id] = SimpleNamespace(transports={client: SimpleNamespace(writer=stream)},
                                                      layer=SimpleNamespace(context=context))
        self.addon.client_connected(client)
        self.assertEqual(context.options.connection_strategy, "eager")
        self.assertEqual(stream.reports, ["admitted"])

    async def test_an_address_grant_needs_a_connection_without_sni(self):
        self.addon.policy = bridge.Policy.parse(document(2, [grant()], domains=["192.0.2.1"]))

        def hello(sni, sent):
            extensions = [SimpleNamespace(type=0x00)] if sent else [SimpleNamespace(type=0x10)]
            return SimpleNamespace(sni=sni, alpn_protocols=[], _client_hello=SimpleNamespace(
                extensions=SimpleNamespace(extensions=extensions)))

        for ident, value, sent, expected in (("none", None, False, "192.0.2.1"), ("invalid", None, True, None),
                                             ("other", "other.example", True, "other.example")):
            client = Client(ident, sockname=("192.0.2.1", 443))
            context = SimpleNamespace(client=client, server=SimpleNamespace(address=("192.0.2.1", 443)))
            info = self.addon.classify_client(context, hello(value, sent))
            self.assertEqual(info.consent_key, expected, ident)
            self.assertEqual(info.key, value or "192.0.2.1", ident)
            granted = self.addon.consent(client, info.consent_key)
            self.assertEqual(granted is not None, ident == "none", ident)

    async def test_malformed_policy_lists_are_invalid_not_errors(self):
        for field in ("httpsApps", "httpsDomains"):
            with self.subTest(field):
                with self.assertRaises(bridge.PolicyError):
                    bridge.Policy.parse(dict(document(apps=[grant()]), **{field: [["unhashable"]]}))

    async def test_a_paused_connection_sends_no_tls_diagnostic(self):
        self.addon.clients["c"] = bridge.ClientState(hidden=True)
        data = SimpleNamespace(context=SimpleNamespace(client=SimpleNamespace(id="c"),
                                                       server=SimpleNamespace(address=("192.0.2.1", 443))),
                               conn=SimpleNamespace(sni="secret.example"))
        self.addon.tls_failed_client(data)
        self.assertEqual(self.events, [])

    async def test_a_bound_dial_still_has_the_deadline(self):
        fallback = bridge.LoopbackFallback()

        class Slow:
            async def open_connection(self, *args, **kwargs):
                await asyncio.sleep(5)

        fallback.original = Slow()
        fallback.stand_in = object()
        fallback.deadline.set((asyncio.current_task(), ("192.0.2.1", 443), fallback.stand_in))
        with patch_engine(bridge, "DIAL_LIMIT", 0.05):
            with self.assertRaises(TimeoutError) as raised:
                await fallback.dial("192.0.2.1", 443, local_addr=("10.0.0.2", 0))
        self.assertEqual(bridge.dial_status(str(raised.exception)), "timedOut")


class QuiesceHoldTests(QuiesceHarness):
    async def test_hold_timers_cannot_release_while_quiesce_is_owed(self):
        self.addon.disconnect()
        await asyncio.sleep(0.01)
        self.assertTrue(self.timer.cancelled)
        self.assertEqual(self.released, [])

    async def test_without_an_acknowledgement_held_flows_are_aborted(self):
        with patch_engine(bridge, "PROVIDER_LIMIT", 0.05):
            self.addon.disconnect()
            await asyncio.sleep(0.15)
        self.assertTrue(self.addon.abort_holds)

    async def test_an_acknowledged_quiesce_gives_every_admitted_connection_the_grace(self):
        self.addon.paused = {}
        self.connections["open-1"] = SimpleNamespace()
        self.connections["open-2"] = SimpleNamespace()
        self.addon.disconnect()
        await asyncio.sleep(0.01)
        await self.acknowledge(0, quiesced=True)
        await asyncio.sleep(0.01)
        self.assertEqual(self.shutdowns, [])
        self.assertEqual(self.addon.closing_clients, {"open-1", "open-2"})


if __name__ == "__main__":
    unittest.main()
