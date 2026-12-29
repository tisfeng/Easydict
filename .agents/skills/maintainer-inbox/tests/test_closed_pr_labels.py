import os
import sqlite3
import unittest
from unittest.mock import patch

from test_inbox import inbox, make_item
import closed_pr_labels as labels
import workflow


class ClosedPRLabels(unittest.TestCase):
    def setUp(self):
        self.db = sqlite3.connect(":memory:")
        self.addCleanup(self.db.close)
        inbox.init_db(self.db)
        self.enterContext(patch.dict(os.environ, EASYDICT_MAINTENANCE="1", EASYDICT_MAINTENANCE_TRIGGER="manual"))
        self.api = self.enterContext(patch.object(inbox, "api", return_value={"login": "tisfeng"}))
        names = ["in progress", "P2", "PR admitted", "bug", "duplicate", "custom"]
        self.pr = dict(number=7, id="PR", headRefOid="head", state="MERGED", closedAt="now",
                       labels=dict(totalCount=len(names), nodes=[dict(name=v, id=f"L{i}") for i, v in enumerate(names)]))
        self.query = self.enterContext(patch.object(inbox, "query", return_value=dict(pullRequest=self.pr)))
        self.write = self.enterContext(patch.object(inbox, "graphql"))
        self.live = dict(make_item(7, kind="pullRequest", state="MERGED"), headRefOid="head",
                         labels=self.pr["labels"]["nodes"][3:])
        self.enterContext(patch.object(inbox, "fetch", side_effect=lambda *_: iter([self.live])))
        inbox._upsert_item(self.db, dict(self.live, labels=self.pr["labels"]["nodes"]))

    def test_preview_revalidates_identity_state_and_protection(self):
        req = dict(op="closed-pr-labels", number=7)
        preview = workflow.run(self.db, req)
        self.assertEqual(preview["remove"], ["P2", "PR admitted", "in progress"])
        req.update(approved=preview["token"])
        self.pr["state"] = "OPEN"
        self.assertEqual(workflow.run(self.db, req)["status"], "skip")
        self.pr["state"] = "CLOSED"
        with self.assertRaisesRegex(ValueError, "Stale"):
            workflow.run(self.db, req)
        self.pr["state"] = "MERGED"
        inbox.kv_put(self.db, "manualHold:7", True)
        self.assertEqual(workflow.run(self.db, req)["status"], "protected")
        inbox.kv_put(self.db, "manualHold:7", False)
        self.write.assert_not_called()
        self.assertEqual(workflow.run(self.db, req)["status"], "verified")
        self.assertIn('labelIds:["L0", "L1", "L2"]', self.write.call_args.args[0])
        self.assertEqual(labels.cached(self.db), [])
        self.pr["labels"] = dict(totalCount=3, nodes=self.live["labels"])
        self.assertEqual(workflow.run(self.db, req)["status"], "skip")
        self.write.assert_called_once()

    def test_external_close_and_uncertain_write_recover_from_live_state(self):
        os.environ["EASYDICT_MAINTENANCE_TRIGGER"] = "webhook"
        self.pr["state"] = self.live["state"] = "CLOSED"
        inbox._upsert_item(self.db, dict(make_item(8, state="CLOSED"), labels=[dict(name="P2")]))
        self.write.side_effect = inbox.ApiError("timeout")
        self.assertEqual(labels.finish(self.db, 7)["status"], "recheck")
        self.assertEqual(labels.cached(self.db), [7])
        self.pr["labels"] = dict(totalCount=3, nodes=self.live["labels"])
        inbox.kv_put(self.db, "patrol", dict(id="run", started=workflow.time.time(), full=False))
        report = workflow.run(self.db, dict(op="end", id="run", completed=True))
        self.assertEqual(report["closedPRLabels"][0]["status"], "skip")
        self.write.assert_called_once()
        self.assertEqual(labels.cached(self.db), [])

    def test_protected_or_incomplete_snapshot_never_writes(self):
        os.environ["EASYDICT_MAINTENANCE_TRIGGER"] = "webhook"
        for name in ("no bot", "manual review"):
            self.pr["labels"]["nodes"][-1]["name"] = name
            self.assertEqual(labels.on_close(self.db, 7)["status"], "protected")
        self.pr["labels"]["totalCount"] += 1
        self.assertEqual(labels.finish(self.db, 7)["status"], "recheck")
        self.write.assert_not_called()

    def test_explicit_cleanup_preserves_takeover_and_blocks_unverified_merge(self):
        self.pr["labels"]["nodes"][-1]["name"] = "manual review"
        inbox.kv_put(self.db, "direction:7", dict(action="taken-over"))
        inbox.kv_put(self.db, "mergeIssues:7", dict(head="head"))
        self.assertEqual(labels.plan(self.db, self.pr)["status"], "protected")
        inbox.kv_put(self.db, "mergeIssues:7", dict(verifiedAt="now"))
        self.assertEqual(labels.on_close(self.db, 7)["status"], "verified")
        self.assertTrue(inbox.manual_review(self.db, inbox.get_item(self.db, 7)))
        self.assertEqual(inbox.kv_get(self.db, "direction:7")["action"], "taken-over")

    def test_history_failure_does_not_block_event_sync_or_consume_daily_scan(self):
        inbox.kv_put(self.db, "patrol", dict(id="run", numbers=[]))
        self.api.side_effect = [[], [], []]
        self.query.side_effect = inbox.ApiError("timeout")
        with patch.object(inbox, "_collect_changed_open_numbers", return_value=([], [])):
            self.assertEqual(workflow.scan(self.db)["closedPRHistory"]["status"], "recheck")
        self.assertTrue(inbox.kv_get(self.db, "gitThrough"))
        self.assertIsNone(inbox.kv_get(self.db, "closedLabelDay"))
        self.query.side_effect = [
            dict(pullRequests=dict(nodes=[], pageInfo=dict(hasNextPage=True, endCursor="next"))),
            dict(pullRequests=dict(nodes=[dict(self.pr, number=9)], pageInfo=dict(hasNextPage=False)))]
        self.assertEqual(labels.discover(self.db, "today")["scanned"], 1)
        self.assertEqual(labels.cached(self.db), [7, 9])
        self.assertEqual(labels.discover(self.db, "today")["status"], "covered")
        self.write.assert_not_called()
