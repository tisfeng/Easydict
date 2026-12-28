"""Real process contention for the shared Xcode build slots."""

import select
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parents[1]


class BuildQueueTests(unittest.TestCase):
    def test_cancellation_and_owner_exit_release_the_queue(self):
        with tempfile.TemporaryDirectory() as directory:
            self.run_contenders(directory)

    def run_contenders(self, directory):
        script = """
import sys
from pathlib import Path
from xcode_slots import acquire
with acquire(Path(sys.argv[1])):
    sys.stdin.read()
"""
        processes = []

        def launch():
            process = subprocess.Popen(
                [sys.executable, "-B", "-c", script, directory], cwd=SCRIPTS,
                stdin=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            )
            processes.append(process)
            return process

        def message(process):
            ready, _, _ = select.select([process.stderr], [], [], 5)
            self.assertTrue(ready, "Timed out waiting for build admission")
            return process.stderr.readline()

        try:
            owners = []
            for _ in range(4):
                owner = launch()
                self.assertIn("acquired", message(owner))
                owners.append(owner)
            cancelled = launch()
            self.assertIn("busy", message(cancelled))
            next_build = launch()
            self.assertIn("Waiting", message(next_build))
            cancelled.terminate()
            cancelled.wait(timeout=5)
            first = owners.pop(0)
            first.kill()
            first.wait(timeout=5)
            output = next_build.communicate(timeout=5)[1]
            self.assertEqual(next_build.returncode, 0, output)
            self.assertIn("acquired", output)
            for owner in owners:
                self.assertIsNone(owner.poll())
        finally:
            for process in processes:
                if process.poll() is None:
                    process.kill()
                process.wait(timeout=5)
                process.stdin.close()
                process.stderr.close()
