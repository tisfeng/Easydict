import os
import sqlite3
import unittest
from unittest.mock import patch

from test_inbox import inbox, make_item
import branch_update
import conflict
import coordination as coord
import workflow


class ManualReviewTests(unittest.TestCase):
    def setUp(self):
        env = patch.dict(os.environ, EASYDICT_MAINTENANCE_TRIGGER="webhook")
        env.start()
        self.addCleanup(env.stop)
        self.db = sqlite3.connect(":memory:")
        inbox.init_db(self.db)
        self.addCleanup(self.db.close)
        self.pr = make_item(1, kind="pullRequest")

    def sync(self):
        inbox._upsert_item(self.db, self.pr, fetched=True)
        return inbox.manual_review(self.db, self.pr)

    def test_review_history_is_advisory_even_with_unpublished_legacy_hold(self):
        bot = dict(login=coord.CODEX, __typename="Bot")
        self.pr["commits"] = dict(totalCount=51)
        self.pr["reviews"] = [dict(author=bot, commit=dict(oid=str(i))) for i in range(12)]
        self.pr["reviewThreads"] = [
            dict(isResolved=i > 1, comments=[dict(author=bot, path="a", body=str(i),
                                                  originalCommit=dict(oid=str(i)), url=str(i))])
            for i in range(31)]
        self.assertIsNone(self.sync())
        inbox.kv_put(self.db, "manualReview:1", dict(active=True, reason="versions"))
        self.assertIsNone(self.sync())
        self.assertFalse(workflow.manual_queue(self.db))
        self.assertEqual(workflow.digest(self.db)["reviewRisks"][1]["examples"], ["0", "1"])
        self.pr["reviewThreads"][1]["isResolved"] = True
        self.sync()
        self.assertFalse(workflow.digest(self.db)["reviewRisks"])

    def test_persistent_hold_and_receipt_after_reactivation(self):
        inbox.kv_put(self.db, "follow:1", dict(stage="merge"))
        self.pr["labels"] = [dict(name=coord.MANUAL)]
        self.assertEqual(self.sync()["reason"], "label")
        self.assertIsNone(inbox.kv_get(self.db, "follow:1"))
        self.pr.update(headRefOid="new", commits=dict(totalCount=1), labels=[dict(name=coord.MANUAL)])
        self.pr["comments"] = [dict(author=dict(login="easydict-bot", __typename="Bot"),
                                    body=coord.HANDOFF, url="receipt")]
        state = self.sync()
        self.pr.update(labels=[], comments=[])
        self.assertEqual(self.sync()["receipt"], "receipt")
        for op in ("invite", "reserve", "remind", "follow"):
            with self.assertRaises(ValueError):
                workflow.run(self.db, dict(number=1, op=op))
        state.update(active=False, labeled=False)
        inbox.kv_put(self.db, "manualReview:1", state)
        self.pr.update(commits=dict(totalCount=51))
        self.assertIsNone(self.sync())
        self.pr.update(labels=[dict(name=coord.MANUAL)])
        self.assertEqual(self.sync()["receipt"], "receipt")

    def test_manual_conflict_only_after_handoff_and_fork_consent(self):
        self.pr.update(labels=[dict(name=coord.MANUAL)], isDraft=False, mergeable="CONFLICTING",
                       headRefName="topic", baseRef=dict(target=dict(oid="base")), mergeStateStatus="DIRTY",
                       autoMergeRequest=None, mergeQueueEntry=None, isCrossRepository=True,
                       maintainerCanModify=False, viewerCanUpdateBranch=False)
        state = self.sync()
        self.assertFalse(inbox.conflict_allowed(self.db, dict(self.pr, labels=[])))
        self.assertTrue(state["labeled"])
        self.assertNotIn("receipt", state)
        self.assertEqual(branch_update.eligibility(self.db, self.pr), "no_permission")
        self.pr["maintainerCanModify"] = True
        self.assertTrue(branch_update.plan(self.db, [self.pr])["conflict"][0]["mechanicalOnly"])
        self.assertEqual(branch_update.eligibility(self.db, self.pr, repairing=True), "manual_review")
        self.assertEqual(branch_update.eligibility(self.db, dict(self.pr, mergeable="MERGEABLE")), "manual_review")
        inbox.kv_put(self.db, "manualHold:1", True)
        self.assertEqual(branch_update.eligibility(self.db, self.pr), "no_bot")

    def test_manual_local_conflict_keeps_automation_and_publication_protected(self):
        inbox.kv_put(self.db, "patrol", dict(realtime=True, numbers=[1]))
        self.pr.update(labels=[dict(name=coord.MANUAL)])
        self.sync()
        key = "EASYDICT_MAINTENANCE_TRIGGER"
        before = os.environ.get(key)
        if before is None:
            self.addCleanup(os.environ.pop, key, None)
        else:
            self.addCleanup(os.environ.__setitem__, key, before)
        request = dict(number=1, role="development", purpose="manual-conflict", head="abc123", base="base")
        bind = dict(request, op="bind", thread="original", branch="feature", worktree="/isolated")
        reserve = dict(request, op="reserve")
        for source in ("auto", "webhook", "scheduled"):
            os.environ[key] = source
            with self.assertRaisesRegex(ValueError, "Manual request"):
                workflow.run(self.db, reserve)
        os.environ[key] = "manual"
        inbox.kv_put(self.db, "manualHold:1", True)
        with self.assertRaises(ValueError):
            workflow.task(self.db, reserve, 1)
        inbox.kv_put(self.db, "manualHold:1", False)
        state = workflow.task(self.db, reserve, 1)
        self.assertFalse(state["mechanicalOnly"])
        self.assertEqual(state["localConflict"], dict(head="abc123", base="base"))
        with self.assertRaisesRegex(ValueError, "scope or revision"):
            workflow.task(self.db, dict(bind, base="moved"), 1)
        workflow.task(self.db, bind, 1)
        self.assertTrue(inbox.protected(self.db, self.pr))
        self.assertEqual(branch_update.run(self.db, 1, dict(op="resolve-conflict", approved=True))["status"], "busy")
        end = dict(op="finish", number=1, role="development", thread="original", result="local only")
        os.environ[key] = "auto"
        with self.assertRaises(ValueError):
            workflow.run(self.db, end)
        os.environ[key] = "manual"
        workflow.run(self.db, end)
        os.environ[key] = "auto"
        again = workflow.task(self.db, dict(op="reserve", number=1, role="development", mechanicalOnly=True), 1)
        self.assertTrue(again["mechanicalOnly"])
        self.assertNotIn("localConflict", again)
        self.assertEqual(again["thread"], "original")

    def test_new_owner_restriction_blocks_even_mechanical_work(self):
        self.pr.update(labels=[dict(name=coord.MANUAL)])
        self.sync()
        self.pr["comments"].append(dict(author=dict(login="tisfeng", __typename="User"),
                                        body="暂停", url="owner", updatedAt=inbox.now_iso()))
        self.sync()
        self.assertEqual(inbox.attention(self.db, self.pr), "owner-review")
        context = workflow.run(self.db, dict(op="context", number=1))
        os.environ["EASYDICT_MAINTENANCE_TRIGGER"] = "manual"
        workflow.run(self.db, dict(op="direction", number=1, version=context["version"], action="paused",
                                   source="owner", intent="pause", responsible="maintainer",
                                   reason="owner request", next="wait"))
        self.assertEqual(inbox.manual_pause(self.db, self.pr), "paused")
        self.assertTrue(inbox.protected(self.db, self.pr))

    def test_decision_wait_preserves_only_conflict_maintenance(self):
        self.sync()
        self.assertRaises(ValueError, inbox.guard, self.db, self.pr, dict(op="comment", value="收到"))
        key = "direction:1"
        wait = dict(action="human-hold", snapshot=inbox.digest(inbox.human_inputs(self.db, self.pr)))
        inbox.kv_put(self.db, key, wait)
        marker = dict(op="label", value=inbox.CONFLICT)
        with self.assertRaises(ValueError):
            inbox.guard(self.db, self.pr, marker)
        inbox.kv_put(self.db, key, dict(wait, decisionOnly=True))
        inbox.guard(self.db, self.pr, marker)
        self.pr["comments"].append(dict(author=dict(login="tisfeng", __typename="User"),
                                        body="确认", url="owner", updatedAt=inbox.now_iso()))
        self.assertEqual(inbox.attention(self.db, self.pr), "owner-review")
        self.assertTrue(inbox.mechanical_only(self.db, self.pr))
        with self.assertRaisesRegex(ValueError, "human-hold"):
            inbox.guard(self.db, self.pr, dict(op="label", value="in progress"))
        inbox.kv_put(self.db, "manualHold:1", True)
        with self.assertRaises(ValueError):
            inbox.guard(self.db, self.pr, marker)

    def test_age_survives_rechecks_and_unknown_until_clean(self):
        self.sync()
        row = dict(head="head", mergeable="CONFLICTING")
        first = workflow.track_conflicts(self.db, {"1": row}, {})[1]
        self.assertFalse(first["report"])
        inbox.kv_put(self.db, "conflictAge:1", dict(first, since=first["since"] - 86401))
        self.assertTrue(workflow.track_conflicts(self.db, {}, {})[1]["recheck"])
        self.assertTrue(workflow.track_conflicts(self.db, {"1": row}, {})[1]["report"])
        self.assertFalse(workflow.track_conflicts(self.db, {"1": dict(row, mergeable="MERGEABLE")}, {}))
        workflow.track_conflicts(self.db, {"1": row}, {})
        inbox.kv_put(self.db, "manualHold:1", True)
        workflow.track_conflicts(self.db, {}, {})
        self.assertIsNone(inbox.kv_get(self.db, "conflictAge:1"))
