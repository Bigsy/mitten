"""Shared vectors for rules both the app and the engine implement (Tests/Vectors).

The engine is loaded as the other unit tests load it. The app's limits are read from its Swift source, so
this suite notices when one side changes a limit without the other.
"""
import ast
import json
from pathlib import Path
import re
import sys
import unittest
from unittest.mock import patch

if __package__:
    from .bridge_test_support import ROOT, load_bridge
else:
    with patch.object(sys, "path", [str(Path(__file__).resolve().parent), *sys.path]):
        from bridge_test_support import ROOT, load_bridge

bridge, _ = load_bridge("mitten_events_vectors")
VECTORS = ROOT / "Tests/Vectors"

# Each shared limit: the engine's constant, then the Swift file and the static constant that mirror it.
LIMITS = {
    "mockEditableBytes": ("MOCK_EDITABLE_LIMIT", "Mitten/Model/SavedMockBodyStore.swift", "editableLimit"),
    "mockBodyBytes": ("MOCK_FILE_LIMIT", "Mitten/Model/SavedMockBodyStore.swift", "bodyLimit"),
    "rules": ("RULE_LIMIT", "Mitten/Model/SavedMockBodyStore.swift", "ruleLimit"),
    "commandBytes": ("COMMAND_LIMIT", "Mitten/Capture/EngineControl.swift", "commandLimit"),
    "policyIdentities": ("POLICY_IDENTITIES", "Mitten/Capture/CapturePolicy.swift", "identityLimit"),
    "policyRoots": ("POLICY_ROOTS", "Mitten/Capture/CapturePolicy.swift", "rootLimit"),
    "policyDomains": ("POLICY_DOMAINS", "Mitten/Capture/CapturePolicy.swift", "domainLimit"),
    "policyWatchedPorts": ("POLICY_WATCHED_PORTS", "Mitten/Capture/CapturePolicy.swift", "watchedPortLimit"),
    "routingBytes": ("ROUTING_LIMIT", "Mitten/Capture/CapturePolicy.swift", "routingLimit"),
}


def vectors(name):
    return json.loads((VECTORS / name).read_text())


def integer(expression):
    """The value of a constant integer expression such as `4 << 20` or `64 * 1024`, without eval."""
    def value(node):
        if isinstance(node, ast.Constant) and type(node.value) is int:
            return node.value
        if isinstance(node, ast.BinOp) and isinstance(node.op, (ast.LShift, ast.Mult)):
            left, right = value(node.left), value(node.right)
            return left << right if isinstance(node.op, ast.LShift) else left * right
        raise ValueError(f"not a constant integer expression: {expression}")
    return value(ast.parse(expression.replace("_", ""), mode="eval").body)


def swift_constant(path, name):
    found = re.findall(rf"^\s*(?:nonisolated )?static let {name} = ([0-9_ <*]+)$", (ROOT / path).read_text(), re.MULTILINE)
    if len(found) != 1:
        raise AssertionError(f"{path} defines {name} {len(found)} times")
    return integer(found[0].strip())


class SystemPathTests(unittest.TestCase):
    def test_the_engine_classifies_system_paths_as_the_app_does(self):
        # AppIdentityTests.testSharedSystemVectors reads the same vectors.
        for vector in vectors("identity.json")["system"]:
            with self.subTest(path=vector["path"]):
                self.assertIs(bridge.system_process(vector["path"]), vector["system"])


class LimitTests(unittest.TestCase):
    def test_every_shared_limit_has_a_vector(self):
        self.assertEqual(set(vectors("limits.json")["limits"]), set(LIMITS))

    def test_the_engine_and_the_app_enforce_the_shared_limits(self):
        for name, value in vectors("limits.json")["limits"].items():
            constant, path, swift = LIMITS[name]
            with self.subTest(limit=name):
                self.assertEqual(getattr(bridge, constant), value, constant)
                self.assertEqual(swift_constant(path, swift), value, f"{path}: {swift}")

    def test_the_source_reader_rejects_anything_but_constant_arithmetic(self):
        self.assertEqual((integer("4 << 20"), integer("64 * 1024"), integer("65_536")), (4 << 20, 65536, 65536))
        with self.assertRaises(ValueError):
            integer("limit * 2")


class ExactRuleURLTests(unittest.TestCase):
    def test_the_engine_accepts_the_exact_rule_urls_the_app_does(self):
        # SavedRulesTests.testSharedExactRuleURLVectors reads the same vectors. The joiner cases need idna, so
        # Tests/engine_test_capture.py runs them in the pinned runtime.
        urls = vectors("exact-rule-urls.json")
        for key, expected in (("accepted", True), ("rejected", False)):
            for url in urls[key]:
                with self.subTest(url=url):
                    self.assertIs(bridge.valid_exact_rule_url(url), expected)


class PatternRuleTests(unittest.TestCase):
    @staticmethod
    def parse(**fields):
        return bridge.RuleMatch.parse({"kind": "pattern", "host": "api.example.test", "path": "/", **fields})

    def test_the_engine_accepts_the_pattern_fields_the_app_saves(self):
        # SavedRulesTests.testSharedPatternRuleVectors reads the same vectors.
        shared = vectors("pattern-rules.json")
        for name in ("path", "method", "port"):
            for value in shared[name + "s"]["accepted"]:
                with self.subTest(**{name: value}):
                    self.parse(**{name: value})
            for value in shared[name + "s"]["rejected"]:
                with self.subTest(**{name: value}), self.assertRaises(bridge.CommandError):
                    self.parse(**{name: value})
        for vector in shared["hosts"]:
            if vector["key"] is not None:
                with self.subTest(host=vector["host"]):
                    self.assertEqual(self.parse(host=vector["key"]).host, vector["key"])


if __name__ == "__main__":
    unittest.main()
