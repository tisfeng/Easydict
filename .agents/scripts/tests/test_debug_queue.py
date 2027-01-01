"""Desktop ownership across worktrees and interruption of waiting clients."""
import json
import runpy
import sys
import tempfile
import time
import unittest
from pathlib import Path

scripts = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(scripts))
app = runpy.run_path(str(scripts / "agent-debug-app.py"))


class DesktopQueueTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.path = Path(tmp.name) / "queue.json"

    def request(self, task, command="acquire", priority="low"):
        return app["ui_queue"](self.path, self.path.parent / task, task, command, priority)

    def test_nonpreemptive_priority_and_cleanup(self):
        self.assertEqual(self.request("running"), 0)
        for task, priority in [("auto", "low"), ("owner", "normal"), ("A", "high"), ("B", "high")]:
            self.assertEqual(self.request(task, priority=priority), 75)
        self.assertNotEqual(self.request("A", "stop"), 0)
        state = self.path.parent / "running" / app["STATE_RELATIVE_PATH"]
        state.parent.mkdir(parents=True)
        state.touch()
        self.assertNotEqual(self.request("running", "release"), 0)
        state.unlink()
        for task in ["running", "A", "B", "owner", "auto"]:
            self.assertEqual(self.request(task), 0)
            self.assertEqual(self.request(task, "release"), 0)
        self.assertEqual(json.loads(self.path.read_text()), [])

    def test_old_waiter_keeps_position_after_an_earlier_overtake(self):
        self.request("holder")
        self.request("auto")
        self.request("owner", priority="normal")
        tickets = json.loads(self.path.read_text())
        tickets[-1]["since"] -= 660
        self.path.write_text(json.dumps(tickets))
        self.request("new", priority="high")
        self.assertEqual([t["session"] for t in json.loads(self.path.read_text())],
                         ["holder", "owner", "auto", "new"])

    def test_stale_waiter_cannot_block_or_evict_a_holder(self):
        self.request("holder")
        self.request("abandoned")
        tickets = json.loads(self.path.read_text())
        for ticket in tickets:
            ticket.update(lastActive=int(time.time()) - 1800)
        self.path.write_text(json.dumps(tickets))
        self.assertEqual(self.request("next"), 75)
        self.assertEqual(self.request("holder", "release"), 0)
        self.assertEqual(self.request("next"), 0)
