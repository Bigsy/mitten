"""Complete bodies, kept in the app's private spool.

The spool and its writer thread (Spool), the encrypted body file format, the presentation key, the
saved mock bodies of a publication run (MockBodyInput) and the previews of streamed bodies
(StreamPreview).
"""
import collections
import errno
import fcntl
import itertools
import os
import re
import select
import stat
import threading
import time
import uuid
import weakref

from mitten_bodies import body_content_type
from mitten_common import BODY_LIMIT, SIDES

MOCK_RUN_INFO = b"Mitten mock publication v1\0"

# Complete bodies. The app creates a private spool
# directory for the session and passes it with its limits. The engine writes each body there and
# reports it in a `stored` event. Body bytes never cross the event socket.
SPOOL_VERSION = 2
SPOOL_LIMITS = ("body", "ceiling", "floor", "queue")
# A body's encoding as the spool records it: its Content-Encoding and Content-Type values (body_encoding).
NO_ENCODING = ("", "")
# The writer checks free space before each file and after this many bytes written.
FLOOR_CHECK = 16 * 1024 * 1024
# After a write error, new bodies are not kept for this long.
WRITE_FAILURE_PAUSE = 5.0
# The writer rescans the directory for the session ceiling at most this often.
SCAN_INTERVAL = 0.5
# Bodies being written at once. A new body beyond this is reported as `backlog`.
OPEN_LIMIT = 256
# Body files the writer keeps open. The engine shares launchd's default of 256 descriptors with
# every proxied connection, so the writer reopens a body for append rather than hold more.
FILE_LIMIT = 8
# The writer lets work build up for this long from the first pending enqueue, or until a batch
# is ready. Larger queues have headroom to delay some writer work until a transfer has arrived,
# while the per-chunk writes still release the interpreter lock.
WRITE_DELAY = 0.01
WRITE_BATCH_MIN = 1024 * 1024
WRITE_BATCH = 4 * 1024 * 1024
# writev takes at most IOV_MAX (1024 on macOS) buffers per call.
WRITE_BUFFERS = 512
# A streamed body's preview comes from its first chunks, sent while the body is still arriving: at once
# when BODY_LIMIT bytes are in, otherwise after this delay, which doubles for each later preview of the
# same body up to the limit, so a trickling stream costs a few frames rather than one per chunk.
PREVIEW_DELAY = 0.1
PREVIEW_DELAY_LIMIT = 2.0
FLOW_ID = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")
BODY_FILE = re.compile(FLOW_ID.pattern + r"\.(?:request|response)")
OWNER_LOCK = "owner.lock"
# Encryption at rest. A body file is a header, then
# AES-256-GCM chunks of 64 KiB of plaintext under a key derived for that file alone.
BODY_MAGIC = b"MTNB\x01"
CHUNK_SIZE = 64 * 1024
TAG_SIZE = 16
SALT_SIZE = 32
HEADER_SIZE = len(BODY_MAGIC) + 4 + SALT_SIZE
KEY_SIZE = 32
# How long load waits for the app to write the presentation key on standard input.
KEY_WAIT = 2.0
BODY_INFO = b"Mitten body v1\0"
# Content-Encoding as a list of RFC 9110 tokens, at most 128 characters.
ENCODING = re.compile(r"(?=.{1,128}$)[!#$%&'*+.^_`|~0-9A-Za-z-]+(?:[ \t]*,[ \t]*[!#$%&'*+.^_`|~0-9A-Za-z-]+)*")


def parse_spool_limits(text):
    """`body=N,ceiling=N,floor=N,queue=N` in bytes, as the app passes it in MITTEN_BODY_LIMITS."""
    limits = {}
    for field in text.split(","):
        name, _, value = field.partition("=")
        if name not in SPOOL_LIMITS or name in limits or not value.isascii() or not value.isdecimal() or len(value) > 18:
            raise ValueError("Invalid spool limits")
        limits[name] = int(value)
    if (limits.keys() != set(SPOOL_LIMITS) or limits["body"] < 1 or limits["ceiling"] < limits["body"]
            or limits["queue"] < BODY_LIMIT):
        raise ValueError("Invalid spool limits")
    return limits


