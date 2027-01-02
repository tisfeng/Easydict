import io
import json
import os
import sqlite3
import subprocess
import tempfile
import time
import unittest
from unittest.mock import patch

from test_inbox import inbox, make_item
import workflow as flow
import mail_preview
import reviewer_invites as invites


class MaintenanceWorkflow(unittest.TestCase):
    def setUp(self):
        credential = patch.object(inbox.comment_bot, "installation_token", return_value="bot-token")
        credential.start()
        self.addCleanup(credential.stop)
        self.db = sqlite3.connect(":memory:")
        inbox.init_db(self.db)
        self.addCleanup(self.db.close)
        self.item = make_item(1)
        self.seed()

    def seed(self):
        inbox._upsert_item(self.db, self.item)
        self.version = inbox.fingerprint(self.item, True)

    def invoke(self, op, **kwargs):
        return flow.run(self.db, dict(op=op, number=1, version=self.version, **kwargs))

    def test_held_and_deferred_ui_items_do_not_trigger_foreground_work(self):
        for n in (15, 16, 17):
            inbox._upsert_item(self.db, make_item(n))
            inbox.kv_put(self.db, f"uiPending:{n}", dict(reason="verify"))
        inbox.kv_put(self.db, "manualHold:15", "label")
        inbox.record(self.db, "decide", [dict(number=16, version=inbox.summary(self.db, 16)["version"],
                                             state="deferred", until="2099-01-01", progress="unchanged", reason="wait")])
        self.assertEqual(list(inbox.verification_candidates(self.db)), [17])
        with patch.object(flow, "mode", return_value="normal"):
            self.assertEqual(flow.audit(self.db)["verifyFirst"], [17])

    def test_authorship_schedules_without_granting_authority(self):
        for n, author, label in [(2, "alice", "P0"), (3, "tisfeng", "P2"), (4, "bob", inbox.OWNER_LABEL)]:
            item = make_item(n)
            item["author"]["login"] = author
            item["labels"] = [{"name": label}]
            inbox._upsert_item(self.db, item)
            inbox.kv_put(self.db, f"uiPending:{n}", dict(reason="verify"))
        self.assertEqual(list(inbox.verification_candidates(self.db)), [4, 3, 2])
        edited = inbox.get_item(self.db, 3)
        edited["body"] = "Edited description"
        inbox._upsert_item(self.db, edited)
        self.assertEqual(list(inbox.verification_candidates(self.db)), [4, 3, 2])
        self.assertFalse(inbox.owner_pending(self.db, inbox.get_item(self.db, 3)))
        self.assertEqual(flow.owner_queue(self.db)["ownerLabelChanges"], [])

    @patch.object(flow, "mode", return_value="normal")
    def test_reuse_requires_local_evidence_for_the_current_candidate(self, _mode):
        item = make_item(5, kind="pullRequest")
        item["author"]["login"] = "tisfeng"
        item.update(headRefOid="head", baseRefOid="base", baseRefName="dev")
        inbox._upsert_item(self.db, item)
        inbox.kv_put(self.db, "verifiedHead:head", dict(head="head", base="base", checks={"ui.play": "played"}))
        item["body"] = "Updated demo"
        inbox._upsert_item(self.db, item)
        req = dict(op="ui-done", number=5, reason="checked playback", reuse=["ui.play"],
                   version=inbox.discussion_version(item))
        with self.assertRaises(ValueError):
            flow.run(self.db, dict(req, reuse=["ui.missing"]))
        flow.run(self.db, req)
        self.assertEqual(flow.verification_states(self.db)[5], "reused")
        item["baseRefOid"] = "moved"
        inbox._upsert_item(self.db, item)
        with self.assertRaises(ValueError):
            flow.run(self.db, dict(req, version=inbox.discussion_version(item)))
        for head in ["second", "third"]:
            item["headRefOid"] = head
            inbox._upsert_item(self.db, item, fetched=True)
            self.assertEqual(inbox.local_verification(self.db, item)["match"], "impact_review")
        item["author"]["login"] = "other"
        self.assertIsNone(inbox.local_verification(self.db, item))

    @patch.object(flow, "mode", return_value="normal")
    def test_ui_pending_done_and_clear(self, _mode):
        self.invoke("ui-pending", reason="verify focus")
        self.assertIn(1, inbox.verification_candidates(self.db))
        self.assertIn(1, flow.audit(self.db)["verifyFirst"])
        # UI label changes are not locked out by uiPending/uiResult state.
        inbox.guard(self.db, self.item, dict(op="label", value=inbox.UI_LABEL))
        self.invoke("ui-done", outcome="verified", reason="verified on dev build")
        self.assertIsNone(inbox.kv_get(self.db, "uiPending:1"))
        self.assertEqual(inbox.kv_get(self.db, "uiResult:1")["outcome"], "verified")
        self.invoke("ui-clear")
        self.assertIsNone(inbox.kv_get(self.db, "uiResult:1"))

    def test_ui_followup_tracks_labels_and_rejects_stale_write_after_cancellation(self):
        self.invoke("ui-pending", reason="verify OCR")
        add = flow.audit(self.db)["uiFollowup"][1]["label"]
        self.assertEqual(add["op"], "label")
        self.item["labels"].append(dict(name=inbox.UI_LABEL))
        self.seed()
        self.invoke("ui-done", outcome="cancelled", reason="scope changed")
        remove = flow.audit(self.db)["uiFollowup"][1]["label"]
        self.assertEqual(remove["op"], "unlabel")
        self.invoke("ui-pending", reason="new candidate")
        with self.assertRaisesRegex(ValueError, "UI queue changed"):
            inbox.guard(self.db, self.item, remove)
        inbox.kv_put(self.db, "manualHold:1", "label")
        self.assertNotIn(1, flow.audit(self.db)["uiFollowup"])

    def test_quiet_notice_and_first_complete_weekend_window(self):
        item = make_item(2, kind="pullRequest")
        pending = dict(since="2026-12-25T22:00:00+08:00", quiet=True)

        def plan(stamp):
            return flow.ui_followup(item, pending, True, flow.datetime.fromisoformat(stamp + "+08:00"))

        with patch.object(flow.maintenance_time, "QUIET_FILE", flow.Path("/nonexistent/ui-quiet")):
            self.assertNotIn("quietNotice", plan("2026-12-26T02:59"))
            self.assertNotIn("overdueSince", plan("2026-12-26T08:59"))
            self.assertIn("overdueSince", plan("2026-12-26T09:00"))
            pending["progressAt"] = "2026-12-26T03:01:00+08:00"
            self.assertNotIn("overdueSince", plan("2026-12-26T09:00"))
            self.assertIn("overdueSince", plan("2026-12-27T09:00"))

    def test_released_deferral_allows_a_full_window_before_reporting_delay(self):
        for kind in ("issue", "pullRequest"):
            self.item = make_item(1, kind=kind)
            self.seed()
            inbox.kv_put(self.db, "uiPending:1", dict(since="2025-01-02T12:00:00+08:00", retryAfter=1735891200))
            self.invoke("ui-pending", reason="display available", advanced=kind == "issue")
            pending = inbox.kv_get(self.db, "uiPending:1")
            self.assertNotIn("retryAfter", pending)
            self.assertNotIn("overdueSince", flow.audit(self.db)["uiFollowup"][1])

    def test_conflict_resumes_after_reassessment_without_reusing_review_thread(self):
        self.item = make_item(1, kind="pullRequest")
        self.seed()
        inbox.kv_put(self.db, "branchSnapshot", dict(rows={"1": dict(
            head="abc123", base="latest", observedBase="def456", target="dev", mergeable="CONFLICTING")}))
        inbox.kv_put(self.db, "conflictAge:1", dict(route="conflict", since=1, head="abc123"))
        inbox.kv_put(self.db, "task:1", dict(thread="review", issue=2))
        inbox.kv_put(self.db, "task:2", dict(thread="development", pr=1, step="finish"))
        old = dict(since="original", reason="old", blocker="legacy isolation", retryAfter=9999999999)
        inbox.kv_put(self.db, "uiPending:1", old)
        self.assertEqual(flow.audit(self.db)["conflictReady"][0]["uiDeferredUntil"], old["retryAfter"])
        self.invoke("ui-pending", reason="verify card locally")
        pending = inbox.kv_get(self.db, "uiPending:1")
        self.assertEqual(pending["since"], "original")
        self.assertNotIn("blocker", pending)
        self.assertEqual(inbox.kv_get(self.db, "previousVerification:1"), old)
        with patch.object(flow, "mode", return_value="quiet"):
            report = flow.audit(self.db)
            self.assertFalse(report["verifyFirst"])
            self.assertEqual(report["conflictReady"][0]["developmentThread"], "development")
        with self.assertRaisesRegex(ValueError, "current blocker"):
            self.invoke("ui-defer", reason="later", retryAfter=flow.time.time() + 600)
        self.invoke("ui-defer", reason="device", blocker="missing external display", retryAfter=flow.time.time() + 600)
        report = flow.audit(self.db)
        self.assertFalse(report["verifyFirst"])
        self.assertEqual(report["conflictAlerts"][0]["blocker"], "missing external display")
        blocked = inbox.kv_get(self.db, "uiPending:1")
        for version in (None, "outdated"):
            with self.assertRaisesRegex(ValueError, "Stale verification"):
                flow.run(self.db, dict(op="ui-pending", number=1, reason="old task", version=version))
            self.assertEqual(inbox.kv_get(self.db, "uiPending:1"), blocked)
        self.invoke("ui-pending", reason="device ready")
        self.item["headRefOid"] = "new"
        self.seed()
        self.assertFalse(flow.audit(self.db)["conflictReady"])

    def test_conflict_delivery_during_ui_defer_requires_current_revisions(self):
        inbox.kv_put(self.db, "patrol", dict(id="test", realtime=True, started=time.time(), numbers=[1]))
        self.item = make_item(1, kind="pullRequest")
        self.seed()
        inbox.kv_put(self.db, "branchSnapshot", dict(rows={"1": dict(
            head="abc123", base="latest", observedBase="def456", target="dev", mergeable="CONFLICTING")}))
        inbox.kv_put(self.db, "conflictAge:1", dict(route="conflict", since=flow.time.time(), head="abc123"))
        self.invoke("ui-defer", reason="test picker", blocker="display", retryAfter=flow.time.time() + 600)
        with patch.dict(os.environ, EASYDICT_MAINTENANCE_TRIGGER="webhook"):
            self.assertEqual(flow.digest(self.db)["conflictAlerts"][0]["number"], 1)
            request = dict(role="development", purpose="conflict", head="abc123", base="latest")
            for overrides in (dict(purpose=None), dict(head="old"), dict(base="old")):
                with self.assertRaisesRegex(ValueError, "retry not due"):
                    self.invoke("reserve", **(request | overrides))
            self.invoke("reserve", **request)
            self.assertFalse(flow.audit(self.db)["conflictReady"])
            self.assertEqual(inbox.kv_get(self.db, "uiPending:1")["blocker"], "display")
            self.invoke("cancel-reservation", role="development")
        deadline = inbox.kv_get(self.db, "uiPending:1")["retryAfter"]
        with self.assertRaisesRegex(ValueError, "Refresh conflict"):
            self.invoke("ui-pending", reason="test picker", conflictTree="a" * 40, base="old")
        self.invoke("ui-pending", reason="test picker", conflictTree="a" * 40, base="latest")
        report = flow.audit(self.db)
        self.assertFalse(report["verifyFirst"])
        self.assertEqual(report["conflictAlerts"][0]["blocker"], "display")
        self.assertEqual(report["conflictAlerts"][0]["tree"], "a" * 40)
        self.assertEqual(report["conflictReady"][0]["uiDeferredUntil"], deadline)
        expired = inbox.kv_get(self.db, "uiPending:1")
        expired.update(since="2025-01-02T12:00:00+08:00", retryAfter=1735891200)
        inbox.kv_put(self.db, "uiPending:1", expired)
        self.invoke("ui-pending", reason="test picker", conflictTree="a" * 40, base="latest")
        self.assertNotIn("overdueSince", flow.audit(self.db)["uiFollowup"][1])
        self.invoke("ui-pending", reason="display restored")
        self.assertFalse(flow.audit(self.db)["conflictAlerts"])
        self.invoke("ui-pending", reason="test picker", conflictTree="a" * 40, base="latest")
        self.assertTrue(flow.audit(self.db)["conflictAlerts"])
        row = inbox.kv_get(self.db, "branchSnapshot")
        row["rows"]["1"]["base"] = "new"
        inbox.kv_put(self.db, "branchSnapshot", row)
        self.assertFalse(flow.audit(self.db)["conflictAlerts"])
        self.item["labels"] = [dict(name="needs decision"), dict(name="P2")]
        self.seed()
        self.assertEqual(flow.audit(self.db)["conflictReady"][0]["base"], "new")
        inbox.record(self.db, "decide", [dict(number=1, version=self.version, expectedState="needs decision",
                                             reason="await owner")])
        report = flow.audit(self.db)
        self.assertTrue(report["conflictAlerts"][0]["pendingManual"])
        self.assertFalse(list(inbox.verification_candidates(self.db)))
        with patch.dict(os.environ, EASYDICT_MAINTENANCE_TRIGGER="webhook"):
            with self.assertRaisesRegex(ValueError, "maintainer decision"):
                self.invoke("reserve", role="development")
            with self.assertRaisesRegex(ValueError, "maintainer decision"):
                self.invoke("reserve", **request)
            self.invoke("reserve", **(request | dict(base="new")))
            self.invoke("cancel-reservation", role="development")
        self.assertTrue(inbox.latest_decision(self.db, 1)["pending_manual"])
        self.assertFalse(report["verifyFirst"])
        inbox.kv_put(self.db, "manualHold:1", "protected")
        self.assertFalse(flow.audit(self.db)["conflictAlerts"])
        self.assertFalse(flow.audit(self.db)["conflictReady"])

    def test_maintainer_label_requires_public_reason_and_action(self):
        note = dict(url="receipt", author={"login": "tisfeng"}, body="等待处理")
        self.item = make_item(1, kind="pullRequest", comments=[note])
        self.seed()
        for action in (dict(op="label", value="needs maintainer"),
                       dict(op="labels", add=["needs maintainer"]),
                       dict(op="intake", labels=["needs maintainer"])):
            action["explanation"] = "receipt"
            note["body"] = "介入原因：旧视图已移除。\n<!-- 维护者任务：迁移 -->"
            with self.assertRaisesRegex(ValueError, "why and what"):
                inbox.guard(self.db, self.item, action)
            note["body"] = "介入原因：旧视图已移除。\n维护者任务：迁移词条并验证开关。"
            inbox.guard(self.db, self.item, action)
            with self.assertRaisesRegex(ValueError, "verified maintainer"):
                inbox.guard(self.db, self.item, dict(action, explanation="elsewhere"))

    def test_report_reloads_holds_and_direction_between_queries(self):
        self.assertIn(1, flow.status(self.db)["issueProgress"])
        inbox.kv_put(self.db, "manualHold:1", "label")
        self.assertNotIn(1, flow.status(self.db)["issueProgress"])
        self.db.execute("DELETE FROM kv WHERE key='manualHold:1'")
        self.item["comments"].append(dict(url="owner", author={"__typename": "User", "login": "tisfeng"}, body="wait"))
        self.seed()
        # owner-review surfaces as an advisory signal in directions, not a global freeze.
        self.assertEqual(flow.status(self.db)["directions"][1]["action"], "owner-review")

    def test_review_handoff_requires_current_pass_and_manual_decision(self):
        pr = make_item(2, kind="pullRequest")
        pr.update(isDraft=False, commits={"nodes": [{"commit": {"statusCheckRollup": {"state": "SUCCESS"}}}]})
        inbox._upsert_item(self.db, pr)
        flow.run(self.db, dict(op="reserve", number=2))
        flow.run(self.db, dict(op="bind", number=2, thread="reviewer"))
        flow.run(self.db, dict(op="finish", number=2, thread="reviewer", head="abc123",
                               base="def456", result="pass", stage="manual"))
        self.assertFalse(invites.gate(self.db, pr))
        inbox.record(self.db, "decide", [dict(progress="unchanged", number=2, state="shown", pending_manual=True,
                                              version=inbox.fingerprint(pr, True), reason="technical choice")])
        self.assertFalse(invites.gate(self.db, pr))
        version = inbox.fingerprint(pr, True)
        evidence = dict(number=2, version=version, head="abc123", base="def456", independent_review="reviewer",
                        scores=dict.fromkeys(flow.pr_review.WEIGHTS, 4), risk="feature", blockers=[],
                        alternative="existing list", tradeoff="extra button", recommendation="accept",
                        reason="verified", need="revisit results", approach="use per-window history",
                        implementation="bounded list", verification="local Xcode run",
                        scenarios=[dict(input="back", expected="previous", actual="previous", status="pass")])
        for key in ("need", "approach", "implementation", "verification", "independent_review"):
            inbox.record(self.db, "evidence", [dict(evidence, **{key: ""})])
            self.assertFalse(invites.gate(self.db, pr))
        inbox.record(self.db, "evidence", [dict(evidence, scenarios=[dict(status="fail")])])
        self.assertFalse(invites.gate(self.db, pr))
        inbox.record(self.db, "evidence", [evidence])
        self.assertTrue(invites.gate(self.db, pr))
        self.assertFalse(invites.gate(self.db, dict(pr, body="new scope")))
        flow.run(self.db, dict(op="follow", number=2, stage="review", version=version))
        flow.run(self.db, dict(op="reserve", number=2))
        flow.run(self.db, dict(op="finish", number=2, thread="reviewer", head="abc123",
                               base="def456", result="pass", stage="ci"))
        self.assertFalse(invites.gate(self.db, pr))
        flow.run(self.db, dict(op="follow", number=2, stage="manual", version=version))
        self.assertFalse(invites.gate(self.db, pr))
        inbox.record(self.db, "decide", [dict(progress="unchanged", number=2, state="shown",
                                              pending_manual=True, version=version, reason="still needed")])
        self.assertTrue(invites.gate(self.db, pr))
        inbox.kv_put(self.db, "invitation:2", dict(status="done", purpose="acceptance"))
        self.assertEqual(flow.next_action(self.db, pr), ("reconcile", "bot"))
        inbox.kv_put(self.db, "invitation:2", dict(status="done", purpose="review", head="previous"))
        self.assertEqual(flow.next_action(self.db, pr), ("reconfirm", "maintainer"))
        self.assertFalse(invites.gate(self.db, pr))
        inbox.kv_put(self.db, "invitation:2", {})
        for change in (dict(headRefOid="new"), dict(baseRefOid="new"), dict(isDraft=True),
                       dict(reviewThreads=[dict(isResolved=False)]), dict(commits={"nodes": []}),
                       dict(reviewDecision="CHANGES_REQUESTED"), dict(labels=[dict(name="needs author")])):
            self.assertFalse(invites.gate(self.db, dict(pr, **change)))

    def test_manual_work_wakes_on_revision_feedback_or_ci_not_own_comment(self):
        pr = make_item(2, kind="pullRequest")
        pr.update(isDraft=False, commits={"nodes": [{"commit": {"statusCheckRollup": {"state": "SUCCESS"}}}]})
        inbox._upsert_item(self.db, pr)
        inbox.record(self.db, "decide", [dict(progress="unchanged", number=2, state="author", authorBlocker="Missing fork permission", reason="fix navigation",
                                              version=inbox.fingerprint(pr, True))])
        self.assertEqual(flow.progress(self.db)[2]["action"], "await_author")
        self.assertFalse(flow.status(self.db)["followups"])
        inbox.kv_put(self.db, "uiPending:2", dict(reason="test after permission"))
        self.assertEqual(list(inbox.verification_candidates(self.db)), [])
        bot = dict(author=dict(login="easydict-bot", __typename="Bot"), body="receipt")
        self.assertEqual(flow.next_action(self.db, dict(pr, comments=[bot]))[0], "await_author")
        for delta in (dict(headRefOid="new"), dict(baseRefOid="new"), dict(commits={"nodes": []}),
                      dict(comments=[dict(author=dict(login="alice"), body="fixed")]),
                      dict(reviewThreads=[dict(isResolved=False)])):
            self.assertEqual(flow.next_action(self.db, dict(pr, **delta)), ("recheck", "bot"))
        inbox._upsert_item(self.db, dict(pr, state="CLOSED"))
        self.assertNotIn(2, flow.progress(self.db))

    def test_checked_ui_wait_consumes_only_the_reviewed_change(self):
        pr = make_item(2, kind="pullRequest")
        inbox._upsert_item(self.db, pr)
        inbox.record(self.db, "decide", [dict(number=2, state="test", reason="verify",
                                              version=inbox.discussion_version(pr))])
        revised = dict(pr, headRefOid="new")
        inbox._upsert_item(self.db, revised)
        req = dict(op="ui-pending", number=2, reason="new steps", version=inbox.discussion_version(revised))
        flow.run(self.db, req)
        self.assertEqual(flow.next_action(self.db, revised)[0], "recheck")
        flow.run(self.db, dict(req, checked=True))
        flow.run(self.db, dict(req, op="ui-defer", reason="still offline"))
        same = dict(revised, commits=dict(revised.get("commits") or {}, totalCount=25))
        self.assertIn(flow.next_action(self.db, same)[0], ("verify", "defer-ui"))
        for change in (dict(baseRefOid="later"), dict(comments=[dict(body="new")]),
                       dict(commits={"nodes": [{"commit": {"statusCheckRollup": {"state": "FAILURE"}}}]})):
            self.assertEqual(flow.next_action(self.db, dict(same, **change))[0], "recheck")

    def test_automatic_receipt_is_bound_to_one_dispatch_and_never_finishes_review(self):
        inbox.kv_put(self.db, "patrol", dict(id="test", realtime=True, started=time.time(), numbers=[2]))
        pr = make_item(2, kind="pullRequest")
        inbox._upsert_item(self.db, pr)
        with patch.dict(os.environ, EASYDICT_MAINTENANCE_TRIGGER="webhook", CODEX_THREAD_ID="parent"):
            flow.run(self.db, dict(op="reserve", number=2, lane="static"))
            bind = dict(op="bind", number=2, thread="child", focus="复核 CI", anchor="#discussion_r123",
                        context={"baseline": "private"})
            with self.assertRaisesRegex(ValueError, "anchor"):
                flow.run(self.db, dict(bind, temporary=True, anchor="bad](https://example.org)"))
            sent = flow.run(self.db, bind)
            self.assertIn("[PR #2](https://github.com/tisfeng/Easydict/pull/2#discussion_r123)", sent["message"])
            self.assertNotIn("private", sent["message"])
            req = dict(number=2, ticket=sent["ticket"])
            result = dict(req, op="task-return", receipt={"report": {"need": "review"}})
            with self.assertRaises(ValueError):
                flow.run(self.db, result)
            with patch.dict(os.environ, CODEX_THREAD_ID="child"):
                self.assertEqual(flow.run(self.db, dict(req, op="task-brief"))["context"], bind["context"])
                flow.run(self.db, result)
                flow.run(self.db, result)
                with self.assertRaises(ValueError):
                    flow.run(self.db, dict(result, receipt={"other": True}))
            inbox._upsert_item(self.db, dict(pr, headRefOid="new"))
            read = flow.run(self.db, dict(req, op="task-read"))
            self.assertTrue(read["changed"])
            self.assertEqual(read["receipt"], result["receipt"])
            self.assertIn(2, inbox.active_tasks(self.db))
            flow.run(self.db, dict(op="cancel-reservation", number=2))
            with self.assertRaises(ValueError):
                flow.run(self.db, dict(req, op="task-read"))

    def test_local_assessment_is_not_a_merge_pass_or_a_new_decision(self):
        pr = dict(make_item(2, kind="pullRequest"), isDraft=False)
        inbox._upsert_item(self.db, pr)
        wait = dict(signal="older", state="shown")
        inbox.kv_put(self.db, "waiting:2", wait)
        prior = dict(step="finish", result="pass", head="older", base="def456", thread="reviewer")
        inbox.kv_put(self.db, "task:2", prior)
        inbox.kv_put(self.db, "invitation:2", dict(status="done", purpose="review"))
        self.assertIn(2, flow.status(self.db)["assessmentBacklog"])
        flow.run(self.db, dict(op="reserve", number=2))
        flow.run(self.db, dict(op="bind", number=2, thread="reviewer"))
        note = dict(need="case", approach="plan", alternative="option", implementation="path",
                    verification="UI pending", next="test", scores=dict(need=4, approach=4.5, implementation=4, verification=None))
        req = dict(op="finish", number=2, thread="reviewer", head="abc123", base="def456",
                   version=inbox.discussion_version(pr), result="static_review", report=note)
        for delta in (dict(version="stale"), dict(stage="merge"), dict(thread="other")):
            with self.assertRaises(ValueError):
                flow.run(self.db, dict(req, **delta))
        flow.run(self.db, req)
        self.assertEqual(inbox.kv_get(self.db, "waiting:2"), wait)
        self.assertEqual(inbox.kv_get(self.db, "task:2"), prior)
        self.assertNotIn(2, flow.status(self.db)["assessmentBacklog"])
        self.assertNotEqual(flow.next_action(self.db, pr)[0], "recheck")
        self.db.execute("DELETE FROM kv WHERE key='waiting:2'")
        self.assertNotEqual(flow.next_action(self.db, pr)[0], "recheck")
        self.assertFalse(invites.gate(self.db, pr))
        inbox._upsert_item(self.db, dict(pr, reviewThreads=[dict(isResolved=False)]))
        self.assertIn(2, flow.status(self.db)["assessmentBacklog"])
        self.assertEqual(flow.progress(self.db)[2]["action"], "recheck")

    def test_static_review_keeps_validation_local(self):
        pr = make_item(2, kind="pullRequest")
        pr.update(isDraft=False, commits={"nodes": [{"commit": {"statusCheckRollup": {"state": "SUCCESS"}}}]})
        inbox._upsert_item(self.db, pr)
        flow.run(self.db, dict(op="reserve", number=2))
        flow.run(self.db, dict(op="bind", number=2, thread="reviewer"))
        result = dict(op="finish", number=2, thread="reviewer", head="abc123", base="def456", result="static_pass")
        with self.assertRaises(ValueError):
            flow.run(self.db, dict(result, stage="merge"))
        flow.run(self.db, dict(result, stage="manual"))
        self.assertFalse(invites.gate(self.db, pr))
        inbox.record(self.db, "decide", [dict(progress="unchanged", number=2, state="test", pending_manual=True,
                                              version=inbox.fingerprint(pr, True), reason="device required")])
        self.assertEqual(flow.progress(self.db)[2], dict(action="validate", owner="bot"))
        self.assertFalse(invites.run(self.db, dict(op="reviewers"), pr)["ready"])
        for op in ("invite", "remind", "backup"):
            with self.assertRaisesRegex(ValueError, "validation"):
                invites.run(self.db, dict(op=op, approved=True), pr)
        self.assertFalse(invites.gate(self.db, dict(pr, headRefOid="different")))
        self.assertFalse(invites.gate(self.db, dict(pr, commits={"nodes": []})))

    def test_simplified_decide_core_fields(self):
        for number, kind in ((1, "issue"), (2, "pullRequest")):
            item = make_item(number, kind=kind)
            inbox._upsert_item(self.db, item)
            decision = dict(number=number, state="test", version=inbox.discussion_version(item), reason="reproduced")
            inbox.record(self.db, "decide", [decision])
            self.assertEqual(inbox.summary(self.db, number)["decision"], "test")

    def test_invite_deadlines_and_partial_receipts(self):
        prior = dict(status="done", targets=["a", "b"], receipt="url", at=0)
        def due(hours, **changes):
            return invites.followup_targets(dict(prior, **changes), [{"login": "c"}], {"a", "b"},
                                            set(), set(), hours * 3600)
        self.assertEqual(due(47), ([], []))
        self.assertEqual(due(48), (["a", "b"], []))
        self.assertEqual(due(49, reminder={"receipt": "sent"}), ([], []))
        self.assertEqual(due(72, reminder={"token": "unknown"}), ([], []))
        self.assertEqual(due(72), ([], ["c"]))
        self.assertEqual(due(72, status="pending"), ([], []))
        self.assertEqual(due(72, purpose="acceptance"), ([], []))
        args = (prior, [{"login": "old"}, {"login": "c"}], {"a", "b"}, {"old"}, set(), 300000)
        self.assertEqual(invites.followup_targets(*args), ([], ["c"]))
        self.assertEqual(invites.followup_targets(*args, responders={"old"}), ([], []))
        self.assertEqual(invites.followup_targets(prior, [{"login": "c"}], {"a", "b"},
                                                  {"b"}, set(), 300000), ([], []))

    def test_invitation_receipt_survives_new_revision(self):
        pr = make_item(2, kind="pullRequest")
        pr["headRefOid"] = "new"
        for status in ("failed", "done"):
            receipt = dict(status=status, targets=["one", "two"], head="old")
            inbox.kv_put(self.db, "invitation:2", receipt)
            self.assertEqual(invites.run(self.db, dict(op="invite"), pr), receipt)

    def test_reviewers_only_fill_open_slots(self):
        people = [dict(login=name) for name in ("first", "second", "third")]
        self.assertEqual(invites.selection(people, set(), set(), set())[1], ["first", "second"])
        self.assertEqual(invites.selection(people[:1], set(), set(), set())[1], ["first"])
        self.assertEqual(invites.selection(people, {"first"}, {"first"}, {"second"})[1], ["third"])
        self.assertFalse(invites.selection(people, {"first"}, {"second"}, set())[1])
        self.assertEqual(invites.selection(people, {"first"}, set(), {"first"})[1], ["second"])
        self.assertEqual(invites.selection(people, {"outside"}, set(), set())[1], ["first"])
        self.assertFalse(invites.selection(people, set(), set(), {"first", "second"})[1])

    def test_notice(self):
        self.item["labels"] = [{"name": "pending closure"}]
        self.seed()
        rec = inbox.preview(self.db, [dict(op="comment", purpose="request", value="一天后关闭", version=self.version, number=1)])[0]
        tok = rec["action"]["token"]
        body = f"{inbox.coord.INTRO}一天后关闭\n\n<!-- maintainer-inbox:{tok} -->"
        response = dict(html_url="url", user=dict(login="easydict-bot[bot]", type="Bot"), body=body)
        with patch.object(inbox, "fetch", return_value=iter([self.item])), patch.object(inbox, "api", return_value=response):
            inbox.apply_one(self.db, tok)
        self.item["comments"].append(dict(url="url", author={"login":"easydict-bot","__typename":"Bot"}, body=body))
        self.seed()
        notice = self.invoke("notice", token=tok)
        with self.assertRaises(ValueError):
            self.invoke("expire")
        with patch.object(flow.time, "time", return_value=notice["deadline"]):
            self.assertEqual(self.invoke("expire")[0]["action"]["comment_token"], tok)
            for field, change in [("body", "updated"), ("labels", []), ("comments", self.item["comments"] + [{"body":"new"}])]:
                self.assertEqual(flow.notice_status(dict(self.item, **{field:change}), notice), "reassess")

    def test_closed_wakeup(self):
        self.item["state"] = "CLOSED"
        self.seed()
        args = inbox.argparse.Namespace(queue=True)
        self.assertEqual(inbox._list_rows(self.db, args)[0]["number"], 1)
        inbox.record(self.db, "decide", [dict(progress="unchanged", number=1, version=self.version, state="done", reason="checked")])
        self.assertFalse(inbox._list_rows(self.db, args))

    def test_pr_development_and_review_are_serial_and_keep_separate_bindings(self):
        inbox._upsert_item(self.db, make_item(2, kind="pullRequest"))

        def run(op, **fields):
            return flow.run(self.db, dict(op=op, number=2, **fields))

        run("reserve")
        run("bind", thread="review", worktree="/review/")
        run("finish", thread="review", head="abc123", base="def456", result="needs fix", stage="manual")
        first = run("reserve", role="development")
        self.assertEqual((first["dispatch"], first["taskRole"]), ("lookup", "development"))
        with self.assertRaises(ValueError):
            run("reserve")
        for thread, tree in [("review", "/fix"), ("fix", "/review")]:
            with self.assertRaises(ValueError):
                run("bind", role="development", thread=thread, worktree=tree, branch="feature")
        run("bind", role="development", thread="fix", worktree="/fix", branch="feature")
        status = self.invoke("status")
        self.assertEqual(status["tasks"]["2"]["thread"], "review")
        self.assertEqual(status["prDevelopment"]["2"]["thread"], "fix")
        self.assertEqual(inbox.summary(self.db, 2)["chat"], "fix")
        rows = inbox._list_rows(self.db, inbox.argparse.Namespace(queue=True))
        self.assertEqual(next(r["chat"] for r in rows if r["number"] == 2), "fix")
        with self.assertRaises(ValueError):
            run("finish", role="development", thread="fix", result="pass", stage="merge")
        with self.assertRaises(ValueError):
            run("finish", thread="review", head="abc123", base="def456", result="pass", stage="merge")
        run("finish", role="development", thread="fix", result="candidate ready")
        self.assertNotIn(2, inbox.active_tasks(self.db))
        resumed = run("reserve", role="development")
        self.assertEqual((resumed["dispatch"], resumed["thread"]), ("resume", "fix"))
        run("cancel-reservation", role="development", confirmed_not_started=True)
        review = run("reserve")
        self.assertEqual((review["dispatch"], review["taskRole"], review["thread"]), ("resume", "review", "review"))
        run("bind", thread="review", worktree="/review/")

    @patch.dict(os.environ, EASYDICT_MAINTENANCE_TRIGGER="manual", CODEX_THREAD_ID="here")
    def test_direct_pr_uses_current_workspace_without_redirecting_patrol(self):
        inbox._upsert_item(self.db, make_item(2, kind="pullRequest"))
        repo = tempfile.TemporaryDirectory()
        self.addCleanup(repo.cleanup)
        self.addCleanup(os.chdir, os.getcwd())
        os.chdir(repo.name)
        subprocess.run(["git", "init", "-q", "-b", "feature"], check=True)
        prior = dict(thread="worker", worktree="/worker", branch="old", step="finish")
        inbox.kv_put(self.db, "prDevelopment:2", prior)

        def run(op, **fields):
            return flow.run(self.db, dict(op=op, number=2, role="development", **fields))

        with patch.dict(os.environ, EASYDICT_MAINTENANCE_TRIGGER="auto"):
            with self.assertRaises(ValueError):
                run("reserve", current=True)
        pr = inbox.get_item(self.db, 2)
        inbox._upsert_item(self.db, dict(pr, labels=[dict(name=inbox.UI_LABEL)]))
        inbox.kv_put(self.db, "branch:2", dict(status="pending"))
        with self.assertRaisesRegex(ValueError, "Reconcile"):
            run("reserve", current=True)
        inbox.kv_put(self.db, "branch:2", {})
        run("reserve", current=True)
        with patch.dict(os.environ, CODEX_THREAD_ID="", ANTIGRAVITY_CONVERSATION_ID=""):
            with tempfile.TemporaryDirectory() as other:
                os.chdir(other)
                with self.assertRaises(ValueError):
                    run("cancel-reservation")
                os.chdir(repo.name)
            run("touch")
        run("cancel-reservation", confirmed_not_started=True)
        self.assertEqual(inbox.kv_get(self.db, "prDevelopment:2"), prior)
        state = run("reserve", current=True)
        self.assertEqual((state["dispatch"], state["thread"], state["worktree"]), ("current", "here", os.getcwd()))
        with self.assertRaises(ValueError):
            run("bind", thread="here", worktree="/worker", branch="feature")
        with self.assertRaises(ValueError):
            run("bind", thread="here", worktree=os.getcwd(), branch="other")
        run("bind", thread="here", worktree=os.getcwd(), branch="feature")
        with patch.dict(os.environ, EASYDICT_MAINTENANCE_TRIGGER="auto"):
            self.assertEqual(flow.run(self.db, dict(op="update-branch", number=2))["status"], "busy")
            with self.assertRaises(ValueError):
                run("finish", thread="here", result="done")
            with self.assertRaises(ValueError):
                run("reserve")
            for operation in ("threads", "labels", "decide", "ui-clear"):
                self.assertTrue(inbox.restriction(self.db, inbox.get_item(self.db, 2), operation))
            with self.assertRaisesRegex(ValueError, "Manual PR task"):
                inbox.guard(self.db, inbox.get_item(self.db, 2), dict(op="label", value=inbox.CONFLICT))
            with self.assertRaises(ValueError):
                flow.run(self.db, dict(op="force-release", number=2))
            self.assertEqual(flow.prune_active_tasks(self.db, now=10**10), [2])
        with patch.dict(os.environ, CODEX_THREAD_ID="other"):
            with self.assertRaises(ValueError):
                run("touch")
        pr = inbox.get_item(self.db, 2)
        with self.assertRaisesRegex(ValueError, "head"):
            run("finish", thread="here", result="verified", head="stale")
        run("finish", thread="here", result="verified", head=pr["headRefOid"])
        self.assertTrue(flow.progress(self.db)[2]["manualProgress"]["sameHead"])
        inbox._upsert_item(self.db, dict(pr, headRefOid="next"))
        self.assertFalse(inbox._show_item(self.db, 2)["manualProgress"]["sameHead"])
        self.assertEqual(inbox.kv_get(self.db, "prDevelopment:2"), prior)
        self.assertEqual(run("reserve")["dispatch"], "resume")

    @patch.dict(os.environ, EASYDICT_MAINTENANCE_TRIGGER="webhook")
    def test_parallel_static_reviews_and_single_foreground_slot(self):
        inbox.kv_put(self.db, "patrol", dict(id="test", realtime=True, started=time.time(), numbers=[1, 2, 3, 10, 11]))
        for n in range(2, 12):
            inbox._upsert_item(self.db, make_item(n, kind="pullRequest"))
        with patch.object(flow, "mode", return_value="quiet"):
            self.invoke("ui-pending", reason="verify")
            with self.assertRaisesRegex(ValueError, "unavailable"):
                self.invoke("reserve", lane="ui")
            for n in range(2, 4):
                flow.run(self.db, dict(op="reserve", number=n, lane="static"))
            with self.assertRaisesRegex(ValueError, "capacity"):
                flow.run(self.db, dict(op="reserve", number=10, lane="static"))
            with self.assertRaisesRegex(ValueError, "cannot approve"):
                flow.run(self.db, dict(op="finish", number=2, result="pass", stage="merge"))
        with patch.object(flow, "mode", return_value="normal"):
            self.invoke("reserve", lane="ui")
            self.db.execute("UPDATE items SET decision_state='deferred' WHERE number=1")
            with self.assertRaisesRegex(ValueError, "unavailable"):
                self.invoke("bind", thread="ui", worktree="/ui", branch="fix/ui")
            self.db.execute("UPDATE items SET decision_state=NULL WHERE number=1")
            self.invoke("bind", thread="ui", worktree="/ui", branch="fix/ui")
            self.invoke("ui-pending", reason="different candidate")
            with self.assertRaisesRegex(ValueError, "Candidate changed"):
                self.invoke("ui-done", reason="original candidate")
            pr = inbox.get_item(self.db, 10)
            flow.run(self.db, dict(op="ui-pending", number=10, reason="layout", version=inbox.discussion_version(pr)))
            with self.assertRaisesRegex(ValueError, "capacity"):
                flow.run(self.db, dict(op="reserve", number=10, lane="ui"))
            flow.run(self.db, dict(op="reserve", number=11, role="development"))
            self.assertEqual(flow.status(self.db)["dispatch"]["free"], dict(static=0, ui=0, work=0))
            self.invoke("cancel-reservation")
            flow.run(self.db, dict(op="reserve", number=10, lane="ui"))

    @patch.object(flow, "mode", return_value="normal")
    def test_ui_rotation_uses_wait_time_and_current_static_report(self, _mode):
        pr = make_item(2, kind="pullRequest")
        inbox._upsert_item(self.db, pr)
        inbox.kv_put(self.db, "uiPending:1", dict(since="2020-01-01T00:00:00+08:00"))
        inbox.kv_put(self.db, "uiPending:2", dict(since=inbox.now_iso()))
        inbox.kv_put(self.db, "reviewNote:2", dict(readyForUI=True, reviewed=inbox.review_input(pr)))
        self.assertEqual(self.invoke("status")["dispatch"]["nextUI"], 2)
        inbox.kv_put(self.db, "uiStreak", 3)
        self.assertEqual(self.invoke("status")["dispatch"]["nextUI"], 1)
        inbox.kv_put(self.db, "uiStreak", 0)
        inbox._upsert_item(self.db, dict(pr, headRefOid="new"))
        self.assertEqual(self.invoke("status")["dispatch"]["nextUI"], 1)

    def test_heavy_task_binding_and_capacity(self):
        inbox.kv_put(self.db, "patrol", dict(id="test", realtime=True, started=time.time(), numbers=[1, 2, 3, 4, 5]))
        os.environ["EASYDICT_MAINTENANCE_TRIGGER"] = "webhook"
        self.addCleanup(os.environ.pop, "EASYDICT_MAINTENANCE_TRIGGER", None)
        self.invoke("reserve")
        with self.assertRaises(ValueError):
            self.invoke("bind", thread="abc", worktree="/issue", branch="dev")
        with self.assertRaises(ValueError):
            self.invoke("bind", thread="abc", branch="fix/one")
        self.invoke("bind", thread="abc", worktree="/issue", branch="fix/one")
        self.assertEqual(inbox.summary(self.db, 1)["chat"], "abc")
        with self.assertRaises(ValueError):
            self.invoke("bind", thread="def")
        with self.assertRaises(ValueError):
            self.invoke("reserve")
        self.invoke("finish", result="done")
        self.invoke("reserve")
        for n in (2, 3, 4):
            inbox._upsert_item(self.db, make_item(n))
        with self.assertRaisesRegex(ValueError, "capacity"):
            flow.run(self.db, dict(op="reserve", number=2))
        with self.assertRaises(ValueError):
            flow.run(self.db, dict(op="reserve", number=4))
        os.environ["EASYDICT_MAINTENANCE_TRIGGER"] = "manual"
        flow.run(self.db, dict(op="reserve", number=4))
        with self.assertRaisesRegex(ValueError, "already active"):
            flow.run(self.db, dict(op="reserve", number=4))
        os.environ["EASYDICT_MAINTENANCE_TRIGGER"] = "webhook"
        self.invoke("finish", result="done")
        inbox._upsert_item(self.db, make_item(5))
        flow.run(self.db, dict(op="reserve", number=5))
        flow.run(self.db, dict(op="cancel-reservation", number=5))
        os.environ["EASYDICT_MAINTENANCE_TRIGGER"] = "manual"
        flow.run(self.db, dict(op="cancel-reservation", number=4))
        os.environ["EASYDICT_MAINTENANCE_TRIGGER"] = "webhook"
        flow.run(self.db, dict(op="reserve", number=2))
        self.assertEqual(flow.status(self.db)["active"], [2])
        flow.run(self.db, dict(op="bind", number=2, thread="abc", worktree="/second", branch="fix/second"))
        with self.assertRaises(ValueError):
            self.invoke("reserve")
        with self.assertRaisesRegex(ValueError, "capacity"):
            flow.run(self.db, dict(op="reserve", number=4))

    def test_patrol_overlap_and_incomplete_scan(self):
        first = self.invoke("begin", fullAfter=100)
        self.assertTrue(first["full"])
        self.assertEqual(self.invoke("begin", fullAfter=100)["busy"], first)
        with self.assertRaises(ValueError):
            self.invoke("end", id="stale")
        self.invoke("end", id=first["id"], completed=True)
        self.assertTrue(self.invoke("begin", fullAfter=100)["full"])

    def test_unstarted_reservation_recovery(self):
        self.invoke("reserve")
        self.invoke("cancel-reservation")
        self.assertEqual(self.invoke("status")["active"], [])
        self.invoke("reserve")
        self.invoke("bind", thread="a", worktree="/one", branch="codex/one")
        with self.assertRaises(ValueError):
            self.invoke("bind", thread="a", branch="codex/two")
        # P1: cancel-reservation is also permitted from bind state without confirmed_not_started.
        self.invoke("cancel-reservation")
        self.assertEqual(self.invoke("status")["active"], [])

    def test_delivery_review_repair_and_recovery(self):
        inbox.kv_put(self.db, "ownerGoal:1", dict(goal="deliver-pr"))
        pr = make_item(2, kind="pullRequest")
        inbox._upsert_item(self.db, pr)
        def review(op, **fields):
            return flow.run(self.db, dict(op=op, number=2, **fields))
        self.invoke("reserve")
        self.invoke("bind", thread="developer", worktree="/developer", branch="HEAD")
        delivery = dict(pr=2, thread="developer", head="abc123", base="def456", branch="fix/test")
        info = dict(state="open", user=dict(login="tisfeng"), base=dict(sha="def456", ref="dev"),
                    head=dict(repo=dict(full_name="other/fork"), ref="fix/test", sha="abc123"))
        with patch.object(inbox, "api", return_value=info):
            with self.assertRaises(ValueError):
                self.invoke("handoff", **delivery)
            self.assertEqual(self.invoke("status")["active"], [1])
            self.assertIn(1, self.invoke("status")["ownerPriority"])
            info["head"]["repo"]["full_name"] = inbox.REPO
            self.invoke("handoff", **delivery)
            self.assertNotIn(1, self.invoke("status")["ownerPriority"])
            with self.assertRaises(ValueError):
                self.invoke("handoff", **delivery)
            self.assertEqual(self.invoke("status")["followups"]["2"]["stage"], "review")
            review("reserve")
            with self.assertRaises(ValueError):
                review("bind", thread="developer")
            review("bind", thread="reviewer")
            with self.assertRaises(ValueError):
                self.invoke("reserve")
            result = dict(thread="reviewer", head="abc123", base="def456")
            review("finish", **result, result="changes", stage="fix")
            self.invoke("reserve")
            with self.assertRaises(ValueError):
                self.invoke("handoff", **dict(delivery, branch="codex/wrong"))
            self.invoke("handoff", **delivery)
            review("reserve")
            stale = review("finish", **dict(result, base="stale"), result="pass", stage="merge")
            self.assertTrue(stale["revisionChanged"])
            self.assertEqual(stale["stage"], "review")
            review("reserve")
            review("finish", **result, result="pass", stage="ci")
            version = inbox.fingerprint(pr, True)
            with self.assertRaises(ValueError):
                review("follow", stage="merge", version=version)
            review("follow", stage="review", version=version)
            review("reserve")
            review("finish", **result, result="pass", stage="manual")
            self.assertFalse(self.invoke("status")["followups"])
            inbox.kv_put(self.db, "patrol", dict(id="test", realtime=True, started=time.time(), numbers=[1]))
            with patch.dict(os.environ, EASYDICT_MAINTENANCE_TRIGGER="webhook"):
                with self.assertRaisesRegex(ValueError, "No repair"):
                    self.invoke("reserve")
            self.assertEqual(self.invoke("reserve")["thread"], "developer")

    def test_mail(self):
        rows = [dict(id=k, from_="github-actions[bot] <notifications@github.com>",
                     subject="[tisfeng/Easydict] test (Issue #1)") for k in ("x", "y")]
        inbox.mail_events(self.db, rows)
        with self.assertRaises(ValueError):
            self.invoke("mail", ids=["x"], status="read")
        self.invoke("mail", ids=["x"], status="processed", reason="verified translation")
        inbox.mail_events(self.db, rows)
        self.assertEqual(self.invoke("status")["mail"]["processed"][1], ["x"])
        self.invoke("mail", ids=["x"], status="read")
        self.assertEqual(self.invoke("status")["mail"], {"new": {1:["y"]}})

    def test_completed_running_notice_does_not_clear_review_gate_for_new_head(self):
        item = make_item(1, kind="pullRequest")
        url = item["url"] + "#issuecomment-3"
        note = dict(url=url, author=dict(login=flow.coord.CODEX, __typename="Bot"), updatedAt="2026-12-02T00:00:00Z")
        item["comments"] = [note]
        msg = dict(from_='"chatgpt-codex-connector[bot]" notifications@github.com', links=[url],
                   email_ts="2026-12-01T00:00:00Z", subject="Re: [tisfeng/Easydict] feat (PR #1)",
                   snippet="chatgpt-codex-connector[bot] left a comment (tisfeng/Easydict#1) Codex Review Summary: 🔄 Running")
        for status in ("running", "completed"):
            record = json.dumps(dict(code_review=dict(commit_sha="old", status=status)))
            note["body"] = f"<!-- codex-review-state:v1 {record} -->"
            self.assertEqual(flow.coord.codex_summary(item), "missing")
            self.assertEqual(bool(flow.mail_evidence.Notifications(item).check(msg)), status == "completed")

    def test_ci_failure_requires_a_later_success_from_the_same_workflow_and_fork(self):
        run = dict(name="Build", workflow_id=7, head_sha="a" * 40, head_branch="fix", head_repository=dict(id=2),
                   event="pull_request", pull_requests=[dict(number=1)], id=11,
                   conclusion="failure", created_at="2026-12-20T10:00:00Z")
        pr = dict(head=dict(ref="fix", repo=dict(id=2), sha="a" * 40))
        msg = dict(from_="tisfeng notifications@github.com", success=52305703765,
                   subject="[tisfeng/Easydict] PR run failed: Build - fix (aaaaaaa)",
                   links=["https://github.com/tisfeng/Easydict/actions/runs/11"])
        success = dict(run, id=msg["success"], conclusion="success", created_at="2026-12-20T10:10:00Z")
        for change in ({}, dict(workflow_id=8), dict(head_repository=dict(id=3)), dict(event="push"),
                       dict(pull_requests=[dict(number=2)]), dict(conclusion="skipped"), dict(created_at=run["created_at"])):
            with patch.object(inbox, "api", side_effect=[run, pr, success | change]):
                self.assertEqual(bool(flow.mail_evidence.ci_recovery(1, msg)), not change)
        # Fork runs can omit the PR association. Same-name concurrent PRs are ambiguous.
        candidate = dict(number=1, createdAt=run["created_at"], closedAt=None, headRepository=dict(databaseId=2))
        page = dict(pageInfo=dict(hasNextPage=False), nodes=[candidate])
        with patch.object(inbox, "query", return_value=dict(pullRequests=page)):
            missing = dict(run, pull_requests=[])
            self.assertTrue(flow.mail_evidence.same_pull_request(1, missing, success))
            page["nodes"].append(dict(candidate, number=2))
            self.assertFalse(flow.mail_evidence.same_pull_request(1, missing, success))

    def test_new_head_does_not_clear_unresolved_or_incomplete_push(self):
        old, head = "a" * 40, "b" * 40
        item = make_item(1, kind="pullRequest")
        item["headRefOid"] = head
        msg = dict(from_="Alice notifications@github.com", subject="Re: [tisfeng/Easydict] feat (PR #1)",
                   links=["https://github.com/tisfeng/Easydict/commit/" + old], snippet="@alice pushed 1 commit. fix")
        verifier = flow.mail_evidence.Notifications(item)
        pr = dict(headRefOid=head, commits=dict(nodes=[dict(commit=dict(oid=sha)) for sha in (old, head)]))
        with patch.object(inbox, "query", return_value=dict(pullRequest=pr)):
            self.assertTrue(verifier.check(msg))
            self.assertFalse(verifier.check(dict(msg, snippet="@alice pushed 2 commits. fix")))
            self.assertFalse(verifier.check(dict(msg, links=[msg["links"][0].replace(old, head)])))
            item["reviewThreads"] = [dict(isResolved=False, comments=[dict(originalCommit=dict(oid=old))])]
            self.assertFalse(verifier.check(msg))

    def test_only_fully_resolved_review_mail_is_staged_and_manual_decisions_survive(self):
        self.item = make_item(1, kind="pullRequest")
        url = self.item["url"] + "#discussion_r"
        bot = dict(login="chatgpt-codex-connector", __typename="Bot")
        self.item["reviewThreads"] = [dict(id=str(i), isResolved=i == 1, comments=[dict(url=url + str(i), author=bot)])
                                      for i in (1, 2)]
        self.seed()
        msg = dict(id="resolved", from_='"chatgpt-codex-connector[bot]" notifications@github.com',
                   subject="Re: [tisfeng/Easydict] Test (PR #1)", is_read=False, links=[url + "1"],
                   snippet="@chatgpt-codex-connector[bot] commented on this pull request.")
        inbox.kv_put(self.db, "gmail:manual", dict(status="manual", number=1))
        batch = [msg, dict(msg, id="mixed", links=[url + "1", url + "2"]), dict(msg, id="manual"),
                 dict(msg, id="unknown", links=[url + "3"]), dict(msg, id="read", is_read=True)]
        with patch.object(inbox, "fetch", return_value=iter([self.item])):
            result = self.invoke("mail-check", account="Primary", complete=True, messages=batch)
        self.assertEqual(result["processed"], ["resolved"])
        self.assertEqual(self.invoke("status")["mail"], {"manual": {1: ["manual"]}, "processed": {1: ["resolved"]}})
        self.item.update(state="MERGED", labels=[dict(name="manual review")])
        self.seed()
        self.assertEqual(self.invoke("status")["mailRecheck"], {1: ["manual"]})
        self.assertNotIn("processed", self.invoke("status")["mail"])

    def test_preview_matches_late_translation_without_staging_or_reopening_read_mail(self):
        url = self.item["url"] + "#issuecomment-"
        source = dict(url=url + "10", author=dict(login="tisfeng"))
        note = dict(url=url + "11", author=dict(login="github-actions", __typename="Bot"),
                    body="<!-- issues-translate-action:issue-comment:10:" + "a" * 64 + " -->")
        self.item.update(state="CLOSED", closedAt="2026-12-01T00:00:00Z", comments=[source, note])
        msg = dict(id="late", from_='"github-actions[bot]" notifications@github.com',
                   subject="Re: [tisfeng/Easydict] title (Issue #1)", links=[note["url"]],
                   labels=["UNREAD"], is_read=False, email_ts="2026-12-01T00:01:00Z",
                   message_id="<tisfeng/Easydict/issues/1/11@github.com>")
        inbox.kv_put(self.db, "gmail:again", dict(number=1, status="read"))
        batch = [msg, dict(msg, id="again"), dict(msg, id="mixed", links=[url+"12", note["url"]]),
                 dict(msg, id="wrong", message_id="<tisfeng/Easydict/issues/1/12@github.com>")]
        self.db.execute("PRAGMA query_only=ON")
        self.assertEqual([r["status"] for r in mail_preview.preview(self.db, batch, {1: self.item})],
                         ["candidate", "keep", "keep", "keep"])
        source["author"]["login"] = "alice"
        self.assertEqual(next(mail_preview.preview(self.db, [msg], {1: self.item}))["status"], "keep")

    def test_new_activity_rechecks_only_pending_decisions_and_never_explicit_keeps(self):
        for mid in ("pending", "protected"):
            inbox.kv_put(self.db, "gmail:" + mid, dict(number=1, status="manual", at="2026-12-01T00:00:00Z"))
            inbox.kv_put(self.db, "mailSeen" + inbox.digest(mid), True)
        self.invoke("mail", ids=["protected"], status="keep", reason="explicit request")
        self.assertEqual(self.invoke("status")["mailRecheck"], {1: ["pending"]})
        with self.assertRaises(ValueError):
            self.invoke("mail", ids=["protected"], status="processed", reason="closed")
        self.invoke("mail", ids=["pending"], status="processed", reason="answered")
        self.invoke("mail", ids=["pending"], status="keep", reason="explicit request before retry")
        self.assertEqual(self.invoke("status")["mail"], {})

    def test_closed_unmerged_pr_separates_submission_from_new_feedback(self):
        pr = make_item(1, kind="pullRequest", state="CLOSED")
        pr.update(mergedAt=None)
        version = inbox.discussion_version(pr)
        pr.update(closedAt="2026-12-02T00:00:00Z")
        self.assertEqual(inbox.discussion_version(pr), version)
        original = dict(id="post", from_="Alice notifications@github.com", is_read=False,
                        subject="[tisfeng/Easydict] test (PR #1)", labels=["UNREAD"], links=[pr["url"]],
                        message_id="<tisfeng/Easydict/pull/1@github.com>", email_ts="2026-12-01T00:00:00Z")
        reply = dict(original, id="reply", subject="Re: " + original["subject"],
                     email_ts="2026-12-03T00:00:00Z", message_id="<tisfeng/Easydict/pull/1/c2@github.com>")
        rows = list(mail_preview.preview(self.db, [original, reply], {1: pr}))
        self.assertEqual([r["status"] for r in rows], ["candidate", "keep"])
        self.assertEqual(rows[1]["reason"], "结帖后收到的消息")

    def test_handled_mail_is_scoped_to_reviewed_activity_and_survives_failed_marking(self):
        inbox.kv_put(self.db, "mailThrough", 1234)
        review = self.invoke("mail-review")
        self.assertIn('subject:"Issue #1"', review["query"])
        self.assertNotIn("after:", review["query"])
        old = dict(id="old", from_='"github-actions[bot]" notifications@github.com',
                   subject="Re: [tisfeng/Easydict] menu (Issue #1)", email_ts="2025-05-10T00:00:00Z", is_read=False)
        rows = [old, dict(old, id="manual"), dict(old, id="unreviewed"),
                dict(old, id="other", subject="[tisfeng/Easydict] menu (Issue #11)"),
                dict(old, id="spoof", from_="notifications@github.com <wrong@example.org>"),
                dict(old, id="late", email_ts="2026-12-04T00:00:01Z")]
        inbox.mail_events(self.db, [rows[1]])
        self.invoke("mail", ids=["manual"], status="manual", reason="decision")
        request = dict(account="Primary", messages=rows, token=review["token"], complete=True,
                       handled={m["id"]: "verified reply" for m in rows if m["id"] != "unreviewed"})
        for override in (dict(account="other"), dict(complete=False), dict(token="stale")):
            with self.assertRaises(ValueError):
                self.invoke("mail-backfill", **(request | override))
        self.assertEqual(self.invoke("mail-backfill", **request)["processed"], ["old"])
        inbox.kv_put(self.db, "direction:1", {"action": "human-hold"})
        with self.assertRaises(ValueError):
            self.invoke("mail-backfill", **request)
        paused = self.invoke("status")
        self.assertFalse(paused["mailReviews"])
        self.assertNotIn("processed", paused["mail"])
        inbox.kv_put(self.db, "direction:1", {})
        self.assertEqual(inbox.kv_get(self.db, "mailThrough"), 1234)
        self.assertEqual(self.invoke("status")["mail"], {"manual": {1: ["manual"]}, "processed": {1: ["old"]}})
        self.assertNotIn("subject", inbox.kv_get(self.db, "gmail:old"))
        with patch.object(flow.time, "time", return_value=review["nextCheck"]):
            self.assertFalse(self.invoke("mail-backfill", **request)["processed"])
        self.assertFalse(self.invoke("status")["mailReviews"])
        self.assertEqual(self.invoke("status")["mail"]["processed"], {1: ["old"]})
        self.invoke("mail", ids=["old"], status="read")
        self.assertEqual(self.invoke("status")["mail"], {"manual": {1: ["manual"]}})

    def test_empty_window_recovers_old_deliveries(self):
        rows = [dict(id=k, from_="github-actions[bot] <notifications@github.com>",
                     subject="[tisfeng/Easydict] test (Issue #1)") for k in "abcd"]
        inbox.mail_events(self.db, rows)
        self.invoke("mail", ids=["a", "b"], status="processed", reason="verified")
        self.invoke("mail", ids=["a"], status="read")
        self.invoke("mail", ids=["c"], status="manual", reason="decision")
        args = inbox.argparse.Namespace(command="mail-sync", through=1)
        with patch("sys.stdin", io.StringIO("[]")):
            result = inbox.run(self.db, args)
        self.assertEqual(result["outstanding"], {"new": {1: ["d"]}, "processed": {1: ["b"]}})
        self.assertEqual(self.invoke("status")["mail"]["manual"], {1: ["c"]})

    @patch.object(inbox, "_resolve_label_name", side_effect=lambda name: name)
    def test_one_classification_approval_preserves_other_labels_and_checks_no_bot(self, resolve):
        self.item["labels"] = [dict(name=name) for name in ("bug", "custom", "need more info", "P1")]
        self.seed()
        rec, = self.invoke("labels", state="needs triage", priority="P2")
        action = rec["action"]
        self.assertEqual(action["add"], ["needs triage", "P2"])
        self.assertEqual(action["remove"], ["need more info", "P1"])
        final_item = dict(self.item, labels=[dict(name=n) for n in action["final"]])
        with patch.object(inbox, "fetch", side_effect=[iter([self.item]), iter([final_item])]), patch.object(inbox, "api") as api:
            result = inbox.apply_one(self.db, action["token"])
            self.assertEqual(result["status"], "done")
            self.assertEqual(api.call_count, 3)
            self.assertEqual(api.call_args_list[0].args[1], {"labels": action["add"]})
            self.assertEqual(action["final"], ["P2", "bug", "custom", "needs triage"])
        self.version = inbox.discussion_version(final_item)
        rec, = self.invoke("labels", priority="P0")
        changed = dict(final_item, labels=final_item["labels"] + [dict(name="P0"), dict(name="no bot")])
        with patch.object(inbox, "fetch", side_effect=[iter([final_item]), iter([changed])]), patch.object(inbox, "api"):
            with self.assertRaisesRegex(ValueError, "no bot"):
                inbox.apply_one(self.db, rec["action"]["token"])

    @patch.object(inbox, "_resolve_label_name", side_effect=lambda name: name)
    def test_partial_label_write_requires_reconciliation(self, resolve):
        from argparse import Namespace
        for status in (403, 404):
            item = dict(make_item(status), labels=[dict(name="P1")])
            inbox._upsert_item(self.db, item)
            req = dict(op="labels", number=status, priority="P2", version=inbox.discussion_version(item))
            rec, = flow.run(self.db, req)
            token = rec["action"]["token"]
            partial = dict(item, labels=item["labels"] + [dict(name="P2")])
            err = inbox.ApiError("rejected", status=status)
            reads = [iter([item]), iter([partial])]
            with patch.object(inbox, "fetch", side_effect=reads), patch.object(inbox, "api", side_effect=[{}, err]):
                with self.assertRaises(inbox.ApiError):
                    inbox.apply_one(self.db, token)
                result = inbox.run(self.db, Namespace(command="reconcile", confirmed_unsent=token))
                self.assertEqual(result["resolution"], "replan")
            req.update(version=inbox.discussion_version(partial))
            remaining, = flow.run(self.db, req)
            self.assertEqual(remaining["action"]["add"], [])
            self.assertEqual(remaining["action"]["remove"], ["P1"])

    def test_transition_and_cutoff(self):
        self.item["labels"] = [{"name": k} for k in ("bug","need more info","P1","custom")]
        self.seed()
        self.assertFalse(inbox.summary(self.db, 1)["require_app_version"])
        self.item["createdAt"] = "2026-12-08T10:08:02Z"
        self.seed()
        self.assertTrue(inbox.summary(self.db, 1)["require_app_version"])
        with self.assertRaises(ValueError):
            self.invoke("labels", state="needs review")

    @patch.object(inbox, "_resolve_label_name", side_effect=lambda name: name)
    def test_status_labels_without_mandatory_explanation(self, _resolve):
        status = "fixed in next release"
        self.assertEqual(self.invoke("labels", state=status)[0]["action"]["add"], [status])
        self.assertEqual(self.invoke("labels", priority="P2")[0]["action"]["add"], ["P2"])
        self.item["labels"] = [dict(name=status)]
        self.seed()
        self.assertEqual(self.invoke("labels", state=status), [])
        with self.assertRaisesRegex(ValueError, "Invalid workflow label"):
            self.invoke("labels", state=None)

    def test_guidance_scope(self):
        history = "docs/histories/2026-11/2026-11-23-xcode-build-guidance.md"
        def check(paths, **evidence):
            item = dict(number=1, files=[dict(path=p) for p in paths])
            with patch.object(inbox, "api", return_value=[dict(filename=p, status=s) for p,s in paths.items()]):
                return flow.safe_files(item, evidence)
        paths = {"CONTRIBUTING.md":"modified", "docs/user-docs/zh/GUIDE.md":"modified", history:"added"}
        ev = dict(risk="docs", docs_scope="guidance")
        self.assertTrue(check(paths, **ev))
        self.assertFalse(check(paths, risk="docs"))
        self.assertFalse(check(paths, risk="cleanup", docs_scope="guidance"))
        self.assertFalse(check({history:"added"}, **ev))
        for path, change in ((history,"modified"), ("CONTRIBUTING.md","renamed"),
                             ("docs/agents/rules.md","added"), ("Easydict/App.swift","modified")):
            self.assertFalse(check({**paths, path:change}, **ev))

    def test_ci_only_change(self):
        self.item = dict(make_item(1, kind="pullRequest"), commits={"nodes":[]})
        self.seed()
        row = dict(number=1, updatedAt=self.item["updatedAt"], headRefOid="abc123",
                   comments={"totalCount":0}, reviews={"totalCount":0}, reviewThreads={"totalCount":0},
                   commits={"nodes":[{"commit":{"statusCheckRollup":{"state":"SUCCESS"}}}]})
        page = {"nodes":[row], "pageInfo":{"hasNextPage":False}}
        with patch.object(inbox, "query", return_value={"pullRequests":page}):
            self.assertEqual(inbox._collect_changed_open_numbers(self.db, "pullRequest")[1], [1])

    def test_scan_and_gate(self):
        self.item = dict(make_item(1, kind="pullRequest"), files=[{"path":"README.md"}], isDraft=False)
        self.item["comments"] = [
            dict(author=dict(login="tisfeng"), url="reply", body="复审通过，准备合并。"),
            dict(author=dict(login="alice"), url="other", body="谢谢"),
            dict(author=dict(login="tisfeng"), url="empty", body=" <!-- maintainer-inbox:token --> "),
        ]
        self.seed()
        with patch.object(inbox, "api", side_effect=[[],[],[{"pull_request_url":"url/1"}]]), patch.object(inbox, "_collect_changed_open_numbers", return_value=([],[])), patch.object(inbox, "sync_numbers", return_value={}) as sync:
            flow.scan(self.db)
            sync.assert_called_once_with(self.db, [1], all_holds=True)
        with self.assertRaises(ValueError):
            self.invoke("gate")
        self.invoke("reserve")
        self.invoke("bind", thread="review")
        self.invoke("finish", thread="review", result="pass", stage="merge", head="abc123", base="def456")
        evidence = dict(number=1, version=self.version, head="abc123", base="def456",
                        scenarios=[dict(status="pass", input="docs", expected="ok", actual="ok")],
                        independent_review="review", risk="docs", reason="checked", credits=[],
                        scores=dict.fromkeys(flow.pr_review.WEIGHTS, 4), alternative="retain old text",
                        blockers=[], **dict.fromkeys(flow.pr_review.WEIGHTS, "verified docs"))
        with self.assertRaisesRegex(ValueError, "independent review"):
            inbox.record(self.db, "evidence", [dict(evidence, independent_review="other")])
            self.invoke("gate")
        inbox.record(self.db, "evidence", [evidence])
        good = self.db.execute("SELECT evidence_json FROM items WHERE number=1").fetchone()[0]
        incomplete = dict(json.loads(good), scenarios=[dict(status="pass")])
        self.db.execute("UPDATE items SET evidence_json=?", (json.dumps(incomplete),))
        with self.assertRaises(ValueError):
            self.invoke("gate")
        self.db.execute("UPDATE items SET evidence_json=?", (good,))
        checks = [dict(name=n,state="SUCCESS") for n in ("Build (macOS)","GitGuardian Security Checks")]
        info = dict(login="tisfeng", mergeable_state="clean", head=dict(sha="abc123"), base=dict(sha="def456"), commits=1,
                    commit=dict(sha="def456"))
        with patch.object(inbox, "api", return_value=info), patch.object(flow.subprocess, "check_output",return_value=json.dumps(checks)), patch.object(inbox,"fetch",side_effect=lambda *args: iter([self.item])):
            self.db.execute("UPDATE items SET decision_state='deferred',decision_until='2099-01-01'")
            with self.assertRaisesRegex(ValueError, "Unresolved"):
                self.invoke("gate")
            self.db.execute("UPDATE items SET decision_until='2000-01-01'")
            for key, value in [("waiting:1", dict(progress="pending")), ("branch:1", dict(status="pending"))]:
                inbox.kv_put(self.db, key, value)
                flow.follow(self.db, 1, "merge")
                with self.assertRaisesRegex(ValueError, "Unresolved"):
                    self.invoke("gate")
                inbox.kv_put(self.db, key, {})
            with patch("merge_issues.before", side_effect=ValueError("Closure blocked")):
                with self.assertRaisesRegex(ValueError, "Closure blocked"):
                    self.invoke("gate")
            with patch("merge_issues.before", return_value={"head": "abc123"}) as check:
                self.assertEqual(self.invoke("gate")["head"], "abc123")
                check.assert_called_once_with(self.db, 1, "def456", "abc123", credits=[], message=None, integration=None)
            with patch.object(inbox, "fetch", return_value=iter([dict(self.item, headRefOid="new-head")])):
                with self.assertRaisesRegex(ValueError, "activity changed"):
                    self.invoke("gate")
            info["commit"]["sha"] = "new-dev"
            with self.assertRaisesRegex(ValueError, "activity changed"):
                self.invoke("gate")
            self.item["isDraft"] = True
            self.seed()
            with self.assertRaises(ValueError):
                self.invoke("gate")
        self.assertFalse(flow.safe_path(".github/workflows/ci.yml"))


