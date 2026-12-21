import fcntl
from pathlib import Path
import sqlite3
import tempfile
import unittest
from contextlib import closing

from test_inbox import inbox
import health


class HealthTests(unittest.TestCase):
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
