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

    def test_assignment_retry_only_on_author_comment_or_new_day(self):
        row = dict(issue=2, pr=11, login="alice", active=True, coverage="partial", assignment="ineligible")
        inbox.kv_put(self.db, "issuePR:2:11", row)
        self.assertEqual(issue_pr.assignment_queue(self.db), [])
        self.assertEqual(list(issue_pr.waiting(self.db, legacy=True)), [row])
        self.assertEqual(issue_pr.retry_assignments(self.db, enroll=[[2, 12]]), [])
        self.assertTrue(issue_pr.due(row, self.issue, True))
        issue_pr.checkpoint(row, self.issue, issue_pr.PENDING)
        inbox.kv_put(self.db, "issuePR:2:11", row)
        self.assertEqual(len(issue_pr.assignment_queue(self.db)), 1)
        self.issue["comments"].extend([
            dict(id="other", author={"__typename": "User", "login": "bob"}),
            dict(id="bot", author={"__typename": "Bot", "login": "alice"}),
        ])
        self.assertFalse(issue_pr.due(row, self.issue, True))
        self.issue["comments"].append(dict(id="author", author={"__typename": "User", "login": "alice"}))
        self.assertTrue(issue_pr.due(row, self.issue, False))
        issue_pr.checkpoint(row, self.issue, issue_pr.PENDING)
        self.issue["comments"][-1]["body"] = "edited"
        self.assertFalse(issue_pr.due(row, self.issue, False))
        row["assignmentChecked"] = "2000-01-01"
        self.assertTrue(issue_pr.due(row, self.issue, True))
        self.assertFalse(issue_pr.due(row, self.issue, False))
        for status in ("manual", "keep", "add"):
            issue_pr.checkpoint(row, self.issue, status)
            inbox.kv_put(self.db, "issuePR:2:11", row)
            self.assertEqual(issue_pr.assignment_queue(self.db), [])

    def test_assignment_wait_ends_when_link_or_issue_ends(self):
        row = dict(issue=2, pr=11, login="alice", active=True, coverage="direct", assignment=issue_pr.PENDING)
        inbox.kv_put(self.db, "issuePR:2:11", row)
        self.assertEqual(len(issue_pr.assignment_queue(self.db)), 1)
        for pr in (dict(self.pr, body=""), dict(self.pr, state="MERGED"), dict(self.pr, state="CLOSED")):
            inbox._upsert_item(self.db, pr)
            self.assertEqual(issue_pr.assignment_queue(self.db), [])
        inbox._upsert_item(self.db, self.pr)
        inbox._upsert_item(self.db, dict(self.issue, state="CLOSED"))
        self.assertEqual(issue_pr.assignment_queue(self.db), [])

    def test_legacy_refresh_requires_same_author_and_link_generation(self):
        row = dict(issue=2, pr=11, login="alice", active=True, coverage="direct", generation=2, assignment="keep")
        inbox.kv_put(self.db, "issuePR:2:11", row)
        previous = dict(row, assignment="ineligible")
        inbox.kv_put(self.db, "issuePRHistory:2:11:1", dict(previous, generation=1))
        inbox.kv_put(self.db, "issuePRHistory:2:11:2", dict(previous, login="bob"))
        self.assertEqual(list(issue_pr.waiting(self.db, legacy=True)), [])
        inbox.kv_put(self.db, "issuePRHistory:2:11:2", previous)
        self.assertEqual(list(issue_pr.waiting(self.db, legacy=True)), [row])
        issue_pr.checkpoint(row, self.issue, "keep")
        inbox.kv_put(self.db, "issuePR:2:11", row)
        self.assertEqual(list(issue_pr.waiting(self.db, legacy=True)), [])
