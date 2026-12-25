#!/usr/bin/env python3
"""Cleanup of tests/isolated-rex.py, without Rex."""
import importlib.util
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

sys.dont_write_bytecode = True
SPEC = importlib.util.spec_from_file_location("isolated_rex", Path(__file__).with_name("isolated-rex.py"))
ISO = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(ISO)


class CleanupTests(unittest.TestCase):
    def test_stop_ends_children_that_outlive_the_leader(self):
        leader = subprocess.Popen(["sh", "-c", "sleep 60 >/dev/null & echo $!"],
                                  stdout=subprocess.PIPE, text=True, start_new_session=True)
        child = int(leader.stdout.readline())
        leader.stdout.close()
        leader.wait()
        os.kill(child, 0)  # still running
        ISO.stop(leader)
        with self.assertRaises(ProcessLookupError):
            os.kill(child, 0)

    @unittest.skipUnless(sys.platform.startswith("linux"), "needs /proc")
    def test_kill_escaped_only_hits_the_exact_marker(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            def sleeper(value):
                p = subprocess.Popen(["sleep", "60"], env={"REX_TEST_SOCKET": value}, start_new_session=True)
                self.addCleanup(p.wait)
                self.addCleanup(p.kill)
                return p
            escaped = sleeper(f"{root}/rex.sock")
            others = [sleeper(f"{root}/rex.sock2"), sleeper(f"{root}x/rex.sock")]
            ISO.kill_escaped(root)
            self.assertEqual(escaped.wait(timeout=5), -9)
            self.assertEqual([p.poll() for p in others], [None, None])


if __name__ == "__main__":
    unittest.main()
