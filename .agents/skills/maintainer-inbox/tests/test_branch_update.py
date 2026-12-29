import json
import os
import sqlite3
import unittest
from unittest.mock import patch

from test_inbox import inbox, make_item
import branch_update
import branch_sync
import webhook_listener as listener
import workflow


class BranchUpdateTests(unittest.TestCase):
    def setUp(self):
        env = patch.dict(os.environ, EASYDICT_MAINTENANCE_TRIGGER="webhook")
        env.start()
        self.addCleanup(env.stop)
        self.db = sqlite3.connect(":memory:")
        inbox.init_db(self.db)
        self.addCleanup(self.db.close)
        self.head, self.base, self.new = "1" * 40, "2" * 40, "3" * 40
        self.pr = dict(make_item(1, kind="pullRequest"), headRefOid=self.head, headRefName="feature",
                       baseRef=dict(target=dict(oid=self.base)), mergeStateStatus="BEHIND",
                       mergeable="MERGEABLE", viewerCanUpdateBranch=True, isCrossRepository=False,
                       maintainerCanModify=False, autoMergeRequest=None, mergeQueueEntry=None,
                       isDraft=False, commits=dict(nodes=[dict(commit=dict(statusCheckRollup=dict(state="PENDING")))]))
        self.pr.update(baseRefOid=self.base, files=[dict(path="README.md")],
                       commits=dict(nodes=[dict(commit=dict(statusCheckRollup=dict(state="SUCCESS")))]))
        inbox._upsert_item(self.db, self.pr)
        self.req = dict(op="update-branch", number=1, head=self.head, base=self.base, version=inbox.discussion_version(self.pr), approved=True)
        inbox.kv_put(self.db, "task:1", dict(step="finish", result="pass", thread="t", head=self.head, base=self.base))
        inbox.kv_put(self.db, "follow:1", dict(stage="merge", nextCheck=10**11))
        inbox.record(self.db, "evidence", [dict(self.req, risk="docs", independent_review="t", reason="docs",
            scores=dict.fromkeys(workflow.pr_review.WEIGHTS, 4), blockers=[], alternative="old text",
            scenarios=[dict(input="link", expected="ok", actual="ok", status="pass")],
            **dict.fromkeys(workflow.pr_review.WEIGHTS, "checked"))])

    def test_listener_sync_preserves_wait_only_for_the_verified_merge(self):
        self.pr.update(labels=[dict(name=inbox.ADMITTED)], isCrossRepository=True, maintainerCanModify=True)
        inbox._upsert_item(self.db, self.pr)
        self.db.execute("DELETE FROM kv WHERE key='follow:1'")
        inbox.kv_put(self.db, "waiting:1", dict(signal=inbox.pr_signal(self.pr), state="shown"))
        self.db.execute("UPDATE items SET decision_state='shown', wake=0")
        merged = dict(self.pr, headRefOid=self.new)
        commit = dict(parents=[dict(sha=self.head), dict(sha=self.base)], author=dict(login="tisfeng"),
                      committer=dict(login="web-flow"), commit=dict(verification=dict(verified=True)))
        event = listener.batch([dict(event="push", numbers=[0], id=str(listener.uuid4()))])
        with patch.object(inbox, "open_pages", return_value=[[self.pr]]), \
                patch.object(inbox, "query", return_value=dict(pullRequest=self.pr)), \
                patch.object(inbox, "fetch", side_effect=[iter([self.pr]), iter([merged])]), \
                patch.object(inbox, "api", side_effect=[dict(login="tisfeng"), {}, commit]) as api:
            self.assertTrue(branch_sync.handle(self.db, event, lambda: True))
            api.assert_any_call(f"repos/{inbox.REPO}/pulls/1/update-branch",
                                {"expected_head_sha": self.head}, method="PUT")
        self.assertEqual(workflow.next_action(self.db, merged), ("check_handoff", "maintainer"))
        inbox.kv_put(self.db, "invitation:1", dict(status="done", head=self.head))
        inbox.kv_put(self.db, "waiting:1", dict(state="shown", signal=inbox.pr_signal(merged)))
        self.assertEqual(workflow.next_action(self.db, merged), ("check_handoff", "maintainer"))
        self.assertFalse(branch_sync.candidate(self.db, dict(merged, maintainerCanModify=False), merged))
        for changed in (dict(merged, headRefOid="4" * 40), dict(merged, body="edited"),
                        dict(merged, comments=[dict(body="new feedback", author=dict(login="alice"))]),
                        dict(merged, commits=dict(nodes=[dict(commit=dict(statusCheckRollup=dict(state="FAILURE")))]))):
            self.assertFalse(branch_sync.accept_echo(self.db, changed))
            action = workflow.next_action(self.db, changed)[0]
            if changed["headRefOid"] != self.new:
                self.assertEqual(action, "await-codex")
            else:
                self.assertEqual(action, "recheck")
        for kind in ("pull_request", "check_suite", "issue_comment"):
            event = listener.batch([dict(event=kind, numbers=[1], id=str(listener.uuid4()))])
            with patch.object(inbox, "fetch", return_value=iter([merged])), \
                    patch.object(inbox, "api", return_value=dict(login="tisfeng")):
                self.assertTrue(branch_sync.handle(self.db, event, lambda: True))
        event = listener.batch([dict(event=kind, numbers=nums, id=str(listener.uuid4()))
                                for kind, nums in (("push", [0]), ("check_suite", [1]))])
        behind = dict(merged, baseRef=dict(target=dict(oid="5" * 40)))
        with patch.object(inbox, "fetch", return_value=iter([merged])), \
                patch.object(inbox, "open_pages", return_value=[[behind]]), \
                patch.object(inbox, "api", return_value=dict(login="tisfeng")):
            self.assertTrue(branch_sync.handle(self.db, event, lambda: True))
            self.assertGreater(inbox.kv_get(self.db, "syncAfter"), branch_sync.time.time())

    def test_sync_callbacks_do_not_requeue_review_or_hide_feedback(self):
        def summary(head, status, findings):
            review = dict(commit_sha=head, status=status, has_any_findings=findings,
                          has_unresolved_findings=findings)
            return dict(author=dict(login="chatgpt-codex-connector", __typename="Bot"),
                        body="<!-- codex-review-state:v1 " + json.dumps(dict(code_review=review)) + " -->")

        old = dict(self.pr, comments=[summary(self.head, "completed", False)])
        inbox._upsert_item(self.db, old)
        evidence = workflow.pr_review.evidence(self.db, 1)
        inbox.record(self.db, "evidence", [dict(evidence, version=inbox.discussion_version(old))])
        branch_sync.save(self.db, dict(number=1, head=self.head, base=self.base, newHead=self.new,
                                       status="updated", **branch_sync.baseline(self.db, old)))
        inbox.kv_put(self.db, "follow:1", dict(stage="merge", nextCheck=1))
        inbox.kv_put(self.db, "codex:1", dict(head=self.new, waiting=True, deadline=1))
        translation = dict(author=dict(login="github-actions", __typename="Bot"),
                           body="<!-- issues-translate-action:issue-comment:123:abc -->")
        for state, findings in (("running", None), ("completed", False)):
            item = dict(old, headRefOid=self.new, updatedAt="2026-12-29T12:53:37Z",
                        comments=[summary(self.new, state, findings), translation])
            event = listener.batch([dict(id=str(listener.uuid4()), event=kind, numbers=[1])
                                    for kind in ("pull_request", "issue_comment", "check_suite")])
            with patch.object(inbox, "fetch", return_value=iter([item])):
                self.assertTrue(branch_sync.handle(self.db, event, lambda: True))
            self.assertFalse(listener.due(self.db, branch_sync.time.time()))
            self.assertFalse(inbox._upsert_item(self.db, item, fetched=True))
        self.assertEqual(workflow.next_action(self.db, item)[0], "verify_sync")
        self.assertEqual(workflow.next_action(self.db, dict(item, commits={}))[0], "check_ci")
        self.assertFalse(workflow.reviewer_invites.accepted(item, inbox.kv_get(self.db, "task:1"),
                                                          workflow.pr_review.evidence(self.db, 1)))
        for note in (summary(self.new, "completed", True), summary(self.new, "failed", None),
                     dict(translation, author=dict(login="github-actions", __typename="User")),
                     dict(summary(self.new, "completed", False), author=dict(login="alice", __typename="User"))):
            self.assertFalse(branch_sync.accept_echo(self.db, dict(item, comments=[note])))
        inbox._upsert_item(self.db, make_item(2))
        mixed = listener.batch([dict(id=str(listener.uuid4()), event=kind, numbers=[n])
                                for kind, n in (("issue_comment", 1), ("issue_comment", 2))])
        with patch.object(inbox, "fetch", return_value=iter([item])):
            self.assertFalse(branch_sync.handle(self.db, mixed, lambda: True))
        self.assertEqual(mixed["numbers"], [2])
        self.assertEqual(len(mixed["ids"]), 2)

    def test_only_verified_sync_chain_can_keep_the_original_review(self):
        def merge(old, head):
            branch_sync.save(self.db, dict(number=1, head=old["headRefOid"], base=self.base, newHead=head,
                                           status="updated", **branch_sync.baseline(self.db, old)))
            return dict(old, headRefOid=head)

        first = merge(self.pr, self.new)
        second = merge(first, "4" * 40)
        self.assertEqual(workflow.next_action(self.db, second)[0], "verify_sync")
        edited = merge(dict(second, headRefOid="5" * 40), "6" * 40)
        self.assertEqual(workflow.next_action(self.db, edited)[0], "recheck")
        inbox.kv_put(self.db, "waiting:1", dict(state="shown", signal=inbox.pr_signal(edited)))
        feedback = dict(edited, comments=[dict(body="please change this", author=dict(login="alice"))])
        self.assertEqual(workflow.next_action(self.db, merge(feedback, "7" * 40))[0], "recheck")

    def test_listener_never_replays_uncertain_update_or_ignores_cooldown(self):
        self.pr["labels"] = [dict(name=inbox.ADMITTED)]
        inbox._upsert_item(self.db, self.pr)
        for wait in (dict(state="author", authorBlocker="confirm", signal=inbox.pr_signal(self.pr)),
                     dict(state="shown", progress="pending")):
            inbox.kv_put(self.db, "waiting:1", wait)
            self.assertFalse(branch_sync.candidate(self.db, self.pr, self.pr))
        self.db.execute("DELETE FROM kv WHERE key='waiting:1'")
        with patch.object(inbox, "fetch", return_value=iter([self.pr])), \
                patch.object(inbox, "query", return_value=dict(pullRequest=self.pr)), \
                patch.object(inbox, "api", side_effect=inbox.ApiError("timeout", status=504)) as api:
            self.assertFalse(branch_sync.sync_one(self.db, self.pr, lambda: True))
            self.assertEqual(inbox.kv_get(self.db, "branch:1")["status"], "pending")
            branch_sync.sync_one(self.db, self.pr, lambda: True)
            self.assertEqual(api.call_count, 1)
        branch_sync.save(self.db, dict(number=1, status="updated", newHead=self.head,
                                       head=self.new, verifiedAt=inbox.now_iso()))
        self.assertTrue(branch_sync.sync_one(self.db, self.pr, lambda: True))
        self.assertGreater(inbox.kv_get(self.db, "syncAfter"), branch_sync.time.time())

    def test_manual_retry_respects_active_tasks_and_fork_permissions(self):
        inbox.kv_put(self.db, "branch:1", dict(status="rejected", at=inbox.now_iso(),
                                               head=self.head, base=self.base))
        self.assertEqual(branch_update.eligibility(self.db, self.pr), "rejected")
        os.environ["EASYDICT_MAINTENANCE_TRIGGER"] = "manual"
        self.assertEqual(branch_update.eligibility(self.db, self.pr), "eligible")
        self.assertEqual(branch_update.eligibility(self.db, dict(self.pr, isCrossRepository=True)), "no_permission")
        inbox.kv_put(self.db, "task:1", dict(issue=2))
        clean = dict(self.pr, mergeStateStatus="CLEAN")
        self.assertEqual(branch_update.eligibility(self.db, clean, repairing=True), "eligible")
        for n in (1, 2):
            inbox.kv_put(self.db, "heavy", [n])
            self.assertEqual(branch_update.eligibility(self.db, self.pr), "busy")
            self.assertEqual(branch_update.eligibility(self.db, clean, repairing=True), "busy")

    def test_behind_waits_for_real_blockers_and_limits_successive_syncs(self):
        row = dict(self.pr, baseRef=dict(target=dict(oid=self.new)))
        self.assertEqual(workflow.next_action(self.db, self.pr, row)[0], "update")
        for key, value in (("uiPending:1", dict(reason="focus")),
                           ("follow:1", dict(stage="review"))):
            old = inbox.kv_get(self.db, key)
            inbox.kv_put(self.db, key, value)
            self.assertEqual(branch_update.eligibility(self.db, row), "not_ready")
            self.assertNotEqual(workflow.next_action(self.db, self.pr, row)[0], "update")
            inbox.kv_put(self.db, key, old)
        self.db.execute("UPDATE items SET pending_manual=1")
        self.assertEqual(branch_update.eligibility(self.db, row), "not_ready")
        self.db.execute("UPDATE items SET pending_manual=0")
        row.pop("labels")
        inbox._upsert_item(self.db, dict(self.pr, labels=[dict(name="P0")]))
        inbox.kv_put(self.db, f"verifiedBranch:1:{self.head}", dict(head=self.new, verifiedAt=inbox.now_iso()))
        self.assertEqual(branch_update.cooldown_until(self.db, row), 0)
        for tip, parent in [(self.head, self.new), (self.new, self.base)]:
            inbox.kv_put(self.db, f"verifiedBranch:1:{tip}", dict(head=parent, verifiedAt=inbox.now_iso()))
        report = workflow.branch_report(self.db, [row])
        self.assertEqual(report["progress"][1], dict(action="cooldown", owner="bot",
                                                     until=branch_update.cooldown_until(self.db, row)))
        with patch.object(branch_update.time, "time", return_value=branch_update.time.time() + 86401):
            self.assertEqual(branch_update.eligibility(self.db, row), "eligible")

    def test_repeated_environment_blocker_waits_for_change(self):
        req = dict(op="ui-defer", number=1, version=self.req["version"], reason="required",
                   blocker="display", retryAfter=workflow.time.time() + 10)
        workflow.run(self.db, req)
        with patch.object(workflow.time, "time", return_value=req["retryAfter"] + 10):
            workflow.run(self.db, dict(req, retryAfter=req["retryAfter"] + 20))
        with patch.object(workflow.time, "time", return_value=req["retryAfter"] + 50):
            self.assertFalse(list(inbox.verification_candidates(self.db)))
            self.assertEqual(workflow.next_action(self.db, self.pr)[0], "await_environment")
            inbox._upsert_item(self.db, dict(self.pr, headRefOid=self.new), fetched=True)
            self.assertTrue(inbox.retry_due(inbox.kv_get(self.db, "uiPending:1")))

    def test_confirmed_repair_can_sync_only_for_reviewed_tip(self):
        self.pr["labels"] = [dict(name="in progress")]
        self.pr["commits"]["nodes"][0]["commit"]["statusCheckRollup"]["state"] = "FAILURE"
        inbox._upsert_item(self.db, self.pr)
        inbox.kv_put(self.db, "follow:1", {})
        self.assertEqual(branch_update.eligibility(self.db, self.pr), "not_ready")
        inbox.record(self.db, "decide", [dict(number=1, state="test", reason="fix build",
            version=inbox.discussion_version(self.pr), repairBase=self.base)])
        self.assertEqual(workflow.branch_report(self.db, [self.pr])["progress"][1]["action"], "update_for_repair")
        changed = dict(self.pr, baseRef=dict(target=dict(oid=self.new)))
        self.assertEqual(branch_update.eligibility(self.db, changed), "not_ready")

    def test_only_repeat_clean_sync_on_verified_head_is_deferred(self):
        inbox.kv_put(self.db, f"verifiedBranch:1:{self.head}", dict(verifiedAt=inbox.now_iso()))
        row = dict(self.pr)
        row.pop("labels")
        report = workflow.branch_report(self.db, [row])
        self.assertEqual(report["branches"], {"cooldown": [1]})
        self.assertEqual(report["progress"][1]["action"], "cooldown")
        deadline = report["progress"][1]["until"]
        self.assertFalse(listener.due(self.db, deadline - 1))
        self.assertTrue(listener.due(self.db, deadline))
        with patch.object(branch_update.time, "time", return_value=deadline):
            self.assertIn("eligible", workflow.branch_report(self.db, [self.pr])["branches"])
            self.assertFalse(listener.due(self.db, deadline))
        self.assertEqual(branch_update.eligibility(self.db, dict(self.pr, mergeable="CONFLICTING")), "conflict")
        self.assertEqual(branch_update.eligibility(self.db, dict(self.pr, headRefOid=self.new)), "not_ready")

    def test_credit_lookup_does_not_change_sync_cooldown(self):
        record = dict(number=1, verifiedAt=inbox.now_iso())
        inbox.kv_put(self.db, "creditPending:" + self.head, record)
        self.assertEqual(branch_update.eligibility(self.db, self.pr), "cooldown")
        inbox.kv_put(self.db, "creditPending:" + self.head, dict(record, repair=True))
        self.assertEqual(branch_update.eligibility(self.db, self.pr), "eligible")

    def test_repair_checks_fork_consent_independently_of_update_button(self):
        pr = dict(self.pr, mergeStateStatus="CLEAN", viewerCanUpdateBranch=False, isCrossRepository=True)
        self.assertEqual(branch_update.eligibility(self.db, pr, repairing=True), "no_permission")
        pr["maintainerCanModify"] = True
        self.assertEqual(branch_update.eligibility(self.db, pr, repairing=True), "eligible")
        self.assertEqual(branch_update.eligibility(self.db, pr), "not_behind")

    def test_duplicate_pr_numbers_return_unknown_while_mixed_bases_plan_normally(self):
        other = dict(self.pr, number=2, baseRef=dict(target=dict(oid=self.new)))
        inbox._upsert_item(self.db, other)
        planned = branch_update.plan(self.db, [self.pr, other])
        self.assertEqual([r["number"] for r in planned["eligible"]], [1])
        self.assertEqual(planned["not_ready"], [2])
        self.assertEqual(branch_update.plan(self.db, [self.pr, self.pr]), {"unknown": [1]})

    def test_unknown_snapshot_precedes_ui_but_not_a_hold(self):
        row = dict(self.pr, mergeStateStatus="CLEAN", baseRefOid=self.base)
        inbox._upsert_item(self.db, row)
        inbox.kv_put(self.db, "uiPending:1", dict(reason="verify"))
        for rows in ([row, row], [dict(row, mergeStateStatus="UNKNOWN")]):
            self.assertEqual(workflow.branch_report(self.db, rows)["progress"][1]["action"], "refresh")
        inbox.kv_put(self.db, "heavy", [1])
        self.assertEqual(workflow.branch_report(self.db, [row, row])["progress"][1]["action"], "inflight")

    def test_unknown_backoff_and_snapshot(self):
        rows = [dict(self.pr, mergeable="UNKNOWN")]
        inbox.kv_put(self.db, "codex:1", dict(head=self.head, deadline=90))
        with patch.object(branch_update.time, "time", return_value=100):
            report = workflow.branch_report(self.db, rows)
            self.assertEqual(report["branchRetry"]["due"], 130)
            self.assertEqual(report["progress"][1]["action"], "refresh")
        with patch.object(branch_update.time, "time", return_value=130):
            self.assertTrue(listener.due(self.db, 130))
            self.assertEqual(workflow.branch_report(self.db, rows)["branchRetry"]["due"], 250)
        with patch.object(branch_update.time, "time", return_value=250):
            self.assertEqual(workflow.branch_report(self.db, rows)["branchRetry"]["due"], 550)
        with patch.object(branch_update.time, "time", return_value=550):
            self.assertIsNone(workflow.branch_report(self.db, rows)["branchRetry"])
            self.assertFalse(listener.due(self.db, 550))
        self.assertIsNone(workflow.branch_report(self.db, [self.pr])["branchRetry"])
        self.assertFalse(inbox.kv_get(self.db, "branchRetry"))

    def test_scan_unchanged_pr_and_new_base(self):
        row = dict(self.pr, comments=dict(totalCount=0), reviews=dict(totalCount=0),
                   reviewThreads=dict(totalCount=0))
        page = dict(issues=dict(nodes=[], pageInfo=dict(hasNextPage=False)), pullRequests=dict(nodes=[row], pageInfo=dict(hasNextPage=False)))
        with patch.object(inbox, "query", return_value=page), patch.object(inbox, "api", return_value=[]):
            result = workflow.run(self.db, {"op": "scan"})
        self.assertEqual(result["changed"], [])
        self.assertEqual(result["classification"]["missingStatus"], [1])
        self.assertEqual(result["classification"]["missingPriority"], [1])
        self.assertEqual(result["branches"], {"eligible": [dict(number=1, head=self.head, base=self.base, version=self.req["version"])]})

    def test_conflict_audit_tracks_readback_and_rejects_stale_heads(self):
        pr = dict(self.pr, baseRefOid=self.base, mergeable="CONFLICTING", mergeStateStatus="DIRTY")
        inbox._upsert_item(self.db, pr)
        pr["labels"] = [dict(name="needs review")]
        drift = dict(pr, baseRef=dict(target=dict(oid=self.new)))
        self.assertIn(1, workflow.branch_report(self.db, [drift])["conflictLabelChanges"])
        pr["baseRefOid"] = self.new
        inbox._upsert_item(self.db, pr)
        self.assertEqual(workflow.audit(self.db)["classification"]["conflictUnknown"], [1])
        self.assertIn(1, workflow.branch_report(self.db, [pr])["conflictLabelChanges"])
        self.assertEqual(workflow.audit(self.db)["classification"]["conflictMismatch"], [1])
        self.assertEqual(workflow.audit(self.db)["classification"]["conflictReview"], [1])
        inbox._upsert_item(self.db, dict(pr, labels=[dict(name=inbox.CONFLICT), dict(name="needs review")]))
        self.assertEqual(workflow.audit(self.db)["classification"]["conflictReview"], [1])
        inbox._upsert_item(self.db, dict(pr, labels=[dict(name=inbox.CONFLICT), dict(name="needs maintainer")]))
        self.assertFalse(workflow.audit(self.db)["classification"]["conflictReview"])
        self.assertFalse(workflow.audit(self.db)["classification"]["conflictMismatch"])
        inbox._upsert_item(self.db, dict(pr, headRefOid=self.new))
        gaps = workflow.audit(self.db)["classification"]
        self.assertEqual(gaps["conflictUnknown"], [1])
        self.assertFalse(gaps["conflictMismatch"])
        self.assertFalse(gaps["conflictReview"])

    def test_eligibility(self):
        for change, expected in [
            (dict(isCrossRepository=True, maintainerCanModify=True, headRefName="dev"), "eligible"),
            (dict(isCrossRepository=True), "no_permission"), (dict(viewerCanUpdateBranch=False), "no_permission"),
            (dict(isDraft=True), "draft"), (dict(state="CLOSED"), "out_of_scope"),
            (dict(baseRefName="main"), "out_of_scope"), (dict(headRefName="dev"), "protected"),
            (dict(mergeable="CONFLICTING"), "conflict"), (dict(mergeable="UNKNOWN"), "unknown"),
            (dict(mergeStateStatus="CLEAN"), "not_behind"), (dict(baseRef=None), "unknown"),
            (dict(autoMergeRequest=dict(enabledAt="now")), "queued"), (dict(mergeQueueEntry=dict(id="1")), "queued"),
        ]:
            self.assertEqual(branch_update.eligibility(self.db, dict(self.pr, **change)), expected)
        self.db.execute("UPDATE items SET decision_state='deferred',decision_until='2099-01-01'")
        self.assertEqual(branch_update.eligibility(self.db, self.pr), "paused")

    def test_no_write_on_drift_or_missing_authorization(self):
        with patch.object(inbox, "query", return_value=dict(pullRequest=self.pr)), \
                patch.object(inbox, "sync_numbers"), patch.object(inbox, "api", return_value=dict(login="tisfeng")) as api:
            for change in [dict(approved=False), dict(head=self.new), dict(base=self.new)]:
                with self.assertRaises(ValueError):
                    workflow.run(self.db, dict(self.req, **change))
            with self.assertRaisesRegex(ValueError, "activity changed"):
                workflow.run(self.db, dict(self.req, version="old"))
            self.pr["isDraft"] = True
            self.assertEqual(workflow.run(self.db, self.req)["status"], "draft")
            api.return_value = dict(login="other")
            with self.assertRaises(ValueError):
                workflow.run(self.db, self.req)
            self.assertTrue(all(c.args == ("user",) for c in api.call_args_list))

    def test_accepted_or_interrupted_update_requires_verified_parents(self):
        for response in [dict(message="Updating"), inbox.ApiError("timeout")]:
            self.db.execute("DELETE FROM kv WHERE key='branch:1'")
            inbox._upsert_item(self.db, self.pr)
            with patch.object(inbox, "query", return_value=dict(pullRequest=self.pr)), \
                    patch.object(inbox, "sync_numbers"), patch.object(branch_update.time, "sleep"), \
                    patch.object(inbox, "api", side_effect=[dict(login="tisfeng"), response,
                                 dict(parents=[dict(sha=self.head), dict(sha=self.base)])]) as api:
                self.assertEqual(workflow.run(self.db, self.req)["status"], "pending")
                self.assertEqual(branch_update.plan(self.db, [self.pr]), {"verify": [1]})
                inbox._upsert_item(self.db, dict(self.pr, headRefOid=self.new))
                self.assertEqual(workflow.run(self.db, self.req)["status"], "updated")
                api.assert_any_call("repos/tisfeng/Easydict/pulls/1/update-branch",
                                    {"expected_head_sha": self.head}, method="PUT")
                self.assertEqual(api.call_count, 3)

    def test_rejection_is_not_success(self):
        with patch.object(inbox, "query", return_value=dict(pullRequest=self.pr)), \
                patch.object(inbox, "sync_numbers"), \
                patch.object(inbox, "api", side_effect=[dict(login="tisfeng"), inbox.ApiError("stale", 422)]):
            self.assertEqual(workflow.run(self.db, self.req)["status"], "rejected")
            self.assertEqual(branch_update.plan(self.db, [self.pr]), {"rejected": [1]})
            self.assertEqual(workflow.status(self.db)["branches"]["1"]["http"], 422)

    def test_new_fork_commit_temporarily_missing(self):
        pending = dict(number=1, head=self.head, base=self.base, status="pending")
        branch_update.save(self.db, pending)
        inbox._upsert_item(self.db, dict(self.pr, headRefOid=self.new))
        with patch.object(inbox, "sync_numbers"), patch.object(inbox, "api", side_effect=[
            inbox.ApiError("Not Found", 404), dict(parents=[dict(sha=self.head), dict(sha=self.base)])
        ]) as api:
            first = workflow.run(self.db, self.req)
            self.assertEqual(first["status"], "pending")
            self.assertIn("404", first["verificationError"])
            again = workflow.run(self.db, dict(op="check-branch", number=1))
            self.assertEqual(again["status"], "updated")
            self.assertNotIn("verificationError", again)
            self.assertTrue(all(c.args == (f"repos/tisfeng/Easydict/commits/{self.new}",) for c in api.call_args_list))


