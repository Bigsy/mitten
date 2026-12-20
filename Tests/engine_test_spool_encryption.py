"""Bodies at rest: encryption, the on-disk format and the spool key's handoff from the app."""
import errno
import os
from pathlib import Path
import sys
import threading
import time
import unittest
from unittest.mock import patch


if __package__:
    from .bridge_test_support import patch_engine
    from .origin_helpers import poll_until
    from .spool_test_support import bridge, LIMITS, KEY, SpoolCase
else:
    with patch.object(sys, "path", [str(Path(__file__).resolve().parent), *sys.path]):
        from bridge_test_support import patch_engine
        from origin_helpers import poll_until
        from spool_test_support import bridge, LIMITS, KEY, SpoolCase


class EncryptionTests(SpoolCase):
    """The on-disk format."""

    def read(self, name, secret=KEY):
        fd = os.open(self.directory, os.O_RDONLY | os.O_DIRECTORY)
        try:
            return bridge.read_body(fd, name, secret)
        finally:
            os.close(fd)

    def stored_body(self, data, **limits):
        spool = self.spool(**limits)
        key = self.key()
        for start in range(0, len(data), 40_000):
            spool.data(key, data[start:start + 40_000])
        spool.finish(key)
        [record] = self.records(spool, 1)
        return key, record

    def test_bodies_round_trip_at_every_chunk_boundary(self):
        size_of = bridge.CHUNK_SIZE
        for size in (1, size_of - 1, size_of, size_of + 1, 2 * size_of, 2 * size_of + 7, 300_000):
            with self.subTest(size=size):
                data = os.urandom(size)
                key, record = self.stored_body(data)
                self.assertEqual((record["bytes"], record["complete"]), (size, True))
                self.assertEqual(record["diskBytes"], bridge.disk_size(size))
                self.assertEqual(os.stat(Path(self.directory, bridge.body_file(key))).st_size, bridge.disk_size(size))
                self.assertEqual(self.contents(key), data)
                if size >= 16:
                    # A shorter run of random bytes can occur in ciphertext by chance.
                    self.assertNotIn(data[:64], self.raw(key))

    def test_disk_and_plaintext_limits_agree(self):
        for limit in (bridge.HEADER_SIZE, bridge.HEADER_SIZE + bridge.TAG_SIZE + 1, 1000, 65_593, 65_594, 131_186,
                      64 * 1024 * 1024, 1024 * 1024 * 1024):
            plain = bridge.plaintext_limit(limit)
            self.assertLessEqual(bridge.disk_size(plain), limit)
            self.assertGreater(bridge.disk_size(plain + 1), limit)

    def test_a_wrong_key_is_refused(self):
        key, _ = self.stored_body(os.urandom(100_000))
        with self.assertRaisesRegex(ValueError, "corrupt"):
            self.contents(key, secret=bytes(32))

    def test_a_flipped_byte_anywhere_is_refused(self):
        data = os.urandom(150_000)
        key, _ = self.stored_body(data)
        path = Path(self.directory, bridge.body_file(key))
        original = path.read_bytes()
        chunk = bridge.CHUNK_SIZE + bridge.TAG_SIZE
        for label, offset in (("magic", 0), ("chunk size", 6), ("salt", 20), ("ciphertext", bridge.HEADER_SIZE + 5),
                              ("tag", bridge.HEADER_SIZE + chunk - 3), ("final chunk", len(original) - 1)):
            with self.subTest(label=label):
                altered = bytearray(original)
                altered[offset] ^= 1
                path.write_bytes(altered)
                with self.assertRaises(ValueError):
                    self.contents(key)
        path.write_bytes(original)
        self.assertEqual(self.contents(key), data)

    def test_truncation_is_detected(self):
        key, _ = self.stored_body(os.urandom(3 * bridge.CHUNK_SIZE))
        path = Path(self.directory, bridge.body_file(key))
        original = path.read_bytes()
        chunk = bridge.CHUNK_SIZE + bridge.TAG_SIZE
        path.write_bytes(original[:bridge.HEADER_SIZE + chunk])
        with self.assertRaisesRegex(ValueError, "truncated"):
            self.contents(key)
        path.write_bytes(original[:bridge.HEADER_SIZE + chunk + 1000])
        with self.assertRaisesRegex(ValueError, "corrupt"):
            self.contents(key)
        path.write_bytes(original[:bridge.HEADER_SIZE])
        with self.assertRaisesRegex(ValueError, "truncated"):
            self.contents(key)
        path.write_bytes(original[:bridge.HEADER_SIZE + 10])
        with self.assertRaisesRegex(ValueError, "corrupt"):
            self.contents(key)

    def test_swapped_chunks_are_refused(self):
        key, _ = self.stored_body(os.urandom(3 * bridge.CHUNK_SIZE))
        path = Path(self.directory, bridge.body_file(key))
        data = path.read_bytes()
        chunk = bridge.CHUNK_SIZE + bridge.TAG_SIZE
        head, first, second = data[:bridge.HEADER_SIZE], data[bridge.HEADER_SIZE:bridge.HEADER_SIZE + chunk], \
            data[bridge.HEADER_SIZE + chunk:bridge.HEADER_SIZE + 2 * chunk]
        path.write_bytes(head + second + first + data[bridge.HEADER_SIZE + 2 * chunk:])
        with self.assertRaisesRegex(ValueError, "corrupt"):
            self.contents(key)

    def test_a_file_renamed_to_another_body_is_refused(self):
        first, _ = self.stored_body(os.urandom(1000))
        second = (first[0], "request")
        os.rename(Path(self.directory, bridge.body_file(first)), Path(self.directory, bridge.body_file(second)))
        with self.assertRaisesRegex(ValueError, "corrupt"):
            self.contents(second)

    def test_a_kept_prefix_of_an_incomplete_body_verifies(self):
        data = os.urandom(5 * bridge.CHUNK_SIZE)
        limit = bridge.disk_size(2 * bridge.CHUNK_SIZE + 123)
        key, record = self.stored_body(data, body=limit)
        self.assertEqual((record["complete"], record["reason"]), (False, "bodyLimit"))
        self.assertEqual(self.contents(key), data[:record["bytes"]])
        self.assertLessEqual(record["diskBytes"], limit)

    def test_an_interrupted_body_keeps_a_sealed_prefix(self):
        spool = self.spool()
        key = self.key()
        spool.data(key, b"p" * 100_000)
        spool.finish(key, "interrupted")
        [record] = self.records(spool, 1)
        self.assertEqual(record["reason"], "interrupted")
        self.assertEqual(self.contents(key), b"p" * 100_000)

    def test_every_file_has_its_own_salt_and_key(self):
        spool = self.spool()
        keys = [self.key() for _ in range(200)]
        for key in keys:
            spool.store(key, b"same plaintext")
        self.records(spool, len(keys))
        salts = {self.raw(key)[9:bridge.HEADER_SIZE] for key in keys}
        ciphertexts = {self.raw(key)[bridge.HEADER_SIZE:] for key in keys}
        self.assertEqual(len(salts), len(keys))
        self.assertEqual(len(ciphertexts), len(keys))

    def test_buffered_plaintext_stays_counted_in_the_queue(self):
        spool = self.spool()
        key = self.key()
        spool.data(key, b"b" * 1000)
        poll_until(lambda: key in spool.files)
        time.sleep(0.1)
        self.assertEqual(spool.queued, 1000)
        spool.finish(key)
        self.records(spool, 1)
        time.sleep(0.05)
        self.assertEqual(spool.queued, 0)

    def test_a_failed_write_keeps_no_file(self):
        spool = self.spool()
        original = os.writev
        calls = [0]

        def failing_second(fd, buffers):
            calls[0] += 1
            if calls[0] == 2:
                raise OSError(errno.EIO, "I/O error")
            return original(fd, buffers)

        key = self.key()
        with patch.object(bridge.os, "writev", failing_second):
            spool.data(key, os.urandom(3 * bridge.CHUNK_SIZE))
            spool.finish(key)
            [record] = self.records(spool, 1)
        self.assertEqual((record["reason"], record["bytes"], record["diskBytes"]), ("writeFailed", 0, 0))
        self.assertFalse(Path(self.directory, bridge.body_file(key)).exists())

    def wait_for_buffers(self, spool, keys, timeout=3):
        if not poll_until(lambda: all(key in spool.files and spool.files[key].buffer for key in keys), timeout, 0.005):
            self.fail("the writer never buffered the bodies")

    def test_buffered_bodies_are_reserved_against_the_ceiling(self):
        # Each body's buffer and final tag count before they reach disk, across rescans.
        spool = self.spool(body=150, ceiling=150)
        first, second = self.key(), self.key()
        spool.data(first, b"a" * 50)
        self.wait_for_buffers(spool, [first])
        self.now[0] += 10
        spool.data(second, b"b" * 50)
        self.wait_for_buffers(spool, [first])
        time.sleep(0.1)
        spool.finish(first)
        spool.finish(second)
        records = {record["flowID"]: record for record in self.records(spool, 2)}
        self.assertTrue(records[first[0]]["complete"])
        self.assertEqual(records[second[0]]["reason"], "sessionLimit")
        on_disk = sum(entry.stat().st_size for entry in Path(self.directory).iterdir())
        self.assertLessEqual(on_disk, 150)
        self.assertEqual(spool.reserved, 0)

    def test_records_queued_before_a_discard_never_reach_the_app(self):
        # A record for a file the discard deletes must not follow the diagnostic.
        Path(self.directory, bridge.OWNER_LOCK).write_bytes(b"")
        spool = self.spool()
        spool.store(self.key(), b"x")
        poll_until(spool.has_records, interval=0.005)
        os.unlink(Path(self.directory, bridge.OWNER_LOCK))
        spool.store(self.key(), b"y")
        poll_until(lambda: not os.path.exists(self.directory), interval=0.005)
        time.sleep(0.05)
        self.assertEqual(spool.take(64), [{"diagnostic": "spoolDiscarded"}])
        self.assertIsNone(spool.key)

    def failing_cipher(self, index, final):
        """body_cipher whose AES-GCM fails on one chunk, as an exception inside cryptography would."""
        real = bridge.body_cipher

        def make(key, salt, name):
            cipher = real(key, salt, name)

            class Failing:
                def encrypt(self, nonce, data, aad):
                    if nonce == bridge.chunk_nonce(index, final):
                        raise MemoryError("injected")
                    return cipher.encrypt(nonce, data, aad)
            return Failing()
        return patch_engine(bridge, "body_cipher", make)

    def test_an_encryption_failure_mid_body_keeps_nothing(self):
        # A failed middle chunk must not leave a mis-sealed body reported complete.
        spool = self.spool()
        key = self.key()
        with self.failing_cipher(1, False):
            spool.store(key, os.urandom(3 * bridge.CHUNK_SIZE))
            [record] = self.records(spool, 1)
        self.assertEqual((record["reason"], record["bytes"], record["diskBytes"]), ("writeFailed", 0, 0))
        self.assertFalse(Path(self.directory, bridge.body_file(key)).exists())

    def test_an_encryption_failure_at_the_final_chunk_keeps_nothing_and_reports_once(self):
        spool = self.spool()
        key, after = self.key(), self.key()
        with self.failing_cipher(0, True):
            spool.store(key, b"z")
            [record] = self.records(spool, 1)
        self.assertEqual((record["flowID"], record["reason"], record["bytes"]), (key[0], "writeFailed", 0))
        self.assertFalse(Path(self.directory, bridge.body_file(key)).exists())
        self.assertNotIn(key, spool.open_files)
        spool.store(after, b"fine")
        [record] = self.records(spool, 1)
        self.assertTrue(record["complete"])

    def test_a_failed_write_stops_sealing_and_the_buffer_holds_one_chunk(self):
        # No second copy of a whole batch, and no sealing after the disk refused a write.
        spool = self.spool()
        key = self.key()
        gate = threading.Event()
        original_handle = spool.handle
        spool.handle = lambda op: (gate.wait(5), original_handle(op))
        largest = [0]
        seals = [0]
        real = bridge.body_cipher

        def watching(secret, salt, name):
            cipher = real(secret, salt, name)

            class Watching:
                def encrypt(self, nonce, data, aad):
                    seals[0] += 1
                    target = spool.files.get(key)
                    if target is not None:
                        largest[0] = max(largest[0], len(target.buffer))
                    return cipher.encrypt(nonce, data, aad)
            return Watching()

        piece = os.urandom(bridge.CHUNK_SIZE)
        with patch_engine(bridge, "body_cipher", watching):
            for _ in range(64):
                spool.data(key, piece)
            spool.finish(key)
            gate.set()
            [record] = self.records(spool, 1)
        self.assertTrue(record["complete"])
        self.assertLessEqual(largest[0], bridge.CHUNK_SIZE)
        self.assertEqual(seals[0], 64)
        # Recheck P2.5: one input as large as the queue is copied a chunk at a time too.
        key = self.key()
        largest[0] = seals[0] = 0
        whole = os.urandom(32 * 1024 * 1024)
        with patch_engine(bridge, "body_cipher", watching):
            spool.store(key, whole)
            [record] = self.records(spool, 1)
        self.assertTrue(record["complete"])
        self.assertLessEqual(largest[0], bridge.CHUNK_SIZE)
        self.assertEqual(self.contents(key), whole)

        failing = self.key()
        original = os.writev
        calls = [0]

        def refuse_after_header(fd, buffers):
            calls[0] += 1
            if calls[0] == 2:
                raise OSError(errno.ENOSPC, "No space left on device")
            return original(fd, buffers)

        seals[0] = 0
        key = failing
        with patch_engine(bridge, "body_cipher", watching), patch.object(bridge.os, "writev", refuse_after_header):
            spool.data(failing, os.urandom(512 * bridge.CHUNK_SIZE))
            poll_until(lambda: getattr(spool.files.get(failing), "reason", None) == "writeFailed", 5, 0.005)
            # The failed body holds nothing until it ends.
            self.assertEqual((len(spool.files[failing].buffer), spool.files[failing].reserved), (0, 0))
            spool.finish(failing)
            [record] = self.records(spool, 1)
        self.assertEqual(record["reason"], "writeFailed")
        self.assertEqual(seals[0], 1)

    def test_a_failed_header_write_keeps_no_file_or_descriptor(self):
        # Recheck P2.4: a failure other than OSError while writing the header.
        spool = self.spool()
        key, after = self.key(), self.key()
        original = os.writev
        calls = [0]

        def failing_first(fd, buffers):
            calls[0] += 1
            if calls[0] == 1:
                raise MemoryError("injected")
            return original(fd, buffers)

        with patch.object(bridge.os, "writev", failing_first):
            spool.store(key, b"x")
            [record] = self.records(spool, 1)
        self.assertEqual((record["flowID"], record["reason"], record["bytes"]), (key[0], "writeFailed", 0))
        self.assertFalse(Path(self.directory, bridge.body_file(key)).exists())
        self.assertNotIn(key, spool.open_files)
        self.assertNotIn(key, spool.files)
        spool.store(after, b"fine")
        [record] = self.records(spool, 1)
        self.assertTrue(record["complete"])

    def test_a_write_that_makes_no_progress_fails_the_body(self):
        spool = self.spool()
        key = self.key()
        original = os.writev
        calls = [0]

        def stalled(fd, buffers):
            calls[0] += 1
            return 0 if calls[0] == 2 else original(fd, buffers)

        with patch.object(bridge.os, "writev", stalled):
            spool.store(key, os.urandom(2 * bridge.CHUNK_SIZE))
            [record] = self.records(spool, 1)
        self.assertEqual(record["reason"], "writeFailed")

    def test_a_discarded_presentation_is_reported(self):
        Path(self.directory, bridge.OWNER_LOCK).write_bytes(b"")
        spool = self.spool()
        os.unlink(Path(self.directory, bridge.OWNER_LOCK))
        spool.store(self.key(), b"x")
        # The spool halts on discarding, so the diagnostic is the last thing it reports.
        self.assertEqual(self.records(spool, 1), [{"diagnostic": "spoolDiscarded"}])
        time.sleep(0.1)
        self.assertEqual(spool.take(64), [])

    def test_a_spool_needs_a_32_byte_key(self):
        for key in (None, b"", bytes(31), bytes(33), "k" * 32):
            with self.subTest(key=key), self.assertRaises(ValueError):
                bridge.Spool(self.directory, LIMITS, self.ready.set, key)


