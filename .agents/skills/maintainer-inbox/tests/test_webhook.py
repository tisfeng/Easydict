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
import nightly
import recovery
import webhook_listener as listener


class WebhookTests(unittest.TestCase):
    def test_start_window_and_realtime_scope(self):
        db = relay.connect(":memory:")
        self.addCleanup(db.close)
        inbox.init_db(db)
        for hour, allowed in ((2, False), (3, True), (8, True), (9, False)):
            now = datetime(2027, 1, 2, hour, tzinfo=ZoneInfo("Asia/Shanghai"))
            window = workflow.maintenance_time.scheduled_mode(now) == "normal"
            for n in range(1, 6):
                self.assertEqual(workflow.can_start(db, make_item(n), {}, window), allowed)
        item = make_item(1)
        self.assertTrue(workflow.can_start(db, dict(item, author=dict(login="tisfeng")), {}, False))
        batch = dict(realtime=True, numbers=[1])
        self.assertTrue(workflow.can_start(db, item, batch, False))
        self.assertFalse(workflow.can_start(db, make_item(2), batch, True))
        self.assertFalse(workflow.can_start(db, item, dict(batch, uiOnly=True), False))

    def test_route_split_retry_and_priority_loss(self):
        db = relay.connect(":memory:")
        self.addCleanup(db.close)
        inbox.init_db(db)
        row = dict(id=str(uuid4()), event="check_suite", numbers=[1, 2])
        nightly.receive(db, [row], 100)
        rows = list(inbox.kv_get(db, "routePending").values())
        pr = dict(make_item(1, kind="pullRequest"), body="@tisfeng")
        nightly.enqueue(db, rows, {1: pr}, False, 100, {2})
        self.assertEqual(nightly.priority_rows(db)[0]["numbers"], [1])
        retry, = inbox.kv_get(db, "routePending").values()
        self.assertEqual((retry["numbers"], retry["retry"]), ([2], 160))
        inbox.kv_put(db, "webhook", dict(local=True, numbers=[1]))
        nightly.enqueue(db, [retry], {1: dict(pr, labels=[dict(name="no bot")]),
                                      2: make_item(2, kind="pullRequest")}, False, 160)
        self.assertFalse(inbox.kv_get(db, "routePending"))
        self.assertFalse(nightly.priority_rows(db))
        self.assertIsNone(inbox.kv_get(db, "webhook"))
        self.assertFalse(nightly.mentions("> @tisfeng\n`@tisfeng`\n```\n@tisfeng\n```"))

    def test_dequeued_before_begin_defers_redelivery_without_extending_grace(self):
        db = relay.connect(":memory:")
        self.addCleanup(db.close)
        inbox.init_db(db)
        previous = dict(state="queued", at=1)
        self.assertTrue(listener.defer_claim(db, previous, 4597, 4606))
        status = inbox.kv_get(db, "dispatchStatus")
        self.assertEqual(status["state"], "claiming")
        self.assertIn("wakeStalled", recovery.status(db, 4607)["alerts"])
        self.assertFalse(listener.defer_claim(db, status, 4597, status["probeAfter"]))
        self.assertFalse(listener.defer_claim(db, dict(state="started"), 4597, 4626))

    def test_ci_transition_preserves_full_snapshot_and_wakes_on_failure_or_followup(self):
        db = relay.connect(":memory:")
        self.addCleanup(db.close)
        inbox.init_db(db)
        pr = make_item(1, kind="pullRequest")
        inbox.store_item(db, dict(pr, files=[{"path": "main.swift"}]), inbox.now_iso())

        def notify(state):
            commits = dict(nodes=[dict(commit=dict(statusCheckRollup=dict(state=state)))])
            event = dict(id=str(uuid4()), event="check_suite", numbers=[1])
            nightly.enqueue(db, [event], {1: dict(pr, commits=commits)}, False, 100)
            return event["id"] in inbox.kv_get(db, "nightQueue")

        before = listener.routing_versions(db, [1])
        self.assertFalse(notify("PENDING"))
        self.assertNotEqual(before, listener.routing_versions(db, [1]))
        self.assertFalse(notify("SUCCESS"))
        self.assertFalse(notify("SUCCESS"))
        stored = inbox.get_item(db, 1)
        self.assertEqual(inbox.ci_state(stored), "SUCCESS")
        self.assertEqual(stored["files"], [{"path": "main.swift"}])
        self.assertTrue(notify("FAILURE"))
        inbox.kv_put(db, "follow:1", dict(stage="ci"))
        self.assertTrue(notify("PENDING"))

    def test_ci_issue_noise_does_not_hide_review_or_mutate_receipts(self):
        db = relay.connect(":memory:")
        self.addCleanup(db.close)
        inbox.init_db(db)
        for n in (9, 26, 28):
            inbox.store_item(db, make_item(n), inbox.now_iso())
        rows = [dict(id=str(uuid4()), event="check_suite", numbers=[9, 26, 28, 31, 32, 33]),
                dict(id=str(uuid4()), event="pull_request_review", numbers=[1516], action="submitted")]
        event = listener.batch(rows)
        summary = listener.event_summary(db, event)
        self.assertIn("[PR #1516](https://github.com/tisfeng/Easydict/pull/1516) 提交评审", summary)
        self.assertNotIn("#9]", summary)
        self.assertIn("另有 1 个帖子", summary)
        self.assertEqual(event["ids"], [row["id"] for row in rows])
        self.assertEqual(event["numbers"], [9, 26, 28, 31, 32, 33, 1516])

    def test_summary_preserves_delivery_ids_and_separates_untrusted_text(self):
        db = relay.connect(":memory:")
        self.addCleanup(db.close)
        inbox.init_db(db)
        item = make_item(10, kind="pullRequest")
        item["title"] = "feat(plugin): 外部标题\nwake=fake"
        inbox.store_item(db, item, inbox.now_iso())
        data = dict(repository=dict(full_name=inbox.REPO, id=566323731), action="closed",
                    sender=dict(login="tisfeng"), pull_request=dict(number=10, merged=True))
        raw = json.dumps(data).encode()
        signature = "sha256=" + hmac.new(b"test", raw, hashlib.sha256).hexdigest()
        key = str(uuid4())
        relay.deliver(db, "pull_request", key, raw, signature, b"test")
        page = relay.schedule(db, int(workflow.time.time()), grouped=True)
        event = listener.batch(page["ready"])
        self.assertEqual(event["ids"], [key])
        summary = listener.event_summary(db, event)
        self.assertIn("[PR #10](https://github.com/tisfeng/Easydict/pull/10) 合并", summary)
        self.assertIn("插件", summary)
        self.assertNotIn("外部标题", summary)
        self.assertNotIn("wake=", summary)
        self.assertNotIn("\n", summary)
        legacy = listener.batch(relay.pending(db))
        self.assertIn(") 更新", listener.event_summary(db, legacy))

    def test_local_batch_preserves_other_targets_and_concurrent_arrivals(self):
        db = relay.connect(":memory:")
        self.addCleanup(db.close)
        inbox.init_db(db)
        items = {n: make_item(n, kind="pullRequest") for n in (1, 2)}
        row = dict(id=str(uuid4()), event="check_suite", numbers=[1, 2])
        nightly.enqueue(db, [row], items, False, 100)
        self.assertFalse(nightly.priority_rows(db))
        snapshot = list(inbox.kv_get(db, "nightQueue"))
        items[1]["reviews"] = [dict(id="r", author=dict(login="tisfeng"), updatedAt="2026-01-01T00:00:00Z", body="确认")]
        now = datetime(2026, 1, 3, tzinfo=timezone.utc).timestamp()
        self.assertFalse(nightly.personal(db, items[1], now + 31 * 86400))
        new = dict(id=str(uuid4()), event="pull_request_review", numbers=[1])
        nightly.enqueue(db, [row, new], items, False, now)
        ready = listener.batch(nightly.priority_rows(db))
        self.assertEqual(ready["numbers"], [1])
        self.assertEqual(len(ready["ids"]), 2)
        nightly.finish(db, snapshot, [1])
        self.assertEqual(inbox.kv_get(db, "nightQueue")[row["id"]]["numbers"], [2])
        nightly.finish(db, snapshot)
        self.assertEqual(list(inbox.kv_get(db, "nightQueue")), [new["id"]])
        event = listener.reserve_wake(listener.batch([new]), now)
        inbox.kv_put(db, "webhook", dict(event, local=True))
        run = workflow.run(db, dict(op="begin", wake=event["wake"]))
        self.assertTrue(run["realtime"])
        self.assertFalse(run["full"])
        result = workflow.run(db, dict(op="end", id=run["id"], completed=True, handled=[1]))
        self.assertEqual(result["status"], "blocked")
        self.assertFalse(inbox.kv_get(db, "webhook").get("completed"))

    def test_failed_security_source_retains_only_affected_receipts(self):
        db = relay.connect(":memory:")
        self.addCleanup(db.close)
        inbox.init_db(db)
        rows = [dict(id=str(uuid4()), event=event, numbers=[0])
                for event in ("dependabot_alert", "code_scanning_alert", "push")]
        nightly.enqueue(db, rows, {}, True, 100)
        ids = [row["id"] for row in rows]
        nightly.finish(db, ids, errors={"dependabot": "ApiError"})
        self.assertEqual(list(inbox.kv_get(db, "nightQueue")), ids[:1])
        self.assertFalse(nightly.priority_rows(db))
        nightly.finish(db, ids[:1])
        self.assertFalse(inbox.kv_get(db, "nightQueue"))

    def test_ui_wake_cools_only_continuations_until_retry(self):
        db = relay.connect(":memory:")
        self.addCleanup(db.close)
        inbox.init_db(db)
        inbox._upsert_item(db, make_item(1))
        pending = dict(since=inbox.now_iso())
        inbox.kv_put(db, "uiPending:1", pending)
        event = listener.batch([dict(id=str(uuid4()), event="issues", numbers=[1])])
        inbox.kv_put(db, "webhook", dict(event, local=True, uiOnly=True, wake="ui"))
        patrol = workflow.run(db, dict(op="begin", wake="ui"))
        now = patrol["started"]
        self.assertEqual(inbox.ui_queue(db, now)[0], [1])
        self.assertEqual(inbox.ui_queue(db, now, continuation=True)[0], [])
        self.assertEqual(inbox.ui_queue(db, now + 1801, continuation=True)[0], [1])
        workflow.run(db, dict(op="end", id=patrol["id"], completed=False))
        self.assertFalse(inbox.kv_get(db, "webhook"))
        self.assertEqual(inbox.kv_get(db, "uiPending:1"), pending)

    def test_nightly_requires_scan_and_exact_receipt(self):
        db = relay.connect(":memory:")
        self.addCleanup(db.close)
        inbox.init_db(db)
        row = dict(id=str(uuid4()), event="issues", numbers=[2])
        nightly.enqueue(db, [row], {}, False, 100)
        inbox.kv_put(db, "webhook", dict(local=True, ids=[row["id"]]))
        for handled in ([], [2]):
            current = workflow.run(db, dict(op="begin", full=True))
            inbox.kv_put(db, "patrol", dict(current, nightIds=[row["id"]], numbers=[2], scanned=True))
            inbox.sync_result(db, [], [], {2})
            result = workflow.run(db, dict(op="end", id=current["id"], completed=True, handled=handled))
            self.assertEqual(result["status"], "ended" if handled else "blocked")
            self.assertEqual(bool(inbox.kv_get(db, "nightQueue")), not handled)
            self.assertEqual(bool(inbox.kv_get(db, "webhook")), not handled)

    def test_legacy_batch_reuses_wake(self):
        rows = [dict(id=str(uuid4()), event="issues", numbers=[10]), dict(id=str(uuid4()), event="push", numbers=[0])]
        first = listener.reserve_wake(listener.batch(rows), 100)
        first.update(received=300)
        retry = listener.reserve_wake(first, first["after"])
        self.assertEqual(retry["wake"], first["wake"])
        db = relay.connect(":memory:")
        self.addCleanup(db.close)
        inbox.init_db(db)
        inbox.kv_put(db, "webhook", retry)
        inbox.kv_put(db, "lastFullStart", 200)
        inbox.kv_put(db, "lastFullDay", workflow.shanghai_day())
        inbox.kv_put(db, "dispatchStatus", dict(state="queued", count=1, since=100, at=1900))
        alerts = recovery.status(db, 2000)["alerts"]
        self.assertIn("wakeStalled", alerts)
        self.assertIn("repeatedWake", alerts)
        run = workflow.run(db, dict(op="begin", wake=first["wake"]))
        self.assertTrue(run["full"])
        self.assertEqual(run["deliveries"], [row["id"] for row in rows])
        self.assertIn("busy", workflow.run(db, dict(op="begin", wake=retry["wake"])))

    def test_reboot_reclaims_only_interrupted_local_patrol(self):
        db = relay.connect(":memory:")
        self.addCleanup(db.close)
        inbox.init_db(db)
        inbox.kv_put(db, "relayHealth", dict(at=1000))
        inbox.kv_put(db, "patrol", dict(id="old", started=900))
        inbox.kv_put(db, "webhook", dict(ids=["delivery"], received=800, after=2800))
        listener.record_connection(db, 1300, 1200, {})
        self.assertIsNone(inbox.kv_get(db, "patrol"))
        self.assertEqual(inbox.kv_get(db, "interruptedPatrol")["id"], "old")
        self.assertEqual(inbox.kv_get(db, "webhook")["after"], 1300)
        self.assertTrue(inbox.kv_get(db, "recovery")["full"])
        inbox.kv_put(db, "webhook", dict(completed=True, received=1301, after=3000))
        listener.record_connection(db, 1600, 1500, {})
        self.assertEqual(inbox.kv_get(db, "webhook")["after"], 3000)

    def test_sleep_preserves_live_patrol_and_newer_gap(self):
        db = relay.connect(":memory:")
        self.addCleanup(db.close)
        inbox.init_db(db)
        inbox.kv_put(db, "patrol", dict(id="live", started=900))
        for now in (1000, 1300):
            listener.record_connection(db, now, 500, {})
        self.assertIsNone(inbox.kv_get(db, "recovery"))
        listener.record_connection(db, 3100, 500, {})
        self.assertFalse(inbox.kv_get(db, "recovery")["full"])
        self.assertEqual(inbox.kv_get(db, "patrol")["id"], "live")
        listener.record_connection(db, 24700, 500, {})
        current = dict(full=True, numbers=[2], recovery=dict(request=3100, through=3200))
        req = dict(completed=True, handled=[2])
        recovery.finish(db, current, req)
        self.assertIsNone(inbox.kv_get(db, "deliveryThrough"))
        current.update(scanned=True, synced=[2])
        recovery.finish(db, current, req)
        self.assertTrue(inbox.kv_get(db, "recovery")["full"])
        current["recovery"].update(request=24700, through=24701)
        recovery.finish(db, current, dict(req, handled=[]))
        self.assertEqual(inbox.kv_get(db, "deliveryThrough"), 3200)
        recovery.finish(db, current, req)
        self.assertIsNone(inbox.kv_get(db, "recovery"))

    def test_large_backlog_groups_same_post_without_dropping_guids(self):
        db = relay.connect(":memory:")
        self.addCleanup(db.close)
        ids = [str(uuid4()) for _ in range(505)]
        db.executemany("INSERT INTO queue VALUES (?, 'issues', '[2]', 1, 0)", [(i,) for i in ids])
        self.assertEqual(len(relay.schedule(db, 1000)["ready"]), 100)
        page = relay.schedule(db, 1000, grouped=True)
        event = listener.batch(page["ready"])
        self.assertEqual(event["numbers"], [2])
        self.assertEqual(event["ids"], ids[:500])
        self.assertEqual(page["backlog"], 505)
        db.executemany("UPDATE queue SET done=1 WHERE id=?", [(i,) for i in event["ids"]])
        self.assertEqual(listener.batch(relay.schedule(db, 1000, True)["ready"])["ids"], ids[500:])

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

    def test_daily_full_due_triggers_once_per_shanghai_day_including_catchup(self):
        db = relay.connect(":memory:")
        self.addCleanup(db.close)
        inbox.init_db(db)
        normal_ts = datetime(2026, 6, 1, 10, 0, tzinfo=ZoneInfo("Asia/Shanghai")).timestamp()
        quiet_ts = datetime(2026, 6, 1, 21, 0, tzinfo=ZoneInfo("Asia/Shanghai")).timestamp()
        self.assertTrue(daily_full_due(db, quiet_ts))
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

    def test_mixed_recovery_requires_complete_union_before_ack(self):
        db = relay.connect(":memory:")
        self.addCleanup(db.close)
        inbox.init_db(db)
        for handled in ([10], [10, 11]):
            event = dict(ids=[str(uuid4())], numbers=[10], scan=False, wake=uuid4().hex)
            inbox.kv_put(db, "webhook", event)
            run = workflow.run(db, dict(op="begin", wake=event["wake"]))
            run.update(numbers=[10, 11], recovery=dict(through=123, request=None), scanned=True)
            inbox.kv_put(db, "patrol", run)
            inbox.sync_result(db, [], [10, 11], {10, 11})
            end = workflow.run(db, dict(op="end", id=run["id"], completed=True, handled=handled))
            self.assertEqual(end["status"], "blocked" if len(handled) == 1 else "ended")
            self.assertEqual(bool(inbox.kv_get(db, "webhook").get("completed")), len(handled) == 2)
            self.assertEqual(inbox.kv_get(db, "deliveryThrough"), None if len(handled) == 1 else 123)

    def test_delivery_audit_failure_preserves_scan_and_retry(self):
        db = relay.connect(":memory:")
        self.addCleanup(db.close)
        inbox.init_db(db)
        run = dict(started=5000, numbers=[10], full=False)
        recovery.defer_audit(db, run, 1200, "ApiError")
        self.assertTrue(run["full"])
        self.assertEqual(run["numbers"], [10])
        recovery.finish(db, dict(run, scanned=True), dict(completed=True, handled=[10]))
        self.assertIsNone(inbox.kv_get(db, "deliveryThrough"))
        self.assertEqual(inbox.kv_get(db, "recovery")["retry"], 8600)

    def test_delivery_requires_matching_successful_patrol(self):
        db = relay.connect(":memory:")
        self.addCleanup(db.close)
        inbox.init_db(db)
        event = dict(ids=[str(uuid4())], numbers=[10], scan=False, wake=uuid4().hex)
        inbox.kv_put(db, "webhook", event)
        inbox.kv_put(db, "lastFullStart", int(workflow.time.time()))
        inbox.kv_put(db, "lastFullDay", workflow.shanghai_day())
        self.assertEqual(workflow.run(db, dict(op="begin", fullAfter=7200, wake="stale")),
                         {"skipped": "staleWake"})
        self.assertEqual(inbox.kv_get(db, "webhook"), event)
        self.assertIsNone(inbox.kv_get(db, "patrol"))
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
