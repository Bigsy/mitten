"""The engine entry (Engine/mitten_events.py) and its sibling modules, as the app bundles them and the
tests load them."""
from pathlib import Path
import re
import unittest

TESTS = Path(__file__).resolve().parent
ROOT = TESTS.parent
ENGINE = ROOT / "Engine"
# A suite whose module-level bridge is the engine entry: loaded here, or imported from a support module.
ENGINE_SUITE = re.compile(r"^bridge\b[^=\n]*= load_(?:bridge|script)\(|^\s*from \.?(?:control|spool)_test_support import .*\bbridge\b",
                          re.MULTILINE)
DIRECT_PATCH = re.compile(r"patch\.object\(\s*bridge\s*,")


class EngineModuleTests(unittest.TestCase):
    def test_suites_patch_engine_names_where_the_engine_reads_them(self):
        # The entry re-exports names from its siblings, so patch.object(bridge, ...) would miss the code that
        # reads them. bridge_test_support.patch_engine patches every engine module that has the name.
        for path in sorted(TESTS.glob("*.py")):
            text = path.read_text()
            if not ENGINE_SUITE.search(text):
                continue
            for number, line in enumerate(text.splitlines(), 1):
                if DIRECT_PATCH.search(line):
                    self.fail(f"{path.name}:{number} patches the engine entry; use patch_engine")

    def test_the_app_bundles_every_engine_module(self):
        # The entry imports its siblings from its own folder, the app's Contents/Resources.
        project = (ROOT / "Mitten.xcodeproj/project.pbxproj").read_text()
        for path in sorted(ENGINE.glob("*.py")):
            with self.subTest(module=path.name):
                self.assertIn(f"/* {path.name} in Resources */,", project)

    def test_no_sibling_imports_the_entry(self):
        # mitmproxy, runpy and the tests each load the entry under a different module name.
        for path in sorted(ENGINE.glob("mitten_*.py")):
            if path.name != "mitten_events.py":
                with self.subTest(module=path.name):
                    self.assertNotRegex(path.read_text(), r"(?m)^\s*(?:from|import)\s+mitten_events\b")


if __name__ == "__main__":
    unittest.main()