def body_file(key):
    return f"{key[0]}.{key[1]}"


def disk_size(plaintext):
    """The size of a body file holding this much plaintext."""
    if plaintext <= 0:
        return 0
    return HEADER_SIZE + plaintext + TAG_SIZE * -(-plaintext // CHUNK_SIZE)


def plaintext_limit(disk_limit):
    """The most plaintext whose body file fits within disk_limit bytes."""
    room = disk_limit - HEADER_SIZE
    if room <= TAG_SIZE:
        return 0
    full, rest = divmod(room, CHUNK_SIZE + TAG_SIZE)
    return full * CHUNK_SIZE + max(0, rest - TAG_SIZE)


def chunk_nonce(index, final):
    return index.to_bytes(8, "big") + b"\0\0\0" + (b"\1" if final else b"\0")


def body_cipher(key, salt, name):
    """AES-256-GCM under a key for this file alone: HKDF-SHA256 of the presentation key, the file's
    random salt and its name. A file renamed to another body's name no longer verifies."""
    from cryptography.hazmat.primitives import hashes
    from cryptography.hazmat.primitives.ciphers.aead import AESGCM
    from cryptography.hazmat.primitives.kdf.hkdf import HKDF
    derived = HKDF(algorithm=hashes.SHA256(), length=32, salt=salt,
                   info=BODY_INFO + name.encode("ascii")).derive(key)
    return AESGCM(derived)


def body_header(salt):
    return BODY_MAGIC + CHUNK_SIZE.to_bytes(4, "big") + salt


def canonical_uuid(name):
    if type(name) is not str or len(name) != 36:
        return False
    try:
        return str(uuid.UUID(name)) == name
    except ValueError:
        return False


def open_private(path, kind, mode=None, *, dir_fd=None, flags=0, error="not private"):
    """Open `path` read-only without following a final symlink, as a `kind` (stat.S_IFDIR or
    stat.S_IFREG) that this user owns, with exactly `mode` permission bits, or with no group or other
    bits when `mode` is None. Return the descriptor and its fstat. Anything else closes the descriptor
    and raises ValueError(error)."""
    if kind == stat.S_IFDIR:
        flags |= os.O_DIRECTORY
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC | flags, dir_fd=dir_fd)
    try:
        info = os.fstat(fd)
        permissions = stat.S_IMODE(info.st_mode)
        if (stat.S_IFMT(info.st_mode) != kind or info.st_uid != os.getuid()
                or (permissions & 0o077 if mode is None else permissions != mode)):
            raise ValueError(error)
    except BaseException:
        os.close(fd)
        raise
    return fd, info


def body_chunks(directory_fd, name, key, limit, *, expected=None):
    """Yield authenticated chunks. The caller must consume through the final authenticated chunk."""
    from cryptography.exceptions import InvalidTag
    fd, info = open_private(name, stat.S_IFREG, 0o600, dir_fd=directory_fd, flags=os.O_NONBLOCK, error="corrupt")
    with os.fdopen(fd, "rb") as source:
        length = info.st_size
        if length < HEADER_SIZE or length > limit or (expected is not None and length != expected):
            raise ValueError("corrupt")
        header = source.read(HEADER_SIZE)
        if (len(header) != HEADER_SIZE or header[:len(BODY_MAGIC)] != BODY_MAGIC
                or int.from_bytes(header[5:9], "big") != CHUNK_SIZE):
            raise ValueError("corrupt")
        if length == HEADER_SIZE:
            raise ValueError("truncated")
        cipher = body_cipher(key, header[9:], name)
        offset, index = HEADER_SIZE, 0
        while offset < length:
            count = min(length - offset, CHUNK_SIZE + TAG_SIZE)
            sealed = source.read(count)
            if len(sealed) != count or count <= TAG_SIZE:
                raise ValueError("corrupt")
            last = offset + count == length
            if last and source.read(1):
                raise ValueError("corrupt")
            try:
                yield cipher.decrypt(chunk_nonce(index, last), sealed, header)
            except InvalidTag:
                if last:
                    try:
                        cipher.decrypt(chunk_nonce(index, False), sealed, header)
                        raise ValueError("truncated")
                    except InvalidTag:
                        pass
                raise ValueError("corrupt") from None
            offset += count
            index += 1


