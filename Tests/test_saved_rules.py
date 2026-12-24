"""Saved rules from the app: parsing, publication with setRules and selection."""
from hashlib import sha256
import json
from pathlib import Path
import sys
from types import SimpleNamespace
import unittest
from urllib.parse import urlsplit
from unittest.mock import patch
import uuid


if __package__:
    from .bridge_test_support import record_sends
    from .control_test_support import bridge
else:
    with patch.object(sys, "path", [str(Path(__file__).resolve().parent), *sys.path]):
        from bridge_test_support import record_sends
        from control_test_support import bridge


class SavedRuleTests(unittest.TestCase):
    parcel = "bundle:com.example.Parcel"
    curl = "path:/usr/bin/curl"
    team = "ABCDE12345"
    url = "https://api.example.test/orders"
    swift_fixture = Path(__file__).parent / "Vectors/set-rules-command.json"

    def policy(self, revision=7, *, https=None, team=None):
        return bridge.Policy.parse({
            "revision": revision, "system": False, "paused": False,
            "apps": [
                {"app": self.parcel, "roots": ["/Applications/Parcel.app"], "binding": team or self.team},
                {"app": self.curl, "executable": "/usr/bin/curl", "binding": "unsigned"},
            ],
            "httpsApps": [self.parcel, self.curl] if https is None else https,
            "httpsDomains": ["api.example.test"],
        })

    def setUp(self):
        self.addon = bridge.AllAppsBridge()
        self.addon.policy = self.policy()
        self.addon.admit_command = lambda: True
        self.answers = record_sends(self.addon)

    @staticmethod
    def frame(rules, **fields):
        return json.dumps({"v": 1, "id": "test", "type": "setRules", "policyRevision": 7,
                           "rules": rules, **fields}, ensure_ascii=False, separators=(",", ":")).encode() + b"\n"

    def deliver(self, frame):
        lines = bridge.CommandReader().feed(frame)
        self.assertEqual(len(lines), 1)
        self.addon.handle_command(lines[0])
        kind, answer = self.answers.pop()
        self.assertEqual(kind, "answer")
        return answer

    def install(self, *rules, **fields):
        answer = self.deliver(self.frame(list(rules), **fields))
        self.assertTrue(answer["ok"], answer)

    def pattern(self, ident, path="/orders", **fields):
        return {"id": ident, "app": self.parcel, "enabled": True, "action": {"break": ["request"]},
                "match": {"kind": "pattern", "host": "api.example.test", "path": path, **fields}}

    def exact(self, ident, method="GET", url=None):
        return dict(self.pattern(ident), match={"kind": "exact", "method": method, "url": url or self.url})

    @staticmethod
    def mock(rule, body="local", headers=(), status=500):
        return dict(rule, action={"mock": {"status": status, "body": body, "headers": list(headers)}})

    def selected(self, method=b"GET", url=None, scheme="https", host="api.example.test", port=None,
                 path=b"/orders", identity=None, binding=None):
        app = self.parcel if identity is None else identity
        team = self.team if binding is None else binding
        result = bridge.select_saved_rule(self.addon.saved_rules, self.addon.policy, app, team,
                                          method=method, url=url or self.url, scheme=scheme, host=host, port=port, path=path)
        return result.id if result is not None else None

    def test_swift_fixture_retains_actions_and_exact_utf8_spelling(self):
        wire = self.swift_fixture.read_bytes()
        self.assertEqual(self.deliver(wire), {"id": "1", "ok": True})
        stop, exact, pattern = self.addon.saved_rules
        self.assertEqual(stop.phases, {"request", "response"})
        self.assertEqual(exact.mock.status, 500)
        self.assertEqual(exact.mock.body, "é\n".encode())
        self.assertEqual(exact.mock.headers, ((b"Set-Cookie", b"a=1"), (b"Set-Cookie", b"b=2")))
        self.assertEqual(exact.addresses, ("192.0.2.11:443",))
        self.assertEqual(pattern.addresses, ("[2001:db8::1]:8443", "192.0.2.10:443"))
        url = "https://API.Example.test:443/v1/orders?quantity=0&escape=%2F&name=cafe\u0301"
        self.assertEqual(exact.match.url, url.encode())
        self.assertEqual(self.selected(method=b"POST", url=url), exact.id)
        self.assertIsNone(self.selected(method=b"post", url=url))
        for variant in (url.replace(":443", ""), url.replace("API.", "api."), url.replace("%2F", "%2f"),
                        url.replace("quantity=0&escape=%2F", "escape=%2F&quantity=0"),
                        url.replace("e\u0301", "\u00e9")):
            with self.subTest(url=variant):
                self.assertIsNone(self.selected(method=b"POST", url=variant))
        self.assertEqual(self.selected(path=b"/v1/a%2Fb?view=full", host="API.Example.TEST.", port=8443), stop.id)
        self.assertEqual(self.selected(identity=self.curl, binding="unsigned"), pattern.id)
        self.assertIsNone(self.selected(identity=self.curl, binding="unsigned", port=8443))

    def test_exact_rules_preserve_captured_authority_spelling(self):
        for host, different in (("api%2Eexample.test", "api%2eexample.test"),
                                ("[fe80::1%25en0]:8080", "[fe80::1%25en1]:8080"),
                                ("[fe80::1%25%65n0]:8080", "[fe80::1%en0]:8080"),
                                ("[fe80::1%25]:8080", "[fe80::1%2525]:8080"),
                                ("café.example", "xn--caf-dma.example"),
                                ("api.example.test:000443", "api.example.test:443")):
            with self.subTest(host=host):
                request = SimpleNamespace(first_line_format="relative", host_header=host, scheme="http", path="/orders")
                url = bridge.original_url(request)
                self.install(self.exact("captured", url=url))
                self.assertEqual(self.selected(url=url, scheme="http"), "captured")
                self.assertIsNone(self.selected(url=url.replace(host, different), scheme="http"))
        for authority in ("api%2Gexample.test", "api\u0080.example", "api\u202e.example",
                          "[fe80::1%]:8080", "[fe80::1%25%GG]:8080", "[fe80::1%en0%1]:8080",
                          "[192.0.2.1]", "api.example.test:65536", "api.example.test:"):
            with self.subTest(authority=authority):
                answer = self.deliver(self.frame([self.exact("invalid", url=f"http://{authority}/orders")]))
                self.assertEqual(answer, {"id": "test", "ok": False, "error": "invalidRules"})

    def test_scoped_ipv6_destinations_survive_replacement_and_refusal(self):
        interface = bridge.format_address(("fe80::1%en0", 443))
        addresses = [interface, bridge.format_address(("fe80::1%12", 8443))]
        mock = self.mock(self.pattern("link-local"))
        self.install(dict(mock, route={"addresses": addresses}))
        before = self.addon.saved_rules
        self.assertEqual(before[0].addresses, ("[fe80::1%en0]:443", "[fe80::1%12]:8443"))
        for malformed in ("[fe80::1%]:443", "[fe80::1%en 0]:443", "[fe80::1%en0%1]:443", "fe80::1%en0:443"):
            with self.subTest(address=malformed):
                replacement = dict(mock, route={"addresses": [malformed]})
                self.assertEqual(self.deliver(self.frame([replacement])),
                                 {"id": "test", "ok": False, "error": "invalidRules"})
                self.assertIs(self.addon.saved_rules, before)

    def test_pattern_compares_raw_path_and_scheme_default_or_explicit_port(self):
        self.install(self.pattern("prefix", "/v1/a%2F*", method="GET", scheme="https"))
        self.assertEqual(self.selected(path=b"/v1/a%2Fb?view=full", port=443), "prefix")
        for fields in ({"path": b"/v1/a%2fb"}, {"path": b"/v1/a/b"}, {"path": b"/"},
                       {"port": 8443}, {"method": b"POST"}, {"host": "other.example"}, {"scheme": "http"}):
            with self.subTest(fields=fields):
                self.assertIsNone(self.selected(**({"path": b"/v1/a%2Fb"} | fields)))

        self.install(self.pattern("literal"), self.pattern("explicit", port=8443))
        self.assertEqual(self.selected(path=b"/orders?view=small", scheme="http", port=80), "literal")
        self.assertEqual(self.selected(scheme="https", port=443), "literal")
        self.assertEqual(self.selected(scheme="http", port=8443), "explicit")
        self.assertEqual(self.selected(scheme="https", port=8443), "explicit")
        self.assertIsNone(self.selected(scheme="http", port=443))
        self.assertIsNone(self.selected(path=b"/orders2"))

    def test_precedence_uses_exact_then_explicit_port_then_longer_path_then_order(self):
        exact = self.exact("exact")
        short = self.pattern("short", "/*", port=443)
        long = self.pattern("long", port=443)
        default = self.pattern("default")
        self.install(default, short, long, exact)
        self.assertEqual(self.selected(), "exact")
        self.assertEqual(self.selected(url=self.url + "?n=1"), "long")
        self.install(default, short)
        self.assertEqual(self.selected(), "short")
        self.install(short, default)
        self.assertEqual(self.selected(), "short")
        for first, second in ((long, dict(long, id="equal")), (exact, dict(exact, id="equal"))):
            self.install(first, second)
            self.assertEqual(self.selected(), first["id"])
            self.install(second, first)
            self.assertEqual(self.selected(), second["id"])

    def test_shared_host_pattern_vectors(self):
        vectors = json.loads(self.swift_fixture.with_name("rule-host-patterns.json").read_text())
        for case in vectors["hosts"]:
            with self.subTest(host=case["host"]):
                rule = self.pattern("host", host=case["host"])
                answer = self.deliver(self.frame([rule]))
                self.assertEqual(answer["ok"], case["valid"])
        for case in vectors["exactURLs"]:
            with self.subTest(url=case["url"]):
                answer = self.deliver(self.frame([self.exact("exact", url=case["url"])]))
                self.assertEqual(answer["ok"], case["valid"])
        for case in vectors["paths"]:
            with self.subTest(path=case["path"]):
                answer = self.deliver(self.frame([self.pattern("path", path=case["path"])]))
                self.assertEqual(answer["ok"], case["valid"])
        rules = [{**rule, "app": self.parcel, "enabled": True, "action": {"break": ["request"]}}
                 for rule in vectors["rules"]]
        self.install(*rules)
        for case in vectors["requests"]:
            with self.subTest(url=case["url"]):
                url = case["url"]
                parts = urlsplit(url)
                path = parts.path.encode()
                port = parts.port or bridge.DEFAULT_WEB_PORT[parts.scheme]
                host = bridge.domain_key(parts.hostname)
                matches = [rule.id for rule in self.addon.saved_rules
                           if rule.match.matches(b"GET", url.encode(), parts.scheme, host, port, path)]
                self.assertEqual(matches, case["matches"])
                self.assertEqual(self.selected(url=url, scheme=parts.scheme, host=host, port=port, path=path),
                                 case.get("winner"))

    def test_rule_decision_only_exports_uuid_scope_and_match_shape(self):
        ident = "0DEFF370-5525-4Fb7-BE29-9F4298DE7678"
        app_path = "/Applications/Parcel.app/Contents/MacOS/Parcel"
        exact = self.exact(ident)
        for scope, original, shape in (
                ("development", exact, "exactURL"),
                ("anyApp", self.pattern(ident), "hostPath"),
                ("executable", self.pattern(ident, "/private/*"), "hostPrefix"),
                ("anyApp", self.pattern(ident, host="*.example.test"), "wildcardPath"),
                ("development", self.pattern(ident, "/private/*", host="*.example.test"), "wildcardPrefix")):
            with self.subTest(scope=scope, shape=shape):
                fields = self.mock(original)
                if scope != "development":
                    del fields["app"]
                    fields["scope"] = "anyApp" if scope == "anyApp" else "appPath"
                if scope == "executable":
                    fields["executablePath"] = app_path
                self.install(fields)
                rule = self.addon.saved_rules[0]
                flow = SimpleNamespace(metadata={})
                self.addon.record_rule_decision(flow, rule, "mock", "prepared")
                self.assertEqual(self.addon.rule_decision_fields(flow), {
                    "ruleDecision": dict(id=ident, scope=scope, match=shape, action="mock",
                                         phase="request", outcome="prepared")})

        for invalid in ("parcel", ident.replace("-", ""), "{" + ident + "}", ident[:-1] + "Z"):
            with self.subTest(invalid=invalid):
                self.install(self.mock(dict(exact, id=invalid)))
                flow = SimpleNamespace(metadata={})
                self.addon.record_rule_decision(flow, self.addon.saved_rules[0], "mock", "prepared")
                self.assertEqual(self.addon.rule_decision_fields(flow), {})

    def test_trailer_rejection_records_the_map_without_installing_the_rewrite(self):
        ident = "0DEFF370-5525-4FB7-BE29-9F4298DE7678"
        fields = {"id": ident, "scope": "anyApp", "enabled": True,
                  "match": {"kind": "exact", "method": "POST", "url": self.url},
                  "action": {"mapRemote": "http://other.example.test"}}
        self.install(fields)
        killed = []
        request = SimpleNamespace(first_line_format="relative", host_header="api.example.test", scheme="https",
                                  path="/orders", is_http2=False, headers={"trailer": "X-Fixture"})
        flow = SimpleNamespace(request=request, metadata={}, kill=lambda: killed.append(True))
        self.addon.map_remote(flow, self.addon.saved_rules[0])
        self.assertEqual(killed, [True])
        self.assertEqual(request.scheme, "https")
        self.assertEqual(request.host_header, "api.example.test")
        self.assertEqual(self.addon.rule_decision_fields(flow), {
            "ruleDecision": dict(id=ident, scope="anyApp", match="exactURL", action="mapRemote",
                                 phase="request", outcome="rejected")})

    def test_wildcard_pattern_stays_bound_to_the_approved_localhost_port(self):
        port = 31005
        self.addon.policy = bridge.Policy.parse({
            "revision": 7, "system": False, "paused": False, "development": True,
            "apps": [{"app": self.parcel, "roots": ["/Applications/Parcel.app"], "binding": self.team,
                      "developmentCode": {"path": "/Applications/Parcel.app/Contents/MacOS/Parcel", "cdHash": "a" * 40}}],
            "httpsApps": [], "httpsDomains": [], "localhostPorts": {self.parcel: port},
        })
        local = dict(self.pattern("local", host="*.example.test", port=port), localhostPort=port)
        self.install(local)
        request = dict(method=b"GET", url=f"http://api.example.test:{port}/orders", scheme="http",
                       host="api.example.test", port=port, path=b"/orders")
        rule = bridge.select_saved_rule(self.addon.saved_rules, self.addon.policy, self.parcel, self.team,
                                        localhost_port=port, **request)
        self.assertEqual(rule.id, local["id"])
        self.assertIsNone(bridge.select_saved_rule(self.addon.saved_rules, self.addon.policy, self.parcel, self.team,
                                                  localhost_port=port + 1, **request))

    def test_head_falls_through_nonempty_methodless_mock(self):
        nonempty = self.mock(self.pattern("mock"))
        empty = self.mock(self.pattern("empty"), body="")
        stop = self.pattern("stop")
        self.install(nonempty, stop, empty)
        self.assertEqual(self.selected(), "mock")
        self.assertEqual(self.selected(method=b"HEAD"), "stop")
        self.install(nonempty, empty, stop)
        self.assertEqual(self.selected(method=b"HEAD"), "empty")
        self.install(nonempty)
        self.assertIsNone(self.selected(method=b"HEAD"))
        self.install(self.mock(self.exact("explicit", method="HEAD"), body=""))
        self.assertEqual(self.selected(method=b"HEAD"), "explicit")

    def test_any_app_scope_accepts_exact_and_pattern_mocks_and_breakpoints(self):
        rule = self.mock(self.exact("any-app"))
        del rule["app"]
        rule["scope"] = "anyApp"
        self.install(rule)
        installed = self.addon.saved_rules
        self.assertIsNone(installed[0].app)
        for changes in ({"scope": None}, {"app": self.parcel}, {"localhostPort": 443},
                        {"route": {"addresses": ["192.0.2.1:443"]}},
                        {"action": {"break": []}}, {"action": {"break": ["response", "response"]}},
                        {"action": {"break": ["unknown"]}},
                        {"match": self.pattern("pattern", host="api.*.example.test")["match"]}):
            with self.subTest(changes=changes):
                self.assertEqual(self.deliver(self.frame([dict(rule, **changes)])),
                                 {"id": "test", "ok": False, "error": "invalidRules"})
                self.assertIs(self.addon.saved_rules, installed)
        for phases in (["request"], ["response"], ["request", "response"]):
            with self.subTest(phases=phases):
                self.install(dict(rule, action={"break": phases}))
                self.assertEqual(self.addon.saved_rules[0].phases, set(phases))
        self.install(dict(rule, match=self.pattern("wildcard", host="*.example.test")["match"]))
        self.assertEqual(self.addon.saved_rules[0].match.host, "*.example.test")

    def test_exact_any_app_map_remote_requires_different_origin_and_complete_target(self):
        rule = {"id": "map", "scope": "anyApp", "enabled": True,
                "match": {"kind": "exact", "method": "POST", "url": "https://parcel.test/orders?escape=%2F"},
                "action": {"mapRemote": "https://destination.test", "destinationPath": "/dev"}}
        self.install(rule)
        installed = self.addon.saved_rules
        self.assertIsNone(installed[0].app)
        self.assertIsNone(installed[0].localhost_port)
        self.assertEqual(installed[0].mapped_origin.url, "https://destination.test")
        self.assertEqual(installed[0].destination_path, b"/dev")
        for changes in ({"action": {"mapRemote": "https://parcel.test"}},
                        {"match": {**rule["match"], "url": "https://parcel.test?query=1"}},
                        {"route": {"addresses": ["192.0.2.1:443"]}}, {"localhostPort": 443}):
            with self.subTest(changes=changes):
                answer = self.deliver(self.frame([dict(rule, **changes)]))
                self.assertEqual(answer, {"id": "test", "ok": False, "error": "invalidRules"})
                self.assertIs(self.addon.saved_rules, installed)

    def test_pattern_map_remote_rejects_destination_origin_overlap(self):
        rule = {"id": "map", "scope": "anyApp", "enabled": True,
                "match": {"kind": "pattern", "host": "*.example.test", "path": "/orders*"},
                "action": {"mapRemote": "https://destination.test", "destinationPath": "/dev"}}
        self.install(rule)
        installed = self.addon.saved_rules
        bindings = self.addon.saved_rule_bindings
        for match, destination in (
                ({"host": "api.example.test"}, "https://api.example.test"),
                ({"host": "api.example.test", "scheme": "http", "method": "POST", "path": "/other"},
                 "http://api.example.test"),
                ({}, "https://api.example.test"),
                ({}, "http://ab.cd.example.test"),
                ({"port": 8443}, "https://api.example.test:8443"),
                ({"scheme": "http", "port": 443}, "http://api.example.test:443"),
                ({"host": "*.xn--caf-dma.test"}, "https://api.xn--caf-dma.test"),
                ({"host": "192.0.2.10"}, "https://192.0.2.10"),
                ({"host": "[2001:db8::1]"}, "https://[2001:db8::1]")):
            with self.subTest(match=match, destination=destination):
                replacement = dict(rule, id="replacement", match=rule["match"] | match,
                                   action={"mapRemote": destination, "destinationPath": "/new"})
                self.assertEqual(self.deliver(self.frame([rule, replacement])),
                                 {"id": "test", "ok": False, "error": "invalidRules"})
                self.assertIs(self.addon.saved_rules, installed)
                self.assertIs(self.addon.saved_rule_bindings, bindings)

        for match, destination in (
                ({}, "https://example.test"),
                ({}, "https://badexample.test"),
                ({}, "https://example.test.other"),
                ({}, "https://api.example.test:8443"),
                ({"scheme": "http"}, "https://api.example.test"),
                ({"port": 8443}, "https://api.example.test"),
                ({"host": "*.0.2.10"}, "https://192.0.2.10"),
                ({"host": "[2001:db8::1]", "port": 8443}, "https://[2001:db8::1]")):
            with self.subTest(match=match, destination=destination):
                self.install(dict(rule, match=rule["match"] | match, action={"mapRemote": destination}))
                self.assertEqual(self.addon.saved_rules[0].mapped_origin.url, destination)

    def test_pattern_map_remote_checks_match_limits_and_scope_atomically(self):
        path = "/" + "é" * 32767 + "*"
        match = {"kind": "pattern", "host": "api.example.test", "path": path, "method": "A" * 128}
        rule = {"id": "map", "scope": "anyApp", "enabled": True, "match": match,
                "action": {"mapRemote": "https://destination.test"}}
        self.install(rule)
        installed, = self.addon.saved_rules
        self.assertEqual(installed.match.path, path[:-1].encode())
        self.assertEqual(installed.match.method, b"A" * 128)
        self.assertTrue(installed.match.prefix)
        before = self.addon.saved_rules
        for changes in (
                {"match": match | {"method": "A" * 129}},
                {"match": match | {"method": "CoNnEcT"}},
                {"match": match | {"method": ""}},
                {"match": match | {"path": path[:-1] + "a*"}},
                {"match": match | {"path": "/" + "é" * 32768}},
                {"match": match | {"path": "/a?b"}},
                {"match": match | {"path": "/a*b"}},
                {"match": match | {"host": "*.Example.test"}},
                {"action": {"mapRemote": "https://DESTINATION.test"}},
                {"action": {"mapRemote": "https://destination.test", "destinationPath": "/bad?"}},
                {"route": {"addresses": ["192.0.2.10:443"]}},
                {"localhostPort": 443}, {"scope": "appPath"},
                {"scope": "unused", "app": self.parcel}):
            with self.subTest(changes=str(changes)[:200]):
                replacement = dict(rule, id="replacement", **changes)
                self.assertEqual(self.deliver(self.frame([rule, replacement])),
                                 {"id": "test", "ok": False, "error": "invalidRules"})
                self.assertIs(self.addon.saved_rules, before)
        self.install(dict(rule, match={key: value for key, value in match.items() if key != "method"},
                          scope="appPath", executablePath="/Applications/Parcel.app/Contents/MacOS/Parcel"))
        self.assertIsNone(self.addon.saved_rules[0].match.method)

    def test_pattern_map_remote_development_scope_requires_explicit_approved_port(self):
        port = 443
        self.addon.policy = bridge.Policy.parse({
            "revision": 7, "system": False, "paused": False, "development": True,
            "apps": [{"app": self.parcel, "roots": ["/Applications/Parcel.app"], "binding": self.team,
                      "developmentCode": {"path": "/Applications/Parcel.app/Contents/MacOS/Parcel", "cdHash": "a" * 40}}],
            "httpsApps": [], "httpsDomains": [], "localhostPorts": {self.parcel: port},
        })
        rule = dict(self.pattern("map", "/orders*", host="*.example.test", scheme="https", port=port),
                    localhostPort=port, action={"mapRemote": "https://destination.test"})
        self.install(rule)
        installed = self.addon.saved_rules
        bindings = self.addon.saved_rule_bindings
        for replacement, error in (
                (dict(rule, match={key: value for key, value in rule["match"].items() if key != "port"}), "invalidRules"),
                (dict(rule, match=rule["match"] | {"port": port + 1}), "invalidRules"),
                (dict(rule, localhostPort=port + 1, match=rule["match"] | {"port": port + 1}), "developmentGrantRequired"),
                ({key: value for key, value in rule.items() if key != "localhostPort"}, "invalidRules")):
            with self.subTest(replacement=replacement):
                self.assertEqual(self.deliver(self.frame([replacement])),
                                 {"id": "test", "ok": False, "error": error})
                self.assertIs(self.addon.saved_rules, installed)
                self.assertIs(self.addon.saved_rule_bindings, bindings)
        request = dict(method=b"POST", url="https://api.example.test/orders?view=x", scheme="https",
                       host="api.example.test", port=port, path=b"/orders?view=x")
        self.assertIs(bridge.select_saved_rule(installed, self.addon.policy, self.parcel, self.team,
                                             localhost_port=port, **request), installed[0])
        self.assertIsNone(bridge.select_saved_rule(installed, self.addon.policy, self.parcel, self.team,
                                                  localhost_port=port + 1, **request))

    def test_pattern_map_remote_uses_existing_web_precedence_and_raw_path_matching(self):
        mapping = {"id": "map", "scope": "anyApp", "enabled": True,
                   "match": {"kind": "pattern", "host": "*.example.test", "path": "/v1/a%2F*"},
                   "action": {"mapRemote": "https://destination.test"}}
        literal = dict(mapping, id="literal", match=mapping["match"] | {"host": "api.example.test"})
        url = "https://api.example.test/v1/a%2Fb?view=full"
        exact = dict(mapping, id="exact", match={"kind": "exact", "method": "POST", "url": url})
        executable = "/Applications/Parcel.app/Contents/MacOS/Parcel"
        app = dict(mapping, id="app", scope="appPath", executablePath=executable)
        flow = SimpleNamespace(client_conn=SimpleNamespace(id="client"),
                               request=SimpleNamespace(first_line_format="relative", is_http2=False, stream=True))
        target = (b"POST", url.encode(), "https", "api.example.test", 443, b"/v1/a%2Fb")
        mapped = []
        self.addon.map_remote = lambda _, rule: mapped.append(rule.id)

        def select(target=target):
            mapped.clear()
            self.addon.apply_web_header_rule(flow, target, simulation_eligible=False)
            return mapped[0] if mapped else None

        self.install(mapping, literal, exact, app)
        self.assertEqual(select(), "exact")
        self.install(exact, literal, mapping, app)
        self.assertEqual(select(), "exact")
        self.addon.clients["client"] = bridge.ClientState(verified_executable=executable)
        self.assertEqual(select(), "app")
        self.addon.clients["client"] = bridge.ClientState(verified_executable="/usr/bin/curl")
        self.assertEqual(select(), "exact")

        self.install(mapping, literal)
        self.assertEqual(select(), "literal")
        self.assertEqual(select((b"PATCH", b"https://other.example.test/v1/a%2Fb", "https", "other.example.test", 443,
                                 b"/v1/a%2Fb")), "map")
        for host, port, path in (("api.example.test", 443, b"/v1/a%2fb"), ("api.example.test", 443, b"/v1/a/b"),
                                 ("example.test", 443, target[-1]), (None, 443, target[-1]),
                                 ("api.example.test", 8443, target[-1])):
            with self.subTest(host=host, port=port, path=path):
                self.assertIsNone(select((*target[:3], host, port, path)))
        flow.request.first_line_format = "absolute"
        self.assertIsNone(select())

    def test_rewrite_shared_validation_vectors_and_web_scope(self):
        vectors = json.loads(self.swift_fixture.with_name("rewrite-rules.json").read_bytes())
        rule = self.pattern(str(uuid.uuid4()))
        del rule["app"]
        rule["scope"] = "anyApp"
        for rewrite in vectors["accepted"]:
            with self.subTest(rewrite=rewrite):
                self.install(dict(rule, action={"rewrite": rewrite}))
        shortest = dict(phase="request", kind="json", name="/é" + "é" * 2046 + "a", value="true", remove=False)
        self.assertEqual(len(shortest["name"].encode()), 4096)
        self.install(dict(rule, action={"rewrite": shortest}))
        installed = self.addon.saved_rules
        for rewrite in [*vectors["rejected"], dict(shortest, name=shortest["name"] + "a"),
                        dict(shortest, phase=[]), dict(shortest, kind={}), dict(shortest, extra=False)]:
            with self.subTest(rewrite=rewrite):
                answer = self.deliver(self.frame([dict(rule, action={"rewrite": rewrite})]))
                self.assertEqual(answer, {"id": "test", "ok": False, "error": "invalidRules"})
                self.assertIs(self.addon.saved_rules, installed)
        invalid = {"rewrite": shortest}
        for fields in (dict(self.pattern(rule["id"]), action=invalid),
                       dict(rule, action=invalid, localhostPort=8443), dict(rule, action=dict(invalid, **{"break": ["request"]}))):
            self.assertEqual(self.deliver(self.frame([fields])), {"id": "test", "ok": False, "error": "invalidRules"})
            self.assertIs(self.addon.saved_rules, installed)
        self.install(dict(rule, action=invalid, scope="appPath", executablePath="/Applications/Parcel.app/Contents/MacOS/Parcel"))

    def test_executable_rule_requires_an_absolute_executable_path(self):
        rule = {"id": "path-rule", "scope": "appPath", "executablePath": "/Applications/Parcel.app/Contents/MacOS/Parcel",
                "enabled": True, "match": {"kind": "exact", "method": "POST", "url": "https://parcel.test/orders"}}
        for action in ({"mock": {"status": 204, "headers": [], "body": ""}}, {"break": ["response"]},
                       {"mapRemote": "https://destination.test"}):
            self.install(dict(rule, action=action))
            self.assertEqual(self.addon.saved_rules[0].executable_path, rule["executablePath"])
        installed = self.addon.saved_rules
        rule["action"] = {"break": ["request"]}
        for changes in ({"scope": "anyApp"}, {"app": self.parcel}, {"localhostPort": 443},
                        {"executablePath": None}, {"executablePath": "Parcel"}, {"executablePath": "/app/../Parcel"},
                        {"executablePath": "/Applications//Parcel"}):
            with self.subTest(changes=changes):
                answer = self.deliver(self.frame([dict(rule, **changes)]))
                self.assertEqual(answer, {"id": "test", "ok": False, "error": "invalidRules"})
                self.assertIs(self.addon.saved_rules, installed)
        self.install(dict(rule, match=self.pattern("wildcard", host="*.example.test")["match"]))
        self.assertEqual(self.addon.saved_rules[0].match.host, "*.example.test")

    def test_only_enabled_rules_for_currently_granted_app_evidence_are_selected(self):
        self.install(dict(self.exact("disabled"), enabled=False), self.pattern("enabled"))
        self.assertEqual(self.selected(), "enabled")
        self.assertIsNone(self.selected(identity=self.curl, binding="unsigned"))
        self.assertIsNone(self.selected(binding=""))
        self.addon.policy = self.policy(revision=8, https=[])
        self.assertIsNone(self.selected())
        # An older named revision is accepted against current membership even without an app grant.
        self.install(self.pattern("saved"))
        self.assertIsNone(self.selected())
        self.addon.policy = self.policy(revision=9, team="ZZZZZ12345")
        self.assertIsNone(self.selected())
        self.assertEqual(self.selected(binding="ZZZZZ12345"), "saved")

    def test_pending_mock_identity_uses_file_content_without_transfer_name(self):
        def pending(name, body):
            reply = {"status": 200, "headers": [], "bodyFile": {
                "name": name, "bytes": len(body), "sha256": sha256(body).hexdigest(), "mode": "readOnly",
            }}
            fields = dict(self.exact("file"), action={"mock": reply})
            return bridge.SavedRule.parse(fields, self.addon.policy, allow_files=True).pending_action()

        first = "00000000-0000-4000-8000-000000000001"
        second = "00000000-0000-4000-8000-000000000002"
        original = pending(first, b"original")
        self.assertEqual(original, pending(second, b"original"))
        self.assertNotEqual(original, pending(second, b"modified"))

    def test_rejected_replacements_keep_previous_rules_and_cached_routes(self):
        original = self.mock(self.exact("keep"))
        original["route"] = {"addresses": ["192.0.2.10:443"]}
        self.install(original)
        before = self.addon.saved_rules
        valid = self.pattern("valid")
        for name, rule, error in (
            ("unknown identity", dict(valid, app="bundle:unknown"), "invalidRules"),
            ("noncanonical host", self.pattern("host", host="API.Example.test"), "invalidRules"),
            ("invalid host wildcard", self.pattern("host", host="api.*.example.test"), "invalidRules"),
            ("invalid scheme", self.pattern("scheme", scheme="ftp"), "invalidRules"),
            ("null scheme", self.pattern("scheme", scheme=None), "invalidRules"),
            ("bad port", self.pattern("port", port=65536), "invalidRules"),
            ("query in pattern", self.pattern("query", "/orders?q=1"), "invalidRules"),
            ("middle wildcard", self.pattern("wildcard", "/ord*ers"), "invalidRules"),
            ("malformed URL", self.exact("url", url="https://user@api.example.test/orders"), "invalidRules"),
            ("both actions", dict(valid, action={"break": ["request"], "mock": original["action"]["mock"]}), "invalidRules"),
            ("repeated phase", dict(valid, action={"break": ["request", "request"]}), "invalidRules"),
            ("route on breakpoint", dict(valid, route=original["route"]), "invalidRules"),
            ("bare IPv6", dict(original, route={"addresses": ["2001:db8::1:443"]}), "invalidRules"),
            ("address URL", dict(original, route={"addresses": ["http://192.0.2.10:443"]}), "invalidRules"),
            ("address port zero", dict(original, route={"addresses": ["192.0.2.10:0"]}), "invalidRules"),
            ("address hostname", dict(original, route={"addresses": ["example.test:443"]}), "invalidRules"),
            ("too many addresses", dict(original, route={"addresses": [f"192.0.2.{n}:443" for n in range(1, 10)]}), "tooLarge"),
            ("explicit HEAD body", self.mock(self.exact("head", method="HEAD")), "invalidRules"),
            ("body for 204", self.mock(valid, status=204), "invalidRules"),
            ("informational status", self.mock(valid, status=100), "invalidRules"),
            ("managed header", self.mock(valid, headers=[["Content-Length", "5"]]), "invalidRules"),
            ("line break header", self.mock(valid, headers=[["x-test", "a\rb"]]), "invalidRules"),
            ("unsupported charset", self.mock(valid, headers=[["Content-Type", "text/plain; charset=utf-16"]]), "invalidRules"),
            ("broken quote", self.mock(valid, headers=[["Content-Type", 'text/plain; charset="utf-8']]), "invalidRules"),
            ("duplicate charset", self.mock(valid, headers=[["Content-Type", "text/plain; charset=utf-8; CHARSET=ascii"]]), "invalidRules"),
            ("non-Swift whitespace", self.mock(valid, headers=[["Content-Type", "text/plain; charset=\u0085utf-8\u0085"]]), "invalidRules"),
            ("non-ASCII body", self.mock(valid, body="é", headers=[["Content-Type", "text/plain; charset=ascii"]]), "invalidRules"),
            ("too many headers", self.mock(valid, headers=[["x", "v"]] * 128), "tooLarge"),
            ("headers too large", self.mock(valid, headers=[["x", "v" * bridge.HEADER_LIMIT]]), "tooLarge"),
            ("body too large", self.mock(valid, body="é" * (bridge.BODY_LIMIT // 2 + 1)), "tooLarge"),
        ):
            with self.subTest(name=name):
                answer = self.deliver(self.frame([dict(valid, id="first"), rule]))
                self.assertEqual(answer, {"id": "test", "ok": False, "error": error})
                self.assertIs(self.addon.saved_rules, before)
        for frame, error in ((self.frame([valid, valid]), "invalidRules"),
                             (self.frame([valid], policyRevision=True), "invalidRules"),
                             (self.frame([valid], policyRevision=8), "policyNotInstalled")):
            self.assertEqual(self.deliver(frame), {"id": "test", "ok": False, "error": error})
            self.assertIs(self.addon.saved_rules, before)
        self.assertEqual(self.selected(), "keep")
        self.assertEqual(before[0].addresses, ("192.0.2.10:443",))
        self.install()
        self.assertEqual(self.addon.saved_rules, ())
        self.assertIsNone(self.selected())

    def test_mock_and_route_at_their_limits(self):
        rule = self.mock(self.exact("bounds"), body="é" * (bridge.BODY_LIMIT // 2),
                         headers=[["x", "v"]] * 126 + [["y", "v" * (bridge.HEADER_LIMIT - 32 - 126 * 10 - 9)]])
        addresses = [f"192.0.2.{n}:443" for n in range(1, bridge.RULE_ROUTE_LIMIT + 1)]
        self.install(dict(rule, route={"addresses": addresses}))
        installed, = self.addon.saved_rules
        self.assertEqual(len(installed.mock.body), bridge.BODY_LIMIT)
        self.assertEqual(len(installed.mock.headers), 127)
        self.assertEqual(installed.addresses, tuple(addresses))

    def test_map_destination_path_validation_keeps_the_published_set_on_refusal(self):
        port = 31005
        self.addon.policy = bridge.Policy.parse({
            "revision": 7, "system": False, "paused": False, "development": True,
            "apps": [{"app": self.parcel, "roots": ["/Applications/Parcel.app"], "binding": self.team,
                      "developmentCode": {"path": "/Applications/Parcel.app/Contents/MacOS/Parcel", "cdHash": "a" * 40}}],
            "httpsApps": [], "httpsDomains": [], "localhostPorts": {self.parcel: port},
        })
        origin = {"mapRemote": "https://localhost:41005"}
        rule = dict(self.exact("map", method="POST", url=f"http://localhost:{port}/orders?"),
                    action=origin, localhostPort=port)
        self.install(rule)
        self.assertIsNone(self.addon.saved_rules[0].destination_path)
        for value in ("/", "/a//b/", "/dev/a%2Fb/%3f/%23/%25/%C3%A9/", "/AZaz09._~!$&'()*+,;=:@/-", "/" + "a" * 4095):
            with self.subTest(accepted=value):
                self.install(dict(rule, action=dict(origin, destinationPath=value)))
                self.assertEqual(self.addon.saved_rules[0].destination_path, value.encode("ascii"))
        before = self.addon.saved_rules
        bindings = self.addon.saved_rule_bindings
        invalid = (None, 1, True, [], {}, "", "relative", "//host/a", "https://host/a", "/p?", "/p#", "/a\\b",
                   "/a b", "/a\t", "/a\n", "/a\0", "/\x7f", "/café", "/a[1]", "/p%", "/p%2", "/p%GG", "/" + "a" * 4096)
        actions = [dict(origin, destinationPath=value) for value in invalid] + [
            {"destinationPath": "/"}, {"break": ["request"], "destinationPath": "/"},
            dict(origin, destinationPath="/", extra=True),
        ]
        for action in actions:
            with self.subTest(refused=action):
                answer = self.deliver(self.frame([dict(rule, id="first"), dict(rule, action=action)]))
                self.assertEqual(answer, {"id": "test", "ok": False, "error": "invalidRules"})
                self.assertIs(self.addon.saved_rules, before)
                self.assertIs(self.addon.saved_rule_bindings, bindings)

    def test_mock_charset_accepts_swift_latin1_whitespace(self):
        value = 'text/plain;\u00a0charset\u00a0=\u00a0"utf-8"\u00a0'
        rule = self.mock(self.exact("whitespace"), body="é", headers=[["Content-Type", value]])
        self.install(rule)
        self.assertEqual(self.addon.saved_rules[0].mock.headers, ((b"Content-Type", value.encode("latin1")),))

    def test_batch_and_frame_limits_and_the_retired_pid_command(self):
        # The retired PID scope's command, rules by key with no policy revision, is refused.
        pid_rule = b'{"v":1,"id":"pid","type":"setRules","rules":[{"key":"' + b"0" * 64 + b'","phases":["response"]}]}\n'
        self.assertEqual(self.deliver(pid_rule), {"id": "pid", "ok": False, "error": "invalidRules"})
        self.addon.policy = None
        self.assertEqual(self.deliver(self.frame([])), {"id": "test", "ok": False, "error": "policyNotInstalled"})
        self.addon.policy = self.policy()
        batch = [self.pattern(f"rule-{n}") for n in range(64)]
        self.install(*batch)
        self.assertEqual(len(self.addon.saved_rules), 64)
        prior = self.addon.saved_rules
        answer = self.deliver(self.frame([*batch, self.pattern("rule-64")]))
        self.assertEqual(answer, {"id": "test", "ok": False, "error": "tooLarge"})
        self.assertIs(self.addon.saved_rules, prior)
        max_body = self.mock(self.exact("largest", url=self.url), body="é" * (bridge.BODY_LIMIT // 2))
        remaining = bridge.COMMAND_LIMIT - len(self.frame([max_body]))
        max_body["match"]["url"] += "x" * remaining
        accepted = self.frame([max_body])
        self.assertEqual(len(accepted), bridge.COMMAND_LIMIT)
        self.assertEqual(self.deliver(accepted), {"id": "test", "ok": True})
        installed = self.addon.saved_rules
        max_body["match"]["url"] += "x"
        self.assertEqual(self.deliver(self.frame([max_body])), {"id": "test", "ok": False, "error": "oversizedCommand"})
        self.assertIs(self.addon.saved_rules, installed)


if __name__ == "__main__":
    unittest.main()
