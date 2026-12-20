"""Contract drift checks, not a JSON Schema validator; no third-party dependencies.

Compile only the real public Codable types into a scratch executable. Full schema
validation is an optional offline authoring check documented in docs/cli.md.
"""
import copy
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

try:
    from jsonschema import Draft202012Validator
except ImportError:
    Draft202012Validator = None

ROOT = Path(__file__).resolve().parents[1]

HARNESS = r'''
import Foundation

func object<T: Encodable>(_ value: T) throws -> Any {
    try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
}
let row = CLIRow(id: "row-1", method: "POST", state: "decoded", status: 422,
                 milliseconds: 12.5, app: "Example Client", mocked: false,
                 mapped: false, streamed: false, sequence: 1, replayOf: "row-0")
let minimalRow = CLIRow(id: "row-1", method: "TLS", state: "opaque", status: nil,
                        milliseconds: nil, app: nil, mocked: false, mapped: false,
                        streamed: false, sequence: 1)
let scope = CLIStatus(host: "example.test", state: "live", session: "share-1",
                      mode: "allApps", field: nil, expiresIn: 240, tlsFailure: nil)
// Shape probes populate every optional key, not a command-specific reply.
let fullScope = CLIStatus(host: "example.test", state: "live", session: "share-1",
                          mode: "allApps", field: "error", expiresIn: 240,
                          tlsFailure: "clientTLS", hostInspectionActive: true,
                          runOrigin: "https://127.0.0.1:7443", captureControl: true)
let run = CLIRunSummary(id: "run-1", state: "ready", marker: "marker-1", expiresIn: 45)
let minimalRun = CLIRunSummary(id: "run-1", state: "empty")
let operation = CLICaptureOperation(id: "operation-1", action: "capturePause", state: "succeeded")
let offer = CLIOfferReceipt(id: "8ECC2E3B-C380-4C58-AD14-16C24C372002", state: "offered")
let decision = CLIExplanation.Decision(phase: .request, action: .breakpoint, outcome: .held)
let observed = CLIExplanation.HoldQueue(state: .observed, phases: [.request, .response])
let unavailable = CLIExplanation.HoldQueue(state: .unavailable, phases: nil)
let explanation = CLIExplanation(decisions: [decision], holdQueue: observed)
let minimalExplanation = CLIExplanation(decisions: [], holdQueue: unavailable)
let full = CLIReply(scope: fullScope, rows: [row], cursor: 2, value: "example",
                    run: run, operation: operation, offer: offer, explanation: explanation)
let examples = try CommandLine.arguments.dropFirst().map { path in
    try object(JSONDecoder().decode(CLIReply.self, from: Data(contentsOf: URL(fileURLWithPath: path))))
}
let probes: [String: Any] = [
    "reply": [try object(CLIReply(scope: scope)), try object(full)],
    "scope": [try object(scope), try object(fullScope)],
    "row": [try object(minimalRow), try object(row)],
    "run": [try object(minimalRun), try object(run)],
    "operation": [try object(operation), try object(operation)],
    "offer": [try object(offer), try object(offer)],
    "explanation": [try object(minimalExplanation), try object(explanation)],
    "decision": [try object(decision), try object(decision)],
    "holdQueue": [try object(unavailable), try object(observed)]
]
let values: [String: Any] = ["reply": full, "scope": fullScope, "row": row,
                             "run": run, "operation": operation, "offer": offer,
                             "explanation": explanation, "decision": decision, "holdQueue": observed]
let storedKeys = values.mapValues { value in
    Mirror(reflecting: value).children.compactMap(\.label).filter { $0 != "error" }
}
var decisions: [[String: Any]] = []
for phase in CLIExplanation.Phase.allCases {
    for action in CLIExplanation.Action.allCases {
        for outcome in CLIExplanation.Outcome.allCases {
            let value = CLIExplanation.Decision(phase: phase, action: action, outcome: outcome)
            decisions.append(["value": try object(value), "valid": value.isValid])
        }
    }
}
let result: [String: Any] = ["probes": probes, "storedKeys": storedKeys, "examples": examples,
                           "decisions": decisions,
                           "methods": CLIRow.filterMethods.sorted(),
                           "listStates": CLIRow.listStates.sorted()]
FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: result))
'''