def read_body(directory_fd, name, key, limit=1 << 31):
    """Assemble a verified body. Test-only: the engine itself streams with body_chunks, and the tests
    and Tests/spool_reader.py read whole bodies through this."""
    plaintext = bytearray()
    for chunk in body_chunks(directory_fd, name, key, limit):
        plaintext.extend(chunk)
    return bytes(plaintext)


def mock_run_key(presentation_key, name):
    from cryptography.hazmat.primitives import hashes
    from cryptography.hazmat.primitives.kdf.hkdf import HKDF
    return HKDF(algorithm=hashes.SHA256(), length=32, salt=None,
                info=MOCK_RUN_INFO + name.encode("ascii")).derive(presentation_key)


class MockBodyInput:
    """The engine's shared lease on a single private publication run."""
    def __init__(self, path, session, presentation_key):
        name = session.lower()
        if not canonical_uuid(name) or os.path.basename(path) != name or len(presentation_key or b"") != KEY_SIZE:
            raise ValueError("invalid mock run")
        self.key = mock_run_key(presentation_key, name)
        error = "invalid mock run"
        root, _ = open_private(os.path.dirname(path), stat.S_IFDIR, 0o700, error=error)
        try:
            self.fd, _ = open_private(name, stat.S_IFDIR, 0o700, dir_fd=root, error=error)
        finally:
            os.close(root)
        try:
            self.owner, _ = open_private(OWNER_LOCK, stat.S_IFREG, 0o600, dir_fd=self.fd, flags=os.O_NONBLOCK,
                                         error=error)
            try:
                fcntl.flock(self.owner, fcntl.LOCK_SH | fcntl.LOCK_NB)
            except BaseException:
                os.close(self.owner)
                raise
        except BaseException:
            os.close(self.fd)
            raise

    def close(self):
        os.close(self.fd)
        os.close(self.owner)


def read_spool_key(fd=0, timeout=KEY_WAIT):
    """The presentation key the app writes on the engine's standard input: exactly 32 bytes, then end
    of file. Standard input then points at /dev/null, so nothing the engine starts inherits it."""
    data = bytearray()
    deadline = time.monotonic() + timeout
    try:
        while len(data) <= KEY_SIZE:
            remaining = deadline - time.monotonic()
            if remaining <= 0 or not select.select([fd], [], [], remaining)[0]:
                return None
            chunk = os.read(fd, KEY_SIZE + 1 - len(data))
            if not chunk:
                break
            data += chunk
    except OSError:
        return None
    finally:
        try:
            null = os.open(os.devnull, os.O_RDONLY | os.O_CLOEXEC)
        except OSError:
            null = None
        # If fd was already closed, /dev/null may have taken its number: then it is already in place.
        if null is not None and null != fd:
            try:
                os.dup2(null, fd)
            except OSError:
                pass
            finally:
                os.close(null)
    return bytes(data) if len(data) == KEY_SIZE else None


class SpooledStream:
    """A message's `stream` attribute that hands the HTTP layer the spool's copy callable.

    The pinned HTTP layer (mitmproxy 12.3.2, HttpStream.check_body_size) switches a buffered body of
    unknown length to streaming mid-transfer by assigning `stream = True`, and runs no hook in
    between. Whenever the stored value is True, this returns the copy callable instead, so the layer
    passes every chunk through it. Any other value, including False, reads back unchanged.
    """

    def __get__(self, message, owner=None):
        if message is None:
            return self
        state = message.__dict__
        value = state.get("_mitten_stream", False)
        if value is True and state.get("_mitten_copy") is not None:
            return state["_mitten_copy"]
        return value

    def __set__(self, message, value):
        message.__dict__["_mitten_stream"] = value


_spooled_classes = {}


def spooled_class(cls):
    """A subclass of a message class whose `stream` is a SpooledStream. isinstance checks still hold."""
    if isinstance(cls.__dict__.get("stream"), SpooledStream):
        return cls
    spooled = _spooled_classes.get(cls)
    if spooled is None:
        spooled = type(cls.__name__, (cls,), {"stream": SpooledStream(), "__module__": cls.__module__,
                                              "__qualname__": cls.__qualname__})
        _spooled_classes[cls] = spooled
    return spooled