class KeyHandoffTests(unittest.TestCase):
    """The presentation key arrives on the engine's standard input and nowhere else."""

    def handoff(self, payload, close=True, timeout=1.0):
        read_end, write_end = os.pipe()
        try:
            if payload:
                os.write(write_end, payload)
            if close:
                os.close(write_end)
                write_end = None
            key = bridge.read_spool_key(read_end, timeout=timeout)
            # The descriptor now reads from /dev/null.
            self.assertEqual(os.read(read_end, 10), b"")
            return key
        finally:
            os.close(read_end)
            if write_end is not None:
                os.close(write_end)

    def test_exactly_32_bytes_then_end_of_file(self):
        self.assertEqual(self.handoff(KEY), KEY)

    def test_short_extra_and_missing_keys_are_refused(self):
        self.assertIsNone(self.handoff(KEY[:31]))
        self.assertIsNone(self.handoff(KEY + b"x"))
        self.assertIsNone(self.handoff(b""))

    def write_later(self, write_end, pieces):
        def later():
            try:
                for delay, piece in pieces:
                    time.sleep(delay)
                    os.write(write_end, piece)
            except OSError:
                # The reader has given up and closed its end.
                pass
            finally:
                os.close(write_end)
        thread = threading.Thread(target=later)
        thread.start()
        self.addCleanup(thread.join)

    def test_a_key_that_arrives_late_within_the_wait_is_accepted(self):
        read_end, write_end = os.pipe()
        self.write_later(write_end, [(0.1, KEY[:10]), (0.2, KEY[10:])])
        try:
            self.assertEqual(bridge.read_spool_key(read_end, timeout=2), KEY)
        finally:
            os.close(read_end)

    def test_a_key_that_arrives_after_the_wait_is_refused(self):
        read_end, write_end = os.pipe()
        self.write_later(write_end, [(0.5, KEY)])
        try:
            self.assertIsNone(bridge.read_spool_key(read_end, timeout=0.2))
        finally:
            os.close(read_end)

    def test_a_key_that_never_ends_is_refused_after_the_wait(self):
        started = time.monotonic()
        self.assertIsNone(self.handoff(KEY, close=False, timeout=0.3))
        self.assertLess(time.monotonic() - started, 2)

    def test_load_reads_the_key_only_when_a_spool_is_requested(self):
        addon = bridge.AllAppsBridge()
        with patch_engine(bridge, "read_spool_key", return_value=KEY) as reader:
            addon.loop = None
            addon.open_spool(None, "", None)
        reader.assert_not_called()
        self.assertIsNone(addon.spool)
        self.assertFalse(any(bytes(KEY).hex() in value for value in os.environ.values()))


if __name__ == "__main__":
    unittest.main()
