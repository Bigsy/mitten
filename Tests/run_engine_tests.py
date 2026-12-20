"""Run engine tests inside the pinned mitmdump for mitmproxy internals and bundled cryptography.

make test loads this file as a mitmdump script: it runs every Tests/engine_test_*.py module on a
thread of its own (asyncio tests need a thread without a running event loop), then exits with the
result. The script loader must stay blocked until the worker ends: its sys.path restoration can
otherwise overwrite a test fixture's temporary import path during discovery.
"""
import os
import sys
import threading
import traceback
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))


def main():
    status = 1
    worker_status = 1

    def run():
        nonlocal worker_status
        try:
            sys.path.insert(0, HERE)
            suite = unittest.defaultTestLoader.discover(HERE, pattern="engine_test_*.py", top_level_dir=HERE)
            result = unittest.TextTestRunner(verbosity=1, stream=sys.stderr).run(suite)
            worker_status = 0 if result.wasSuccessful() else 1
        except BaseException:
            traceback.print_exc()

    try:
        worker = threading.Thread(target=run, name="engine tests")
        worker.start()
        worker.join()
        status = worker_status
    except BaseException:
        status = 1
        traceback.print_exc()
    finally:
        # Exit even if discovery, the runner, thread startup or flushing failed. Returning to
        # mitmdump would leave a failed test process serving or waiting indefinitely.
        try:
            sys.stderr.flush()
        except BaseException:
            status = 1
            traceback.print_exc()
        finally:
            os._exit(status)


main()