def body_settings():
    """The body spool directory, its limits, the saved mock bodies directory and the run's key, as the app
    launched the engine. The key arrives on standard input, and only when there is a directory to use it."""
    spool, mock_bodies = os.environ.get("MITTEN_BODY_SPOOL"), os.environ.get("MITTEN_MOCK_BODIES")
    key = read_spool_key() if spool or mock_bodies else None
    return spool, os.environ.get("MITTEN_BODY_LIMITS", ""), mock_bodies, key


class StreamPreview:
    """The first chunks of one streamed body, for the `preview` events sent while it still arrives.

    It holds the three headers the preview needs rather than the flow or the message, because the
    message holds the stream callable that holds this.
    """
    __slots__ = ("flow", "headers", "data", "sent", "delay", "timer", "finished", "capped", "retrying",
                 "stream_format")

    def __init__(self, flow, message):
        # Weak, so the flow's message, which holds the stream callable, does not keep the flow alive.
        try:
            self.flow = weakref.ref(flow)
        except TypeError:
            self.flow = lambda: flow
        self.headers = {name: message.headers.get(name, "")
                        for name in ("content-encoding", "content-length")}
        self.headers["content-type"] = body_content_type(message.headers)
        self.data = bytearray()
        self.sent = 0
        self.delay = PREVIEW_DELAY
        self.timer = None
        self.finished = False
        # The budget cut a chunk short: the preview can no longer continue without a gap.
        self.capped = False
        # The timer is a retry after the app was too busy, not the first delay.
        self.retrying = False
        # The copy callable may continue collecting event windows after the raw preview fills.
        self.stream_format = None


class _Body:
    """The event loop's view of one body being kept: bytes queued and the first reason it stopped."""
    __slots__ = ("kept", "reason", "encoding")

    def __init__(self, encoding, reason=None):
        self.kept = 0
        self.reason = reason
        self.encoding = encoding


class _File:
    """The writer's view of one body file. `fd` is None while the file is closed between writes.

    `buffer` holds plaintext not yet sealed: never more than one chunk once a write is done, because
    the last full chunk waits until more data or the end shows whether it is final. `reserved` is what
    the body still has to write once it ends: its buffer and the final chunk's tag.
    """
    __slots__ = ("fd", "created", "written", "disk", "reason", "cipher", "header", "index", "buffer", "reserved")

    def __init__(self, reason=None):
        self.fd = None
        self.created = False
        self.written = 0
        self.disk = 0
        self.reason = reason
        self.cipher = None
        self.header = None
        self.index = 0
        self.buffer = bytearray()
        self.reserved = 0


