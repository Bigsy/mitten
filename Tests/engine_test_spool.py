"""The spool writer: kept bodies, limits and records, and bodies the pinned layer streams."""
import errno
import os
from pathlib import Path
import stat
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch


if __package__:
    from .origin_helpers import poll_until
    from .spool_test_support import bridge, LIMITS, KEY, Message, SlottedMessage, layer_streams, SpoolCase
else:
    with patch.object(sys, "path", [str(Path(__file__).resolve().parent), *sys.path]):
        from origin_helpers import poll_until
        from spool_test_support import bridge, LIMITS, KEY, Message, SlottedMessage, layer_streams, SpoolCase


class SpoolTests(SpoolCase):
    def test_buffered_and_streamed_bodies_are_kept_exactly(self):
        spool = self.spool()
        small, large = self.key("request"), self.key()
        spool.store(small, b'{"quantity":0}')
        chunks = [os.urandom(40_000) for _ in range(30)]
        for chunk in chunks:
            spool.data(large, chunk, ("gzip", ""))
        spool.finish(large)
        records = {record["side"]: record for record in self.records(spool, 2)}
        self.assertEqual(records["request"], {"flowID": small[0], "side": "request", "bytes": 14,
                                              "diskBytes": bridge.disk_size(14), "complete": True})
        self.assertEqual(records["response"], {"flowID": large[0], "side": "response", "bytes": 1_200_000,
                                               "diskBytes": bridge.disk_size(1_200_000), "complete": True,
                                               "encoding": "gzip"})
        self.assertEqual(self.contents(small), b'{"quantity":0}')
        self.assertEqual(self.contents(large), b"".join(chunks))
        for key in (small, large):
            self.assertEqual(stat.S_IMODE(os.stat(Path(self.directory, bridge.body_file(key))).st_mode), 0o600)

    def test_many_tiny_chunks_stay_within_iov_max(self):
        spool = self.spool()
        gate = threading.Event()
        handle = spool.handle
        spool.handle = lambda op: (gate.wait(5), handle(op))
        key = self.key()
        chunks = [bytes([index % 251]) for index in range(5000)]
        for chunk in chunks:
            spool.data(key, chunk)
        spool.finish(key)
        calls = []
        original = os.writev
        with patch.object(bridge.os, "writev", lambda fd, buffers: calls.append(len(buffers)) or original(fd, buffers)):
            gate.set()
            [record] = self.records(spool, 1)
        self.assertTrue(record["complete"], record)
        self.assertEqual(self.contents(key), b"".join(chunks))
        self.assertLessEqual(max(calls), bridge.WRITE_BUFFERS)

    def test_open_files_stay_within_the_descriptor_cap(self):
        spool = self.spool()
        keys = [self.key() for _ in range(3 * bridge.FILE_LIMIT)]
        for key in keys:
            spool.data(key, b"first ")
        poll_until(lambda: len(spool.files) >= len(keys))
        time.sleep(0.05)
        self.assertLessEqual(sum(target.fd is not None for target in list(spool.files.values())), bridge.FILE_LIMIT)
        # Bodies whose files were closed between writes are reopened and appended to.
        for key in keys:
            spool.data(key, b"second")
            spool.finish(key)
        records = self.records(spool, len(keys))
        self.assertTrue(all(record["complete"] and record["bytes"] == 12 for record in records), records)
        for key in keys:
            self.assertEqual(self.contents(key), b"first second")
        self.assertEqual(len(spool.open_files), 0)

    def test_a_body_deleted_between_writes_is_not_recreated(self):
        spool = self.spool()
        keys = [self.key() for _ in range(bridge.FILE_LIMIT + 1)]
        for key in keys:
            spool.data(key, b"first")
        poll_until(lambda: len(spool.files) >= len(keys))
        time.sleep(0.05)
        # The first body's file was closed to make room. The app evicts it meanwhile.
        os.unlink(Path(self.directory, bridge.body_file(keys[0])))
        spool.data(keys[0], b"second")
        spool.finish(keys[0])
        [record] = self.records(spool, 1)
        self.assertEqual(record["reason"], "writeFailed")
        self.assertFalse(Path(self.directory, bridge.body_file(keys[0])).exists())
        for key in keys[1:]:
            spool.finish(key)
        self.records(spool, len(keys) - 1)

    def test_the_engine_removes_a_presentation_the_app_discarded(self):
        Path(self.directory, bridge.OWNER_LOCK).write_bytes(b"")
        spool = self.spool()
        first = self.key()
        spool.store(first, b"kept")
        self.records(spool, 1)
        # Quit: the app unlinks owner.lock first, then deletes what it lists. The engine is still
        # proxying and opens one more body after the app's listing.
        os.unlink(Path(self.directory, bridge.OWNER_LOCK))
        os.unlink(Path(self.directory, bridge.body_file(first)))
        spool.store(self.key(), b"late")
        poll_until(lambda: not os.path.exists(self.directory))
        self.assertFalse(os.path.exists(self.directory))

    def test_close_removes_a_discarded_presentation_left_with_open_bodies(self):
        Path(self.directory, bridge.OWNER_LOCK).write_bytes(b"")
        spool = bridge.Spool(self.directory, LIMITS, self.ready.set, KEY)
        key = self.key()
        spool.data(key, b"still arriving")
        poll_until(Path(self.directory, bridge.body_file(key)).exists)
        os.unlink(Path(self.directory, bridge.OWNER_LOCK))
        # Mitten is still the parent, so only the missing lock says the presentation has ended.
        spool.close(remove=False)
        self.assertFalse(os.path.exists(self.directory))

    def test_a_spool_without_an_owner_lock_is_never_treated_as_discarded(self):
        spool = self.spool()
        spool.store(self.key(), b"x")
        self.records(spool, 1)
        spool.close()
        self.assertTrue(os.path.exists(self.directory))

    def test_an_unreadable_lock_is_not_a_discarded_presentation(self):
        Path(self.directory, bridge.OWNER_LOCK).write_bytes(b"")
        spool = bridge.Spool(self.directory, LIMITS, self.ready.set, KEY)
        original = os.stat

        def denied(path, *args, **kwargs):
            if path == bridge.OWNER_LOCK:
                raise PermissionError(13, "Permission denied")
            return original(path, *args, **kwargs)

        with patch.object(bridge.os, "stat", denied):
            self.assertFalse(spool.discarded())
            spool.close()
        self.assertTrue(os.path.exists(self.directory))

    def test_close_runs_once_when_two_threads_enter(self):
        spool = bridge.Spool(self.directory, LIMITS, self.ready.set, KEY)
        closed = []
        original = os.close
        entered = threading.Barrier(2)

        def counting(fd):
            if fd == spool.fd:
                closed.append(fd)
            return original(fd)

        def close():
            entered.wait()
            spool.close()

        with patch.object(bridge.os, "close", counting):
            threads = [threading.Thread(target=close) for _ in range(2)]
            for thread in threads:
                thread.start()
            for thread in threads:
                thread.join(5)
        self.assertEqual(len(closed), 1)

    def test_halt_opens_no_more_files(self):
        spool = self.spool()
        spool.halt()
        key = self.key()
        spool.store(key, b"after the app has gone")
        time.sleep(0.1)
        self.assertFalse(Path(self.directory, bridge.body_file(key)).exists())
        self.assertFalse(spool.has_records())

    def observe_coalescing_waits(self, spool, first_wait=None):
        """Simulate timed waits with the spool's fake clock and keep real idle notifications."""
        waits = []
        original = spool.wake.wait

        def wait(timeout=None):
            if timeout is None:
                return original()
            waits.append(timeout)
            if first_wait is not None and len(waits) == 1:
                return first_wait(original)
            self.now[0] += timeout
            return False

        patcher = patch.object(spool.wake, "wait", wait)
        patcher.start()
        self.addCleanup(patcher.stop)
        return waits

    def coordinate_coalescing_wait(self, spool):
        entered, resumed = threading.Event(), threading.Event()
        wakes = []

        def wait(original):
            # Keep the real condition and lock, with time to coordinate a notification. The
            # scheduler's requested timeout is recorded before substituting this failure bound.
            entered.set()
            wakes.append(original(3))
            resumed.set()
            return wakes[-1]

        waits = self.observe_coalescing_waits(spool, first_wait=wait)
        return entered, resumed, waits, wakes

    def hold_data(self, spool, key, content):
        entered, release = threading.Event(), threading.Event()
        self.addCleanup(release.set)
        original = spool.handle

        def handle(op):
            if op[:2] == ("data", key):
                entered.set()
                release.wait(5)
            return original(op)

        spool.handle = handle
        spool.data(key, content)
        self.assertTrue(entered.wait(3))
        return release

    def hold_writer(self, spool):
        """Hold a detached batch on the writer thread so subsequent enqueues are deterministic."""
        entered, release = threading.Event(), threading.Event()
        self.addCleanup(release.set)

        def hold():
            entered.set()
            release.wait(5)

        self.assertTrue(spool.barrier(hold))
        self.assertTrue(entered.wait(3))
        return release

    def test_pending_batch_only_waits_for_the_unused_coalescing_time(self):
        # The oldest operation's age governs the whole next batch, even if close and barrier
        # operations arrived immediately before the previous batch finished.
        for age, expected in ((.006, .004), (.015, 0)):
            with self.subTest(age=age):
                spool = self.spool()
                waits = self.observe_coalescing_waits(spool)
                release = self.hold_writer(spool)
                waits.clear()
                first, late = self.key(), self.key()
                flushed = threading.Event()
                try:
                    spool.store(first, b"oldest body")
                    self.now[0] += age - .001
                    spool.store(late, b"late arrival")
                    self.assertTrue(spool.barrier(flushed.set))
                    self.now[0] += .001
                finally:
                    release.set()
                self.assertTrue(flushed.wait(3))
                if expected:
                    self.assertEqual(len(waits), 1, waits)
                    self.assertAlmostEqual(waits[0], expected, places=6)
                else:
                    self.assertEqual(waits, [])
                records = self.records(spool, 2)
                self.assertEqual({record["flowID"] for record in records}, {first[0], late[0]})
                self.assertTrue(all(record["complete"] for record in records), records)
                self.assertEqual(self.contents(first), b"oldest body")
                self.assertEqual(self.contents(late), b"late arrival")

                # Once that batch is detached, a fresh idle batch gets its own coalescing window.
                waits.clear()
                self.now[0] += 1
                idle = threading.Event()
                self.assertTrue(spool.barrier(idle.set))
                self.assertTrue(idle.wait(3))
                self.assertEqual(len(waits), 1, waits)
                self.assertAlmostEqual(waits[0], .01, places=6)
                spool.close()

    def test_adaptive_threshold_wakes_the_real_condition_on_crossing(self):
        for queue_mib, batch_mib in ((8, 1), (16, 2), (32, 4)):
            with self.subTest(queue_mib=queue_mib):
                self.now[0] = 0.0
                spool = self.spool(queue=queue_mib * 1024 * 1024)
                entered, resumed, waits, wakes = self.coordinate_coalescing_wait(spool)
                first, key = threading.Event(), self.key()
                below = b"a" * (batch_mib * 1024 * 1024 - 1)
                try:
                    with patch.object(spool.wake, "notify", wraps=spool.wake.notify) as notify:
                        # A zero-size operation at monotonic time zero is a pending enqueue.
                        self.assertTrue(spool.barrier(first.set))
                        self.assertTrue(entered.wait(3))
                        self.assertAlmostEqual(waits[0], .01, places=6)
                        self.assertEqual(notify.call_count, 1)
                        spool.data(key, below)
                        self.assertEqual(notify.call_count, 1)
                        spool.data(key, b"b")
                        self.assertEqual(notify.call_count, 2)
                        self.assertTrue(resumed.wait(3))
                        self.assertEqual(wakes, [True], "The threshold crossing must wake the waiter")
                        self.assertTrue(first.wait(3))
                    spool.finish(key)
                    [record] = self.records(spool, 1)
                    self.assertTrue(record["complete"], record)
                    self.assertEqual(self.contents(key), below + b"b")
                finally:
                    spool.close()

    def test_halt_wakes_a_real_coalescing_wait_without_handling_the_batch(self):
        spool = self.spool()
        entered, resumed, waits, wakes = self.coordinate_coalescing_wait(spool)
        flushed = threading.Event()
        self.assertTrue(spool.barrier(flushed.set))
        self.assertTrue(entered.wait(3))
        self.assertAlmostEqual(waits[0], .01, places=6)
        spool.halt()
        self.assertTrue(resumed.wait(3))
        self.assertEqual(wakes, [True])
        spool.thread.join(3)
        self.assertFalse(spool.thread.is_alive())
        self.assertFalse(flushed.is_set())
        with spool.lock:
            self.assertIsNone(spool.pending_since)

    def test_rejected_data_does_not_age_a_fresh_pending_batch(self):
        spool = self.spool(queue=bridge.BODY_LIMIT)
        waits = self.observe_coalescing_waits(spool)
        key = self.key()
        content = b"x" * bridge.BODY_LIMIT
        release = self.hold_data(spool, key, content)
        waits.clear()
        flushed = threading.Event()
        try:
            # The writer detached the data but still charges it to the queue. The rejected
            # operation must create neither pending work nor a pending timestamp.
            with spool.lock:
                self.assertEqual(spool.queued, bridge.BODY_LIMIT)
                self.assertIsNone(spool.pending_since)
            self.assertFalse(spool.push(("data", key, b"y"), 1))
            with spool.lock:
                self.assertFalse(spool.ops)
                self.assertIsNone(spool.pending_since)
            self.now[0] += .02
            spool.finish(key)
            self.assertTrue(spool.barrier(flushed.set))
        finally:
            release.set()
        self.assertTrue(flushed.wait(3))
        self.assertEqual(len(waits), 1, waits)
        self.assertAlmostEqual(waits[0], .01, places=6)
        [record] = self.records(spool, 1)
        self.assertTrue(record["complete"], record)
        self.assertEqual(self.contents(key), content)

    def test_halt_discards_aged_pending_work_and_barriers(self):
        spool = self.spool()
        waits = self.observe_coalescing_waits(spool)
        release = self.hold_writer(spool)
        waits.clear()
        discarded = self.key()
        flushed = threading.Event()
        try:
            spool.store(discarded, b"queued behind the writer")
            self.assertTrue(spool.barrier(flushed.set))
            self.now[0] += .02
            spool.halt()
        finally:
            release.set()
        spool.thread.join(3)
        self.assertFalse(spool.thread.is_alive())
        self.assertEqual(waits, [])
        self.assertFalse(flushed.is_set())
        self.assertFalse(spool.has_records())
        self.assertFalse(Path(self.directory, bridge.body_file(discarded)).exists())
        self.assertFalse(spool.barrier(flushed.set))

    def test_aged_pending_work_recovers_capacity_after_a_slow_write(self):
        # Exercise the configured queue bound with in-flight bytes and an aged pending batch.
        # The 64 KiB queue is smaller than ordinary batching thresholds. The same rules must hold
        # for larger constrained queues, including partial-body accounting and recovery.
        for limit in (bridge.BODY_LIMIT, 1024 * 1024, 4 * 1024 * 1024):
            with self.subTest(queue=limit):
                spool = self.spool(queue=limit)
                waits = self.observe_coalescing_waits(spool)
                first, second, recovery = self.key(), self.key(), self.key()
                first_data = b"a" * (limit // 2)
                second_data = b"b" * (limit - len(first_data))
                produced, flushed = threading.Event(), threading.Event()
                release = self.hold_data(spool, first, first_data)
                waits.clear()

                def fill():
                    spool.finish(first)
                    spool.data(second, second_data)
                    spool.data(second, b"over the cap")
                    spool.finish(second)
                    spool.barrier(flushed.set)
                    produced.set()

                producer = threading.Thread(target=fill, daemon=True)
                producer.start()
                try:
                    # These operations must complete while the first write is still held.
                    self.assertTrue(produced.wait(3))
                    self.assertFalse(flushed.is_set())
                    with spool.lock:
                        self.assertEqual(spool.queued, limit)
                    self.now[0] += .02
                finally:
                    release.set()
                    producer.join(3)
                self.assertTrue(flushed.wait(3))
                self.assertEqual(waits, [], "Aged pending work must not get another coalescing wait")
                records = {record["flowID"]: record for record in self.records(spool, 2)}
                self.assertTrue(records[first[0]]["complete"])
                self.assertEqual(records[first[0]]["bytes"], len(first_data))
                self.assertEqual(records[second[0]]["reason"], "backlog")
                self.assertFalse(records[second[0]]["complete"])
                self.assertEqual(records[second[0]]["bytes"], len(second_data))
                self.assertEqual(self.contents(first), first_data)
                self.assertEqual(self.contents(second), second_data)

                # A second barrier runs in the following batch, after the writer has accounted for
                # all plaintext released by the completed writes of the first pending batch.
                settled = threading.Event()
                self.assertTrue(spool.barrier(settled.set))
                self.assertTrue(settled.wait(3))
                with spool.lock:
                    self.assertEqual(spool.queued, 0)
                recovered = b"c" * limit
                spool.store(recovery, recovered)
                [record] = self.records(spool, 1)
                self.assertTrue(record["complete"], record)
                self.assertEqual(record["bytes"], limit)
                self.assertEqual(self.contents(recovery), recovered)
                spool.close()

    def test_chunks_of_one_body_are_written_together_however_they_interleave(self):
        a, b = self.key(), self.key()
        batch = [(("open", a), 0), (("data", a, b"a1"), 2), (("open", b), 0), (("data", b, b"b1"), 2),
                 (("data", a, b"a2"), 2), (("data", b, b"b2"), 2), (("close", a, None, ""), 0),
                 (("data", b, b"b3"), 2), (("close", b, None, ""), 0)]
        self.assertEqual(bridge.Spool.coalesce(batch), [
            ("open", a), ("data", a, [b"a1", b"a2"]), ("open", b), ("data", b, [b"b1", b"b2", b"b3"]),
            ("close", a, None, ""), ("close", b, None, "")])

    def test_interleaved_bodies_beyond_the_descriptor_cap_reopen_once_per_batch(self):
        spool = self.spool()
        gate = threading.Event()
        handle = spool.handle
        spool.handle = lambda op: (gate.wait(5), handle(op))
        keys = [self.key() for _ in range(3 * bridge.FILE_LIMIT)]
        for round_ in range(4):
            for key in keys:
                spool.data(key, bytes([round_]) * 100)
        for key in keys:
            spool.finish(key)
        opens = []
        original = os.open
        with patch.object(bridge.os, "open", lambda *args, **kwargs: opens.append(args[0]) or original(*args, **kwargs)):
            gate.set()
            self.records(spool, len(keys))
        # Each body is created once and, having lost its descriptor, reopened once to seal it.
        self.assertLessEqual(len(opens), 2 * len(keys) + 1)
        for key in keys:
            self.assertEqual(self.contents(key), b"".join(bytes([round_]) * 100 for round_ in range(4)))

    def test_encodings_are_tokens_or_unrecognized(self):
        spool = self.spool()
        for encoding in ("GZIP, br", "x" * 200, "gzip" + chr(0x202E), "gzip; q=1", "deflate"):
            spool.store(self.key(), b"x", (encoding, ""))
        records = self.records(spool, 5)
        self.assertEqual([record["encoding"] for record in records],
                         ["gzip, br", "unrecognized", "unrecognized", "unrecognized", "deflate"])

    def test_body_cap_keeps_the_prefix(self):
        spool = self.spool(body=bridge.disk_size(10))
        key = self.key()
        for chunk in (b"0123", b"4567", b"89ab", b"cdef"):
            spool.data(key, chunk)
        spool.finish(key)
        [record] = self.records(spool, 1)
        self.assertEqual((record["bytes"], record["complete"], record["reason"]), (10, False, "bodyLimit"))
        self.assertEqual(self.contents(key), b"0123456789")

    def test_ceiling_refuses_until_a_rescan_sees_deletions(self):
        spool = self.spool(body=bridge.disk_size(100), ceiling=200)
        first, second, third = self.key(), self.key(), self.key()
        spool.store(first, b"a" * 100)
        self.records(spool, 1)
        self.now[0] += 1
        spool.store(second, b"b" * 100)
        [refused] = self.records(spool, 1)
        self.assertEqual((refused["bytes"], refused["reason"]), (0, "sessionLimit"))
        self.assertFalse(Path(self.directory, bridge.body_file(second)).exists())
        # The app evicts the first body. The next rescan sees the room.
        os.unlink(Path(self.directory, bridge.body_file(first)))
        self.now[0] += 1
        spool.store(third, b"c" * 100)
        [kept] = self.records(spool, 1)
        self.assertTrue(kept["complete"], kept)

    def test_rescans_are_rate_limited(self):
        spool = self.spool(body=bridge.disk_size(100), ceiling=200)
        spool.store(self.key(), b"a" * 100)
        self.records(spool, 1)
        scans = []
        original = spool.scan
        spool.scan = lambda: scans.append(1) or original()
        for _ in range(5):
            spool.store(self.key(), b"b" * 100)
        self.records(spool, 5)
        self.assertLessEqual(len(scans), 1)

    def test_free_space_floor_stops_new_bodies_and_reports_once(self):
        free = [10]
        spool = bridge.Spool(self.directory, dict(LIMITS, floor=1000), self.ready.set, KEY,
                             free_space=lambda: free[0], clock=lambda: self.now[0])
        self.addCleanup(spool.close)
        spool.store(self.key(), b"x")
        spool.store(self.key(), b"y")
        records = self.records(spool, 3)
        self.assertEqual([record.get("diagnostic") for record in records].count("spoolDiskLow"), 1)
        self.assertEqual([record.get("reason") for record in records if "flowID" in record], ["diskLow", "diskLow"])
        free[0] = 2000
        spool.store(self.key(), b"z")
        [kept] = self.records(spool, 1)
        self.assertTrue(kept["complete"])

    def test_write_error_pauses_spooling_without_raising(self):
        spool = self.spool()
        original = os.writev
        failures = [1]

        def failing(fd, buffers):
            if failures[0]:
                failures[0] -= 1
                raise OSError(errno.ENOSPC, "No space left on device")
            return original(fd, buffers)

        with patch.object(bridge.os, "writev", failing):
            first = self.key()
            spool.store(first, b"lost")
            [failed] = self.records(spool, 1)
            self.assertEqual((failed["bytes"], failed["reason"]), (0, "writeFailed"))
            self.assertFalse(Path(self.directory, bridge.body_file(first)).exists())
            spool.store(self.key(), b"during the pause")
            [paused] = self.records(spool, 1)
            self.assertEqual(paused["reason"], "writeFailed")
            self.now[0] += bridge.WRITE_FAILURE_PAUSE
            spool.store(self.key(), b"after the pause")
            [kept] = self.records(spool, 1)
            self.assertTrue(kept["complete"])

    def test_partial_writes_continue_where_they_stopped(self):
        spool = self.spool()
        original = os.writev

        def short(fd, buffers):
            # Write at most 7 bytes per call, splitting buffers mid-way.
            remaining, taken = 7, []
            for buffer in buffers:
                if not remaining:
                    break
                part = bytes(buffer[:remaining])
                taken.append(part)
                remaining -= len(part)
            return original(fd, taken)

        key = self.key()
        gate = threading.Event()
        handle = spool.handle
        spool.handle = lambda op: (gate.wait(5), handle(op))
        chunks = [bytes([index]) * (index + 5) for index in range(12)]
        for chunk in chunks:
            spool.data(key, chunk)
        spool.finish(key)
        with patch.object(bridge.os, "writev", short):
            gate.set()
            [record] = self.records(spool, 1)
        self.assertEqual(record["bytes"], sum(map(len, chunks)))
        self.assertEqual(self.contents(key), b"".join(chunks))

    def test_a_full_queue_never_blocks_the_caller(self):
        spool = self.spool(queue=bridge.BODY_LIMIT)
        gate = threading.Event()
        original = spool.handle
        spool.handle = lambda op: (gate.wait(5), original(op))
        key = self.key()
        started = time.monotonic()
        for _ in range(8):
            spool.data(key, b"q" * 16 * 1024)
        spool.finish(key)
        self.assertLess(time.monotonic() - started, 0.5)
        gate.set()
        [record] = self.records(spool, 1)
        self.assertEqual((record["reason"], record["bytes"]), ("backlog", bridge.BODY_LIMIT))
        self.assertEqual(self.contents(key), b"q" * bridge.BODY_LIMIT)

    def test_planted_symlink_or_file_is_never_followed_or_overwritten(self):
        spool = self.spool()
        outside = Path(tempfile.mkdtemp(prefix="mitten-outside-"))
        self.addCleanup(lambda: (outside / "target").unlink(missing_ok=True) or outside.rmdir())
        (outside / "target").write_bytes(b"untouched")
        linked, existing = self.key(), self.key()
        os.symlink(outside / "target", Path(self.directory, bridge.body_file(linked)))
        Path(self.directory, bridge.body_file(existing)).write_bytes(b"earlier")
        spool.store(linked, b"secret")
        spool.store(existing, b"secret")
        records = self.records(spool, 2)
        self.assertEqual([record["reason"] for record in records], ["writeFailed", "writeFailed"])
        self.assertEqual((outside / "target").read_bytes(), b"untouched")
        self.assertEqual(self.raw(existing), b"earlier")
        # A file in the way does not pause spooling for other bodies.
        spool.store(self.key(), b"next")
        self.assertTrue(self.records(spool, 1)[0]["complete"])
        Path(self.directory, bridge.body_file(linked)).unlink()

    def test_directory_must_be_private_and_not_a_symlink(self):
        os.chmod(self.directory, 0o755)
        with self.assertRaises(ValueError):
            bridge.Spool(self.directory, LIMITS, self.ready.set, KEY)
        os.chmod(self.directory, 0o700)
        link = self.directory + "-link"
        os.symlink(self.directory, link)
        self.addCleanup(os.unlink, link)
        with self.assertRaises(OSError):
            bridge.Spool(link, LIMITS, self.ready.set, KEY)

    def test_limits_are_parsed_strictly(self):
        good = "body=67108864,ceiling=1342177280,floor=2147483648,queue=33554432"
        self.assertEqual(bridge.parse_spool_limits(good)["ceiling"], 1342177280)
        for bad in ("", "body=1", good + ",body=1", good.replace("queue=33554432", "queue=1"),
                    good.replace("ceiling=1342177280", "ceiling=1"), good.replace("67108864", "-1"),
                    good.replace("floor=2147483648", "floor=x"), good + ",extra=1"):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                bridge.parse_spool_limits(bad)

    def test_remove_deletes_only_spool_files_then_the_directory(self):
        spool = bridge.Spool(self.directory, LIMITS, self.ready.set, KEY)
        key = self.key()
        spool.store(key, b"x")
        self.records(spool, 1)
        Path(self.directory, bridge.OWNER_LOCK).write_bytes(b"")
        spool.close(remove=True)
        self.assertFalse(os.path.exists(self.directory))

    def test_remove_leaves_a_directory_with_unknown_files(self):
        spool = bridge.Spool(self.directory, LIMITS, self.ready.set, KEY)
        Path(self.directory, "notes.txt").write_bytes(b"not ours")
        spool.close(remove=True)
        self.assertTrue(Path(self.directory, "notes.txt").exists())


class StreamFollowingTests(SpoolCase):
    def test_late_switch_to_streaming_passes_every_chunk_through_the_copy(self):
        copied = []
        message = Message()
        self.assertTrue(bridge.follow_stream(message, lambda chunk: copied.append(chunk) or chunk))
        self.assertIsInstance(message, Message)
        self.assertEqual(type(message).__name__, "Message")
        # Buffered: the layer reads False and the body is not streamed.
        self.assertIs(message.stream, False)
        chunks = [b"a" * 70_000, b"b" * 10]
        self.assertEqual(layer_streams(message, chunks), chunks)
        self.assertEqual(copied, chunks + [b""])
        # An explicit callable or False still reads back unchanged.
        callback = lambda chunk: chunk
        message.stream = callback
        self.assertIs(message.stream, callback)
        message.stream = False
        self.assertIs(message.stream, False)

    def test_early_switch_is_followed_too(self):
        copied = []
        message = Message()
        message.stream = True
        bridge.follow_stream(message, lambda chunk: copied.append(chunk) or chunk)
        self.assertTrue(callable(message.stream))
        message.stream(b"early")
        self.assertEqual(copied, [b"early"])

    def test_following_twice_reuses_the_spooled_class(self):
        first, second = Message(), Message()
        bridge.follow_stream(first, lambda chunk: chunk)
        bridge.follow_stream(second, lambda chunk: chunk)
        bridge.follow_stream(first, lambda chunk: chunk)
        self.assertIs(type(first), type(second))
        self.assertIs(type(first).__mro__[1], Message)

    def test_a_message_that_cannot_change_class_still_streams(self):
        message = SlottedMessage()
        self.assertFalse(bridge.follow_stream(message, lambda chunk: chunk))
        self.assertEqual(layer_streams(message, [b"x" * 70_000]), [b"x" * 70_000])


if __name__ == "__main__":
    unittest.main()