class ConflictTests(unittest.TestCase):
    def test_destination_protects_default_and_main_branches(self):
        import conflict
        base_pr = dict(headRefName="feature", isCrossRepository=True,
                       headRepository=dict(nameWithOwner="alice/Easydict", defaultBranchRef=dict(name="dev")))
        self.assertEqual(conflict.destination(base_pr), dict(repository="alice/Easydict", branch="feature"))
        for bad_branch in ("dev", "main", "master"):
            with self.assertRaisesRegex(ValueError, "Unsafe source branch"):
                conflict.destination(dict(base_pr, headRefName=bad_branch))

    def test_conflict_cannot_bypass_holds_or_native_update(self):
        with sqlite3.connect(":memory:") as db:
            inbox.init_db(db)
            pr = dict(make_item(1, kind="pullRequest"), mergeable="CONFLICTING",
                      mergeStateStatus="DIRTY", isDraft=False, mergeQueueEntry=None,
                      autoMergeRequest=None, headRefName="feature", baseRef=dict(target=dict(oid="2" * 40)),
                      isCrossRepository=True, maintainerCanModify=False, viewerCanUpdateBranch=True)
            inbox._upsert_item(db, pr)
            self.assertEqual(branch_update.eligibility(db, pr), "no_permission")
            pr["maintainerCanModify"] = True
            self.assertEqual(branch_update.plan(db, [pr])["conflict"][0]["base"], "2" * 40)
            db.execute("UPDATE items SET decision_state='deferred' WHERE number=1")
            os.environ["EASYDICT_MAINTENANCE_TRIGGER"] = "webhook"
            self.addCleanup(os.environ.pop, "EASYDICT_MAINTENANCE_TRIGGER", None)
            self.assertEqual(branch_update.eligibility(db, pr), "paused")
            os.environ["EASYDICT_MAINTENANCE_TRIGGER"] = "manual"
            self.assertEqual(branch_update.eligibility(db, pr), "conflict")
            db.execute("UPDATE items SET inflight_token='pending' WHERE number=1")
            self.assertEqual(branch_update.eligibility(db, pr), "paused")

    def test_contribution_prepare_accepts_discussion_version_with_updated_at(self):
        import contribution
        with sqlite3.connect(":memory:") as db:
            inbox.init_db(db)
            review_url = "https://github.com/tisfeng/Easydict/pull/5#pullrequestreview-1"
            pr = dict(make_item(5, kind="pullRequest"), updatedAt="2026-12-25T10:00:00Z",
                      reviews=[dict(url=review_url, state="COMMENTED", body="Good fix",
                                    author=dict(login="alice", __typename="User"))])
            inbox._upsert_item(db, pr)
            evidence = dict(
                members={"5": inbox.discussion_version(pr)},
                credits=[dict(source=5, review=review_url, reason="Adopted suggestion")],
            )
            with patch.object(inbox, "api", return_value=dict(id=42, login="alice", type="User", name="Alice")):
                prepared = contribution.prepare(db, evidence)
            self.assertEqual(prepared[0]["login"], "alice")
            self.assertEqual(prepared[0]["userId"], 42)
            # Stale version still rejected
            with self.assertRaisesRegex(ValueError, "Missing or stale"):
                contribution.prepare(db, dict(evidence, members={"5": "stale"}))

    def test_mechanical_conflict_plan_returns_needs_decision_when_no_auto_tree(self):
        import conflict
        with patch.dict(os.environ, EASYDICT_MAINTENANCE_TRIGGER="webhook"), \
                sqlite3.connect(":memory:") as db:
            inbox.init_db(db)
            head, base = "1" * 40, "2" * 40
            pr = dict(make_item(7, kind="pullRequest"), headRefOid=head, headRefName="feature",
                      baseRef=dict(target=dict(oid=base)), mergeStateStatus="DIRTY",
                      mergeable="CONFLICTING", isDraft=False, autoMergeRequest=None,
                      mergeQueueEntry=None, isCrossRepository=True, maintainerCanModify=True,
                      viewerCanUpdateBranch=True, headRepository=dict(nameWithOwner="alice/Easydict",
                                                                      defaultBranchRef=dict(name="dev")),
                      labels=[dict(name="manual review")])
            inbox._upsert_item(db, pr)
            inbox.kv_put(db, "manualReview:7", dict(reason="needs owner", labeled=True))
            req = dict(op="conflict-plan", number=7, head=head, base=base,
                       version=inbox.discussion_version(pr))
            with patch.object(inbox, "api", return_value=dict(login="tisfeng")), \
                    patch.object(inbox, "sync_numbers"), \
                    patch.object(inbox, "query", return_value=dict(viewerPermission="ADMIN", pullRequest=pr)), \
                    patch.object(conflict, "automatic_merge", return_value=(None, ["Easydict/App.swift"])):
                result = branch_update.run(db, 7, req)
            self.assertEqual(result["status"], "needs_decision")
            self.assertEqual(result["paths"], ["Easydict/App.swift"])
