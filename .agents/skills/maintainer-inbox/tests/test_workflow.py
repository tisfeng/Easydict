import io
import json
import os
import sqlite3
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from test_inbox import inbox, make_item
import workflow as flow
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

    @patch.object(flow, "mode", return_value="normal")
    def test_ui_dispatch_ages_without_displacing_emergencies_and_requires_binding(self, _mode):
        for n, priority, days in [(2, "P1", 0), (3, "P2", 2), (4, "P2", 1), (5, "P0", 0)]:
            item = make_item(n)
            item["labels"] = [dict(name=priority)]
            inbox._upsert_item(self.db, item)
            since = flow.datetime.fromisoformat(flow.now_iso()) - flow.timedelta(days=days)
            inbox.kv_put(self.db, f"uiPending:{n}", dict(reason="focus", since=since.isoformat()))
        inbox.kv_put(self.db, "direction:4", dict(action="accepted", responsible="bot", source=dict(kind="maintainer"),
                     snapshot=inbox.digest(inbox.human_inputs(self.db, inbox.get_item(self.db, 4))), at=flow.now_iso()))
        patrol = self.invoke("begin", fullAfter=60)
        self.assertEqual(flow.audit(self.db)["verifyFirst"], [5, 4, 3, 2])
        self.assertEqual(self.invoke("end", id=patrol["id"], completed=True)["verifyFirst"], [5, 4, 3, 2])
        patrol = self.invoke("begin", fullAfter=60)
        flow.run(self.db, dict(op="ui-blocked", number=5, version=inbox.summary(self.db, 5)["version"],
                               reason="hardware unavailable, retry in an hour"))
        self.assertNotIn(5, inbox.verification_candidates(self.db))
        flow.run(self.db, dict(op="reserve", number=4))
        with self.assertRaisesRegex(ValueError, "Dispatch UI"):
            self.invoke("end", id=patrol["id"], completed=True)
        flow.run(self.db, dict(op="bind", number=4, thread="dev", worktree="/four", branch="fix/focus"))
        self.assertEqual(self.invoke("end", id=patrol["id"], completed=True)["verifyFirst"], [3, 2])

    @patch.object(flow, "mode", return_value="normal")
    def test_last_ui_reservation_cannot_complete_patrol_without_dispatch(self, _mode):
        self.invoke("ui-defer", reason="focus")
        patrol = self.invoke("begin", fullAfter=60)
        self.invoke("reserve")
        with self.assertRaisesRegex(ValueError, "bind or cancel"):
            self.invoke("end", id=patrol["id"], completed=True)
        self.invoke("cancel-reservation", confirmed_not_started=True)
        self.invoke("ui-blocked", reason="no isolated host, retry later")
        self.invoke("end", id=patrol["id"], completed=True)

    @patch.object(flow, "mode", return_value="normal")
    def test_environment_block_survives_polling_but_new_evidence_wakes_it(self, _mode):
        self.invoke("ui-defer", reason="verify input")
        self.invoke("ui-blocked", reason="device unavailable")
        with patch("time.time", return_value=flow.time.time() + 7200):
            self.assertEqual(list(inbox.verification_candidates(self.db)), [])
        inbox._upsert_item(self.db, dict(self.item, updatedAt="new"), fetched=True)
        self.assertEqual(list(inbox.verification_candidates(self.db)), [])
        self.item["comments"].append(dict(url="reply", author={"__typename": "User", "login": "alice"}, body="steps"))
        inbox._upsert_item(self.db, self.item, fetched=True)
        self.assertIsNone(inbox.kv_get(self.db, "uiPending:1").get("retryAfter"))
        self.assertEqual(inbox.pause_reason(self.db, self.item), "human-review")

    @patch.dict(os.environ, EASYDICT_MAINTENANCE_TRIGGER="scheduled")
    @patch.object(flow, "mode", return_value="normal")
    def test_blocked_verification_has_one_retry_deadline(self, _mode):
        for n, kind in enumerate(("issue", "pullRequest"), 1):
            item = make_item(n, kind=kind)
            item["labels"] = [dict(name="P2"), dict(name="in progress")]
            inbox._upsert_item(self.db, item)
            for op in ("ui-defer", "ui-blocked"):
                flow.run(self.db, dict(op=op, number=n, reason="missing device", version=inbox.fingerprint(item, True)))
            for flags in ({}, {"mechanicalOnly": True}):
                with self.assertRaisesRegex(ValueError, "retry not due"):
                    flow.run(self.db, dict(op="reserve", number=n, **flags))
        status = flow.status(self.db)
        self.assertEqual(status["verifyFirst"], [])
        self.assertEqual(status["progress"][2]["action"], "defer-ui")
        self.assertEqual(status["issueProgress"][1]["action"], "defer-ui")
        with patch("time.time", return_value=flow.time.time() + 86401):
            self.assertEqual(flow.issue_progress(self.db)[1]["action"], "verify")
            self.assertEqual(self.invoke("reserve")["step"], "reserve")

    def test_report_reloads_holds_and_direction_between_queries(self):
        self.assertIn(1, flow.status(self.db)["issueProgress"])
        inbox.kv_put(self.db, "manualHold:1", "label")
        self.assertNotIn(1, flow.status(self.db)["issueProgress"])
        self.db.execute("DELETE FROM kv WHERE key='manualHold:1'")
        self.item["comments"].append(dict(url="owner", author={"__typename": "User", "login": "tisfeng"}, body="wait"))
        self.seed()
        self.assertEqual(flow.digest(self.db)["issueProgress"][1]["action"], "owner-review")

    def test_unchanged_reassessment_keeps_public_verification_commitment(self):
        old = (flow.datetime.fromisoformat(flow.now_iso()) - flow.timedelta(hours=49)).isoformat()
        inbox.kv_put(self.db, "uiPending:1", dict(reason="focus", since=old))
        for progress in ("public", "unchanged"):
            self.db.execute("INSERT INTO decisions(number,entry_json) VALUES (1,?)",
                            (json.dumps(dict(state="test", progress=progress)),))
        self.assertEqual(flow.audit(self.db)["uiAlerts"], [1])

    @patch.object(flow, "mode", return_value="quiet")
    def test_legacy_ui_watch_survives_requeue_and_review_until_real_progress(self, _mode):
        old = (flow.datetime.fromisoformat(flow.now_iso()) - flow.timedelta(hours=49)).isoformat()
        inbox.kv_put(self.db, "uiPending:1", dict(reason="focus"))
        inbox.kv_put(self.db, "waiting:1", dict(at=old))
        inbox.kv_put(self.db, "direction:1", dict(action="accepted", responsible="bot", source=dict(kind="owner"),
                     snapshot=inbox.digest(inbox.human_inputs(self.db, self.item)), at=old))
        self.invoke("ui-defer", reason="still need focus")
        summary = flow.audit(self.db)
        self.assertEqual((summary["verifyFirst"], summary["uiReviewDue"], summary["uiAlerts"]), ([], [1], [1]))
        self.invoke("ui-reviewed", reason="still waiting for hardware")
        self.assertEqual(flow.audit(self.db)["uiReviewDue"], [])
        self.invoke("ui-notified")
        self.assertEqual(flow.audit(self.db)["uiAlerts"], [])
        with self.assertRaises(ValueError):
            self.invoke("ui-notified")
        self.invoke("ui-progress", reason="ported candidate, syntax check passed")
        pending = inbox.kv_get(self.db, "uiPending:1")
        self.assertEqual(pending["since"], old)
        self.assertNotIn("notifiedAt", pending)
        self.assertEqual(flow.audit(self.db)["uiReviewDue"], [])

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

    def test_public_progress_requires_same_item_receipt_without_label_changes(self):
        for number, kind in ((1, "issue"), (2, "pullRequest")):
            comment = dict(author=dict(login="easydict-bot", __typename="Bot"),
                           url=f"https://github.com/tisfeng/Easydict/issues/{number}#issuecomment-1",
                           body="已复现，下一步确认原因。")
            item = make_item(number, kind=kind, comments=[comment])
            inbox._upsert_item(self.db, item)
            decision = dict(number=number, state="test", version=inbox.fingerprint(item, True),
                            progress="public", reason="reproduced")
            with self.assertRaises(ValueError):
                inbox.record(self.db, "decide", [dict(decision, progress=None)])
            inbox.record(self.db, "decide", [dict(decision, progress="pending")])
            self.assertTrue(inbox.summary(self.db, number)["active"])
            with self.assertRaises(ValueError):
                inbox.record(self.db, "decide", [dict(decision, explanation="other")])
            inbox.record(self.db, "decide", [dict(decision, explanation=comment["url"])])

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
        run("reserve", current=True)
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
        run("finish", thread="here", result="verified")
        self.assertEqual(inbox.kv_get(self.db, "prDevelopment:2"), prior)
        self.assertEqual(run("reserve")["dispatch"], "resume")

    def test_heavy_task_binding_and_capacity(self):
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
        for n in (2, 3):
            flow.run(self.db, dict(op="reserve", number=n))
        with self.assertRaises(ValueError):
            flow.run(self.db, dict(op="reserve", number=4))
        self.invoke("finish", result="done")
        self.assertEqual(self.invoke("status")["active"], [2, 3])
        flow.run(self.db, dict(op="bind", number=2, thread="abc", worktree="/second", branch="fix/second"))
        with self.assertRaises(ValueError):
            self.invoke("reserve")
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
        with self.assertRaises(ValueError):
            self.invoke("cancel-reservation")
        self.invoke("cancel-reservation", confirmed_not_started=True)
        self.assertEqual(self.invoke("status")["active"], [])
        self.invoke("reserve")
        self.invoke("bind", thread="a", worktree="/one", branch="codex/one")
        with self.assertRaises(ValueError):
            self.invoke("cancel-reservation", confirmed_not_started=True)
        with self.assertRaises(ValueError):
            self.invoke("bind", thread="a", branch="codex/two")

    def test_delivery_review_repair_and_recovery(self):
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
            info["head"]["repo"]["full_name"] = inbox.REPO
            self.invoke("handoff", **delivery)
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
            with self.assertRaises(ValueError):
                review("finish", **dict(result, base="stale"), result="pass", stage="merge")
            review("finish", **result, result="pass", stage="ci")
            version = inbox.fingerprint(pr, True)
            with self.assertRaises(ValueError):
                review("follow", stage="merge", version=version)
            review("follow", stage="review", version=version)
            review("reserve")
            review("finish", **result, result="pass", stage="manual")
            self.assertFalse(self.invoke("status")["followups"])
            with self.assertRaises(ValueError):
                self.invoke("reserve")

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
    def test_one_classification_approval_preserves_other_labels_and_stops_on_drift(self, resolve):
        self.item["labels"] = [dict(name=name) for name in ("bug", "custom", "need more info", "P1")]
        self.seed()
        rec, = self.invoke("labels", state="needs triage", priority="P2")
        action = rec["action"]
        self.assertEqual(action["add"], ["needs triage", "P2"])
        self.assertEqual(action["remove"], ["need more info", "P1"])
        added = self.item["labels"] + [dict(name=n) for n in action["add"]]
        snapshots = [self.item, dict(self.item, labels=added),
                     dict(self.item, labels=[l for l in added if l["name"] != "need more info"]),
                     dict(self.item, labels=[dict(name=n) for n in action["final"]])]
        with patch.object(inbox, "fetch", side_effect=[iter([x]) for x in snapshots]), patch.object(inbox, "api") as api:
            result = inbox.apply_one(self.db, action["token"])
            self.assertEqual(result["status"], "done")
            self.assertEqual(api.call_count, 3)
            self.assertEqual(api.call_args_list[0].args[1], {"labels": action["add"]})
            self.assertEqual(action["final"], ["P2", "bug", "custom", "needs triage"])
        self.version = inbox.fingerprint(snapshots[-1], True)
        rec, = self.invoke("labels", priority="P0")
        changed = dict(snapshots[-1], labels=snapshots[-1]["labels"] + [dict(name="P0"), dict(name="no bot")])
        with patch.object(inbox, "fetch", side_effect=[iter([snapshots[-1]]), iter([changed])]), patch.object(inbox, "api") as api:
            with self.assertRaisesRegex(ValueError, "no bot"):
                inbox.apply_one(self.db, rec["action"]["token"])
            api.assert_called_once()

    @patch.object(inbox, "_resolve_label_name", side_effect=lambda name: name)
    def test_partial_label_write_requires_reconciliation(self, resolve):
        from argparse import Namespace
        for status in (403, 404):
            item = dict(make_item(status), labels=[dict(name="P1")])
            inbox._upsert_item(self.db, item)
            req = dict(op="labels", number=status, priority="P2", version=inbox.fingerprint(item, True))
            rec, = flow.run(self.db, req)
            token = rec["action"]["token"]
            partial = dict(item, labels=item["labels"] + [dict(name="P2")])
            err = inbox.ApiError("rejected", status=status)
            reads = [iter([item]), err if status == 403 else iter([partial]), iter([partial])]
            with patch.object(inbox, "fetch", side_effect=reads), patch.object(inbox, "api", side_effect=[{}, err]):
                with self.assertRaises(inbox.ApiError):
                    inbox.apply_one(self.db, token)
                result = inbox.run(self.db, Namespace(command="reconcile", confirmed_unsent=token))
                self.assertEqual(result["resolution"], "replan")
            req.update(version=inbox.fingerprint(partial, True))
            remaining, = flow.run(self.db, req)
            self.assertEqual(remaining["action"]["add"], [])
            self.assertEqual(remaining["action"]["remove"], ["P1"])

    def test_manual_scope_can_only_narrow(self):
        for source in ("scheduled", "daily", "webhook", "unknown", "manual"):
            with patch.dict(os.environ, EASYDICT_MAINTENANCE_TRIGGER=source, EASYDICT_MAINTENANCE_SCOPE="1:labels,2:comment"):
                with self.assertRaises(ValueError):
                    inbox.policy.set_scope("1:close")
                if source == "manual":
                    inbox.policy.set_scope("1:labels")
                    self.assertFalse(inbox.policy.directed(2, "comment"))
                else:
                    with self.assertRaises(ValueError):
                        inbox.policy.set_scope("1:labels")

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
    def test_status_explanation(self, _resolve):
        status = "fixed in next release"
        self.item["comments"] = [dict(author=dict(login="alice"), url="other", body="thanks"),
                                 dict(author=dict(login="tisfeng"), url="reply", body="已在 #3 完成，下个版本发布。")]
        self.seed()
        for url in (None, "other", "missing"):
            with self.assertRaisesRegex(ValueError, "explanation"):
                self.invoke("labels", state=status, explanation=url)
        with self.assertRaisesRegex(ValueError, "explanation"):
            inbox.preview(self.db, [dict(number=1, version=self.version, op="label", value=status)])
        self.assertEqual(self.invoke("labels", state=status, explanation="reply")[0]["action"]["add"], [status])
        self.assertEqual(self.invoke("labels", priority="P2")[0]["action"]["add"], ["P2"])
        self.item["labels"] = [dict(name=status)]
        self.seed()
        self.assertEqual(self.invoke("labels", state=status), [])
        with self.assertRaisesRegex(ValueError, "Invalid workflow label"):
            self.invoke("labels", state=None)
        self.item["labels"] = [dict(name="pending closure")]
        self.seed()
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
            self.invoke("scan")
            sync.assert_called_once_with(self.db,[1])
        with self.assertRaises(ValueError):
            self.invoke("gate")
        self.invoke("reserve")
        self.invoke("bind", thread="review")
        self.invoke("finish", thread="review", result="pass", stage="merge", head="abc123", base="def456")
        evidence = dict(number=1, version=self.version, head="abc123", base="def456",
                        scenarios=[dict(status="pass", input="docs", expected="ok", actual="ok")],
                        independent_review="review", risk="docs", reason="checked", credits=[])
        for url in (None, "missing", "other", "empty"):
            inbox.record(self.db, "evidence", [dict(evidence, explanation=url)])
            with self.subTest(url=url), patch.object(inbox, "api") as api:
                with self.assertRaisesRegex(ValueError, "explanation"):
                    self.invoke("gate")
                api.assert_not_called()
        inbox.record(self.db, "evidence", [dict(evidence, explanation="reply")])
        with self.assertRaisesRegex(ValueError, "independent review"):
            inbox.record(self.db, "evidence", [dict(evidence, explanation="reply", independent_review="other")])
            self.invoke("gate")
        inbox.record(self.db, "evidence", [dict(evidence, explanation="reply")])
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
            with self.assertRaisesRegex(ValueError, "issue closure checks"):
                self.invoke("gate")
            inbox.kv_put(self.db, "closureCheck:1", dict(signal=flow.closure_check.signal(self.item),
                                                       coverage="complete", matches=[], markers={}))
            with patch.object(flow.merge_issues, "before", side_effect=ValueError("Closure blocked")):
                with self.assertRaisesRegex(ValueError, "Closure blocked"):
                    self.invoke("gate")
            with patch.object(flow.merge_issues, "before", return_value={"head": "abc123"}) as check:
                self.assertEqual(self.invoke("gate")["head"], "abc123")
                check.assert_called_once_with(self.db, 1, "def456", "abc123", message=None)
            with patch.object(inbox, "fetch", return_value=iter([dict(self.item, comments=[])])):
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
        entry = dict(number=98, version=inbox.fingerprint(pr, True), op="intake",
                     state="needs review", priority="P1", reason="作者已修订，待复核")
        with self.assertRaises(ValueError):
            inbox.preview(self.db, [dict(entry, priority="P2")])
        with self.assertRaisesRegex(ValueError, "explanation"):
            inbox.preview(self.db, [entry])
        inbox.record(self.db, "decide", [dict(number=98, version=entry["version"], reason="review",
                                               state="shown", pending_manual=True, question="Which path?",
                                               options="A or B", recommendation="A", ownerOnly="policy",
                                               expectedState="needs review", progress="public", explanation=url)])
        with self.assertRaisesRegex(ValueError, "owner decision"):
            inbox.preview(self.db, [dict(entry, state="needs decision", explanation=url)])
        with patch.object(inbox, "query", return_value=dict(pullRequest=dict(pr, mergeable="MERGEABLE"))):
            action = inbox.preview(self.db, [dict(entry, explanation=url)])[0]["action"]
        self.assertEqual(action["labels"], ["needs review"])
        for status in ("UNKNOWN", "CONFLICTING"):
            with patch.object(inbox, "query", return_value=dict(pullRequest=dict(pr, mergeable=status))):
                with self.assertRaisesRegex(ValueError, "conflict-free"):
                    inbox.preview(self.db, [dict(entry, explanation=url)])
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

    def test_audit_tracks_pending_progress_and_disagreed_state_without_stealing_patrol(self):
        pr = make_item(97, kind="pullRequest")
        pr["labels"] = [dict(name="needs author"), dict(name="P1")]
        inbox._upsert_item(self.db, pr)
        inbox.record(self.db, "decide", [dict(number=97, version=inbox.fingerprint(pr, True),
                                               state="test", reason="修订待复核", expectedState="needs review",
                                               progress="pending")])
        patrol = flow.run(self.db, dict(op="begin", fullAfter=60))
        result = flow.run(self.db, dict(op="end", id=patrol["id"], completed=True))
        self.assertFalse(result["classificationComplete"])
        self.assertEqual(result["classification"]["pendingExplanation"], [97])
        for progress in ("private", "unchanged"):
            with self.assertRaises(ValueError):
                inbox.record(self.db, "decide", [dict(number=97, version=inbox.fingerprint(pr, True),
                                                      state="test", reason="still pending", progress=progress)])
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
        self.assertEqual(flow.audit(self.db)["classification"]["pendingExplanation"], [97])
        branch["mergeable"] = "MERGEABLE"
        self.assertIsNone(inbox.conflict_change(pr, dict(branch, headRefOid="old")))
        self.assertEqual(inbox.conflict_change(pr, branch), "unlabel")

    def test_inventory_preserves_status_and_requires_assessment(self):
        item = dict(self.item, labels=[dict(name="needs decision")])
        self.assertEqual(inbox.intake_labels(item, "P1"), ["P1"])
        with self.assertRaisesRegex(ValueError, "assessment"):
            inbox.record(self.db, "decide", [dict(self.entry, state="shown", progress="pending", reason="manual")])
        self.assertFalse(inbox.decision_current(self.db, 99))
        decision = dict(self.entry, reason="默认行为", progress="pending", expectedState="needs decision",
                        assessment=dict(decision="product", maintainer="默认值影响全部用户", evidence="已验证两种模式",
                                        recommendation="按需开启", options="默认开启或按需开启", question="默认开启吗？"))
        inbox.record(self.db, "decide", [decision])
        self.assertTrue(inbox.decision_current(self.db, 99))
        with self.assertRaisesRegex(ValueError, "Conflicting"):
            inbox.record(self.db, "decide", [dict(decision, question="换一个问题")])

        notice = dict(author=dict(login="tisfeng"), body="需确认默认行为", url="reply")
        start = dict(self.item, comments=[notice], labels=[dict(name="needs triage")])
        inbox._upsert_item(self.db, start)
        decision.update(version=inbox.fingerprint(start, True), progress="public", explanation="reply")
        inbox.record(self.db, "decide", [decision])
        partial = dict(start, labels=start["labels"] + item["labels"])
        reads = [start, partial, dict(item, comments=[notice])]
        with patch.object(inbox, "_resolve_label_name", side_effect=lambda name: name), \
             patch.object(inbox, "fetch", side_effect=[iter([x]) for x in reads]), patch.object(inbox, "api"):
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
        for invalid in (dict(review="deleted"), dict(userId=1),
                        dict(author="Bob <123+bob@users.noreply.github.com>")):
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
            os.environ["EASYDICT_MAINTENANCE_TRIGGER"] = "manual"
            self.assertEqual(flow.mode(night), "normal")
            self.assertEqual(mode(night), "quiet")
            os.environ["EASYDICT_MAINTENANCE_TRIGGER"] = "auto"
            self.assertEqual(flow.mode(night), "quiet")

    def test_shanghai_boundaries(self):
        from datetime import datetime
        from maintenance_time import mode
        for day, end in ((18, 19), (19, 9), (20, 9)):
            with self.subTest(day=day):
                self.assertEqual(mode(datetime(2026, 12, day, 2, 59)), "quiet")
                self.assertEqual(mode(datetime(2026, 12, day, 3)), "normal")
                self.assertEqual(mode(datetime(2026, 12, day, end - 1, 59)), "normal")
                self.assertEqual(mode(datetime(2026, 12, day, end)), "quiet")

    def test_old_title_and_ui_queue(self):
        with self.assertRaisesRegex(ValueError, "Unsafe title"):
            inbox.preview(self.db, [dict(self.entry, op="title", old="old", value="New title", reason="template")])
        flow.run(self.db, dict(self.entry, op="ui-defer", reason="check menu"))
        self.assertTrue(inbox.kv_get(self.db, "uiPending:99"))
        inbox._upsert_item(self.db, dict(self.item, state="CLOSED"), fetched=True)
        self.assertFalse(inbox.kv_get(self.db, "uiPending:99"))

    def test_ui_label_reconciliation_and_stale_preview(self):
        flow.run(self.db, dict(self.entry, op="ui-defer", reason="check menu"))
        change = flow.status(self.db)["uiLabelChanges"][99]
        self.assertEqual(change["op"], "label")
        inbox.guard(self.db, self.item, change)
        labeled = dict(self.item, labels=[dict(name=inbox.UI_LABEL), dict(name="investigating")])
        inbox._upsert_item(self.db, labeled, fetched=True)
        self.assertFalse(flow.audit(self.db)["uiLabelChanges"])
        done = dict(number=99, op="ui-done", outcome="cancelled", reason="feature removed")
        with self.assertRaisesRegex(ValueError, "Stale"):
            flow.run(self.db, dict(done, version=self.entry["version"]))
        flow.run(self.db, dict(done, version=inbox.fingerprint(labeled, True)))
        self.assertEqual(flow.audit(self.db)["uiLabelChanges"][99]["op"], "unlabel")
        self.assertTrue(inbox.ui_blocked(self.db, labeled))
        with self.assertRaisesRegex(ValueError, "queue changed"):
            inbox.guard(self.db, labeled, change)
        removed = dict(change, op="unlabel")
        inbox.guard(self.db, self.item, removed, matched=inbox.observed(self.item, removed)["matched"])
        revised = dict(labeled, title="changed")
        inbox._upsert_item(self.db, revised, fetched=True)
        self.assertEqual(flow.audit(self.db)["uiLabelChanges"][99]["op"], "reconcile")
        with self.assertRaisesRegex(ValueError, "current UI result"):
            inbox.guard(self.db, revised, dict(change, op="unlabel"))
        inbox.kv_put(self.db, "manualHold:99", True)
        self.assertFalse(flow.audit(self.db)["uiLabelChanges"])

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
