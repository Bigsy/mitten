"""Helpers the wire fixtures in Tests/ share: ports, readiness, engine processes, the app's end of
the event socket, test certificates and the engine settings the fixtures pass.

The engine side of a fixture (the hook script mitmdump loads) has its own helpers in
Tests/engine_hooks.py.
"""
import asyncio
from collections import Counter
from contextlib import ExitStack, contextmanager
import errno
import fcntl
from functools import lru_cache
import http.client
from itertools import islice
import json
from pathlib import Path
import random
import socket
import ssl
import subprocess
import sys
from tempfile import TemporaryDirectory, gettempdir
import threading
import time

MiB = 1024 * 1024


# The wire fixtures generate small hook scripts for the bundled runtime. These lines load the
# engine-side helpers in Tests/engine_hooks.py into one; the script must import runpy first.
ENGINE_HOOKS = f"engine_hooks = runpy.run_path({str(Path(__file__).resolve().with_name('engine_hooks.py'))!r})\n"
# The actual listener addresses, read from the engine after it has bound its sockets.
LISTENER_PORTS_HOOK = ENGINE_HOOKS + "listener_ports = engine_hooks['listener_ports']\n"


def bound_socket(resources, host="127.0.0.1", port=0):
    family = socket.AF_INET6 if ":" in host else socket.AF_INET
    listener = resources.enter_context(socket.socket(family))
    if family == socket.AF_INET6:
        listener.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
    listener.bind((host, port))
    return listener


@lru_cache(maxsize=1)
def ephemeral_ranges():
    names = ("first", "last", "hifirst", "hilast")
    first, last, high_first, high_last = map(int, subprocess.check_output(
        ["/usr/sbin/sysctl", "-n", *(f"net.inet.ip.portrange.{name}" for name in names)],
        text=True,
    ).split())
    return range(first, last + 1), range(high_first, high_last + 1)


def lease_port(resources):
    """Lease a number on both loopback families for the life of a fixture."""
    # Multiple engine modes need distinct listen specifications. Some fixtures also
    # need an unbound port that refuses connections. A lease keeps other fixtures off
    # the port, and choosing outside the ephemeral ranges keeps bind(0) off it.
    directory = Path(gettempdir()) / "mitten-wire-port-locks"
    directory.mkdir(mode=0o700, exist_ok=True)
    automatic = ephemeral_ranges()
    available = (port for port in range(20000, 65536) if not any(port in span for span in automatic))
    candidates = list(islice(available, 256))
    for port in random.sample(candidates, min(100, len(candidates))):
        with ExitStack() as lease:
            lock = lease.enter_context((directory / str(port)).open("a"))
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                with ExitStack() as probe:
                    bound_socket(probe, "127.0.0.1", port)
                    bound_socket(probe, "::1", port)
            except OSError as error:
                if error.errno not in (errno.EADDRINUSE, errno.EAGAIN):
                    raise
                continue
            resources.enter_context(lease.pop_all())
            return port
    raise RuntimeError("Could not lease a port outside the ephemeral ranges")


def wait_for(predicate, process=None, attempts=100):
    """The predicate's first truthy value, polled 50 ms apart; fail early if the process exits."""
    for _ in range(attempts):
        if result := predicate():
            return result
        if process is not None and process.poll() is not None:
            raise RuntimeError(f"Fixture process exited with {process.returncode}")
        time.sleep(.05)
    raise TimeoutError("Fixture did not become ready")


def parcel_config(log, process):
    """Wait for a complete startup record, including cold Python and OpenSSL startup."""
    started = time.monotonic()

    def first_line():
        with log.open("rb") as stream:
            line = stream.readline()
        return line if line.endswith(b"\n") else None

    # Hosted wire jobs can spend tens of seconds starting their subprocesses.
    # Budget only the startup line. Keep the request and engine deadlines intact.
    try:
        line = wait_for(first_line, process, attempts=1200)
    except TimeoutError as error:
        raise TimeoutError(f"Parcel produced no complete startup record after {time.monotonic() - started:.1f}s") from error
    elapsed = time.monotonic() - started
    if elapsed >= 5:
        print(f"Parcel startup record received after {elapsed:.1f}s", file=sys.stderr, flush=True)
    return json.loads(line)


def poll_until(predicate, timeout=3, interval=.01):
    """The predicate's first truthy value, or its last falsy one once the timeout has passed.

    Unlike wait_for it never raises: the caller's own assertion reports what was missing.
    """
    deadline = time.monotonic() + timeout
    while not (result := predicate()) and time.monotonic() < deadline:
        time.sleep(interval)
    return result


async def async_poll_until(predicate, timeout=3, interval=.01):
    """poll_until for a coroutine: the event loop runs between polls."""
    deadline = time.monotonic() + timeout
    while not (result := predicate()) and time.monotonic() < deadline:
        await asyncio.sleep(interval)
    return result


