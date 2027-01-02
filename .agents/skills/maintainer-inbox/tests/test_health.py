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
    def test_daily_schedule_must_confirm_the_reviewed_tree_without_main(self):
        state = dict(configured=True, enabled=True, eventBound=True, missing=[], schedules={
            "daily": [dict(active=True, bound=True, rule="daily", trees=["current"])]
        })
        deploy.check_tasks(state, "current")
        # Also works when no daily schedule is configured
        deploy.check_tasks(dict(configured=True, enabled=True, eventBound=True, missing=[], schedules={}), "current")
        for receipts in ([], ["old"], ["current", "current"]):
            state["schedules"]["daily"][0]["trees"] = receipts
            with self.assertRaises(SystemExit):
                deploy.check_tasks(state, "current")

    def test_deployment_handles_missing_relay_json_gracefully(self):
        with tempfile.TemporaryDirectory() as directory:
            original_root = inbox.ROOT
            inbox.ROOT = Path(directory)
            try:
                state = health.deployment()
                root = Path(health.__file__).resolve().parents[4]
                exported = health.deployment(root)
                self.assertEqual(state["checkoutDiffersFromDev"], exported["checkoutDiffersFromDev"])
                self.assertFalse(state["configured"])
                self.assertFalse(state["enabled"])
                self.assertFalse(state["eventBound"])
                self.assertEqual(state["missing"], [])
                self.assertEqual(state["legacyScheduledActive"], [])
            finally:
                inbox.ROOT = original_root

    def test_deployment_surfaces_legacy_scheduled_active_without_blocking_deploy(self):
        from unittest.mock import patch
        from uuid import uuid4
        import json

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory) / "maintainer"
            root.mkdir()
            home = Path(directory) / "home"
            legacy_id, daily_id, event_tid, daily_tid = (str(uuid4()) for _ in range(4))
            (root / "relay.json").write_text(json.dumps(dict(
                enabled=True, thread=event_tid, dailyThread=daily_tid,
                dailyAutomation=daily_id, automation=legacy_id,
            )))
            (root / "listener").mkdir()
            (root / "listener/old.py").write_text("local")
            legacy_dir = home / ".codex/automations" / legacy_id
            legacy_dir.mkdir(parents=True)
            (legacy_dir / "automation.toml").write_text(
                f'status = "ACTIVE"\nrrule = "FREQ=DAILY;BYHOUR=3,15;BYMINUTE=0;BYSECOND=0"\ntarget_thread_id = "{uuid4()}"\n'
            )
            daily_dir = home / ".codex/automations" / daily_id
            daily_dir.mkdir(parents=True)
            (daily_dir / "automation.toml").write_text(
                f'status = "ACTIVE"\nrrule = "FREQ=DAILY;BYHOUR=22"\ntarget_thread_id = "{daily_tid}"\nprompt = "maintainer-inbox dev tree = current"\n'
            )
            # Unrelated project's BYHOUR=3,15 automation must NOT be flagged
            unrelated_dir = home / ".codex/automations" / str(uuid4())
            unrelated_dir.mkdir(parents=True)
            (unrelated_dir / "automation.toml").write_text(
                f'status = "ACTIVE"\nrrule = "FREQ=DAILY;BYHOUR=3,15;BYMINUTE=0;BYSECOND=0"\ntarget_thread_id = "{uuid4()}"\nprompt = "other project sync"\ncwds = ["/tmp/other-repo"]\n'
            )
            original_root = inbox.ROOT
            inbox.ROOT = root
            try:
                with patch.object(health.Path, "home", return_value=home):
                    state = health.deployment()
                self.assertEqual(state["extraScripts"], ["old.py"])
                self.assertEqual((root / "listener/old.py").read_text(), "local")
                self.assertEqual(len(state["legacyScheduledActive"]), 1)
                self.assertEqual(state["legacyScheduledActive"][0]["id"], legacy_id)
                # Must not block deploy.check_tasks
                deploy.check_tasks(state, "current")
            finally:
                inbox.ROOT = original_root

    def test_restart_waits_for_queue_handoff_and_pending_ack(self):
        with closing(sqlite3.connect(":memory:")) as db:
            inbox.init_db(db)
            now = 10000
            inbox.kv_put(db, "dispatchStatus", dict(state="sending", at=now))
            self.assertTrue(deploy.busy(db, now + 60))
            self.assertFalse(deploy.busy(db, now + 90))
            inbox.kv_put(db, "dispatchStatus", dict(state="submitted", at=now))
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
