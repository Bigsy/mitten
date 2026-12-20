"""Watching the app: the command reader's setup and the event socket's peer."""
import errno
import os
from pathlib import Path
import socket
import sys
import tempfile
import threading
from types import SimpleNamespace
import unittest
from unittest.mock import patch


if __package__:
    from .control_test_support import bridge
else:
    with patch.object(sys, "path", [str(Path(__file__).resolve().parent), *sys.path]):
        from control_test_support import bridge


class WatchSetupTests(unittest.TestCase):
    def watcher(self):
        addon = bridge.AllAppsBridge()
        addon.closed = threading.Event()
        addon.parent = os.getppid()
        stops = []

        def shutdown():
            stops.append(True)
            addon.closed.set()

        addon.master = SimpleNamespace(shutdown=shutdown)
        addon.loop = SimpleNamespace(call_soon_threadsafe=lambda callback: callback())
        engine, app = socket.socketpair()
        self.addCleanup(engine.close)
        self.addCleanup(app.close)
        addon.connection = engine
        return addon, stops

    def test_watch_that_cannot_start_stops_the_engine(self):
        class Unregistrable:
            def control(self, *_):
                raise OSError(errno.EBADF, "Bad file descriptor")

            def close(self):
                pass

        for failure in (OSError(errno.EMFILE, "Too many open files"), None):
            with self.subTest(failure=failure):
                addon, stops = self.watcher()
                kqueue = (patch.object(bridge.select, "kqueue", side_effect=failure) if failure
                          else patch.object(bridge.select, "kqueue", return_value=Unregistrable()))
                with kqueue:
                    # Without its watch the engine could not notice the app leaving, so it stops.
                    addon.watch_parent()
                self.assertEqual(stops, [True])
                self.assertTrue(addon.disconnected and addon.app_gone.is_set())

    def test_watch_registered_before_ready_is_the_one_the_reader_uses(self):
        addon, stops = self.watcher()
        addon.watch = addon.open_watch()
        prepared = addon.watch
        with patch.object(bridge.select, "kqueue", side_effect=AssertionError("created a second watch")):
            addon.connection.shutdown(socket.SHUT_RDWR)
            addon.watch_parent()
        self.assertIsNone(addon.watch)
        self.assertEqual(stops, [True])
        with self.assertRaises(ValueError):
            prepared.fileno()


class PeerIdentityTests(unittest.TestCase):
    @staticmethod
    def stop(process):
        process.kill()
        process.wait()
        process.stdout.close()

    def listen(self, directory):
        path = directory + "/events"
        listener = socket.socket(socket.AF_UNIX)
        listener.bind(path)
        listener.listen(1)
        self.addCleanup(listener.close)
        return path

    def test_engine_connects_only_to_its_parent(self):
        with tempfile.TemporaryDirectory(dir="/tmp") as directory:
            path = self.listen(directory)
            addon = bridge.AllAppsBridge()
            addon.parent = os.getpid()
            self.assertTrue(addon.connect_events(path))
            addon.connection.close()
            addon.parent = os.getppid()
            self.assertFalse(addon.connect_events(path))
            addon.connection.close()
            self.assertFalse(addon.connect_events(directory + "/missing"))
            addon.connection.close()

    def test_same_user_process_cannot_take_the_app_role(self):
        import subprocess
        with tempfile.TemporaryDirectory(dir="/tmp") as directory:
            path = directory + "/events"
            # Another process of this user binds the path the engine expects.
            impostor = subprocess.Popen(
                [sys.executable, "-c", "import socket, sys, time\n"
                 "s = socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.listen(4)\n"
                 "print('listening', flush=True); time.sleep(10)", path], stdout=subprocess.PIPE)
            self.addCleanup(self.stop, impostor)
            self.assertEqual(impostor.stdout.readline().strip(), b"listening")
            addon = bridge.AllAppsBridge()
            addon.parent = os.getpid()
            self.assertFalse(addon.connect_events(path))
            addon.connection.close()
            addon.parent = impostor.pid
            self.assertTrue(addon.connect_events(path))
            addon.connection.close()


if __name__ == "__main__":
    unittest.main()
