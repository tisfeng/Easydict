from datetime import datetime, timedelta, timezone
import json
import os
from pathlib import Path
import sqlite3
import tempfile
import time
import unittest
from unittest.mock import patch

from test_inbox import inbox, make_item
import coordination
import maintenance_time
import outreach
import policy
import workflow


class TriggerPolicyTests(unittest.TestCase):
    def setUp(self):
        self.db = sqlite3.connect(":memory:")
        inbox.init_db(self.db)
        self.addCleanup(self.db.close)
        for key in ("EASYDICT_MAINTENANCE", "EASYDICT_MAINTENANCE_TRIGGER", "EASYDICT_MAINTENANCE_SCOPE",
                    "CODEX_THREAD_ID", "ANTIGRAVITY_CONVERSATION_ID"):
            if key in os.environ:
                self.addCleanup(os.environ.__setitem__, key, os.environ[key])
            else:
                self.addCleanup(os.environ.pop, key, None)
        self.pr = make_item(1, kind="pullRequest")
        self.pr.update(labels=[dict(name=coordination.MANUAL)])
        inbox._upsert_item(self.db, self.pr, fetched=True)
        self.db.commit()
        os.environ.pop("EASYDICT_MAINTENANCE", None)
        os.environ.pop("EASYDICT_MAINTENANCE_TRIGGER", None)
        os.environ.pop("EASYDICT_MAINTENANCE_SCOPE", None)

    def test_ui_quiet_override_is_live_and_expires_on_shanghai_midnight(self):
        friday = datetime(2027, 1, 1, 14, tzinfo=maintenance_time.SHANGHAI)
        with tempfile.TemporaryDirectory() as home, patch.object(
            maintenance_time, "QUIET_FILE", Path(home) / "ui-quiet"
        ) as state:
            state.write_text("2027-01-01")
            stamp = friday.replace(hour=0).timestamp()
            os.utime(state, (stamp, stamp))
            self.assertEqual(maintenance_time.task_mode(friday), "normal")
            self.assertEqual(maintenance_time.mode(friday.replace(hour=4)), "quiet")
            os.environ["EASYDICT_MAINTENANCE_TRIGGER"] = "webhook"
            self.assertEqual(maintenance_time.task_mode(friday), "quiet")
            self.assertEqual(maintenance_time.task_mode(friday.replace(hour=4)), "quiet")
            self.assertEqual(maintenance_time.scheduled_mode(friday), "quiet")
            self.assertEqual(maintenance_time.quiet_status(friday + timedelta(hours=10))["override"], "off")
            saturday = friday + timedelta(hours=13)
            self.assertEqual(maintenance_time.task_mode(saturday), "normal")
            with self.assertRaises(ValueError):
                maintenance_time.quiet_command("off")
            os.environ.pop("EASYDICT_MAINTENANCE_TRIGGER")
            self.assertEqual(maintenance_time.quiet_command("on")["override"], "on")
            state.write_text("broken")
            self.assertEqual(maintenance_time.mode(friday), "quiet")
            maintenance_time.quiet_command("off")
            self.assertEqual(maintenance_time.mode(friday), "quiet")
            self.assertEqual(maintenance_time.mode(friday.replace(hour=20)), "quiet")

    def test_quiet_until_blocks_all_day_and_defers_first_full_window(self):
        monday = datetime(2027, 1, 4, tzinfo=maintenance_time.SHANGHAI)
        with tempfile.TemporaryDirectory() as home, patch.object(
            maintenance_time, "QUIET_FILE", Path(home) / "ui-quiet"
        ) as state:
            state.write_text("2027-01-06")
            set_ts = monday.timestamp()
            os.utime(state, (set_ts, set_ts))
            for invalid in (None, "", "2000-01-03", "2027-02-30"):
                with self.assertRaises(ValueError):
                    maintenance_time.quiet_command("until", invalid)
            for day in range(3):
                for hour, minute in ((2, 59), (3, 0), (8, 59), (9, 0), (18, 59)):
                    local = monday + timedelta(days=day, hours=hour, minutes=minute)
                    self.assertEqual(maintenance_time.mode(local.astimezone(timezone.utc)), "quiet")
            thursday = monday + timedelta(days=3)
            self.assertEqual(maintenance_time.mode(thursday.replace(hour=3)), "normal")
            self.assertEqual(maintenance_time.mode(thursday.replace(hour=9)), "quiet")
            set_ts = monday.replace(hour=10).timestamp()
            os.utime(maintenance_time.QUIET_FILE, (set_ts, set_ts))
            queued = "2027-01-03T18:00:00+08:00"
            self.assertEqual(maintenance_time.first_full_window(queued)[1], monday.replace(hour=9))
            for hour, minute, day in ((9, 0, 4), (8, 59, 7)):
                stamp = monday.replace(hour=hour, minute=minute).timestamp()
                os.utime(state, (stamp, stamp))
                self.assertEqual(maintenance_time.first_full_window(queued)[1].day, day)
            start, end = maintenance_time.first_full_window("2027-01-04T10:00:00+08:00")
            self.assertEqual((start.date().isoformat(), start.hour, end.hour), ("2027-01-07", 3, 9))
            # Items queued before quiet was enabled keep their historical window.
            old_start, old_end = maintenance_time.first_full_window("2027-01-01T10:00:00+08:00")
            self.assertEqual((old_start.date().isoformat(), old_start.hour, old_end.hour), ("2027-01-02", 3, 9))

    def test_quiet_renewal_and_early_release_keep_interrupted_windows(self):
        today = datetime.now(maintenance_time.SHANGHAI).replace(hour=0, minute=0, second=0, microsecond=0)
        first = today - timedelta(days=2)
        queued = (first - timedelta(hours=6)).isoformat()
        with tempfile.TemporaryDirectory() as home, patch.object(
            maintenance_time, "QUIET_FILE", Path(home) / "ui-quiet"
        ) as state:
            state.write_text(today.date().isoformat())
            stamp = first.replace(hour=6).timestamp()
            os.utime(state, (stamp, stamp))
            through = today + timedelta(days=2)
            maintenance_time.quiet_command("until", through.date().isoformat())
            self.assertEqual(maintenance_time.first_full_window(queued)[1], through + timedelta(days=1, hours=9))
            self.assertEqual(maintenance_time.quiet_command("today")["override"], "today")
            maintenance_time.quiet_command("on")
            self.assertIsNone(maintenance_time.first_full_window(queued)[1])
            self.assertEqual(maintenance_time.quiet_command("off")["override"], "off")
            self.assertGreaterEqual(maintenance_time.first_full_window(queued)[1], today.replace(hour=9))

    def test_unset_trigger_defaults_to_manual_and_quiet_hours_apply_to_auto(self):
        self.assertEqual(maintenance_time.trigger(), "manual")
        self.assertTrue(maintenance_time.manual_trigger())
        self.assertFalse(hasattr(maintenance_time, "patrol_slot"))
        quiet_time = datetime(2026, 12, 25, 22, 0, tzinfo=maintenance_time.SHANGHAI)
        self.assertEqual(maintenance_time.mode(quiet_time), "quiet")
        self.assertEqual(maintenance_time.task_mode(quiet_time), "normal")
        self.assertEqual(maintenance_time.shanghai_day(quiet_time), "2026-12-25")
        utc_near_midnight = datetime(2026, 12, 25, 16, 30, tzinfo=timezone.utc)
        self.assertEqual(maintenance_time.shanghai_day(utc_near_midnight.timestamp()), "2026-12-26")
        # Automated sub-session (EASYDICT_MAINTENANCE=1) with unset trigger defaults to "auto" (not "manual").
        os.environ["EASYDICT_MAINTENANCE"] = "1"
        self.assertEqual(maintenance_time.trigger(), "auto")
        self.assertFalse(maintenance_time.manual_trigger())
        self.assertEqual(maintenance_time.task_mode(quiet_time), "quiet")
        # Explicit trigger always takes precedence over EASYDICT_MAINTENANCE=1.
        os.environ["EASYDICT_MAINTENANCE_TRIGGER"] = "manual"
        self.assertEqual(maintenance_time.trigger(), "manual")
        self.assertEqual(maintenance_time.task_mode(quiet_time), "normal")
        os.environ["EASYDICT_MAINTENANCE_TRIGGER"] = "bogus"
        self.assertEqual(maintenance_time.trigger(), "unknown")
        for trig in ("webhook", "scheduled"):
            os.environ["EASYDICT_MAINTENANCE_TRIGGER"] = trig
            self.assertEqual(maintenance_time.task_mode(quiet_time), "quiet")

    def test_manual_overrides_soft_gates_but_keeps_hard_walls(self):
        self.assertIsNone(inbox.restriction(self.db, self.pr, "threads"))
        self.assertIsNone(inbox.restriction(self.db, self.pr, "close"))
        self.assertTrue(inbox.protected(self.db, self.pr))
        # Manual runs are not blocked by paused / human-hold / owner-review.
        inbox.kv_put(self.db, "direction:1", dict(action="paused", snapshot=inbox.digest([])))
        self.assertIsNone(inbox.restriction(self.db, self.pr, "threads"))
        self.pr["comments"].append(dict(author=dict(login="tisfeng", __typename="User"),
                                        body="暂停", url="owner", updatedAt=inbox.now_iso()))
        self.assertIsNone(inbox.restriction(self.db, self.pr, "threads"))
        # Automated runs remain blocked by manual review / pause; daily is report-only.
        for trig in ("scheduled", "webhook", "auto"):
            os.environ["EASYDICT_MAINTENANCE_TRIGGER"] = trig
            self.assertEqual(inbox.restriction(self.db, self.pr, "threads"), "manual review")
        os.environ["EASYDICT_MAINTENANCE_TRIGGER"] = "daily"
        self.assertEqual(inbox.restriction(self.db, self.pr, "threads"), "report only")
        # Hard wall: no bot / manualHold blocks even manual runs.
        os.environ["EASYDICT_MAINTENANCE_TRIGGER"] = "manual"
        inbox.kv_put(self.db, "manualHold:1", True)
        self.assertEqual(inbox.restriction(self.db, self.pr, "threads"), "no bot/manualHold")

    def test_only_merged_release_notice_can_pass_pending_ui(self):
        pr = make_item(2, kind="pullRequest", state="MERGED")
        pr["labels"] = [dict(name="awaiting UI verification")]
        inbox.kv_put(self.db, "uiPending:2", dict(reason="external display"))
        outreach.require_allowed(self.db, pr, "release-comment")
        self.assertEqual(inbox.kv_get(self.db, "uiPending:2")["reason"], "external display")
        for item, operation in ((pr, "comment"), (dict(pr, state="OPEN"), "release-comment"),
                                (dict(pr, kind="issue", state="CLOSED"), "release-comment")):
            with self.assertRaisesRegex(ValueError, "UI verification"):
                outreach.require_allowed(self.db, item, operation)
        inbox.kv_put(self.db, "manualHold:2", True)
        with self.assertRaises(outreach.Protected):
            outreach.require_allowed(self.db, pr, "release-comment")

    def test_thread_ui_scope_does_not_consume_pr_queue(self):
        inbox.kv_put(self.db, "uiPending:1", dict(reason="verify on external display"))
        inbox._upsert_item(self.db, self.pr, fetched=True)
        self.assertTrue(inbox.kv_get(self.db, "uiPending:1"))
        self.assertNotIn(1, inbox.verification_candidates(self.db))

        def check(**decision):
            ui = policy.ui_reason("threads", inbox.ui_blocked(self.db, self.pr), decision)
            return inbox.restriction(self.db, self.pr, "threads", ui=ui)
        with policy.audit(self.db, "threads"):
            self.assertIsNone(check(uiRequired=False))
        self.assertEqual(policy.history(self.db, 1)[0]["checks"][0]["effect"], "warn")
        self.assertTrue(check())
        self.assertTrue(check(uiRequired=True))
        self.assertIsNone(check(uiRequired=True, uiVerification="verified new head"))
        self.assertTrue(inbox.ui_blocked(self.db, self.pr))
        os.environ["EASYDICT_MAINTENANCE_TRIGGER"] = "webhook"
        self.assertEqual(policy.ui_reason("threads", True, dict(uiRequired=False)), "UI verification")
        os.environ["EASYDICT_MAINTENANCE_TRIGGER"] = "manual"
        inbox.kv_put(self.db, "manualHold:1", True)
        self.assertEqual(check(uiRequired=False), "no bot/manualHold")
        self.assertIsNone(inbox.restriction(self.db, self.pr, "development"))

    def test_manual_followup_reuses_delivery_and_keeps_bot_protection(self):
        issue = make_item(2)
        issue["labels"] = [dict(name="no bot")]
        inbox._upsert_item(self.db, issue, fetched=True)
        inbox.kv_put(self.db, "task:2", dict(pr=1, step="finish", thread="dev"))
        inbox.kv_put(self.db, "task:1", dict(issue=2, step="finish", thread="review"))
        reserve = dict(op="reserve", number=2)
        self.assertEqual(workflow.run(self.db, reserve)["thread"], "dev")
        with self.assertRaisesRegex(ValueError, "already active"):
            workflow.run(self.db, dict(reserve, number=1))
        workflow.run(self.db, dict(reserve, op="cancel-reservation"))
        self.assertEqual(inbox.restriction(self.db, issue, "comment"), "no bot/manualHold")
        inbox.kv_put(self.db, "follow:1", dict(stage="fix"))
        self.assertEqual(workflow.run(self.db, dict(reserve, number=1))["thread"], "review")

    def test_prior_delivery_blocks_only_automation_and_explains_why(self):
        inbox._upsert_item(self.db, dict(make_item(2), author=dict(login="tisfeng")))
        inbox.kv_put(self.db, "task:2", dict(pr=1, step="finish", thread="dev"))
        self.db.commit()
        os.environ["EASYDICT_MAINTENANCE_TRIGGER"] = "webhook"
        with self.assertRaisesRegex(policy.Blocked, "No repair"):
            with policy.audit(self.db, "reserve", number=2):
                workflow.run(self.db, dict(op="reserve", number=2))
        row = policy.history(self.db, 2)[0]
        self.assertEqual((row["result"], row["schedulingRule"]), ("blocked", "delivered-issue"))
        self.assertTrue(row["automationOnly"])
        os.environ["EASYDICT_MAINTENANCE_TRIGGER"] = "manual"
        inbox.kv_put(self.db, "task:1", dict(issue=2))
        inbox.kv_put(self.db, "follow:1", dict(stage="merge"))
        self.assertEqual(workflow.run(self.db, dict(op="reserve", number=2))["dispatch"], "resume")
        self.assertEqual(workflow.next_action(self.db, self.pr)[0], "inflight")
        workflow.run(self.db, dict(op="finish", number=2, result="checked"))
        self.assertEqual(inbox.kv_get(self.db, "follow:1")["stage"], "merge")

    def test_failed_operation_keeps_decision_but_rolls_back_work(self):
        inbox.kv_put(self.db, "manualHold:1", True)
        self.db.commit()
        with self.assertRaises(ValueError):
            with policy.audit(self.db, "threads"):
                inbox.kv_put(self.db, "partial", True)
                inbox.guard(self.db, self.pr, {}, operation="threads")
        self.assertFalse(inbox.kv_get(self.db, "partial"))
        row = json.loads(self.db.execute("SELECT entry_json FROM maintenance_log").fetchone()[0])
        self.assertEqual((row["trigger"], row["result"], row["reason"]), ("manual", "blocked", "no bot/manualHold"))

    def test_manual_preview_cannot_be_applied_by_automated_trigger(self):
        entry = dict(number=1, op="comment", value="已修复缓存问题。", purpose="result",
                     version=inbox.fingerprint(self.pr, True))
        token = inbox.preview(self.db, [entry])[0]["action"]["token"]
        inbox._upsert_item(self.db, self.pr, fetched=True)
        os.environ["EASYDICT_MAINTENANCE_TRIGGER"] = "webhook"
        with self.assertRaisesRegex(ValueError, "matching authority"):
            inbox.apply_one(self.db, token)

    def test_automatic_task_cannot_take_manual_reservation(self):
        req = dict(number=1, role="development")
        reservation = workflow.run(self.db, dict(req, op="reserve"))
        self.assertFalse(reservation["mechanicalOnly"])
        self.assertEqual(reservation["titlePrefix"], "[自动] PR #1 · 修复 · ")
        os.environ["EASYDICT_MAINTENANCE_TRIGGER"] = "scheduled"
        with self.assertRaisesRegex(ValueError, "take over"):
            workflow.run(self.db, dict(req, op="cancel-reservation"))
        with self.assertRaisesRegex(ValueError, "take over"):
            workflow.run(self.db, dict(req, op="force-release"))

    def test_patrol_ttl_reset_daily_full_and_ui_reserved_end(self):
        # Fresh DB needs a daily full scan.
        status = workflow.patrol_status(self.db)
        self.assertTrue(status["dailyFullDue"])
        self.assertIsNone(status["lastFullDay"])
        # Expired patrol auto-clears on begin.
        inbox.kv_put(self.db, "patrol", dict(id="stale", started=int(time.time()) - workflow.PATROL_TTL - 10, full=True))
        self.assertTrue(workflow.patrol_status(self.db)["patrolExpired"])
        started = workflow.patrol(self.db, dict(op="begin"))
        self.assertNotIn("busy", started)
        self.assertTrue(started["full"])
        inbox.kv_put(self.db, "patrol", dict(started, scanned=True))
        inbox.kv_put(self.db, "heavy", [1])
        inbox.kv_put(self.db, "task:1", dict(step="reserve", at=inbox.now_iso()))
        ended = workflow.patrol(self.db, dict(op="end", id=started["id"], completed=True))
        self.assertEqual(ended["ended"], started["id"])
        self.assertFalse(ended["schedule"]["dailyFullDue"])
        self.assertEqual(ended["schedule"]["lastFullDay"], maintenance_time.shanghai_day(started["started"]))
        # Explicit reset clears an active patrol lock.
        second = workflow.patrol(self.db, dict(op="begin"))
        reset = workflow.patrol(self.db, dict(op="reset"))
        self.assertEqual(reset["reset"], second["id"])
        self.assertIsNone(inbox.kv_get(self.db, "patrol"))

    def test_task_ttl_cancel_from_bind_force_release_and_pr_revision_finish(self):
        pr2 = make_item(2, kind="pullRequest")
        inbox._upsert_item(self.db, pr2, fetched=True)
        # Expired heavy slot auto-prunes on next task op.
        old_ts = (datetime.now(maintenance_time.SHANGHAI) - timedelta(seconds=workflow.TASK_TTL + 60)).isoformat(timespec="seconds")
        inbox.kv_put(self.db, "heavy", [99])
        inbox.kv_put(self.db, "task:99", dict(step="bind", at=old_ts))
        self.assertEqual(workflow.run(self.db, dict(op="status"))["active"], [])
        self.assertEqual(inbox.active_tasks(self.db), [99])
        self.assertEqual(workflow.prune_active_tasks(self.db), [])
        # Reserve -> bind -> cancel-reservation succeeds without confirmed_not_started.
        workflow.run(self.db, dict(op="reserve", number=2))
        workflow.run(self.db, dict(op="bind", number=2, thread="t-review"))
        workflow.run(self.db, dict(op="cancel-reservation", number=2))
        self.assertNotIn(2, inbox.active_tasks(self.db))
        # PR finish when head changed does not deadlock and downgrades merge -> review.
        workflow.run(self.db, dict(op="reserve", number=2))
        workflow.run(self.db, dict(op="bind", number=2, thread="t-review"))
        finished = workflow.run(self.db, dict(op="finish", number=2, thread="t-review",
                                              head="old-sha", base=pr2["baseRefOid"],
                                              stage="merge", result="pass"))
        self.assertTrue(finished["revisionChanged"])
        self.assertEqual(finished["stage"], "review")
        self.assertNotIn(2, inbox.active_tasks(self.db))
        # Direct mode works without CODEX_THREAD_ID and can be force-released.
        os.environ.pop("CODEX_THREAD_ID", None)
        os.environ.pop("ANTIGRAVITY_CONVERSATION_ID", None)
        res = workflow.run(self.db, dict(op="reserve", number=2, role="development", current=True))
        self.assertEqual(res["dispatch"], "current")
        self.assertIsNone(res["titlePrefix"])
        self.assertEqual(res["worktree"], str(Path.cwd().resolve()))
        workflow.run(self.db, dict(op="force-release", number=2, role="development"))
        self.assertNotIn(2, inbox.active_tasks(self.db))
