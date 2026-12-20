"""Dependency-free saved Codable/schema drift checks, with optional offline jsonschema checks."""
import copy
import json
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
let id = "217C92F7-9879-4CA8-824C-59569A7474E9"
let row = CLISavedRow(id: id, method: "POST", state: "failed", status: 422, milliseconds: 12.5, sequence: 1)
let minimum = CLISavedRow(id: id, method: "TLS", state: "opaqueEnded", status: nil, milliseconds: nil, sequence: 1)
let scope = CLISavedScope(host: "example.test", state: "offline", session: id, mode: "savedCapture", expiresIn: 300)
let success = CLISavedReply(scope: scope, rows: [row])
let error = CLISavedReply(error: "denied")
let values: [String: Any] = ["row": row, "scope": scope, "reply": success]
let keys = values.mapValues { Mirror(reflecting: $0).children.compactMap(\.label) }
let examples = try CommandLine.arguments.dropFirst().map {
    try object(JSONDecoder().decode(CLISavedReply.self, from: Data(contentsOf: URL(fileURLWithPath: $0))))
}
let result: [String: Any] = ["keys": keys, "row": [try object(minimum), try object(row)],
                           "scope": try object(scope), "success": try object(success),
                           "error": try object(error), "examples": examples]
FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: result))
'''


class CLISavedSchemaTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.schema = json.loads((ROOT / "docs/cli-saved-output-v1.schema.json").read_text())
        cls.paths = sorted((ROOT / "docs/cli-saved-examples").glob("*.json"))
        cls.examples = [json.loads(path.read_text()) for path in cls.paths]

    @unittest.skipUnless(shutil.which("swiftc"), "Codable checks require Swift")
    def test_codable_shapes_and_example_roundtrips(self):
        with tempfile.TemporaryDirectory(prefix="mitten-saved-schema-") as directory:
            scratch = Path(directory)
            source = scratch / "main.swift"
            source.write_text(HARNESS)
            executable = scratch / "probe"
            environment = {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": str(scratch), "TMPDIR": str(scratch),
                           "LANG": "C", "LC_ALL": "C"}
            subprocess.run([shutil.which("swiftc"), "-j", "1", "-module-cache-path", str(scratch / "modules"),
                            str(ROOT / "Mitten/CLI/CLISavedProtocol.swift"), str(source), "-o", str(executable)],
                           check=True, capture_output=True, env=environment)
            data = json.loads(subprocess.run([str(executable)] + [str(path) for path in self.paths],
                                            check=True, capture_output=True, env=environment).stdout)
        success, error = self.schema["oneOf"]
        for name in ("row", "scope"):
            definition = self.schema["$defs"][name]
            self.assertEqual(set(data["keys"][name]), set(definition["properties"]))
            self.assertFalse(definition["additionalProperties"])
        self.assertEqual(set(data["keys"]["reply"]), set(success["properties"]) | {"error"})
        self.assertEqual(set(data["success"]), set(success["required"]))
        self.assertEqual(set(data["error"]), set(error["required"]))
        self.assertEqual(set(data["row"][0]), set(self.schema["$defs"]["row"]["required"]))
        self.assertEqual(data["examples"], self.examples)

    def test_closed_contract_bounds_and_separate_examples(self):
        self.assertEqual(len(self.paths), 4)
        self.assertTrue(all(path.parent.name == "cli-saved-examples" for path in self.paths))
        row = self.schema["$defs"]["row"]
        self.assertEqual(set(row["properties"]), {"id", "method", "state", "status", "milliseconds", "sequence"})
        self.assertEqual(set(row["properties"]["state"]["enum"]),
                         {"decoded", "failed", "interrupted", "opaqueEnded", "opaqueClosed", "opaqueError"})
        self.assertEqual(row["properties"]["status"]["maximum"], 999)
        self.assertEqual(row["properties"]["sequence"]["maximum"], 5000)
        self.assertEqual(self.schema["$defs"]["scope"]["properties"]["expiresIn"]["maximum"], 300)
        self.assertEqual(self.schema["oneOf"][0]["properties"]["rows"]["maxItems"], 100)
        for branch in self.schema["oneOf"]:
            self.assertFalse(branch["additionalProperties"])

    @unittest.skipUnless(Draft202012Validator, "Optional offline jsonschema is unavailable")
    def test_optional_examples_and_negative_shapes(self):
        Draft202012Validator.check_schema(self.schema)
        validator = Draft202012Validator(self.schema)
        for example in self.examples:
            validator.validate(example)
        rows = next(value for value in self.examples if value.get("rows"))
        mutations = []
        for key in ("value", "cursor", "offer", "operation", "run", "explanation", "diagnostics"):
            value = copy.deepcopy(rows)
            value[key] = None
            mutations.append(value)
        for key in ("app", "mocked", "mapped", "streamed", "replayOf", "url", "note"):
            value = copy.deepcopy(rows)
            value["rows"][0][key] = None
            mutations.append(value)
        for key in ("field", "source", "tlsFailure", "captureControl", "hostInspectionActive", "runOrigin"):
            value = copy.deepcopy(rows)
            value["scope"][key] = None
            mutations.append(value)
        for value in mutations:
            self.assertFalse(validator.is_valid(value))


if __name__ == "__main__":
    unittest.main()
