"""Exercise an uncatchable exit in the real Swift save path, in a disposable directory."""
import os
from pathlib import Path
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import unittest


@unittest.skipUnless(sys.platform == "darwin" and shutil.which("swiftc"), "Requires macOS and Swift")
class InterruptedSaveTests(unittest.TestCase):
    def test_killed_writer_never_replaces_original_or_leaves_public_output(self):
        support = Path(__file__).resolve().parents[1] / "Mitten" / "Support"
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            main = root / "main.swift"
            main.write_text("""
                import Darwin
                import Foundation
                let destination = URL(fileURLWithPath: CommandLine.arguments[1])
                try writeCaptureFileAtomically(to: destination, beforeCommit: {
                    kill(getpid(), SIGKILL)
                }) { handle in
                    try handle.write(contentsOf: Data("synthetic-order".utf8))
                }
            """)
            writer = root / "writer"
            subprocess.run(["swiftc", "-j", "1", "-module-cache-path", root / "modules",
                            support / "POSIX.swift", support / "StagedFile.swift", main, "-o", writer],
                           check=True, timeout=120)
            folder = root / "exports"
            folder.mkdir()
            saved = folder / "orders.har"
            saved.write_bytes(b"original")
            result = subprocess.run([writer, saved], timeout=15)
            self.assertEqual(result.returncode, -signal.SIGKILL)
            self.assertEqual(saved.read_bytes(), b"original")
            # A future implementation may eliminate the leftover altogether.
            leftovers = [path for path in folder.iterdir() if path != saved]
            self.assertLessEqual(len(leftovers), 1)
            for path in leftovers:
                self.assertRegex(path.name, r"^\.orders\.har\.mitten-[a-zA-Z0-9]{6}$")
                info = path.lstat()
                self.assertTrue(stat.S_ISREG(info.st_mode))
                self.assertEqual(info.st_uid, os.getuid())
                self.assertEqual(stat.S_IMODE(info.st_mode), 0o600)
                self.assertEqual(path.read_bytes(), b"synthetic-order")