@unittest.skipUnless(shutil.which("swiftc"), "Codable drift checks require the Swift compiler")
class CLIOutputSchemaTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.schema = json.loads((ROOT / "docs/cli-output-v1.schema.json").read_text())
        cls.paths = sorted((ROOT / "docs/cli-examples").glob("*.json"))
        cls.examples = [json.loads(path.read_text()) for path in cls.paths]
        with tempfile.TemporaryDirectory(prefix="mitten-cli-schema-") as scratch:
            scratch = Path(scratch)
            harness = scratch / "main.swift"
            harness.write_text(HARNESS)
            executable = scratch / "codable-probe"
            # Do not pass agent credentials or unrelated shell state to toolchain/probe children.
            environment = {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "TMPDIR": str(scratch),
                           "HOME": str(scratch), "LANG": "C", "LC_ALL": "C"}
            if os.environ.get("DEVELOPER_DIR"):
                environment["DEVELOPER_DIR"] = os.environ["DEVELOPER_DIR"]
            subprocess.run([
                shutil.which("swiftc"), "-j", "1", "-module-cache-path", str(scratch / "ModuleCache"),
                str(ROOT / "Mitten/CLI/CLIProtocol.swift"), str(harness), "-o", str(executable)
            ], check=True, capture_output=True, text=True, env=environment)
            # Doctor, client plans and local runs use client-only Encodable envelopes, tested
            # against their generated Swift output in native tests rather than CLIReply.
            cls.reply_paths = [path for path in cls.paths
                               if path.stem not in {"doctor", "client-plan", "client-project", "client-setup", "client-run", "client-check"}]
            result = subprocess.run([str(executable), *map(str, cls.reply_paths)],
                                    check=True, capture_output=True, text=True, env=environment)
            cls.actual = json.loads(result.stdout)

    def test_schema_keys_and_required_fields_match_actual_codable(self):
        for name, (minimal, full) in self.actual["probes"].items():
            schema = self.schema if name == "reply" else self.schema["$defs"][name]
            with self.subTest(name=name):
                client_only = {"diagnostics", "clientPlan", "clientSetup", "clientRun", "clientCheck"} if name == "reply" else set()
                self.assertEqual(set(schema["properties"]) - client_only, set(full))
                self.assertEqual(set(schema["properties"]) - client_only, set(self.actual["storedKeys"][name]))
                self.assertEqual(set(schema["required"]), set(minimal))
        self.assertEqual(self.schema["properties"]["version"], {"const": 1})
        self.assertEqual(self.schema["not"], {"required": ["error"]})

    def test_row_enums_track_public_projection_vocabulary(self):
        row = self.schema["$defs"]["row"]["properties"]
        self.assertEqual(set(row["method"]["enum"]), set(self.actual["methods"]))
        self.assertEqual(set(row["state"]["enum"]), set(self.actual["listStates"]) | {"removed"})

    def test_examples_round_trip_without_dropped_keys_or_inserted_defaults(self):
        self.assertEqual({path.stem for path in self.paths}, {
            "status", "rows", "control", "body", "watch-ready", "watch-changes",
            "run-ready", "run-partial", "flows-offer", "doctor", "flows-explain", "client-plan", "client-project",
            "client-setup", "client-run", "client-check"
        })
        self.assertEqual(len(self.paths), len(self.examples))
        self.assertEqual(len(self.reply_paths), len(self.actual["examples"]))
        for path, actual in zip(self.reply_paths, self.actual["examples"]):
            expected = json.loads(path.read_text())
            with self.subTest(example=path.name):
                self.assertEqual(actual, expected)

    @unittest.skipIf(Draft202012Validator is None, "Optional structural validation needs jsonschema with draft 2020-12 support")
    def test_existing_validator_accepts_examples_and_actual_codable_shapes(self):
        Draft202012Validator.check_schema(self.schema)
        validator = Draft202012Validator(self.schema)
        self.assertEqual(len(self.paths), len(self.examples))
        for path, example in zip(self.paths, self.examples):
            with self.subTest(example=path.name):
                validator.validate(example)
        for name, probes in self.actual["probes"].items():
            schema = self.schema if name == "reply" else {
                "$ref": f"#/$defs/{name}", "$defs": self.schema["$defs"]}
            for probe in probes:
                with self.subTest(shape=name):
                    # The full envelope probes every optional Codable key simultaneously.
                    # Explanation is action-specific and cannot coexist with those other payloads.
                    if name == "reply":
                        probe = {key: value for key, value in probe.items() if key != "explanation"}
                    Draft202012Validator(schema).validate(probe)

    @unittest.skipIf(Draft202012Validator is None, "Optional structural validation needs jsonschema")
    def test_client_plan_is_advice_only(self):
        validator = Draft202012Validator(self.schema)
        reply = json.loads((ROOT / "docs/cli-examples/client-plan.json").read_text())
        validator.validate(reply)
        for key in ("command", "password", "proxyURL", "grant", "port", "credentials"):
            changed = copy.deepcopy(reply)
            changed["clientPlan"][key] = "private"
            self.assertFalse(validator.is_valid(changed), key)
        for invalid in (dict(reply, value="private"), dict(reply, truncated=True),
                        dict(reply, rows=[self.actual["probes"]["row"][1]]),
                        dict(reply, operation=self.actual["probes"]["operation"][0])):
            self.assertFalse(validator.is_valid(invalid))
        del reply["diagnostics"]
        self.assertFalse(validator.is_valid(reply))

    @unittest.skipIf(Draft202012Validator is None, "Optional structural validation needs jsonschema")
    def test_client_project_accepts_only_bounded_node_declarations(self):
        validator = Draft202012Validator(self.schema)
        original = json.loads((ROOT / "docs/cli-examples/client-project.json").read_text())
        validator.validate(original)
        for project in (
            dict(directory="/private/project"), dict(scripts={}), dict(dependencyVersions={}),
            dict(versionEvidence="detected"), dict(versionEvidence="unknown"),
            dict(nodeVersion=None), dict(nodeVersion="22.21.0\n"), dict(nodeVersion="v22.21.0"),
            dict(nodeVersion=">=22.21.0"), dict(clientLibraries=["my-private-package"]),
            dict(clientLibraries=["axios", "axios"]),
        ):
            reply = copy.deepcopy(original)
            reply["clientPlan"]["project"].update(project)
            self.assertFalse(validator.is_valid(reply), project)
        reply = copy.deepcopy(original)
        reply["clientPlan"]["runtime"] = "curl"
        self.assertFalse(validator.is_valid(reply))
        reply = copy.deepcopy(original)
        del reply["clientPlan"]["project"]["nodeVersion"]
        self.assertFalse(validator.is_valid(reply))
        for evidence in ("unknown", "conflicting"):
            reply["clientPlan"]["project"]["versionEvidence"] = evidence
            validator.validate(reply)

    @unittest.skipIf(Draft202012Validator is None, "Optional structural validation needs jsonschema")
    def test_client_setup_accepts_only_a_closed_setup_envelope(self):
        validator = Draft202012Validator(self.schema)
        original = json.loads((ROOT / "docs/cli-examples/client-setup.json").read_text())
        validator.validate(original)

        def rejects(label, change):
            reply = copy.deepcopy(original)
            change(reply)
            self.assertFalse(validator.is_valid(reply), label)

        for key in ("cursor", "value", "run", "operation", "offer", "diagnostics", "explanation", "error", "unknown"):
            rejects(key, lambda reply, key=key: reply.update({key: None}))
        for key in ("scope", "clientPlan", "clientSetup"):
            rejects(key, lambda reply, key=key: reply.pop(key))
        rejects("rows", lambda reply: reply["rows"].append(self.actual["probes"]["row"][1]))
        rejects("truncated", lambda reply: reply.update(truncated=True))
        for key in ("field", "captureControl", "runOrigin", "tlsFailure", "unknown"):
            rejects(key, lambda reply, key=key: reply["scope"].update({key: None}))
        for key in ("credential", "password", "grant", "proxyURL", "command", "publicCA", "caPath"):
            for owner in ("clientSetup", "clientPlan"):
                rejects((owner, key), lambda reply, owner=owner, key=key: reply[owner].update({key: "private"}))
        for key in original["clientSetup"]:
            rejects(key, lambda reply, key=key: reply["clientSetup"].pop(key))
        for scope in (dict(state="paused"), dict(mode="allApps"), dict(session="not-a-uuid"),
                      dict(hostInspectionActive=False), dict(expiresIn=0), dict(expiresIn=301),
                      dict(host="127.0.0.1"), dict(host="api.example.test:8443")):
            rejects(scope, lambda reply, scope=scope: reply["scope"].update(scope))
        for setup in (dict(runtime="python"), dict(runtime="curl"), dict(port=1023), dict(port=65536),
                      dict(requiresPassword=1), dict(publicCASHA256="a" * 64),
                      dict(publicCASHA256="A" * 63), dict(publicCASHA256="A" * 64 + "\n")):
            rejects(setup, lambda reply, setup=setup: reply["clientSetup"].update(setup))
        rejects("shared flow evidence", lambda reply: reply["clientPlan"].update(routeEvidence="sharedHost"))
        for origin in ("http://example.test", "https://127.0.0.1", "https://[::1]", "https://127.1",
                       "https://0x7f000001", "https://host.0x42", "https://example.test.",
                       "https://API.example.test", "https://a." + "b" * 64, "https://-host",
                       "https://example.test:443", "https://example.test:65536",
                       "https://example.test:01", "https://example.test?secret=value",
                       "https://user:pass@example.test", "https://example.test/private",
                       "https://example.test#private", "https://example.test\n"):
            for owner in ("clientSetup", "clientPlan"):
                rejects((owner, origin),
                        lambda reply, owner=owner, origin=origin: reply[owner].update(origin=origin))

        for origin in ("https://localhost", "https://example.test:1", "https://example.test:65535"):
            reply = copy.deepcopy(original)
            reply["scope"]["host"] = origin.removeprefix("https://").split(":")[0]
            reply["clientPlan"].update(origin=origin, runtime="curl", nodeProxyFlag="notApplicable")
            reply["clientSetup"].update(origin=origin, runtime="curl", requiresPassword=False)
            validator.validate(reply)

        for name in ("doctor", "client-plan", "status", "flows-explain"):
            reply = json.loads((ROOT / f"docs/cli-examples/{name}.json").read_text())
            reply["clientSetup"] = original["clientSetup"]
            self.assertFalse(validator.is_valid(reply), name)

    @unittest.skipIf(Draft202012Validator is None, "Optional structural validation needs jsonschema")
    def test_client_run_separates_the_process_from_connection_evidence(self):
        validator = Draft202012Validator(self.schema)
        original = json.loads((ROOT / "docs/cli-examples/client-run.json").read_text())
        for key in ("command", "grant", "proxyURL", "password", "stdout", "stderr", "caPath", "status"):
            invalid = copy.deepcopy(original)
            invalid["clientRun"][key] = "private"
            self.assertFalse(validator.is_valid(invalid), key)
        for key in ("clientSetup", "clientPlan", "cursor", "diagnostics", "operation", "run", "value", "unknown"):
            self.assertFalse(validator.is_valid(dict(original, **{key: {}})), key)
        self.assertFalse(validator.is_valid(dict(original, rows=[self.actual["probes"]["row"][1]])))
        self.assertFalse(validator.is_valid(dict(original, truncated=True)))
        for change in (dict(exitCode=256), dict(signal=1), dict(state="cancelled"), dict(connection="decoded"),
                       dict(id="not-an-id"), dict(runtime="other"), dict(cleanedUp=1), dict(origin="http://localhost")):
            self.assertFalse(validator.is_valid(dict(original, clientRun=dict(original["clientRun"], **change))), change)
        del original["clientRun"]["exitCode"]
        self.assertFalse(validator.is_valid(original))
        for state in ("timedOut", "cancelled", "launchFailed"):
            validator.validate(dict(original, clientRun=dict(original["clientRun"], state=state)))
        validator.validate(dict(original, clientRun=dict(original["clientRun"], state="signalled", signal=9)))
        original["clientRun"]["state"] = "accessLost"
        self.assertFalse(validator.is_valid(original))
        original["scope"]["expiresIn"] = 0
        validator.validate(original)

    @unittest.skipIf(Draft202012Validator is None, "Optional structural validation needs jsonschema")
    def test_client_check_discloses_status_only_for_one_decoded_match(self):
        validator = Draft202012Validator(self.schema)
        result = json.loads((ROOT / "docs/cli-examples/client-check.json").read_text())
        evidence = result["clientCheck"]
        for key in ("clientMarker", "body", "url", "peer", "method", "headers", "command", "flowID"):
            self.assertFalse(validator.is_valid(dict(result, clientCheck=dict(evidence, **{key: "private"}))))
        for key in ("clientSetup", "clientPlan", "clientRun", "cursor", "diagnostics", "run", "value", "other"):
            self.assertFalse(validator.is_valid(dict(result, **{key: {}})))
        for key in evidence:
            missing = dict(evidence)
            del missing[key]
            self.assertFalse(validator.is_valid(dict(result, clientCheck=missing)))
        for state in ("pending", "unobserved", "incomplete", "ambiguous", "opaque", "failed"):
            self.assertFalse(validator.is_valid(dict(result, clientCheck=dict(evidence, state=state))))
            minimal = {key: evidence[key] for key in ("id", "origin", "runtime")}
            validator.validate(dict(result, clientCheck=dict(minimal, state=state)))
        for change in (dict(status=600), dict(status=99), dict(mapped=None), dict(mocked=1), dict(state="other")):
            self.assertFalse(validator.is_valid(dict(result, clientCheck=dict(evidence, **change))))
        run = json.loads((ROOT / "docs/cli-examples/client-run.json").read_text())
        run["clientRun"]["checkRequested"] = True
        validator.validate(run)
        run["clientRun"]["checkRequested"] = False
        self.assertFalse(validator.is_valid(run))

    def test_explanation_fixture_has_exact_redacted_contract(self):
        reply = json.loads((ROOT / "docs/cli-examples/flows-explain.json").read_text())
        self.assertEqual(set(reply), {"version", "scope", "rows", "truncated", "explanation"})
        self.assertEqual(len(reply["rows"]), 1)
        self.assertFalse(reply["truncated"])
        self.assertEqual(set(reply["rows"][0]), {"id", "method", "state", "mocked", "mapped", "streamed", "sequence"})
        self.assertEqual(reply["explanation"], {
            "decisions": [{"phase": "request", "action": "breakpoint", "outcome": "held"}],
            "holdQueue": {"state": "observed", "phases": ["request"]}})
        self.assertNotIn("explanation", self.actual["probes"]["reply"][0])
        self.assertIn("explanation", self.actual["probes"]["reply"][1])

    @unittest.skipIf(Draft202012Validator is None, "Optional structural validation needs jsonschema")
    def test_decision_combinations_match_real_dto_validity(self):
        validator = Draft202012Validator(self.schema["$defs"]["decision"])
        for case in self.actual["decisions"]:
            with self.subTest(decision=case["value"]):
                self.assertEqual(validator.is_valid(case["value"]), case["valid"])

    @unittest.skipIf(Draft202012Validator is None, "Optional structural validation needs jsonschema")
    def test_explanation_closed_shapes_order_and_sole_row_rules(self):
        validator = Draft202012Validator(self.schema)
        original = json.loads((ROOT / "docs/cli-examples/flows-explain.json").read_text())
        for queue in ({"state": "observed", "phases": []}, {"state": "unavailable"},
                      {"state": "observed", "phases": ["request", "response"]}):
            reply = copy.deepcopy(original)
            reply["explanation"] = {"decisions": [], "holdQueue": queue}
            validator.validate(reply)

        def rejects(label, change):
            reply = copy.deepcopy(original)
            change(reply)
            self.assertFalse(validator.is_valid(reply), label)

        for key in ("cursor", "value", "run", "operation", "offer", "diagnostics", "unknown"):
            rejects(key, lambda reply, key=key: reply.update({key: None}))
        rejects("empty rows", lambda reply: reply.update(rows=[]))
        rejects("two rows", lambda reply: reply["rows"].append(copy.deepcopy(reply["rows"][0])))
        rejects("truncated", lambda reply: reply.update(truncated=True))
        rejects("null explanation", lambda reply: reply.update(explanation=None))
        rejects("missing queue", lambda reply: reply["explanation"].pop("holdQueue"))
        rejects("missing decisions", lambda reply: reply["explanation"].pop("decisions"))
        rejects("null decisions", lambda reply: reply["explanation"].update(decisions=None))
        for owner, keys in (("scope", ("runOrigin", "captureControl", "unknown")),
                            ("explanation", ("id", "basis", "unknown"))):
            for key in keys:
                rejects(key, lambda reply, owner=owner, key=key: reply[owner].update({key: None}))
        for key in ("app", "replayOf", "unknown"):
            rejects(key, lambda reply, key=key: reply["rows"][0].update({key: "PRIVATE"}))
        for queue in ({"state": "observed"}, {"state": "observed", "phases": None},
                      {"state": "unavailable", "phases": []},
                      {"state": "observed", "phases": ["response", "request"]},
                      {"state": "observed", "phases": ["request", "request"]},
                      {"state": "observed", "phases": [], "id": "PRIVATE"}):
            rejects(str(queue), lambda reply, queue=queue: reply["explanation"].update(holdQueue=queue))
        request = original["explanation"]["decisions"][0]
        response = dict(request, phase="response")
        for decisions in ([request, request], [response, request], [request, response, response],
                          [dict(request, ruleID="PRIVATE")], [dict(request, outcome=None)]):
            rejects(str(decisions), lambda reply, decisions=decisions: reply["explanation"].update(decisions=decisions))
        valid = copy.deepcopy(original)
        valid["explanation"]["decisions"] = [request, response]
        validator.validate(valid)
        # Ordinary v1 replies retain their existing additive policy.
        ordinary = copy.deepcopy(self.actual["probes"]["reply"][0])
        ordinary["futureV1"] = {"value": 1}
        validator.validate(ordinary)


if __name__ == "__main__":
    unittest.main()
