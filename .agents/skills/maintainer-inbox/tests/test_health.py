import fcntl
from pathlib import Path
import sqlite3
import tempfile
import unittest
from contextlib import closing

from test_inbox import inbox
import health
import deploy


class HealthTests(unittest.TestCase):
    def test_both_schedules_must_confirm_the_same_reviewed_tree(self):
        state = dict(enabled=True, eventBound=True, missing=[], schedules={
            role: [dict(active=True, bound=True, rule="daily", trees=["current"])] for role in ("main", "daily")
        })
        deploy.check_tasks(state, "current")
        for receipts in ([], ["old"], ["current", "current"]):
            state["schedules"]["daily"][0]["trees"] = receipts
            with self.assertRaises(SystemExit):
                deploy.check_tasks(state, "current")

    def test_restart_waits_for_queue_handoff_and_pending_ack(self):
        with closing(sqlite3.connect(":memory:")) as db:
            inbox.init_db(db)
            now = 10000
            inbox.kv_put(db, "wakeAfter", now + 1800)
            self.assertTrue(deploy.busy(db, now + 60))
            self.assertFalse(deploy.busy(db, now + 70))
            inbox.kv_put(db, "wakeAfter", now + 600)
            self.assertFalse(deploy.busy(db, now))
            inbox.kv_put(db, "webhook", dict(completed=True))
            self.assertTrue(deploy.busy(db, now))

    def test_diagnostics_only_read_committed_state_during_write(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            with closing(sqlite3.connect(root / "inbox.sqlite3")) as db:
                inbox.init_db(db)
                inbox.kv_put(db, "heavy", [1])
                db.commit()
                with (root / "lock").open("a") as lock:
                    fcntl.flock(lock, fcntl.LOCK_EX)
                    inbox.kv_put(db, "heavy", [2])
                    snapshot = health.read_ledger(root)
                    self.assertTrue(snapshot["lockBusy"])
                    self.assertEqual(list(snapshot["activeTasks"]), [1])
                db.commit()
                snapshot = health.read_ledger(root)
                self.assertFalse(snapshot["lockBusy"])
                self.assertEqual(list(snapshot["activeTasks"]), [2])
