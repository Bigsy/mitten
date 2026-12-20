"""Single edits against the pinned runtime's real message objects."""
from pathlib import Path
import sys
from types import SimpleNamespace
import unittest
from unittest.mock import patch
import uuid

from mitmproxy import http

with patch.object(sys, "path", [str(Path(__file__).resolve().parents[1] / "Engine"), *sys.path]):
    from mitten_all_apps import AllAppsBridge
    from mitten_common import FRAME_LIMIT
    from mitten_policy import Policy
    from mitten_rules import BODY_LIMIT, RewriteSkipped, RuleRewrite, SavedRule


def rewrite(kind, name, value="", *, phase="request", remove=False):
    return RuleRewrite.parse(dict(kind=kind, name=name, value=value, phase=phase, remove=remove))


class RewriteTests(unittest.TestCase):
    def request(self, raw=b"", fields=()):
        return http.Request.make("POST", "http://example.test/p", raw, list(fields))

    def test_header_changes_only_the_selected_occurrence(self):
        request = self.request(fields=[(b"X-One", b"a"), (b"X-fLaG", b"old"), (b"X-One", b"b")])
        edit = rewrite("header", "X-Flag", "é")
        updated, evidence = edit.prepare(request, b"POST")
        self.assertEqual(evidence, dict(phase="request", kind="header", name="X-Flag", before="old", after="é"))
        self.assertEqual(updated.headers.fields, tuple((key, b"\xe9" if key == b"X-fLaG" else value)
                                                       for key, value in request.headers.fields))
        self.assertIn((b"X-fLaG", b"old"), request.headers.fields)
        request.headers.add("Connection", "x-flag")
        with self.assertRaisesRegex(RewriteSkipped, "connectionHeader"):
            edit.prepare(request, b"POST")
        del request.headers["Connection"]
        request.headers.add("X-Flag", "second")
        with self.assertRaisesRegex(RewriteSkipped, "ambiguousTarget"):
            edit.prepare(request, b"POST")

    def test_query_preserves_raw_target_and_escaped_key(self):
        request = self.request()
        path = b"/a%2Fb?keep=%2f+%3B&&f%6cag&last=&"
        request.data.path = path
        request.mitten_target = (b"http", b"ExAmPlE.test:80", path)
        updated, evidence = rewrite("query", "flag", "a+b /é").prepare(request, b"POST")
        expected = b"/a%2Fb?keep=%2f+%3B&&f%6cag=a%2Bb%20%2F%C3%A9&last=&"
        self.assertEqual(updated.data.path, expected)
        self.assertEqual(updated.mitten_target, (b"http", b"ExAmPlE.test:80", expected))
        self.assertEqual(request.data.path, path)
        self.assertEqual((evidence["before"], evidence["after"]), ("", "=a%2Bb%20%2F%C3%A9"))
        removed, evidence = rewrite("query", "flag", remove=True).prepare(updated, b"POST")
        self.assertEqual(removed.data.path, b"/a%2Fb?keep=%2f+%3B&&last=&")
        self.assertNotIn("after", evidence)

    def test_query_skips_missing_duplicate_and_ambiguous_delimiters(self):
        request = self.request()
        for query, reason in ((b"?Flag=0", "missingTarget"), (b"?flag=1&f%6cag=2", "ambiguousTarget"),
                              (b"?flag=1&other=%G1", "invalidQuery"), (b"?flag=1;flag=2", "invalidQuery")):
            with self.subTest(query=query):
                request.data.path = b"/p" + query
                with self.assertRaisesRegex(RewriteSkipped, reason):
                    rewrite("query", "flag", "a").prepare(request, b"POST")
                self.assertEqual(request.data.path, b"/p" + query)

    def test_json_splices_member_and_preserves_large_number_spelling(self):
        raw = b'{"features" : {"a~b/c": 9007199254740993 }, "number": -1.200e+400 }\n'
        request = self.request(raw, [(b"Content-Type", b'application/vnd.mitten+json; charset="utf-8"')])
        updated, evidence = rewrite("json", "/features/a~0b~1c", '  {"n": 1e-400} \n').prepare(request, b"POST")
        self.assertEqual((evidence["before"], evidence["after"]), ("9007199254740993", '{"n": 1e-400}'))
        self.assertEqual(updated.raw_content, raw.replace(b"9007199254740993", b'{"n": 1e-400}'))
        self.assertEqual(updated.headers["content-length"], str(len(updated.raw_content)))
        self.assertEqual(request.raw_content, raw)

    def test_json_removes_first_last_or_only_member_with_its_separator(self):
        for raw, expected in ((b'{  "x" : true  ,  "y" : 2 }', b'{    "y" : 2 }'),
                              (b'{  "y" : 2  ,  "x" : true }', b'{  "y" : 2   }'),
                              (b'{  "x" : true }', b'{   }')):
            with self.subTest(raw=raw):
                request = self.request(raw, [(b"Content-Type", b"application/json")])
                updated, evidence = rewrite("json", "/x", remove=True).prepare(request, b"POST")
                self.assertEqual(updated.raw_content, expected)
                self.assertNotIn("after", evidence)

    def test_json_refuses_malformed_duplicates_array_traversal_and_bindings(self):
        edit = rewrite("json", "/x/a", "true")
        for raw, extra, reason in (
                (b'{"x":{"a":0},"other":[{"n":1,"\\u006e":2}]}', (), "invalidJSON"),
                (b'{"x":{"a":0},"other":"\\ud800"}', (), "invalidJSON"),
                (b'{"x":{"a":0},"other":+0}', (), "invalidJSON"),
                (b'{"x":[{"a":0}]}', (), "missingTarget"),
                (b'{"x":{"a":0}}', [(b"content-encoding", b"gzip")], "unsupportedEncoding"),
                (b'{"x":{"a":0}}', [(b"content-digest", b"sha-256=:foo:")], "bodyBound"),
                (b'{"x":{"a":0}}', [(b"Trailer", b"X-Result")], "trailers"),
                (b'{"x":{"a":0}}', [(b"Content-Type", b"application/json")], "unsupportedMediaType")):
            with self.subTest(raw=raw, extra=extra):
                request = self.request(raw, [(b"Content-Type", b"application/json"), *extra])
                original = request.raw_content
                with self.assertRaisesRegex(RewriteSkipped, reason):
                    edit.prepare(request, b"POST")
                self.assertEqual(request.raw_content, original)

    def test_json_preserves_response_validators_and_partial_representations(self):
        edit = rewrite("json", "/flag", "true", phase="response")
        for status, extra in ((200, [(b"ETag", b'"original"')]), (200, [(b"Last-Modified", b"Wed, 21 Oct 2015 07:28:00 GMT")]),
                              (206, [(b"Content-Range", b"bytes 0-13/100")]), (206, [])):
            with self.subTest(status=status, extra=extra):
                response = http.Response.make(status, b'{"flag":false}', [(b"Content-Type", b"application/json"), *extra])
                with self.assertRaisesRegex(RewriteSkipped, "bodyBound"):
                    edit.prepare(response, b"GET")
                self.assertEqual(response.raw_content, b'{"flag":false}')
                self.assertTrue(all(pair in response.headers.fields for pair in extra))

    def test_status_preserves_body_and_skips_partial_and_bodyless_replies(self):
        edit = rewrite("status", "", "503", phase="response")
        response = http.Response.make(200, b"body", [(b"X-Flag", b"yes")])
        updated, evidence = edit.prepare(response, b"GET")
        self.assertEqual((updated.status_code, updated.reason, updated.raw_content), (503, "Service Unavailable", b"body"))
        self.assertEqual((evidence["before"], evidence["after"]), ("200", "503"))
        self.assertEqual(updated.headers.fields, response.headers.fields)
        for method, status, extra in ((b"HEAD", 200, []), (b"GET", 206, []), (b"GET", 304, []),
                                      (b"GET", 416, [(b"Content-Range", b"bytes */100")])):
            with self.subTest(method=method, status=status):
                with self.assertRaisesRegex(RewriteSkipped, "unsupportedMessage"):
                    edit.prepare(http.Response.make(status, b"", extra), method)

    def test_skips_incomplete_streams_and_original_values_too_large_to_show(self):
        request = self.request(fields=[(b"X-Flag", b"\xe9" * (BODY_LIMIT // 2 + 1))])
        edit = rewrite("header", "X-Flag", "short")
        with self.assertRaisesRegex(RewriteSkipped, "tooLarge"):
            edit.prepare(request, b"POST")
        request.data.path = b"/p?flag=" + b"a" * BODY_LIMIT
        with self.assertRaisesRegex(RewriteSkipped, "tooLarge"):
            rewrite("query", "flag", "short").prepare(request, b"POST")
        request.raw_content = None
        with self.assertRaisesRegex(RewriteSkipped, "incomplete"):
            edit.prepare(request, b"POST")
        request.stream = True
        with self.assertRaisesRegex(RewriteSkipped, "streamed"):
            edit.prepare(request, b"POST")

    def test_listener_rotation_and_frame_limit_never_commit_a_rewrite(self):
        addon = AllAppsBridge()
        addon.policy = Policy.parse(dict(revision=1, apps=[], httpsApps=[], httpsDomains=[], system=False, paused=False))
        rule = SavedRule.parse({"id": str(uuid.uuid4()), "scope": "anyApp", "enabled": True,
                                "match": {"kind": "exact", "method": "POST", "url": "http://example.test/p"},
                                "action": {"rewrite": dict(kind="status", phase="response", name="", value="503", remove=False)}},
                               addon.policy)
        addon.saved_rules = (rule,)
        addon.is_listener = lambda _: True
        addon.active_listener = lambda _: True
        request = self.request()
        response = http.Response.make(200, b"fixture")
        flow = SimpleNamespace(request=request, response=response, metadata={}, client_conn=SimpleNamespace(id="client", tls=False))
        addon.listener_clients["client"] = {"generation": addon.listener_generation}

        def snapshot(current):
            return {"status": current.response.status_code, "response": {"headers": []}}

        addon.listener_generation += 1
        fields = addon.rewrite_fields(flow, rule, "response", snapshot)
        self.assertEqual(fields["rewriteEvidence"]["reason"], "ruleRevoked")
        self.assertIs(flow.response, response)

        addon.listener_clients["client"]["generation"] = addon.listener_generation
        fields = addon.rewrite_fields(flow, rule, "response", lambda current: dict(snapshot(current), url="a" * FRAME_LIMIT))
        self.assertEqual(fields["rewriteEvidence"]["reason"], "tooLarge")
        self.assertIs(flow.response, response)

        fields = addon.rewrite_fields(flow, rule, "response", snapshot)
        self.assertEqual((fields["status"], fields["rewriteEvidence"]["after"]), (503, "503"))
        self.assertEqual(flow.response.status_code, 503)

    def test_request_eligibility_is_measured_before_rules_produce_a_response(self):
        addon = AllAppsBridge()
        addon.policy = Policy.parse(dict(revision=1, apps=[], httpsApps=[], httpsDomains=[], system=False, paused=False))
        rule = SavedRule.parse({"id": str(uuid.uuid4()), "scope": "anyApp", "enabled": True,
                                "match": {"kind": "exact", "method": "POST", "url": "http://example.test/p"},
                                "action": {"mock": dict(status=503, body="local", headers=[])}}, addon.policy)
        addon.saved_rules = (rule,)
        addon.any_app_rule_target = lambda _: (b"POST", b"http://example.test/p", "http", "example.test", 80, b"/p")
        addon.store_body = lambda *_: None
        sent = []
        addon.send = lambda kind, **fields: sent.append((kind, fields))

        early_response = http.Response.make(409, b"already answered")
        flow = SimpleNamespace(id=str(uuid.uuid4()), request=self.request(), response=early_response,
                               metadata={}, client_conn=SimpleNamespace(id="client", tls=False))
        addon.request(flow)
        self.assertIs(flow.response, early_response)
        self.assertNotIn("anyAppMockEligible", sent[-1][1])

        flow.response = None
        addon.request(flow)
        self.assertEqual(flow.response.status_code, 503)
        self.assertTrue(sent[-1][1]["anyAppMockEligible"])
