import hashlib
import hmac
import json
import shutil
import subprocess
import sys
import tempfile
import unittest
from datetime import datetime, timezone
from pathlib import Path
from uuid import uuid4
from zoneinfo import ZoneInfo

from test_inbox import inbox, make_item
import webhook_relay as relay
from webhook_listener import (LISTENER_FILES, authorized_event_thread, daily_full_due, due,
                              follow_due, gmail_due, overdue_active_task, patrol_active)
import workflow


class WebhookTests(unittest.TestCase):
    def test_listener_starts_from_deployed_files_only(self):
        scripts = Path(inbox.__file__).parent
        with tempfile.TemporaryDirectory() as directory:
            for name in LISTENER_FILES:
                shutil.copyfile(scripts / name, Path(directory) / name)
            subprocess.run([sys.executable, "-I", "-B", "-c", """
import sqlite3, sys
sys.path.insert(0, ".")
import webhook_listener as listener
with sqlite3.connect(":memory:") as db:
    listener.init_db(db)
    assert not listener.due(db, 0)
"""], cwd=directory, check=True)

    def test_event_dispatch_authorizes_from_relay_json_without_main_automation(self):
        event, daily = str(uuid4()), str(uuid4())
        self.assertEqual(authorized_event_thread(dict(thread=event)), event)
        self.assertEqual(authorized_event_thread(dict(enabled=True, thread=event, dailyThread=daily)), event)
        self.assertIsNone(authorized_event_thread(dict(enabled=False, thread=event, dailyThread=daily)))
        self.assertIsNone(authorized_event_thread(dict(enabled=True, thread=event, dailyThread=event)))
        self.assertIsNone(authorized_event_thread(dict(enabled=True)))

    def test_due_does_not_spin_on_follow_or_fresh_active_task(self):
        db = relay.connect(":memory:")
        self.addCleanup(db.close)
        inbox.init_db(db)
        now = datetime(2026, 6, 1, 10, 0, tzinfo=ZoneInfo("Asia/Shanghai")).timestamp()
        pr = make_item(42, kind="pullRequest")
        inbox._upsert_item(db, pr)
        # follow:* without nextCheck or at must NOT wake
        inbox.kv_put(db, "follow:42", dict(stage="ci"))
        self.assertFalse(due(db, now))
        # Legacy follow:* without nextCheck falls back to at + 1800s
        recent_follow = datetime.fromtimestamp(now - 600, timezone.utc).isoformat()
        inbox.kv_put(db, "follow:42", dict(stage="review", at=recent_follow))
        self.assertFalse(due(db, now))
        stale_follow = datetime.fromtimestamp(now - 1800, timezone.utc).isoformat()
        inbox.kv_put(db, "follow:42", dict(stage="review", at=stale_follow))
        self.assertTrue(due(db, now))
        # follow:* with future nextCheck must NOT wake (even if at is old)
        inbox.kv_put(db, "follow:42", dict(stage="review", at=stale_follow, nextCheck=now + 600))
        self.assertFalse(due(db, now))
        # follow:* with due nextCheck DOES wake
        inbox.kv_put(db, "follow:42", dict(stage="review", nextCheck=now - 1))
        self.assertTrue(due(db, now))
        # no bot / closed / paused PR with overdue follow:* must NOT wake
        inbox._upsert_item(db, dict(pr, labels=[dict(name="no bot")]))
        self.assertFalse(follow_due(db, now))
        self.assertFalse(due(db, now))
        db.execute("DELETE FROM kv WHERE key='follow:42'")
        # Fresh active task (<3600s) must NOT wake
        inbox.kv_put(db, "heavy", [99])
        recent = datetime.fromtimestamp(now - 300, timezone.utc).isoformat()
        inbox.kv_put(db, "task:99", dict(step="bind", at=recent))
        self.assertFalse(due(db, now))
        # Overdue active task (>=3600s) DOES wake
        stale = datetime.fromtimestamp(now - 3700, timezone.utc).isoformat()
        inbox.kv_put(db, "task:99", dict(step="bind", at=stale))
        self.assertTrue(due(db, now))

    def test_daily_full_due_triggers_once_per_shanghai_day_in_normal_mode(self):
        db = relay.connect(":memory:")
        self.addCleanup(db.close)
        inbox.init_db(db)
        normal_ts = datetime(2026, 6, 1, 10, 0, tzinfo=ZoneInfo("Asia/Shanghai")).timestamp()
        quiet_ts = datetime(2026, 6, 1, 21, 0, tzinfo=ZoneInfo("Asia/Shanghai")).timestamp()
        self.assertFalse(daily_full_due(db, quiet_ts))
        self.assertTrue(daily_full_due(db, normal_ts))
        inbox.kv_put(db, "dailyFullRetry", normal_ts + 1800)
        self.assertFalse(daily_full_due(db, normal_ts))
        inbox.kv_put(db, "dailyFullRetry", 0)
        inbox.kv_put(db, "lastFullDay", "2026-06-01")
        self.assertFalse(daily_full_due(db, normal_ts))
        next_day = datetime(2026, 6, 2, 10, 0, tzinfo=ZoneInfo("Asia/Shanghai")).timestamp()
        self.assertTrue(daily_full_due(db, next_day))

    def test_expired_patrol_lock_does_not_block_listener(self):
        db = relay.connect(":memory:")
        self.addCleanup(db.close)
        inbox.init_db(db)
        now = datetime(2026, 6, 1, 10, 0, tzinfo=ZoneInfo("Asia/Shanghai")).timestamp()
        # Fresh patrol (< 7200s) is active and blocks daily_full_due
        inbox.kv_put(db, "patrol", dict(id="fresh", started=now - 600))
        self.assertTrue(patrol_active(db, now))
        self.assertFalse(daily_full_due(db, now))
        # Expired patrol (>= 7200s) is treated as inactive and does not block listener
        inbox.kv_put(db, "patrol", dict(id="stale", started=now - 7200))
        self.assertFalse(patrol_active(db, now))
        self.assertTrue(daily_full_due(db, now))
        # Heartbeated patrol (> 2h old started, fresh lastActiveAt) stays active
        fresh_hb = datetime.fromtimestamp(now - 300, timezone.utc).isoformat()
        inbox.kv_put(db, "patrol", dict(id="hb", started=now - 9000, lastActiveAt=fresh_hb))
        self.assertTrue(patrol_active(db, now))
        # Heartbeated active task (> 80m old at, fresh lastActiveAt) is NOT overdue
        old_at = datetime.fromtimestamp(now - 5000, timezone.utc).isoformat()
        inbox.kv_put(db, "heavy", [77])
        inbox.kv_put(db, "task:77", dict(step="bind", at=old_at, lastActiveAt=fresh_hb))
        self.assertFalse(overdue_active_task(db, now))
        self.assertFalse(due(db, now))

    def test_gmail_due_requires_explicit_next_check_and_respects_holds(self):
        db = relay.connect(":memory:")
        self.addCleanup(db.close)
        inbox.init_db(db)
        now = datetime(2026, 6, 1, 10, 0, tzinfo=ZoneInfo("Asia/Shanghai")).timestamp()
        pr = make_item(55, kind="pullRequest")
        inbox._upsert_item(db, pr)
        # (a) Legacy gmail:* without nextCheck must NOT trigger due()
        inbox.kv_put(db, "gmail:msg-1", dict(status="new", number=55))
        self.assertFalse(gmail_due(db, now))
        self.assertFalse(due(db, now))
        # (b) Due nextCheck on a `no bot` item must NOT trigger due()
        inbox._upsert_item(db, dict(pr, labels=[dict(name="no bot")]))
        inbox.kv_put(db, "gmail:msg-1", dict(status="new", number=55, nextCheck=now - 1))
        self.assertFalse(gmail_due(db, now))
        self.assertFalse(due(db, now))
        # (c) Due nextCheck on an unprotected open item DOES trigger due()
        inbox._upsert_item(db, pr)
        self.assertTrue(gmail_due(db, now))
        self.assertTrue(due(db, now))

    def test_closed_mail_review_wakes_once_due_but_respects_hold(self):
        db = relay.connect(":memory:")
        self.addCleanup(db.close)
        inbox.init_db(db)
        inbox._upsert_item(db, make_item(55, kind="pullRequest", state="MERGED"))
        review = inbox.queue_mail_review(db, 55, "merged")
        self.assertFalse(gmail_due(db, review["nextCheck"] - 1))
        self.assertTrue(gmail_due(db, review["nextCheck"]))
        inbox.kv_put(db, "direction:55", {"action": "human-hold"})
        self.assertFalse(gmail_due(db, review["nextCheck"]))
        inbox.kv_put(db, "direction:55", {})
        inbox.kv_put(db, "manualHold:55", True)
        self.assertFalse(gmail_due(db, review["nextCheck"]))

    def test_signed_delivery_replay_and_filter(self):
        db = relay.connect(":memory:")
        self.addCleanup(db.close)
        data = dict(repository=dict(full_name=inbox.REPO, id=566323731),
                    sender=dict(login="author"), issue=dict(number=10))
        raw = json.dumps(data).encode()
        signature = "sha256=" + hmac.new(b"test", raw, hashlib.sha256).hexdigest()
        key = str(uuid4())
        with self.assertRaises(PermissionError):
            relay.deliver(db, "issues", key, raw + b" ", signature, b"test")
        self.assertFalse(relay.pending(db))
        for _ in range(2):
            relay.deliver(db, "issues", key, raw, signature, b"test")
        self.assertEqual(relay.pending(db), [dict(id=key, event="issues", numbers=[10])])
        data["sender"]["login"] = "easydict-bot[bot]"
        self.assertFalse(relay.select("issue_comment", data))
        data["repository"]["id"] = 1
        with self.assertRaises(ValueError):
            relay.select("issues", data)

    def test_delivery_requires_matching_successful_patrol(self):
        db = relay.connect(":memory:")
        self.addCleanup(db.close)
        inbox.init_db(db)
        event = dict(ids=[str(uuid4())], numbers=[10], scan=False, wake=uuid4().hex)
        inbox.kv_put(db, "webhook", event)
        inbox.kv_put(db, "lastFullStart", int(workflow.time.time()))
        inbox.kv_put(db, "lastFullDay", workflow.shanghai_day())
        with self.assertRaises(ValueError):
            workflow.run(db, dict(op="begin", fullAfter=7200, wake="stale"))
        scheduled = workflow.run(db, dict(op="begin", fullAfter=7200))
        self.assertNotIn("deliveries", scheduled)
        workflow.run(db, dict(op="end", id=scheduled["id"], completed=True))
        run = workflow.run(db, dict(op="begin", wake=event["wake"]))
        end = workflow.run(db, dict(op="end", id=run["id"], completed=True, handled=[10]))
        self.assertEqual(end["unsynced"], [10])
        self.assertFalse(inbox.kv_get(db, "webhook").get("completed"))
        for success, handled in ((False, [10]), (True, []), (True, [10])):
            run = workflow.run(db, dict(op="begin", fullAfter=7200, wake=event["wake"]))
            self.assertEqual(run["numbers"], [10])
            inbox.sync_result(db, [], [10], {10})
            self.assertIn("busy", workflow.run(db, dict(op="begin", fullAfter=7200)))
            workflow.run(db, dict(op="end", id=run["id"], completed=success, handled=handled))
            self.assertEqual(bool(inbox.kv_get(db, "webhook").get("completed")), success and bool(handled))

    def test_full_webhook_marks_daily_full_day_without_acknowledging_unhandled_numbers(self):
        db = relay.connect(":memory:")
        self.addCleanup(db.close)
        inbox.init_db(db)
        event = dict(ids=["a"], numbers=[10], scan=True, wake=uuid4().hex)
        inbox.kv_put(db, "webhook", event)
        begin = dict(op="begin", fullAfter=7200)
        run = workflow.run(db, dict(begin, wake=event["wake"]))
        self.assertTrue(run["full"])
        inbox.kv_put(db, "patrol", dict(run, scanned=True, synced=[10]))
        workflow.run(db, dict(op="end", id=run["id"], completed=True, handled=[]))
        self.assertFalse(inbox.kv_get(db, "webhook").get("completed"))
        self.assertIsNotNone(inbox.kv_get(db, "lastFullDay"))