class Spool:
    """Writes complete bodies to the app's private spool directory on its own thread.

    The event loop only queues work and never waits on disk. It enforces the per-body cap and the
    queue bound. The writer enforces the session ceiling, the free space floor and write errors. A
    body that cannot be kept in full is reported incomplete, with the prefix that was written and
    the first reason it stopped. Nothing here delays or alters traffic.
    """

    def __init__(self, directory, limits, notify, key, free_space=None, clock=time.monotonic):
        if type(key) is not bytes or len(key) != KEY_SIZE:
            raise ValueError("A 32-byte presentation key is required")
        # Fail here, not on the first body, if the runtime cannot encrypt.
        body_cipher(key, bytes(SALT_SIZE), "probe")
        fd, _ = open_private(directory, stat.S_IFDIR, error="The spool directory is not private to this user")
        self.directory = directory
        self.fd = fd
        self.key = key
        # Test-only: Tests/body_origin.py restores the launch cap from it between cases.
        self.body_limit = limits["body"]
        # The cap is on the file; the loop side counts plaintext.
        self.plaintext_limit = plaintext_limit(limits["body"])
        self.ceiling = limits["ceiling"]
        self.floor = limits["floor"]
        self.queue_limit = limits["queue"]
        self.write_batch = max(WRITE_BATCH_MIN, min(WRITE_BATCH, self.queue_limit // 8))
        # Called on the writer thread when records become available after none were waiting.
        self.notify = notify
        self.free_space = free_space or self.volume_free
        self.clock = clock
        # Event loop side.
        self.bodies = {}
        # Shared.
        self.lock = threading.Lock()
        self.wake = threading.Condition(self.lock)
        self.ops = collections.deque()
        # The age of the oldest operation still pending, including time spent writing a prior batch.
        self.pending_since = None
        self.queued = 0
        self.records = collections.deque()
        self.stopping = False
        # Writer side.
        self.files = {}
        # Bodies whose files are open, least recently written first, at most FILE_LIMIT.
        self.open_files = collections.OrderedDict()
        self.written_since_check = 0
        # Disk bytes that open bodies will still write: buffered plaintext and final tags. Counted with
        # usage against the ceiling, and kept across rescans, which see only what is on disk.
        self.reserved = 0
        self.failed_until = float("-inf")
        self.scanned_at = None
        self.low = False
        self.closed = False
        try:
            # The app holds owner.lock for as long as the presentation lasts and deletes it first when
            # the presentation ends. A spool that started with the lock and has lost it is discarded.
            self.owned = self.has_owner()
            self.usage = self.scan()
            self.thread = threading.Thread(target=self.run, name="Mitten body spool", daemon=True)
            self.thread.start()
        except BaseException:
            os.close(fd)
            raise

    # Event loop side.

    def following(self, key):
        return key in self.bodies

    def data(self, key, chunk, encoding=NO_ENCODING):
        body = self.bodies.get(key)
        if body is None:
            if len(self.bodies) >= OPEN_LIMIT:
                self.bodies[key] = _Body(encoding, "backlog")
                return
            body = self.bodies[key] = _Body(encoding)
            if not self.push(("open", key), 0, force=True):
                body.reason = "backlog"
        if body.reason is not None:
            return
        room = self.plaintext_limit - body.kept
        if len(chunk) > room:
            chunk = chunk[:room]
            body.reason = "bodyLimit"
        if chunk:
            if self.push(("data", key, chunk), len(chunk)):
                body.kept += len(chunk)
            else:
                body.reason = "backlog"

    def finish(self, key, reason=None):
        body = self.bodies.pop(key, None)
        if body is not None:
            self.push(("close", key, body.reason or reason, body.encoding), 0, force=True)

    def store(self, key, content, encoding=NO_ENCODING):
        self.data(key, content, encoding)
        self.finish(key)

    def unavailable(self, key, encoding=NO_ENCODING):
        """A body streamed past the copy callable, so none of it was kept."""
        self.push(("note", key, "streamUnavailable", encoding), 0, force=True)

    def interrupt(self, flow_id):
        for side in SIDES:
            self.finish((flow_id, side), "interrupted")

    def barrier(self, callback):
        """Call `callback` on the writer thread once every operation queued before it has been handled,
        so the records of bodies closed before it have been posted. False once the spool has stopped."""
        return self.push(("barrier", callback), 0, force=True)

    def push(self, op, size, force=False):
        with self.lock:
            if self.stopping or (not force and self.queued + size > self.queue_limit):
                return False
            # Wake an idle writer, or end its wait early once a full batch is ready.
            if not self.ops:
                self.pending_since = self.clock()
                self.wake.notify()
            elif self.queued < self.write_batch <= self.queued + size:
                self.wake.notify()
            self.ops.append((op, size))
            self.queued += size
        return True

    def take(self, limit):
        with self.lock:
            return [self.records.popleft() for _ in range(min(limit, len(self.records)))]

    def has_records(self):
        with self.lock:
            return bool(self.records)

    def has_owner(self):
        try:
            os.stat(OWNER_LOCK, dir_fd=self.fd, follow_symlinks=False)
            return True
        except FileNotFoundError:
            return False
        except OSError:
            # Only a missing lock means the app discarded the presentation.
            return True

    def discarded(self):
        return self.owned and not self.has_owner()

    def halt(self):
        """Stop keeping bodies at once, without waiting: the app can no longer receive their records."""
        with self.lock:
            self.stopping = True
            self.ops.clear()
            self.pending_since = None
            self.wake.notify_all()

    def close(self, remove=False):
        """Stop writing. Bodies still open are left as they are: their records can no longer reach the app.

        With `remove`, Mitten has gone, so delete the session directory as well. A presentation the
        app has already discarded is deleted too, since files written after its deletion would remain.
        """
        with self.lock:
            # done() and the parent-loss fallback can both reach here, on different threads.
            if self.closed:
                return
            self.closed = True
        self.halt()
        self.thread.join(1.0)
        if not self.thread.is_alive():
            for target in self.files.values():
                self.release(target)
            self.files.clear()
            self.open_files.clear()
        if remove or self.discarded():
            self.remove()
        self.key = None
        try:
            os.close(self.fd)
        except OSError:
            pass

    def remove(self):
        try:
            with os.scandir(self.fd) as entries:
                names = [entry.name for entry in entries]
            for name in names:
                if BODY_FILE.fullmatch(name) or name == OWNER_LOCK:
                    try:
                        os.unlink(name, dir_fd=self.fd)
                    except FileNotFoundError:
                        pass
            os.rmdir(self.directory)
        except OSError:
            # The app's next launch sweeps anything left.
            pass

    # Writer side.

    def run(self):
        while True:
            with self.lock:
                while not self.ops and not self.stopping:
                    self.wake.wait()
                if not self.stopping and self.queued < self.write_batch and self.pending_since is not None:
                    elapsed = max(0.0, self.clock() - self.pending_since)
                    remaining = WRITE_DELAY - elapsed
                    if remaining > 0:
                        self.wake.wait(remaining)
                if self.stopping:
                    return
                batch = list(self.ops)
                self.ops.clear()
                self.pending_since = None
            buffered = self.buffered()
            try:
                for op in self.coalesce(batch):
                    # Close must not wait for a long batch, nor find files opened after it removed them.
                    if self.stopping:
                        break
                    try:
                        self.handle(op)
                    except Exception:
                        # A spool failure never stops the writer, and never reaches traffic.
                        pass
            finally:
                # Plaintext waiting in a partial chunk stays counted until it reaches disk.
                released = sum(size for _, size in batch) - (self.buffered() - buffered)
                with self.lock:
                    self.queued -= released

    @staticmethod
    def coalesce(batch):
        """Join every chunk of one body in a batch into one data operation at its first chunk's place.

        Only the order within a body matters: its open comes before its first chunk, and its close
        after its last, so each body is written once per batch however its chunks interleave.
        """
        merged = []
        pending = {}
        for op, _ in batch:
            if op[0] == "data":
                index = pending.get(op[1])
                if index is None:
                    pending[op[1]] = len(merged)
                    merged.append(("data", op[1], [op[2]]))
                else:
                    merged[index][2].append(op[2])
            else:
                if op[0] == "close":
                    pending.pop(op[1], None)
                merged.append(op)
        return merged

    def handle(self, op):
        kind, key = op[0], op[1]
        if kind == "open":
            self.files[key] = self.open(key)
        elif kind == "data":
            target = self.files.get(key)
            if target is not None and target.created and target.reason is None:
                self.write(key, target, op[2])
        elif kind == "close":
            self.seal(key, self.files.pop(key, None), op[2], op[3])
        elif kind == "note":
            self.report(key, 0, op[2], op[3])
        elif kind == "barrier":
            key()

    def open(self, key):
        if self.discarded():
            # The app has deleted the presentation, or something else removed its lock. Keep nothing
            # more, delete what is left, and say so while the app can still hear it. Records still
            # queued describe files about to go, so they never reach the app.
            with self.lock:
                self.records.clear()
            self.post({"diagnostic": "spoolDiscarded"})
            self.halt()
            for target in list(self.open_files.values()):
                self.release(target)
            self.open_files.clear()
            for target in self.files.values():
                target.buffer = bytearray()
                target.cipher = None
            self.key = None
            self.remove()
            return _File("writeFailed")
        if self.clock() < self.failed_until:
            return _File("writeFailed")
        if len(self.files) >= OPEN_LIMIT:
            return _File("backlog")
        if not self.room(HEADER_SIZE):
            return _File("sessionLimit")
        if not self.enough_space():
            return _File("diskLow")
        target = _File()
        try:
            self.hold(key, target, os.open(body_file(key), os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
                                           | os.O_CLOEXEC, 0o600, dir_fd=self.fd))
            target.created = True
        except OSError as error:
            target.reason = "writeFailed"
            # A file already in the way is this body's problem, not the disk's.
            if error.errno not in (errno.EEXIST, errno.ELOOP):
                self.failed_until = self.clock() + WRITE_FAILURE_PAUSE
            return target
        try:
            salt = os.urandom(SALT_SIZE)
            target.header = body_header(salt)
            target.cipher = body_cipher(self.key, salt, body_file(key))
            self.emit(target, [target.header])
        except Exception:
            # The file is closed and deleted when the body ends, with one writeFailed record.
            self.fail(target)
        return target

    def buffered(self):
        return sum(len(target.buffer) for target in self.files.values())

    def hold(self, key, target, fd):
        """Keep `fd` open for this body, closing the least recently written file beyond FILE_LIMIT."""
        target.fd = fd
        self.open_files[key] = target
        self.open_files.move_to_end(key)
        while len(self.open_files) > FILE_LIMIT:
            _, oldest = self.open_files.popitem(last=False)
            self.release(oldest)

    @staticmethod
    def release(target):
        if target.fd is not None:
            try:
                os.close(target.fd)
            except OSError:
                target.reason = target.reason or "writeFailed"
            target.fd = None

    def reopen(self, key, target):
        if target.fd is not None:
            self.open_files.move_to_end(key)
            return True
        try:
            # Append only to the file this body created. The app may have deleted it since.
            self.hold(key, target, os.open(body_file(key), os.O_WRONLY | os.O_APPEND | os.O_NOFOLLOW | os.O_CLOEXEC,
                                           dir_fd=self.fd))
        except OSError:
            target.reason = "writeFailed"
            return False
        return True

    def write(self, key, target, chunks):
        size = sum(len(chunk) for chunk in chunks)
        pending = len(target.buffer) + size
        sealing = max(0, (pending - 1) // CHUNK_SIZE)
        # The disk this body takes once the operation is done: the chunks sealed now, and its buffer
        # with the final tag, reserved until it ends.
        reserve = pending - sealing * CHUNK_SIZE + TAG_SIZE
        if not self.room(sealing * (CHUNK_SIZE + TAG_SIZE) + reserve - target.reserved):
            target.reason = "sessionLimit"
            return
        self.written_since_check += size
        if self.written_since_check >= FLOOR_CHECK:
            self.written_since_check = 0
            if not self.enough_space():
                target.reason = "diskLow"
                return
        if sealing and not self.reopen(key, target):
            return
        self.reserve(target, reserve)
        try:
            for chunk in chunks:
                # Copy each input into the pending chunk only as far as it fills, so the buffer never
                # holds more than one chunk, however large the input.
                with memoryview(chunk) as view:
                    offset = 0
                    while offset < len(view):
                        if len(target.buffer) == CHUNK_SIZE:
                            # More data follows, so this chunk is not the final one.
                            self.seal_chunk(target)
                            if target.reason is not None:
                                self.fail(target)
                                return
                        take = min(CHUNK_SIZE - len(target.buffer), len(view) - offset)
                        target.buffer += view[offset:offset + take]
                        offset += take
        except Exception:
            # Encryption failed: the file is deleted when the body ends, with one writeFailed record.
            self.fail(target)

    def fail(self, target):
        """A body that can no longer be kept: drop what it buffered, which will never be written."""
        target.reason = "writeFailed"
        target.buffer = bytearray()
        self.reserve(target, 0)

    def seal_chunk(self, target):
        """Seal and write the pending chunk, known not to be final. Writing each chunk as it is
        sealed hands the interpreter lock back, which encryption holds, so the loop never waits long."""
        with memoryview(target.buffer) as view:
            sealed = target.cipher.encrypt(chunk_nonce(target.index, False), view[:CHUNK_SIZE], target.header)
        target.index += 1
        del target.buffer[:CHUNK_SIZE]
        target.written += CHUNK_SIZE
        self.emit(target, [sealed])

    def reserve(self, target, amount):
        self.reserved += amount - target.reserved
        target.reserved = amount

    def emit(self, target, pieces):
        """Write sealed bytes in full, at most WRITE_BUFFERS buffers per call."""
        if target.reason == "writeFailed":
            return
        views = collections.deque(memoryview(piece) for piece in pieces if piece)
        try:
            while views:
                count = os.writev(target.fd, list(itertools.islice(views, WRITE_BUFFERS)))
                if count <= 0:
                    raise OSError(errno.EIO, "No progress writing a body")
                target.disk += count
                self.usage += count
                # Drop what was written, including a partly written buffer.
                while views and count >= len(views[0]):
                    count -= len(views[0])
                    views.popleft()
                if views and count:
                    views[0] = views[0][count:]
        except OSError:
            target.reason = "writeFailed"
            self.failed_until = self.clock() + WRITE_FAILURE_PAUSE
        except Exception:
            # Not the disk's fault, such as MemoryError: this body alone fails.
            target.reason = "writeFailed"

    def seal(self, key, target, reason, encoding):
        if target is None:
            self.report(key, 0, reason or "writeFailed", encoding)
            return
        try:
            if target.created and target.reason != "writeFailed" and target.buffer:
                # Seal what is left as the final chunk, so a kept prefix verifies.
                if self.reopen(key, target):
                    final = bytes(target.buffer)
                    sealed = target.cipher.encrypt(chunk_nonce(target.index, True), final, target.header)
                    target.buffer.clear()
                    self.emit(target, [sealed])
                    if target.reason != "writeFailed":
                        target.written += len(final)
                        target.index += 1
        except Exception:
            target.reason = "writeFailed"
        target.buffer.clear()
        self.reserve(target, 0)
        self.open_files.pop(key, None)
        self.release(target)
        if target.created and (target.written == 0 or target.reason == "writeFailed"):
            # An unsealed file cannot be told from a truncated one, so a failed write keeps nothing.
            try:
                os.unlink(body_file(key), dir_fd=self.fd)
                self.usage -= target.disk
            except OSError:
                pass
            target.written = target.disk = 0
        # The writer's reason explains the kept prefix better than a later cap on the loop side.
        reason = target.reason or reason
        if reason is None and target.written == 0:
            reason = "writeFailed"
        self.report(key, target.written, reason, encoding, target.disk)

    def report(self, key, size, reason, encoding, disk=0):
        encoding, content_type = encoding
        record = {"flowID": key[0], "side": key[1], "bytes": size, "diskBytes": disk, "complete": reason is None}
        if reason is not None:
            record["reason"] = reason
        if content_type:
            # The charset of a body whose response event may never come, such as a transfer cut short.
            record["contentType"] = content_type
        if encoding:
            # A list of content-coding tokens, or a placeholder the app shows as unrecognized.
            record["encoding"] = encoding.lower() if ENCODING.fullmatch(encoding) else "unrecognized"
        self.post(record)

    def post(self, record):
        with self.lock:
            first = not self.records
            self.records.append(record)
        if first:
            self.notify()

    def room(self, extra):
        if self.usage + self.reserved + extra <= self.ceiling:
            return True
        # The app deletes evicted bodies, so rescan before refusing, at most once per interval.
        if self.scanned_at is None or self.clock() - self.scanned_at >= SCAN_INTERVAL:
            self.usage = self.scan()
        return self.usage + self.reserved + extra <= self.ceiling

    def scan(self):
        total = 0
        try:
            with os.scandir(self.fd) as entries:
                for entry in entries:
                    try:
                        info = entry.stat(follow_symlinks=False)
                    except OSError:
                        continue
                    if stat.S_ISREG(info.st_mode):
                        total += info.st_size
        except OSError:
            pass
        self.scanned_at = self.clock()
        return total

    def enough_space(self):
        try:
            free = self.free_space()
        except OSError:
            return True
        if free >= self.floor:
            self.low = False
            return True
        if not self.low:
            self.low = True
            self.post({"diagnostic": "spoolDiskLow"})
        return False

    def volume_free(self):
        info = os.fstatvfs(self.fd)
        return info.f_bavail * info.f_frsize