class MaintenancePolicy(unittest.TestCase):
    def setUp(self):
        self.db = sqlite3.connect(":memory:")
        self.addCleanup(self.db.close)
        inbox.init_db(self.db)
        self.item = make_item(99)
        inbox._upsert_item(self.db, self.item)
        self.entry = dict(number=99, version=inbox.fingerprint(self.item, True))

    def test_manual_hold_and_label_block_writes(self):
        for op in ("label", "unlabel"):
            with self.assertRaisesRegex(ValueError, "Manual-only"):
                inbox.preview(self.db, [dict(self.entry, op=op, value="No Bot")])
        for labels, held in (([], True), ([dict(name="no bot")], False)):
            inbox.kv_put(self.db, "manualHold:99", held)
            item = dict(self.item, labels=labels)
            inbox._upsert_item(self.db, item)
            self.assertNotIn(99, flow.issue_progress(self.db))
            with self.assertRaisesRegex(ValueError, "Manual-only"):
                inbox.preview(self.db, [dict(self.entry, version=inbox.fingerprint(item, True), op="comment", purpose="request", value="test")])

    def test_pr_intake_preserves_existing_classification_and_detects_drift(self):
        pr = make_item(98, kind="pullRequest")
        url = pr["url"] + "#issuecomment-10"
        pr["comments"] = [dict(author=dict(login="tisfeng"), body="修订待复核", url=url, id="10", updatedAt=pr["updatedAt"])]
        pr["labels"] = [dict(name="P1"), dict(name="awaiting UI verification")]
        inbox._upsert_item(self.db, pr)
        entry = dict(number=98, version=inbox.discussion_version(pr), op="intake",
                     state="needs review", priority="P1", reason="作者已修订，待复核")
        with self.assertRaises(ValueError):
            inbox.preview(self.db, [dict(entry, priority="P2")])
        with patch.object(inbox, "query", return_value=dict(pullRequest=dict(pr, mergeable="MERGEABLE"))):
            action = inbox.preview(self.db, [entry])[0]["action"]
        self.assertEqual(action["labels"], ["needs review"])
        for status in ("UNKNOWN", "CONFLICTING"):
            with patch.object(inbox, "query", return_value=dict(pullRequest=dict(pr, mergeable=status))):
                with self.assertRaisesRegex(ValueError, "conflict-free"):
                    inbox.preview(self.db, [entry])
                with self.assertRaisesRegex(ValueError, "conflict-free"):
                    inbox.verify_review_transition(pr, dict(op="label", value="needs review"))
        with patch.object(inbox, "fetch", return_value=iter([pr])), patch.object(
                inbox, "query", return_value=dict(pullRequest=dict(pr, mergeable="CONFLICTING"))):
            with self.assertRaisesRegex(ValueError, "conflict-free"):
                inbox.apply_one(self.db, action["token"])
        self.assertIn(98, flow.audit(self.db)["classification"]["missingStatus"])
        pr["labels"].append(dict(name="needs review"))
        self.assertTrue(inbox.observed(pr, action)["matched"])
        pr["labels"].append(dict(name="needs author"))
        self.assertFalse(inbox.observed(pr, action)["matched"])
        inbox._upsert_item(self.db, pr)
        self.assertIn(98, flow.audit(self.db)["classification"]["conflictingStatus"])
        with self.assertRaises(ValueError):
            inbox.intake_labels(pr, "P1", "needs review")

    def test_pending_ui_is_past_pr_triage(self):
        pr = make_item(97, kind="pullRequest")
        pr["labels"] = [dict(name="needs triage"), dict(name="P2")]
        inbox._upsert_item(self.db, pr)
        self.assertNotIn(97, flow.audit(self.db)["classification"]["statusMismatch"])
        flow.run(self.db, dict(op="ui-pending", number=97, version=inbox.discussion_version(pr), reason="settings toggle"))
        self.assertIn(97, flow.audit(self.db)["classification"]["statusMismatch"])
        with self.assertRaisesRegex(ValueError, "assessed"):
            inbox.record(self.db, "decide", [dict(number=97, version=inbox.discussion_version(pr),
                         state="test", reason="settings", expectedState="needs triage")])
        with self.assertRaisesRegex(ValueError, "triage"):
            inbox.guard(self.db, pr, dict(op="label", value="needs triage"))

    def test_audit_tracks_disagreed_state_without_stealing_patrol(self):
        pr = make_item(97, kind="pullRequest")
        pr["labels"] = [dict(name="needs author"), dict(name="P1")]
        inbox._upsert_item(self.db, pr)
        inbox.record(self.db, "decide", [dict(number=97, version=inbox.discussion_version(pr),
                                               state="test", reason="修订待复核", expectedState="needs review")])
        patrol = flow.run(self.db, dict(op="begin", fullAfter=60))
        result = flow.run(self.db, dict(op="end", id=patrol["id"], completed=True))
        self.assertFalse(result["classificationComplete"])
        self.assertEqual(result["classification"]["statusMismatch"], [97])
        self.assertIsNone(inbox.kv_get(self.db, "patrol"))

    def test_conflict_marker_requires_current_head_and_known_mergeability(self):
        pr = make_item(97, kind="pullRequest")
        branch = dict(pr, mergeable="CONFLICTING")
        self.assertEqual(inbox.conflict_change(pr, branch), "label")
        pr["labels"] = [dict(name="has conflicts")]
        self.assertIsNone(inbox.conflict_change(pr, dict(branch, mergeable="UNKNOWN")))
        inbox._upsert_item(self.db, pr, fetched=True)
        cleared = dict(pr, labels=[dict(name="needs review")])
        inbox._upsert_item(self.db, cleared, fetched=True)
        self.assertEqual(flow.audit(self.db)["classification"]["conflictFollowup"], [97])
        branch["mergeable"] = "MERGEABLE"
        self.assertIsNone(inbox.conflict_change(pr, dict(branch, headRefOid="old")))
        self.assertEqual(inbox.conflict_change(pr, branch), "unlabel")

    def test_inventory_preserves_status_and_allows_simple_decision(self):
        item = dict(self.item, labels=[dict(name="needs decision")])
        self.assertEqual(inbox.intake_labels(item, "P1"), ["P1"])
        decision = dict(self.entry, reason="默认行为", expectedState="needs decision")
        inbox.record(self.db, "decide", [decision])
        self.assertTrue(inbox.decision_current(self.db, 99))
        start = dict(self.item, labels=[dict(name="needs triage")])
        inbox._upsert_item(self.db, start)
        decision.update(version=inbox.discussion_version(start))
        inbox.record(self.db, "decide", [decision])
        with patch.object(inbox, "_resolve_label_name", side_effect=lambda name: name), \
             patch.object(inbox, "fetch", side_effect=[iter([start]), iter([item])]), patch.object(inbox, "api"):
            rec, = inbox.preview(self.db, [dict(decision, op="labels", state="needs decision")])
            self.assertEqual(inbox.apply_one(self.db, rec["action"]["token"])["status"], "done")

    @patch.object(inbox, "api", return_value=dict(type="User", id=123, login="alice"))
    def test_contribution_source_and_squash_trailer(self, api):
        source = dict(self.item, comments=[dict(author=dict(login="alice", __typename="User"),
                                               url="consent", body="Yes, please credit me.")])
        inbox._upsert_item(self.db, source)
        author = "Alice <123+alice@users.noreply.github.com>"
        credit = dict(source=99, reason="minimal reproduction", consent="consent", author=author)
        request = dict(op="check-credits", number=99, members={"99": inbox.fingerprint(source, True)},
                       credits=[credit], message="Fix menu\n\nCo-authored-by: " + author)
        flow.check_credits(self.db, request, request["message"])
        inbox.kv_put(self.db, "staleEvidenceMembers", [99])
        with self.assertRaisesRegex(ValueError, "source changed"):
            flow.run(self.db, request)
        for change in (dict(message="Fix menu"), dict(members={}), dict(credits=[credit, credit]),
                       dict(credits=[dict(credit, consent="other")]), dict(credits=None)):
            with self.assertRaises(ValueError):
                flow.check_credits(self.db, dict(request, **change), change.get("message", request["message"]))

    def test_adopted_post_and_discussion_credit_the_actual_author(self):
        note = dict(url="reply", body="Try switching input sources", author=dict(login="bob", __typename="User"))
        for kind in ("issue", "pullRequest"):
            item = make_item(2, kind=kind, comments=[note])
            item["author"]["__typename"] = "User"
            item["body"] = ""
            self.assertEqual(flow.contribution.contributor(item, dict(contribution=item["url"])), "alice")
            self.assertEqual(flow.contribution.contributor(item, dict(contribution="reply")), "bob")
            for invalid in (dict(contribution="missing"), dict(contribution="reply", consent="reply")):
                with self.assertRaises(ValueError):
                    flow.contribution.contributor(item, invalid)

    @patch.object(inbox, "api", return_value=dict(type="User", id=456, login="bob", name=None))
    def test_adopted_review_uses_reviewer_identity(self, api):
        source = make_item(2, kind="pullRequest")
        note = dict(url="review", body="Use the actual label", author=dict(login="bob", __typename="User"))
        credit = dict(source=2, review="review", reason="menu wording")
        for location in ("reviews", "reviewThreads", "comments"):
            pr = dict(source, **{location: [dict(comments=[note])] if location == "reviewThreads" else [note]})
            inbox._upsert_item(self.db, pr)
            request = dict(credits=[credit], members={"2": inbox.fingerprint(pr, True)})
            prepared, = flow.contribution.prepare(self.db, request)
            api.assert_called_with("users/bob")
            self.assertEqual(prepared["author"], "bob <456+bob@users.noreply.github.com>")
            flow.check_credits(self.db, request, "Fix label\n\nCo-authored-by: " + prepared["author"])
        for invalid in (dict(review="deleted"), dict(userId=1)):
            with self.assertRaises(ValueError):
                flow.contribution.prepare(self.db, dict(request, credits=[dict(credit, **invalid)]))
        note["author"]["__typename"] = "Bot"
        inbox._upsert_item(self.db, pr)
        with self.assertRaisesRegex(ValueError, "identity"):
            flow.contribution.prepare(self.db, dict(request, members={"2": inbox.fingerprint(pr, True)}))

    def test_pushed_credit_requires_github_user_and_retries_only_attribution(self):
        sha = "a" * 40
        email = "456+bob@users.noreply.github.com"
        author = f"Bob <{email}>"
        credit = dict(login="bob", userId=456, author=author)
        node = dict(email=email, user=None)
        commit = dict(oid=sha, message="Fix label\n\nCo-authored-by: " + author,
                      authors=dict(pageInfo=dict(hasNextPage=False), nodes=[{}, node]))
        record = dict(number=1, head="old", commit=sha, repair=True, credits=[credit], status="pending")
        with patch.object(inbox, "query", return_value=dict(object=commit)):
            with patch.object(inbox, "sync_numbers"), patch.object(inbox, "get_item", return_value=dict(
                    state="OPEN", headRefOid=sha)), patch.object(inbox, "api", return_value=dict(parents=[dict(sha="old")])):
                with self.assertRaisesRegex(ValueError, "did not confirm"):
                    flow.branch_update.verify(self.db, record)
            pending = inbox.kv_get(self.db, "branch:1")
            self.assertEqual(pending["status"], "credit-unverified")
            self.assertEqual(inbox.kv_get(self.db, "creditPending:" + sha), pending)
            self.assertIsNone(inbox.kv_get(self.db, "verifiedBranch:1:" + sha))
            node["user"] = dict(login="bob", databaseId=999)
            with self.assertRaisesRegex(ValueError, "did not confirm"):
                flow.run(self.db, dict(op="check-branch", number=1))
            node["user"]["databaseId"] = 456
            newer = dict(number=1, status="closed")
            inbox.kv_put(self.db, "branch:1", newer)
            receipt = flow.run(self.db, dict(op="verify-credits", commit=sha, credits=[credit]))
            self.assertEqual(inbox.kv_get(self.db, "branch:1"), newer)
            self.assertIsNone(inbox.kv_get(self.db, "creditPending:" + sha))
            self.assertEqual(receipt, dict(commit=sha, verified={"bob": 456}))
            commit["message"] = "Thanks Bob"
            with self.assertRaisesRegex(ValueError, "trailer"):
                flow.run(self.db, dict(op="verify-credits", commit=sha, credits=[credit]))

    def test_manual_request_in_automated_thread_does_not_change_patrol_hours(self):
        from datetime import datetime
        from maintenance_time import mode
        night = datetime(2026, 12, 18, 21)
        with patch.dict(os.environ, EASYDICT_MAINTENANCE="1"):
            os.environ.pop("EASYDICT_MAINTENANCE_TRIGGER", None)
            self.assertEqual(flow.mode(night), "quiet")
            self.assertEqual(mode(night), "quiet")
            os.environ["EASYDICT_MAINTENANCE_TRIGGER"] = "manual"
            self.assertEqual(flow.mode(night), "normal")
            self.assertEqual(mode(night), "quiet")
            for automated in ("auto", "webhook", "scheduled"):
                os.environ["EASYDICT_MAINTENANCE_TRIGGER"] = automated
                self.assertEqual(flow.mode(night), "quiet")

    def test_shanghai_boundaries(self):
        from datetime import datetime
        from maintenance_time import scheduled_mode as mode
        for day, end in ((18, 9), (19, 9), (20, 9)):
            with self.subTest(day=day):
                self.assertEqual(mode(datetime(2026, 12, day, 2, 59)), "quiet")
                self.assertEqual(mode(datetime(2026, 12, day, 3)), "normal")
                self.assertEqual(mode(datetime(2026, 12, day, end - 1, 59)), "normal")
                self.assertEqual(mode(datetime(2026, 12, day, end)), "quiet")

    def test_old_title_and_ui_queue(self):
        with self.assertRaisesRegex(ValueError, "Unsafe title"):
            inbox.preview(self.db, [dict(self.entry, op="title", old="old", value="New title", reason="template")])
        flow.run(self.db, dict(self.entry, op="ui-pending", reason="check menu"))
        self.assertTrue(inbox.kv_get(self.db, "uiPending:99"))
        inbox._upsert_item(self.db, dict(self.item, state="CLOSED"), fetched=True)
        self.assertFalse(inbox.kv_get(self.db, "uiPending:99"))

    def test_pending_ui_blocks_review_and_merge(self):
        pr = make_item(100, kind="pullRequest")
        inbox._upsert_item(self.db, pr)
        flow.run(self.db, dict(op="ui-defer", number=100, version=inbox.fingerprint(pr, True), reason="menu"))
        self.assertFalse(invites.gate(self.db, pr))
        with self.assertRaisesRegex(ValueError, "Pending UI"):
            flow.merge_gate(self.db, pr, None)

    def test_removed_label_requires_verified_release(self):
        inbox._upsert_item(self.db, dict(self.item, labels=[dict(name="no bot")]), fetched=True)
        inbox._upsert_item(self.db, self.item, fetched=True)
        self.assertTrue(inbox.protected(self.db, self.item))
        self.assertNotIn(99, flow.issue_progress(self.db))

    def test_last_priority_cannot_be_removed(self):
        with self.assertRaisesRegex(ValueError, "priority"):
            inbox.guard(self.db, dict(self.item, labels=[dict(name="P2")]), dict(op="unlabel", value="P2"))

    def test_follow_sets_bounded_next_check(self):
        pr = make_item(101, kind="pullRequest")
        inbox._upsert_item(self.db, pr)
        before = int(flow.time.time())
        rec_ci = flow.follow(self.db, 101, "ci")
        self.assertGreaterEqual(rec_ci["nextCheck"], before + 3595)
        self.assertLessEqual(rec_ci["nextCheck"], before + 3605)
        rec_review = flow.follow(self.db, 101, "review")
        self.assertGreaterEqual(rec_review["nextCheck"], before + 1795)
        self.assertLessEqual(rec_review["nextCheck"], before + 1805)

    def test_patrol_begin_respects_quiet_hours_and_does_not_promote_by_interval(self):
        with patch.object(flow, "mode", return_value="quiet"):
            quiet_run = flow.patrol(self.db, dict(op="begin", fullAfter=60))
            self.assertFalse(quiet_run["full"])
            flow.patrol(self.db, dict(op="end", id=quiet_run["id"], completed=True))
        # Once today's full scan is recorded, ordinary begin does not promote even if lastFullStart is old.
        inbox.kv_put(self.db, "lastFullDay", flow.shanghai_day())
        inbox.kv_put(self.db, "lastFullStart", 1)
        with patch.object(flow, "mode", return_value="normal"):
            normal_run = flow.patrol(self.db, dict(op="begin", fullAfter=60))
            self.assertFalse(normal_run["full"])
            flow.patrol(self.db, dict(op="end", id=normal_run["id"], completed=True))

    def test_prune_active_tasks_expires_dev_binding_so_review_can_reserve(self):
        pr = make_item(102, kind="pullRequest")
        inbox._upsert_item(self.db, pr)
        flow.run(self.db, dict(op="reserve", number=102, role="development"))
        flow.run(self.db, dict(op="bind", number=102, role="development", thread="dev-t", worktree="/dev-102", branch="fix/102"))
        old_ts = (flow.datetime.fromisoformat(flow.now_iso()) - flow.timedelta(seconds=flow.TASK_TTL + 60)).isoformat(timespec="seconds")
        dev = inbox.kv_get(self.db, "prDevelopment:102")
        dev["at"] = old_ts
        dev["lastActiveAt"] = old_ts
        inbox.kv_put(self.db, "prDevelopment:102", dev)
        # Re-reserving as review auto-prunes and expires the stale prDevelopment binding.
        res = flow.run(self.db, dict(op="reserve", number=102))
        self.assertEqual(res["taskRole"], "review")
        self.assertEqual(inbox.kv_get(self.db, "prDevelopment:102")["step"], "expired")
        self.assertFalse(inbox.development_active(inbox.kv_get(self.db, "prDevelopment:102")))

    @patch.dict(os.environ, EASYDICT_MAINTENANCE_TRIGGER="webhook")
    def test_ci_pass_requires_public_outcome_before_automatic_merge(self):
        inbox.kv_put(self.db, "patrol", dict(id="test", realtime=True, started=time.time(), numbers=[103]))
        pr = dict(make_item(103, kind="pullRequest"), files=[{"path": "README.md"}], isDraft=False,
                  commits={"nodes": [{"commit": {"statusCheckRollup": {"state": "SUCCESS"}}}]})
        inbox._upsert_item(self.db, pr)
        flow.run(self.db, dict(op="reserve", number=103))
        flow.run(self.db, dict(op="bind", number=103, thread="review"))
        flow.run(self.db, dict(op="finish", number=103, thread="review", result="pass",
                               stage="ci", head=pr["headRefOid"], base=pr["baseRefOid"]))
        version = inbox.discussion_version(pr)
        ev = dict(number=103, version=version, head=pr["headRefOid"], base=pr["baseRefOid"],
                  scenarios=[dict(status="pass", input="docs", expected="ok", actual="ok")],
                  independent_review="review", risk="docs", reason="checked", credits=[],
                  scores=dict.fromkeys(flow.pr_review.WEIGHTS, 4), alternative="retain old text",
                  blockers=[], **dict.fromkeys(flow.pr_review.WEIGHTS, "verified docs"))
        inbox.record(self.db, "evidence", [dict(ev, risk="manual")])
        self.assertEqual(flow.review_outcome(self.db, pr), "publish_and_request_owner")
        pending = dict(pr, comments=[dict(author=dict(login="easydict-bot", __typename="Bot"),
                                         body="<!-- easydict-outcome:pending -->" + flow.review_report.marker(pr))])
        inbox.record(self.db, "evidence", [dict(ev, scenarios=[dict(status="pending")])])
        self.assertIsNone(flow.review_outcome(self.db, pending))
        inbox.record(self.db, "evidence", [dict(ev, scenarios=[dict(status="fail")])])
        self.assertEqual(flow.review_outcome(self.db, pending), "publish_status")
        inbox.record(self.db, "evidence", [ev])
        self.assertEqual(flow.progress(self.db)[103]["reviewOutcome"], "publish_and_check_merge")
        self.assertIsNone(flow.review_outcome(self.db, dict(pr, body="changed")))
        self.assertIsNone(flow.review_outcome(self.db, dict(pr, labels=[dict(name="no bot")])))
        with self.assertRaisesRegex(ValueError, "Publish"):
            flow.run(self.db, dict(op="follow", number=103, stage="manual", version=version))
        self.assertEqual(flow.next_action(self.db, pr)[0], "prepare_merge")
        flow.run(self.db, dict(op="follow", number=103, stage="merge", version=version))

        checks = [dict(name=n, state="SUCCESS") for n in ("Build (macOS)", "GitGuardian Security Checks")]
        info = dict(login="tisfeng", mergeable_state="clean", head=dict(sha=pr["headRefOid"]),
                    base=dict(sha=pr["baseRefOid"]), commits=1, commit=dict(sha=pr["baseRefOid"]))
        with patch.object(inbox, "api", return_value=info), \
             patch.object(flow.subprocess, "check_output", return_value=json.dumps(checks)):
            with patch.object(inbox, "fetch", return_value=iter([pr])):
                with self.assertRaisesRegex(ValueError, "Publish"):
                    flow.merge_gate(self.db, pr, None)
            live_no_bot = dict(pr, labels=[dict(name="no bot")])
            with patch.object(inbox, "fetch", return_value=iter([live_no_bot])):
                with self.assertRaisesRegex(ValueError, "Live PR state"):
                    flow.merge_gate(self.db, pr, None)
            live_comment = dict(pr, comments=[dict(author=dict(login="alice", __typename="User"),
                                                   body="hold on", url="c-live")])
            with patch.object(inbox, "fetch", return_value=iter([live_comment])):
                with self.assertRaisesRegex(ValueError, "Live PR state"):
                    flow.merge_gate(self.db, pr, None)

    def test_touch_heartbeat_prevents_task_and_patrol_ttl_expiry(self):
        pr = make_item(104, kind="pullRequest")
        inbox._upsert_item(self.db, pr)
        flow.run(self.db, dict(op="reserve", number=104, role="development"))
        flow.run(self.db, dict(op="bind", number=104, role="development", thread="dev-104",
                               worktree="/dev-104", branch="fix/104"))
        old_ts = (flow.datetime.fromisoformat(flow.now_iso()) - flow.timedelta(seconds=flow.TASK_TTL + 60)).isoformat(timespec="seconds")
        dev = inbox.kv_get(self.db, "prDevelopment:104")
        dev["at"] = old_ts
        inbox.kv_put(self.db, "prDevelopment:104", dev)
        # Without touching, we would expire; touch refreshes lastActiveAt so prune keeps it.
        # Set at to fresh first so touch can run on active task, then backdate at while keeping lastActiveAt.
        dev["at"] = flow.now_iso()
        inbox.kv_put(self.db, "prDevelopment:104", dev)
        touched = flow.run(self.db, dict(op="touch", number=104))
        self.assertIn("lastActiveAt", touched)
        touched["at"] = old_ts
        inbox.kv_put(self.db, "prDevelopment:104", touched)
        self.assertEqual(flow.prune_active_tasks(self.db), [104])
        # Patrol touch preserves started unchanged while lastActiveAt keeps patrol active past PATROL_TTL.
        patrol = flow.run(self.db, dict(op="begin"))
        original_started = int(flow.time.time()) - 1000
        inbox.kv_put(self.db, "patrol", dict(patrol, started=original_started))
        refreshed = flow.run(self.db, dict(op="touch", id=patrol["id"]))
        self.assertEqual(refreshed["started"], original_started)
        self.assertIn("lastActiveAt", refreshed)
        # Backdate started beyond PATROL_TTL while keeping fresh lastActiveAt -> patrol stays active.
        aged_started = int(flow.time.time()) - flow.PATROL_TTL - 600
        inbox.kv_put(self.db, "patrol", dict(refreshed, started=aged_started))
        status = flow.patrol_status(self.db)
        self.assertFalse(status["patrolExpired"])
        self.assertEqual(status["activePatrol"], patrol["id"])
        self.assertIsNone(status["checkOwner"])

    def test_re_reserve_reused_task_with_stale_last_active_at_does_not_expire_on_bind(self):
        pr = make_item(105, kind="pullRequest")
        inbox._upsert_item(self.db, pr)
        flow.run(self.db, dict(op="reserve", number=105, role="development"))
        flow.run(self.db, dict(op="bind", number=105, role="development", thread="dev-105",
                               worktree="/dev-105", branch="fix/105"))
        flow.run(self.db, dict(op="finish", number=105, role="development", thread="dev-105", result="done"))
        stale_ts = (flow.datetime.fromisoformat(flow.now_iso()) - flow.timedelta(hours=5)).isoformat(timespec="seconds")
        dev = inbox.kv_get(self.db, "prDevelopment:105")
        dev["lastActiveAt"] = stale_ts
        inbox.kv_put(self.db, "prDevelopment:105", dev)
        res = flow.run(self.db, dict(op="reserve", number=105, role="development"))
        self.assertEqual(res["dispatch"], "resume")
        self.assertNotEqual(res["lastActiveAt"], stale_ts)
        bound = flow.run(self.db, dict(op="bind", number=105, role="development", thread="dev-105",
                                       worktree="/dev-105", branch="fix/105"))
        self.assertEqual(bound["step"], "bind")
