"""Exercise the patched provider's standalone Swift policy and shared identity tests offline."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

if __package__:
    from .bridge_test_support import ROOT, load_script
else:
    from bridge_test_support import ROOT, load_script


@unittest.skipUnless(sys.platform == "darwin" and shutil.which("swiftc"), "Requires macOS and Swift")
class ProviderPolicyTests(unittest.TestCase):
    def test_patched_policy_and_identity_vectors(self):
        builder = load_script("build_single_app", "Scripts/build-single-app.py")
        redirector = Path("mitmproxy-macos/redirector")
        files = [redirector / "network-extension/CapturePolicy.swift",
                 redirector / "network-extension-tests/CapturePolicyTests.swift"]
        with tempfile.TemporaryDirectory(prefix="mitten-provider-policy-") as directory:
            scratch = Path(directory)
            source = scratch / "source"
            source.mkdir()
            temporary = scratch / "tmp"
            temporary.mkdir()
            # Isolate Git from the checkout and the caller's Git configuration. The Swift
            # tests also create and remove a PID-named fixture under NSTemporaryDirectory().
            environment = {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": str(scratch),
                           "TMPDIR": str(temporary) + "/", "GIT_CONFIG_NOSYSTEM": "1",
                           "LANG": "C", "LC_ALL": "C"}
            if os.environ.get("DEVELOPER_DIR"):
                environment["DEVELOPER_DIR"] = os.environ["DEVELOPER_DIR"]
            subprocess.run(["/usr/bin/git", "init", "-q", "--template="],
                           cwd=source, env=environment, check=True, timeout=30)
            includes = [f"--include={path.as_posix()}" for path in files]
            for patch in builder.PATCHES:
                subprocess.run(["/usr/bin/git", "apply", *includes, ROOT / "Engine/Redirector" / patch],
                               cwd=source, env=environment, check=True, timeout=30)

            binary = scratch / "CapturePolicyTests"
            subprocess.run([os.path.abspath(shutil.which("swiftc")), "-j", "1", "-swift-version", "5", "-O",
                            "-module-cache-path", scratch / "modules", *(source / path for path in files),
                            "-o", binary], cwd=scratch, env=environment, check=True, timeout=120)
            subprocess.run([binary, ROOT / "Tests/Vectors/identity.json"], cwd=scratch, env=environment,
                           check=True, timeout=30)