def limits(body=64 * MiB, ceiling=1280 * MiB, floor=1, queue=32 * MiB):
    """The body limits the app passes the engine, as MITTEN_BODY_LIMITS spells them."""
    return f"body={body},ceiling={ceiling},floor={floor},queue={queue}"


# The limits most fixtures run the spool with: a 64 MiB body, a 1.25 GiB session and a 32 MiB queue.
DEFAULT_LIMITS = limits()


def policy(apps=(), domains=(), **extra):
    """A capture policy at revision 1 with no app or domain inspected unless the caller names one."""
    return {"revision": 1, "apps": list(apps), "httpsApps": [], "httpsDomains": list(domains),
            "system": False, "paused": False, **extra}


def fixture_root(resources, prefix):
    """A scratch directory under /tmp, short enough for the Unix socket paths made inside it."""
    return Path(resources.enter_context(TemporaryDirectory(prefix=prefix, dir="/tmp")))


def event_listener(resources, path, timeout=10):
    """The app's listening end of the event socket, which the engine connects to at startup."""
    listener = resources.enter_context(socket.socket(socket.AF_UNIX))
    listener.bind(str(path))
    listener.listen(1)
    listener.settimeout(timeout)
    return listener


def stop(process, grace=5):
    """Terminate a process, and kill it if it has not exited within the grace period."""
    if process.poll() is None:
        process.terminate()
        try:
            process.wait(grace)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()


def assert_clean_log(path, process=None):
    """The engine log, after checking it for an addon exception, which mitmproxy logs and carries on from.
    Call it once the engine has stopped, or pass the process to stop it first, so shutdown errors count."""
    if process is not None:
        stop(process)
    text = Path(path).read_text(errors="replace")
    assert "Traceback" not in text and "Addon error" not in text, text[-5000:]
    return text


def spawn_engine(resources, arguments, log, **options):
    """Start a process with its output in a log file. Leaving resources stops it, killing it if need be."""
    output = resources.enter_context(Path(log).open("w"))
    process = resources.enter_context(subprocess.Popen(
        [str(argument) for argument in arguments], stdout=output, stderr=subprocess.STDOUT, **options))
    resources.callback(stop, process)
    return process


@contextmanager
def log_tail(path, label, size=6000):
    """Print the end of a log, or all of it when size is None, to standard error when the block fails."""
    try:
        yield
    except BaseException:
        path = Path(path)
        if path.exists():
            text = path.read_text(errors="replace")
            print(f"--- {label} ---\n" + (text if size is None else text[-size:]), file=sys.stderr, flush=True)
        raise


class EventReader:
    """The app's end of the event socket: it reads events continuously, in arrival order."""

    # Unknown types share one bucket: traffic must not supply diagnostic labels.
    EVENT_TYPES = frozenset({"ready", "request", "response", "preview", "stored", "error", "answer",
                             "diagnostic", "projectTrace", "tunnel"})

    def __init__(self, connection, on_batch=None):
        self.connection = connection
        # Optional observer receives decoded frames and their host publication time. It runs on
        # the reader thread under condition and must finish promptly without altering the frames.
        self.on_batch = on_batch
        self.events = []
        self.ended = False
        self.termination = None
        self.received_bytes = self.pending_bytes = self.chunks = self.decoded_frames = 0
        self.frame_counts = Counter()
        self.condition = threading.Condition()
        # The caller owns the socket. Keeping the thread allows teardown to shut down the peer and
        # join the reader before releasing its socket; never join while holding condition.
        self.thread = threading.Thread(target=self.read, daemon=True)
        self.thread.start()

    def read(self):
        buffer = b""
        termination = "readerError"
        try:
            while True:
                try:
                    chunk = self.connection.recv(65536)
                except OSError:
                    termination = "socketError"
                    return
                if not chunk:
                    termination = "partialFrameEOF" if buffer else "cleanEOF"
                    return
                buffer += chunk
                with self.condition:
                    self.chunks += 1
                    self.received_bytes += len(chunk)
                    self.pending_bytes += len(chunk)
                    self.condition.notify_all()
                *lines, buffer = buffer.split(b"\n")
                decoded, consumed = [], 0
                try:
                    for line in lines:
                        if line:
                            try:
                                event = json.loads(line)
                            except json.JSONDecodeError:
                                termination = "malformedFrame"
                                return
                            except Exception:
                                termination = "decodeFailure"
                                return
                            if not isinstance(event, dict) or not isinstance(event.get("type"), str):
                                termination = "malformedFrame"
                                return
                            decoded.append(event)
                        consumed += len(line) + 1
                finally:
                    # Publish each received batch together, including the valid prefix before a bad
                    # frame. Decode outside condition so diagnostics can observe a stalled decoder.
                    with self.condition:
                        self.pending_bytes -= consumed
                        if self.on_batch is not None and decoded:
                            self.on_batch(decoded, time.monotonic())
                        self.events.extend(decoded)
                        self.decoded_frames += len(decoded)
                        for event in decoded:
                            kind = event["type"] if event["type"] in self.EVENT_TYPES else "other"
                            self.frame_counts[kind] += 1
                        self.condition.notify_all()
        except BaseException:
            # This is the reader thread boundary. Keep unexpected failures body-free too, and always
            # wake waiters, including when a non-decoder operation terminates the thread.
            pass
        finally:
            with self.condition:
                self.termination = termination
                self.ended = True
                self.condition.notify_all()

    def diagnostics(self):
        """A bounded snapshot, with fixed labels and no event values or exception text."""
        with self.condition:
            return dict(ended=self.ended, termination=self.termination, received_bytes=self.received_bytes,
                        pending_bytes=self.pending_bytes, chunks=self.chunks, decoded_frames=self.decoded_frames,
                        frame_counts=dict(self.frame_counts))

    def wait(self, predicate, timeout=10, consume=False):
        """The first matching event, waiting for it if need be. consume removes it from events."""
        deadline = time.monotonic() + timeout
        with self.condition:
            while True:
                for event in self.events:
                    if predicate(event):
                        if consume:
                            self.events.remove(event)
                        return event
                remaining = deadline - time.monotonic()
                if remaining <= 0 or self.ended:
                    raise AssertionError(f"No matching event; reader={self.diagnostics()}") from None
                self.condition.wait(remaining)

    def wait_all(self, predicate, timeout=10):
        """Every matching event so far, once there is at least one."""
        self.wait(predicate, timeout)
        return [event for event in self.seen() if predicate(event)]

    def seen(self):
        with self.condition:
            return list(self.events)

    def send(self, data):
        self.connection.sendall(data)

    def send_command(self, ident, kind, **fields):
        self.send(json.dumps(dict(v=1, id=ident, type=kind, **fields)).encode() + b"\n")


