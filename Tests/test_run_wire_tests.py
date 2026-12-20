"""Unit checks for the wire fixture list in Tests/run_wire_tests.py."""
from collections import Counter
import unittest

import run_wire_tests
import tunnel_origin


class WireTestListTests(unittest.TestCase):
    def test_tunnel_entries_run_each_group_once(self):
        entries = [arguments for script, *arguments in run_wire_tests.TESTS if script == "tunnel_origin.py"]
        # An entry naming no group would run every group again.
        self.assertTrue(all(entries), entries)
        self.assertEqual(Counter(group for groups in entries for group in groups), Counter(tunnel_origin.GROUPS))


if __name__ == "__main__":
    unittest.main()
