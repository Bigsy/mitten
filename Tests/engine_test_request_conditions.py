"""Request conditions against the pinned runtime's request objects and raw fields."""
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

from mitmproxy import http

with patch.object(sys, "path", [str(Path(__file__).resolve().parents[1] / "Engine"), *sys.path]):
    import mitten_conditions as conditions
    from mitten_common import CommandError
    from mitten_conditions import RequestEvidence, RuleConditions


def item(source, name, comparison, value=None):
    fields = dict(source=source, name=name, comparison=comparison)
    if value is not None:
        fields["value"] = value
    return fields


def group(*items, mode="all"):
    return RuleConditions.parse(dict(mode=mode, items=list(items)))


class ConditionParsingTests(unittest.TestCase):
    def test_invalid_shape_names_operators_values_and_controls(self):
        good = item("header", "X-Flag", "equals", "")
        invalid_items = [None, False, [], {}, dict(good, source="path"), dict(good, comparison="matches"),
                         dict(good, name=""), dict(good, name="Bad Header"), dict(good, name="é"),
                         dict(good, name="x" * 257), dict(good, value=None), dict(good, value=1),
                         dict(good, value="é" * 257), dict(good, value="\ud800"), dict(good, value="\x7f"),
                         dict(good, value="\u0085"), dict(good, value="€"), dict(good, extra=True), dict(good, comparison="exists"), dict(good, comparison="contains"),
                         item("query", "a\0", "exists"), item("query", "é" * 129, "missing"),
                         item("header", "X-Flag", "equals")]
        for bad in invalid_items:
            with self.subTest(bad=bad), self.assertRaisesRegex(CommandError, "invalidRules"):
                group(bad)
        for bad in (None, [], {}, dict(mode="xor", items=[good]), dict(mode="all", items=[]),
                    dict(mode="any", items=[good] * 9), dict(mode="all", items=[good], extra=True),
                    dict(mode="all", items=good)):
            with self.subTest(bad=bad), self.assertRaisesRegex(CommandError, "invalidRules"):
                RuleConditions.parse(bad)
        self.assertEqual(len(group(*([good] * 8)).items), 8)
        self.assertIsNotNone(group(item("query", "é" * 128, "equals", "é" * 256)))

    def test_strict_path_grammar_and_limits(self):
        for path in ("$", "$.operationName", "$.foo_bar9[0].a[999999]", "$" + ".x" * 32):
            with self.subTest(path=path):
                self.assertTrue(group(item("json", path, "exists")).requires_body)
        for path in ("abc", "$.9a", "$.é", "$.x-y", "$.", "$..a", "$[01]", "$[-1]", "$[1000000]",
                     "$[]", "$[1.2]", "$['a']", '$["a"]', "$.a[*]", "$" + ".x" * 33):
            with self.subTest(path=path), self.assertRaisesRegex(CommandError, "invalidRules"):
                group(item("json", path, "exists"))

    def test_strict_decimal_grammar_and_limits(self):
        for value in ("-0", "0.0", "1e+10000", "0.0001E-10000", "9" * 64, "-100.005"):
            with self.subTest(value=value):
                self.assertIsNotNone(group(item("query", "n", "greaterThan", value)))
        for value in ("", "1 ", " 1", "+1", "01", "-.1", "1.", "1e", "1e+", "1e10001", "1e-10001",
                      "NaN", "Infinity", "١", "0x12", "9" * 65, "1_000"):
            with self.subTest(value=value), self.assertRaisesRegex(CommandError, "invalidRules"):
                group(item("json", "$.n", "lessThan", value))