def openssl(*arguments):
    subprocess.run(["openssl", *map(str, arguments)], check=True, capture_output=True)


def make_ca(root, name, subject=None, days=2):
    """A test certificate authority: name.key and name.pem in root."""
    key, cert = root / f"{name}.key", root / f"{name}.pem"
    openssl("req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", days, "-subj", f"/CN={subject or name}",
            "-addext", "basicConstraints=critical,CA:TRUE", "-addext", "keyUsage=critical,keyCertSign",
            "-keyout", key, "-out", cert)
    return key, cert


def issue_leaf(root, name, authority, san, subject=None, days=2):
    """A server certificate from make_ca's authority (key, cert): name.key and name.pem in root."""
    key, csr, cert, extensions = (root / f"{name}.{suffix}" for suffix in ("key", "csr", "pem", "ext"))
    openssl("req", "-newkey", "rsa:2048", "-nodes", "-subj", f"/CN={subject or name}", "-keyout", key, "-out", csr)
    # Python 3.13 and later verify strictly, which needs the leaf's key identifiers.
    extensions.write_text(f"subjectAltName={san}\nextendedKeyUsage=serverAuth\n"
                          "subjectKeyIdentifier=hash\nauthorityKeyIdentifier=keyid,issuer\n")
    openssl("x509", "-req", "-in", csr, "-CA", authority[1], "-CAkey", authority[0], "-CAcreateserial",
            "-days", days, "-extfile", extensions, "-out", cert)
    return key, cert


def self_signed(root, name, san, subject=None, days=1):
    """A self-signed server certificate: name.pem and name-key.pem in root."""
    cert, key = root / f"{name}.pem", root / f"{name}-key.pem"
    openssl("req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", days, "-subj", f"/CN={subject or name}",
            "-addext", f"subjectAltName={san}", "-addext", "extendedKeyUsage=serverAuth", "-keyout", key, "-out", cert)
    return cert, key


def server_context(cert, key):
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(cert, key)
    return context


def connect(port, ca=None, host="127.0.0.1", timeout=4):
    """A loopback connection to port, over TLS that trusts only ca when one is given."""
    connection = socket.create_connection(("127.0.0.1", port), timeout=timeout)
    if not ca:
        return connection
    return ssl.create_default_context(cafile=str(ca)).wrap_socket(connection, server_hostname=host)


def http_client(port, ca=None, timeout=4):
    """An HTTP client for 127.0.0.1:port, or HTTPS that trusts only ca when one is given."""
    if not ca:
        return http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
    return http.client.HTTPSConnection("127.0.0.1", port, timeout=timeout,
                                       context=ssl.create_default_context(cafile=str(ca)))


def serve(resources, server):
    """Serve on a daemon thread until resources closes, then shut the server down."""
    resources.enter_context(server)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    resources.callback(server.shutdown)
    return server

