"""The release scripts' shared identities and pins agree with the copies that must stand alone.

Scripts/release_common.py holds the team, the bundle identities, the launcher protocol and the runtime
pin. prepare-replacement-engine.py ships inside the app, the fixtures run on guests from a bare copy,
and the app and engine are Swift and the pinned runtime, so each keeps its own literal. This suite
checks every one against Engine/Runtime/runtime.lock.json and release_common.
"""
import ast
import re
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

if __package__:
    from .bridge_test_support import ROOT, load_script
else:
    with patch.object(sys, "path", [str(Path(__file__).resolve().parent), *sys.path]):
        from bridge_test_support import ROOT, load_script

common = load_script("release_common", "Scripts/release_common.py")
LOCK = common.RUNTIME_LOCK


def text(path):
    return (ROOT / path).read_text()


class RuntimePinTests(unittest.TestCase):
    def test_the_build_pins_the_locked_mitmproxy_rs(self):
        build = load_script("build_single_app", "Scripts/build-single-app.py")
        self.assertEqual(build.PIN, LOCK["mitmproxy_rs_commit"])

    def test_version_literals_match_the_lock(self):
        mitmproxy, rs = LOCK["mitmproxy"], LOCK["mitmproxy_rs"]
        for path, literal in (
            ("Mitten/Capture/Runtime.swift", f'private static let engineVersion = "{mitmproxy}"'),
            ("Mitten/Capture/CaptureSession+Issues.swift", f"does not have mitmproxy_rs {rs}."),
            ("Engine/mitten_all_apps.py", f'rs_version not in (None, "{rs}")'),
            ("Scripts/prepare-replacement-engine.py", f"with mitmproxy_rs {rs}'"),
            ("Fixtures/orbstack-clojure/run.py", f'"Mitmproxy: {mitmproxy} binary"'),
        ):
            with self.subTest(path=path):
                self.assertIn(literal, text(path))


class IdentityTests(unittest.TestCase):
    def test_the_shipped_preparation_script_matches_release_common(self):
        prepare = load_script("prepare_replacement_engine", "Scripts/prepare-replacement-engine.py")
        self.assertEqual(prepare.LAUNCHER_PROTOCOL, common.LAUNCHER_PROTOCOL)
        self.assertEqual(prepare.EXTENSION, common.EXTENSION)
        source = text("Scripts/prepare-replacement-engine.py")
        literals = [node.value for node in ast.walk(ast.parse(source)) if isinstance(node, ast.Constant)]
        self.assertIn("=" + common.developer_id_requirement(), literals)
        self.assertIn(f"relative = '{common.LAUNCHER_MODULE}'", source)

    def test_the_app_expects_the_same_extension_and_launcher_protocol(self):
        runtime = text("Mitten/Capture/Runtime.swift")
        self.assertIn(f'static let hostID = "{common.HOST}"', runtime)
        self.assertIn(f'static let extensionID = "{common.EXTENSION}"', runtime)
        self.assertIn(f'static let teamID = "{common.TEAM}"', runtime)
        self.assertEqual(re.findall(r"static let launcherProtocol = (\d+)", runtime), [str(common.LAUNCHER_PROTOCOL)])

    def test_the_provider_and_launcher_use_the_production_identity(self):
        self.assertIn(f'+\t\t\t\tPRODUCT_BUNDLE_IDENTIFIER = "{common.EXTENSION}";',
                      text("Engine/Redirector/guarded-capture.patch"))
        self.assertIn('r#"' + common.developer_id_requirement(common.EXTENSION) + '"#',
                      text("Engine/Redirector/flow-status.patch"))
        self.assertIn(common.EXTENSION + ".systemextension", text("Makefile"))

    def test_the_debug_host_has_its_own_identity(self):
        project = text("Mitten.xcodeproj/project.pbxproj")
        self.assertEqual(re.findall(r"PRODUCT_BUNDLE_IDENTIFIER = (.*?);", project)[:2],
                         [common.HOST + ".Debug", common.HOST])

    def test_the_host_requirement(self):
        self.assertEqual(common.host_requirement("com.example.Tool"),
                         'identifier "com.example.Tool" and anchor apple generic and certificate leaf[subject.OU] = "HD342US4ZN"')


if __name__ == "__main__":
    unittest.main()
