import json
from pathlib import Path
import tempfile
import unittest

from large_mock_fixtures import fixtures


class FixtureCheckTests(unittest.TestCase):
    def test_error_case_cannot_be_replaced_even_when_manifest_matches(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "bodies"
            fixtures.generate(root)
            manifest_path = root / "manifest.json"
            original_manifest = manifest_path.read_text(encoding="utf-8")
            replacements = {
                "bad-gzip-crc": b"not a gzip stream",
                "truncated-gzip": bytes.fromhex("1f8b08000000000000ff"),
                "unsupported-coding": b"different unsupported bytes",
            }
            for name, replacement in replacements.items():
                with self.subTest(case=name):
                    manifest = json.loads(original_manifest)
                    record = manifest["cases"][name]
                    body = root / record["file"]
                    original = body.read_bytes()
                    self.assertEqual(fixtures.decoded_outcome(replacement, record["contentEncoding"]),
                                     (record["expected"], None))
                    try:
                        body.write_bytes(replacement)
                        record["wire"] = fixtures.digest(replacement)
                        manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
                        with self.assertRaisesRegex(ValueError, f"{name}: wire bytes"):
                            fixtures.check(root)
                    finally:
                        body.write_bytes(original)
                        manifest_path.write_text(original_manifest, encoding="utf-8")
