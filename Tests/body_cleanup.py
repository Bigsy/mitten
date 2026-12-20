"""Deleting a presentation while the pinned engine is still writing leaves nothing behind.

The test plays the app as Tests/body_origin.py does, with the real addon hooks and the addon's
parent watch, so closing the event socket stops the engine as Stop does. While traffic keeps
flowing, the "app" closes the socket and deletes the presentation the way BodySpool does: the owner
lock first, then every body, then the directory. The engine may still open bodies after the app's
listing. Once the engine has exited, the directory must be gone.

- close: Mitten stays running, as after Close Window or a store reset.
- quit: the app process exits straight after deleting, as on Quit.
"""
import argparse
import fcntl
import http.client
import http.server
import json
import os
from pathlib import Path
import re
import socket
import subprocess
import sys
import tempfile
import threading
import time

from origin_helpers import DEFAULT_LIMITS, LISTENER_PORTS_HOOK, EventReader, assert_clean_log

BODY = re.compile(r"[0-9A-Za-z][0-9A-Za-z-]{0,127}\.(?:request|response)")


class Origin(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    payload = os.urandom(2048)

    def do_POST(self):
        self.rfile.read(int(self.headers.get("Content-Length", "0")))
        self.send_response(200)
        self.send_header("Content-Length", str(len(self.payload)))
        self.end_headers()
        self.wfile.write(self.payload)

    def log_message(self, *_):
        pass


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True

    def handle_error(self, request, client_address):
        # Connections reset as the engine stops are expected here.
        pass


def discard(directory, lock_fd):
    """BodySpool.removeAll(), owner lock first, but with a single pass.

    The app retries its listing up to three times, which usually wins the race by itself. One pass
    leaves the engine the hardest case: whatever it writes after the app's listing, it must delete.
    """
    fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.unlink("owner.lock", dir_fd=fd)
        os.close(lock_fd)
        for name in os.listdir(fd):
            if BODY.fullmatch(name):
                try:
                    os.unlink(name, dir_fd=fd)
                except FileNotFoundError:
                    pass
        try:
            os.rmdir(directory)
        except OSError:
            pass
    finally:
        os.close(fd)


def play_app(engine, root, report):
    """Launch the engine, drive traffic, then close and delete. Writes what the outer test needs."""
    spool = root / "spool"
    spool.mkdir(mode=0o700)
    lock_fd = os.open(spool / "owner.lock", os.O_RDWR | os.O_CREAT | os.O_EXCL, 0o600)
    fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    server = Server(("127.0.0.1", 0), Origin)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    listener = socket.socket(socket.AF_UNIX)
    listener.bind(str(root / "events"))
    listener.listen(1)
    listener.settimeout(20)
    mode = f"reverse:http://127.0.0.1:{server.server_address[1]}@127.0.0.1:0"
    hooks = root / "hooks.py"
    hooks.write_text(
        "import os, runpy, threading\n"
        + LISTENER_PORTS_HOOK +
        f"_, bridge = engine_hooks['make_bridge']('cleanup', {str(root)!r})\n"
        "globals().update(engine_hooks['hooks'](bridge, 'requestheaders', 'request', 'responseheaders', 'response', 'error',\n"
        "                                       'client_disconnected', 'done'))\n"
        "def running():\n"
        f"    engine_hooks['serve_events'](bridge, {str(root / 'events')!r})\n"
        f"    bridge.open_spool({str(spool)!r}, {DEFAULT_LIMITS!r}, os.urandom(32))\n"
        "    threading.Thread(target=bridge.watch_parent, daemon=True).start()\n"
        f"    bridge.send('ready', port=listener_ports()[{mode!r}], **({{'spool': 2}} if bridge.spool else {{}}))\n")
    log = (root / "engine.log").open("w")
    proxy = subprocess.Popen([engine, "--mode", mode,
                              "--set", "stream_large_bodies=64k", "--set", "store_streamed_bodies=false",
                              "--set", f"confdir={root / 'conf'}", "-s", str(hooks)], stdout=log, stderr=subprocess.STDOUT)
    connection = listener.accept()[0]
    # The reader keeps draining events until the app closes the socket.
    port = EventReader(connection).wait(lambda event: event["type"] == "ready", timeout=20)["port"]
    stop = threading.Event()

    def client():
        body = os.urandom(1024)
        conn = None
        while not stop.is_set():
            try:
                if conn is None:
                    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
                conn.request("POST", "/x", body=body)
                conn.getresponse().read()
            except Exception:
                conn = None
                time.sleep(0.01)

    for _ in range(6):
        threading.Thread(target=client, daemon=True).start()
    time.sleep(2)
    files = len(os.listdir(spool))
    # Stop closes the socket; the presentation is deleted straight away, while traffic still flows.
    connection.shutdown(socket.SHUT_RDWR)
    connection.close()
    discard(str(spool), lock_fd)
    report.write_text(json.dumps(dict(engine=proxy.pid, spool=str(spool), files=files)))
    return proxy, stop


def engine_gone(pid, timeout=20):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return True
        time.sleep(0.05)
    return False


def run(engine, variant):
    with tempfile.TemporaryDirectory(prefix="mitten-cleanup-", dir="/tmp") as tmp:
        root = Path(tmp)
        report = root / "report.json"
        if variant == "close":
            proxy, stop = play_app(engine, root, report)
            time.sleep(1)
            stop.set()
            proxy.wait(20)
        else:
            # The app is a separate process that exits as soon as it has deleted, as on Quit.
            app = subprocess.run([sys.executable, "-B", __file__, "--app", str(root), str(engine)], timeout=60)
            assert app.returncode == 0, app.returncode
            assert engine_gone(json.loads(report.read_text())["engine"]), "The engine did not stop after Mitten quit"
        state = json.loads(report.read_text())
        spool = Path(state["spool"])
        left = sorted(os.listdir(spool)) if spool.exists() else []
        if spool.exists():
            log = (root / "engine.log").read_text()[-3000:]
            raise AssertionError(f"{variant}: the presentation outlived the engine with {len(left)} entries "
                                 f"{left[:3]} (had {state['files']} files)\n{log}")
        assert_clean_log(root / "engine.log")
        print(f"PASS {variant}: {state['files']} bodies on disk while traffic flowed; deleted mid-traffic, nothing left once the engine exited")


if __name__ == "__main__":
    if len(sys.argv) > 1 and sys.argv[1] == "--app":
        proxy, stop = play_app(sys.argv[3], Path(sys.argv[2]), Path(sys.argv[2]) / "report.json")
        os._exit(0)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("engine", type=Path)
    parser.add_argument("--rounds", type=int, default=1)
    args = parser.parse_args()
    for _ in range(args.rounds):
        for variant in ("close", "quit"):
            run(args.engine.resolve(), variant)
