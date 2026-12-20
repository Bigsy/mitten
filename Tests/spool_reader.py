"""Decrypt spool files with the addon's own reader (`read_body`), run in the pinned runtime.

The loopback tests run in the Mac's python3, which has no cryptography package. A reader starts one
mitmdump that loads Engine/mitten_events.py and answers requests on its standard input, one line
each: the key in hex, the body file, and where to write its plaintext. The reply is a line on
standard output starting with MARK.
"""
import contextlib
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
MARK = "MITTEN-SPOOL-READER"
SCRIPT = """
import os, runpy, sys, threading
module = runpy.run_path({addon!r})

def serve():
    for line in sys.stdin:
        key, path, out = line.rstrip("\\n").split("\\t")
        try:
            directory = os.open(os.path.dirname(path), os.O_RDONLY | os.O_DIRECTORY)
            try:
                data = module["read_body"](directory, os.path.basename(path), bytes.fromhex(key))
            finally:
                os.close(directory)
            with open(out, "wb") as target:
                target.write(data)
            reply = "ok"
        except ValueError as error:
            reply = "error " + str(error)
        except OSError as error:
            reply = "error " + type(error).__name__
        print({mark!r}, reply, flush=True)
    os._exit(0)

threading.Thread(target=serve, name="spool reader").start()
"""


class SpoolError(Exception):
    """The addon's reader refused a body file: `corrupt`, `truncated` or an OSError name."""


class SpoolReader(contextlib.AbstractContextManager):
    def __init__(self, engine):
        self.scratch = tempfile.TemporaryDirectory(prefix="mitten-spool-reader-")
        root = Path(self.scratch.name)
        script = root / "reader.py"
        script.write_text(SCRIPT.format(addon=str(ROOT / "Engine/mitten_events.py"), mark=MARK))
        self.process = subprocess.Popen(
            [str(engine), "-q", "--listen-host", "127.0.0.1", "--listen-port", "0", "--set", f"confdir={root / 'conf'}",
             "-s", str(script)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        self.count = 0

    def read(self, path, key):
        """The plaintext of one body file, verified, or SpoolError."""
        self.count += 1
        out = Path(self.scratch.name) / f"plain-{self.count}"
        self.process.stdin.write(f"{key.hex()}\t{path}\t{out}\n")
        self.process.stdin.flush()
        for line in self.process.stdout:
            if line.startswith(MARK + " "):
                reply = line[len(MARK) + 1:].strip()
                break
        else:
            raise RuntimeError("The spool reader exited")
        if reply != "ok":
            raise SpoolError(reply.removeprefix("error "))
        try:
            return out.read_bytes()
        finally:
            out.unlink()

    def close(self):
        if self.process.poll() is None:
            self.process.stdin.close()
            try:
                self.process.wait(10)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait()
        self.scratch.cleanup()

    def __exit__(self, *_):
        self.close()


def disk_size(plaintext):
    """The size of a body file holding this much plaintext (Engine/mitten_events.py, disk_size)."""
    if plaintext <= 0:
        return 0
    return 41 + plaintext + 16 * -(-plaintext // 65536)


def plaintext_limit(disk_limit):
    """The most plaintext whose body file fits within disk_limit bytes."""
    room = disk_limit - 41
    if room <= 16:
        return 0
    full, rest = divmod(room, 65536 + 16)
    return full * 65536 + max(0, rest - 16)