class ConditionEvidenceTests(unittest.TestCase):
    def request(self, *, path=b"/", body=b"", fields=()):
        request = http.Request.make("POST", "http://example.test/", body, list(fields))
        request.data.path = path
        return request

    def json_request(self, body, fields=((b"Content-Type", b"application/json"),)):
        return self.request(body=body, fields=fields)

    def evidence(self, request):
        evidence = RequestEvidence(request)
        evidence.complete(request)
        return evidence

    def matches(self, evidence, source, name, comparison, value=None):
        return group(item(source, name, comparison, value)).evaluate(evidence)

    def test_repeated_headers_ascii_names_and_literal_values(self):
        request = self.request(fields=[(b"X-Flag", b"a"), (b"x-FLAG", b"b\xe9"), (b"X-Empty", b""),
                                       (b"X-Utf8", b"\xc3\xa9")])
        evidence = self.evidence(request)
        for name, comparison, value, expected in (
                ("x-flag", "equals", "a", True), ("X-FLAG", "equals", "bé", True),
                ("x-flag", "contains", "é", True), ("x-flag", "equals", "A", False),
                ("x-flag", "notEquals", "a", False), ("x-flag", "notEquals", "bé", False),
                ("x-flag", "notEquals", "c", True), ("authorization", "missing", None, True),
                ("authorization", "notEquals", "a", False), ("x-empty", "exists", None, True),
                ("x-empty", "equals", "", True), ("x-empty", "missing", None, False),
                ("x-utf8", "equals", "Ã©", True), ("x-utf8", "equals", "é", False)):
            with self.subTest(name=name, comparison=comparison, value=value):
                self.assertIs(self.matches(evidence, "header", name, comparison, value), expected)

    def test_repeated_query_literal_percent_encoding_and_unicode(self):
        request = self.request(path=b"/orders?fl%61g=a&flag=b&Flag=c&a+b=%252B&caf%C3%A9=%C3%A9"
                                    b"&cafe%CC%81=e%CC%81&empty&empty2=&escaped=%3B%26%3D&value=a=b")
        evidence = self.evidence(request)
        for name, comparison, value, expected in (
                ("flag", "equals", "a", True), ("flag", "equals", "b", True), ("flag", "equals", "c", False),
                ("Flag", "equals", "c", True), ("flag", "notEquals", "c", True), ("flag", "notEquals", "b", False),
                ("a+b", "equals", "%2B", True), ("a b", "missing", None, True),
                ("café", "equals", "é", True), ("cafe\u0301", "equals", "é", False),
                ("cafe\u0301", "equals", "e\u0301", True), ("empty", "equals", "", True),
                ("empty2", "exists", None, True), ("escaped", "equals", ";&=", True),
                ("value", "equals", "a=b", True)):
            with self.subTest(name=name, comparison=comparison, value=value):
                self.assertIs(self.matches(evidence, "query", name, comparison, value), expected)
        self.assertTrue(self.matches(self.evidence(self.request()), "query", "missing", "missing"))

    def test_bad_query_or_headers_never_imply_missing(self):
        for path in (b"/?a=1&bad=%", b"/?a=1&bad=%0G", b"/?a=1&bad=%ff", b"/?a=1;x=2",
                     b"/?a=1#fragment", b"/?a=1&bad=\xff", b"/?a=" + b"x" * conditions.FRAME_LIMIT,
                     b"/?a=1" + b"&b=" * conditions.FIELD_LIMIT):
            with self.subTest(path=path[:100]):
                evidence = self.evidence(self.request(path=path))
                self.assertFalse(self.matches(evidence, "query", "missing", "missing"))
                self.assertFalse(self.matches(evidence, "query", "a", "notEquals", "2"))
                self.assertFalse(self.matches(evidence, "query", "a", "equals", "1"))
        for fields in ([(b"Bad Name", b"x")], [(b"X-Bad", b"\x00")], [(b"X-Huge", b"x" * conditions.FRAME_LIMIT)],
                       [(b"X-Repeated", b"")] * conditions.FIELD_LIMIT):
            evidence = self.evidence(self.request(fields=fields))
            self.assertFalse(self.matches(evidence, "header", "Authorization", "missing"))

    def test_original_request_snapshot_and_single_json_parse(self):
        request = self.json_request(b'{"operationName":"ShipOrder","quantity":101}',
                                    [(b"Content-Type", b"application/json"), (b"X-Flag", b"original")])
        request.mitten_target = (b"http", b"example.test", b"/graphql?mode=original")
        evidence = RequestEvidence(request)
        self.assertIsNone(self.matches(evidence, "json", "$.operationName", "equals", "ShipOrder"))
        evidence.complete(request)
        request.headers["X-Flag"] = "changed"
        request.mitten_target = (b"http", b"example.test", b"/graphql?mode=changed")
        request.raw_content = b'{"operationName":"DifferentOperation","quantity":1}'
        evidence.complete(request)
        with patch.object(conditions, "json_document", wraps=conditions.json_document) as parse:
            self.assertTrue(group(item("json", "$.operationName", "equals", "ShipOrder"),
                                  item("json", "$.quantity", "greaterThan", "100")).evaluate(evidence))
            self.assertTrue(self.matches(evidence, "json", "$.operationName", "contains", "Ship"))
            self.assertEqual(parse.call_count, 1)
        self.assertTrue(self.matches(evidence, "header", "X-Flag", "equals", "original"))
        self.assertTrue(self.matches(evidence, "query", "mode", "equals", "original"))

    def test_json_values_paths_presence_and_exact_numeric_comparison(self):
        evidence = self.evidence(self.json_request(
            b'{"a":[{"name":"value","null":null,"truth":true,"false":false}],"num":9007199254740993,'
            b'"fraction":1.200e+400,"small":1e-10000,"string":"101","huge":1e10001,"other":{}}'))
        for path, comparison, value, expected in (
                ("$.a[0].name", "equals", "value", True), ("$.a[0].null", "exists", None, True),
                ("$.a[0].null", "equals", "null", True), ("$.a[0].null", "notEquals", "null", False),
                ("$.a[0].truth", "equals", "true", True), ("$.a[0].false", "equals", "false", True),
                ("$.a[1]", "missing", None, True), ("$.notPresent", "missing", None, True),
                ("$.notPresent", "notEquals", "0", False), ("$.a.foo", "missing", None, False),
                ("$.num.foo", "missing", None, False), ("$.a", "exists", None, True),
                ("$.a", "notEquals", "[]", False), ("$.other", "missing", None, False),
                ("$", "exists", None, True), ("$", "contains", "a", False),
                ("$.num", "greaterThan", "9007199254740992", True),
                ("$.num", "lessThan", "9007199254740994", True),
                ("$.num", "greaterThan", "9007199254740993.000000000000000000001", False),
                ("$.fraction", "equals", "1.200e+400", True), ("$.fraction", "equals", "1.2e400", False),
                ("$.fraction", "greaterThan", "1.199e400", True), ("$.small", "greaterThan", "0", True),
                ("$.string", "greaterThan", "100", False), ("$.huge", "greaterThan", "0", False),
                ("$.huge", "equals", "1e10001", True)):
            with self.subTest(path=path, comparison=comparison, value=value):
                self.assertIs(self.matches(evidence, "json", path, comparison, value), expected)
        array = self.evidence(self.json_request(b'[{"method":"createPatient"}]'))
        self.assertTrue(self.matches(array, "json", "$[0].method", "equals", "createPatient"))

    def test_numeric_headers_and_query_repeated_values(self):
        request = self.request(path=b"/?price=+100&price=9007199254740993&price=1e10001",
                               fields=[(b"X-Rate", b"1e-10000"), (b"X-Rate", b" 2")])
        evidence = self.evidence(request)
        self.assertTrue(self.matches(evidence, "query", "price", "greaterThan", "9007199254740992"))
        self.assertFalse(self.matches(evidence, "query", "price", "lessThan", "0"))
        self.assertFalse(self.matches(evidence, "query", "price", "greaterThan", "9007199254740993"))
        self.assertTrue(self.matches(evidence, "header", "X-Rate", "greaterThan", "0"))
        self.assertTrue(self.matches(evidence, "header", "X-Rate", "lessThan", "2e-10000"))
        self.assertFalse(self.matches(evidence, "header", "X-Rate", "greaterThan", "1"))

    def test_invalid_or_unavailable_json_never_implies_missing(self):
        malformed = (b'{"x":1,"other":{"a":1,"\\u0061":2}}', b'{"x":1,"x":2}', b'{"x":1,"bad":"\\ud800"}',
                     b'{"x":1,"bad":"\xff"}', b'{"x":1,"bad":NaN}', b'{"x":1} trailing', b'{"x":1',
                     b'null', b'"text"', b'1', b'{} {}', b'[' * 65 + b']' * 65,
                     b'{"large":"' + b'x' * conditions.JSON_BODY_LIMIT + b'"}')
        for raw in malformed:
            with self.subTest(raw=raw[:100]):
                evidence = self.evidence(self.json_request(raw))
                self.assertFalse(self.matches(evidence, "json", "$.nope", "missing"))
                self.assertFalse(self.matches(evidence, "json", "$.x", "notEquals", "2"))
        for extra in ([(b"Content-Encoding", b"gzip")], [(b"Content-Type", b"application/json")],
                      [(b"Trailer", b"X-Trailer")], [(b"Transfer-Encoding", b"gzip")]):
            request = self.json_request(b'{"x":1}', [(b"Content-Type", b"application/json"), *extra])
            evidence = RequestEvidence(request)
            self.assertFalse(self.matches(evidence, "json", "$.nope", "missing"))
            evidence.complete(request)
            self.assertFalse(self.matches(evidence, "json", "$.x", "notEquals", "2"))
        for invalid in (b"application/javascript", b"text/json", b"application/json; charset=ascii",
                        b"application/json; charset=latin-1", b"application/json; charset=\"utf-8",
                        b"application/json; charset=utf-8; CHARSET=utf-8", b"application/json; broken"):
            request = self.json_request(b'{"x":1}', [(b"Content-Type", invalid)])
            self.assertFalse(self.matches(self.evidence(request), "json", "$.nope", "missing"))
        for accepted in (b"application/json", b"Application/vnd.mitten+JSON ; charset=\"UTF-8\"",
                         b"application/json;other=\"a;b\" ; charset = utf8"):
            request = self.json_request(b'{"x":1}', [(b"Content-Type", accepted), (b"content-encoding", b"identity")])
            self.assertTrue(self.matches(self.evidence(request), "json", "$.x", "equals", "1"))

    def test_stream_incomplete_and_length_limits(self):
        for length in ("99999999999999", "1", "0", "+7", "bad"):
            request = self.json_request(b'{"x":1}')
            request.headers["Content-Length"] = length
            evidence = RequestEvidence(request)
            self.assertFalse(self.matches(evidence, "json", "$.x", "exists"))
        for incomplete in (None, b'{"x":1}', b'{"x":2}'):
            request = self.json_request(b'{"x":1}')
            request.headers["Content-Length"] = "9"
            evidence = RequestEvidence(request)
            self.assertIsNone(self.matches(evidence, "json", "$.x", "exists"))
            request.raw_content = incomplete
            evidence.complete(request)
            self.assertFalse(self.matches(evidence, "json", "$.nope", "missing"))
        request = self.json_request(b'{"x":1}')
        evidence = RequestEvidence(request)
        request.stream = True
        evidence.complete(request)
        self.assertFalse(self.matches(evidence, "json", "$.x", "exists"))
        self.assertFalse(self.matches(RequestEvidence(request), "json", "$.nope", "missing"))
        raw = b'{"large":"' + b'x' * (conditions.JSON_BODY_LIMIT - 12) + b'"}'
        self.assertEqual(len(raw), conditions.JSON_BODY_LIMIT)
        self.assertTrue(self.matches(self.evidence(self.json_request(raw)), "json", "$.large", "exists"))

    def test_all_any_three_state_and_unavailable_source(self):
        request = self.json_request(b'{"x":1}', [(b"Content-Type", b"application/json"), (b"X-Flag", b"ready")])
        evidence = RequestEvidence(request)
        body = item("json", "$.x", "equals", "1")
        yes = item("header", "X-Flag", "equals", "ready")
        no = item("header", "X-Flag", "equals", "no")
        pending = group(yes, body)
        rejected = group(body, no)
        self.assertIsNone(pending.evaluate(evidence))
        self.assertFalse(rejected.evaluate(evidence))
        self.assertIn(pending, evidence.results)
        self.assertTrue(group(body, yes, mode="any").evaluate(evidence))
        self.assertIsNone(group(no, body, mode="any").evaluate(evidence))
        request.stream = True
        evidence.complete(request)
        self.assertNotIn(pending, evidence.results)
        self.assertIs(evidence.results[rejected], False)
        self.assertFalse(pending.evaluate(evidence))
        self.assertTrue(group(body, yes, mode="any").evaluate(evidence))
        self.assertFalse(group(no, body, mode="any").evaluate(evidence))


if __name__ == "__main__":
    unittest.main()
