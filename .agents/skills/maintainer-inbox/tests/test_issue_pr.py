"""Verified link lifecycle across admission, edits and terminal events."""
import sqlite3
import unittest

from test_inbox import inbox, make_item
import issue_pr


class IssuePRTests(unittest.TestCase):
    def setUp(self):
        self.db = sqlite3.connect(":memory:")
        self.addCleanup(self.db.close)
        inbox.init_db(self.db)
        self.issue = make_item(2)
        self.pr = dict(make_item(11, kind="pullRequest"), headRefOid="a",
                       body="## 关联 Issue 与 PR / Related Issues & PRs\nRefs #2\n<details>#3</details>")
        for item in (self.issue, make_item(3), self.pr):
            inbox._upsert_item(self.db, item)

    def test_independent_pr_removal_and_reopen(self):
        self.assertEqual(list(issue_pr.pending(self.db)), [])
        inbox.kv_put(self.db, "prAdmitted:11", dict(reason="trusted"))
        self.assertEqual([p["issue"] for p in issue_pr.pending(self.db)], [2])
        row = dict(issue=2, pr=11, active=True, coverage="direct", event="opened", signature=issue_pr.signature(self.pr, True))
        inbox.kv_put(self.db, "issuePR:2:11", row)
        self.assertEqual(list(issue_pr.pending(self.db)), [])
        for item in (self.issue, self.pr):
            item["labels"] = [dict(name=inbox.UI_LABEL)]
            inbox._upsert_item(self.db, item)
            inbox.kv_put(self.db, f"uiPending:{item['number']}", dict(reason="crosshair"))
        self.assertEqual(list(issue_pr.pending(self.db)), [])
        inbox.kv_put(self.db, "uiPending:11", dict(reason="crosshair", head="a"))
        self.assertEqual(next(issue_pr.pending(self.db))["pr"], 11)
        inbox._upsert_item(self.db, dict(self.pr, body=""))
        self.assertFalse(next(issue_pr.pending(self.db))["linked"])
        self.assertEqual(issue_pr.transition(self.pr, row, "reference"), "removed")
        self.assertEqual(issue_pr.transition(self.pr, row, "direct"), "unchanged")
        self.assertEqual(issue_pr.transition(self.pr, dict(row, active=False, event="closed"), "direct"), "reopened")

    def test_out_of_band_merge_and_protection(self):
        inbox.kv_put(self.db, "prDiscovery", dict(mode="open"))
        merged = dict(self.pr, state="MERGED")
        inbox._upsert_item(self.db, merged, fetched=True)
        self.assertEqual(next(issue_pr.pending(self.db))["state"], "MERGED")
        self.assertEqual(issue_pr.transition(merged, {}, "partial"), "merged")
        self.assertEqual(issue_pr.transition(merged, dict(event="merged"), "direct"), "unchanged")
        self.assertEqual(issue_pr.transition(merged, {}, "reference"), "reference")
        inbox.kv_put(self.db, "manualHold:2", "label")
        self.assertEqual(list(issue_pr.pending(self.db)), [])
