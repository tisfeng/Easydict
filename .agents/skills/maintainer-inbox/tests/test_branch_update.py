import os
import sqlite3
import unittest
from unittest.mock import patch

from test_inbox import inbox, make_item
import branch_update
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
        inbox._upsert_item(self.db, self.pr)
        self.req = dict(op="update-branch", number=1, head=self.head, base=self.base, version=inbox.fingerprint(self.pr, True), approved=True)

    def test_only_repeat_clean_sync_on_verified_head_is_deferred(self):
        inbox.kv_put(self.db, f"verifiedBranch:1:{self.head}", dict(verifiedAt=inbox.now_iso()))
        report = workflow.branch_report(self.db, [self.pr])
        self.assertEqual(report["branches"], {"cooldown": [1]})
        self.assertEqual(report["progress"][1]["action"], "cooldown")
        deadline = report["progress"][1]["until"]
        self.assertFalse(listener.due(self.db, deadline - 1))
        self.assertTrue(listener.due(self.db, deadline))
        with patch.object(branch_update.time, "time", return_value=deadline):
            self.assertIn("eligible", workflow.branch_report(self.db, [self.pr])["branches"])
            self.assertFalse(listener.due(self.db, deadline))
        self.assertEqual(branch_update.eligibility(self.db, dict(self.pr, mergeable="CONFLICTING")), "conflict")
        self.assertEqual(branch_update.eligibility(self.db, dict(self.pr, headRefOid=self.new)), "eligible")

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

    def test_inconsistent_pages_cannot_offer_writes(self):
        other = dict(self.pr, number=2, baseRef=dict(target=dict(oid=self.new)))
        self.assertEqual(branch_update.plan(self.db, [self.pr, other]), {"unknown": [1, 2]})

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
    def test_preserves_independent_insertions_and_surrounding_text(self):
        from conflict import check_additions
        merged = b"before\n<<<<<<< pr\na\n||||||| base\n=======\nb\n>>>>>>> dev\nafter\n"
        for result in (b"a\nb\n", b"b\na\n"):
            check_additions(merged, b"before\n" + result + b"after\n")
        for result in (b"before\na\nafter\n", b"before\na\nb\nafter\nextra\n", merged):
            with self.assertRaises(ValueError):
                check_additions(merged, result)
        with self.assertRaises(ValueError):
            check_additions(merged.replace(b"base\n", b"base\nold\n"), b"before\na\nb\nafter\n")

    def test_context_requires_disjoint_edits_or_a_direct_method_rename(self):
        from conflict import check_additions
        merged = b"<<<<<<< pr\nA\nb\n||||||| base\na\nb\n=======\na\nB\n>>>>>>> dev\n"
        self.assertTrue(check_additions(merged, b"A\nB\n"))
        with self.assertRaises(ValueError):
            check_additions(merged, b"A\nb\n")
        rename = b"<<<<<<< pr\nx.old(2)\n||||||| base\nx.old(1)\n=======\nx.new(1)\n>>>>>>> dev\n"
        self.assertTrue(check_additions(rename, b"x.new(2)\n", "A.swift"))
        with self.assertRaises(ValueError):
            check_additions(rename.replace(b"new(1)", b"new(3)"), b"x.new(2)\n", "A.swift")

        with self.assertRaises(ValueError):
            check_additions(rename.replace(b"(1)", b"(1).run()").replace(b"(2)", b"(1).stop()"),
                            b"x.new(1).stop()\n", "A.swift")

    def test_localized_case_preserves_both_keys(self):
        from conflict import combine
        old = b'    String(localized: "previous")\n'
        new = b'    I18nHelper.localizedString("previous")\n'
        case = b'case .truncated:\n'
        pr = old + case + old.replace(b"previous", b"truncated")
        expected = new + case + new.replace(b"previous", b"truncated")
        self.assertIn(expected, combine(pr, old, new, "Error.swift"))
        self.assertNotIn(expected, combine(pr, old, new.replace(b"previous", b"other"), "Error.swift"))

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
            self.assertEqual(branch_update.eligibility(db, pr), "paused")
