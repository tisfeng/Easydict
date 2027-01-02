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
        self.assertEqual(next(issue_pr.pending(self.db, [2]))["pr"], 11)
        self.assertEqual(next(issue_pr.pending(self.db, [11]))["issue"], 2)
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
        self.assertFalse(next(issue_pr.pending(self.db, [2]))["linked"])
        self.assertFalse(next(issue_pr.pending(self.db, [11]))["linked"])
        self.assertEqual(list(issue_pr.pending(self.db, [3])), [])
        self.assertEqual(issue_pr.transition(self.pr, row, "reference"), "removed")
        self.assertEqual(issue_pr.transition(self.pr, row, "direct"), "unchanged")
        self.assertEqual(issue_pr.transition(self.pr, dict(row, active=False, event="closed"), "direct"), "reopened")

    def test_out_of_band_merge_and_protection(self):
        inbox.kv_put(self.db, "prDiscovery", dict(mode="open"))
        inbox.record(self.db, "decide", [dict(number=11, expectedState="needs decision",
                                             version=inbox.discussion_version(self.pr), reason="product")])
        self.assertTrue(inbox.summary(self.db, 11)["pending_manual"])
        merged = dict(self.pr, state="MERGED")
        inbox._upsert_item(self.db, merged, fetched=True)
        self.assertFalse(inbox.summary(self.db, 11)["pending_manual"])
        self.assertTrue(inbox.latest_decision(self.db, 11)["pending_manual"])
        self.assertEqual(next(issue_pr.pending(self.db))["state"], "MERGED")
        inbox._upsert_item(self.db, dict(self.issue, state="CLOSED"), fetched=True)
        self.assertFalse(list(issue_pr.pending(self.db)))
        self.assertEqual(inbox.sync_result(self.db, [11], [])["missingMergeSnapshot"], [11])
        inbox._upsert_item(self.db, self.issue, fetched=True)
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

    def test_assignment_manual_precedence_and_restore(self):
        before = issue_pr.snapshot([], [], "alice")
        event = dict(event="assigned", id=7, actor=dict(login="bob"), assignee=dict(login="bob"),
                     assigner=dict(login="tisfeng"))
        for users, events in [(["bob"], []), (["bob"], [event]),
                              ([], [event, dict(event, id=8, event="unassigned")])]:
            state = issue_pr.snapshot(users, events, "alice")
            self.assertEqual(issue_pr.decision(None, state, "alice", True, before), "manual")
            self.assertEqual(issue_pr.decision(None, state, "alice", False, before), "manual")
        other = issue_pr.snapshot(["bob"], [dict(event, assigner=dict(login="easydict-bot[bot]"))], "alice")
        self.assertEqual(issue_pr.decision(None, other, "alice", True, before), "add")
        manual = issue_pr.snapshot(["alice"], [dict(event, assignee=dict(login="alice"))], "alice")
        for active in (True, False):
            self.assertEqual(issue_pr.decision(None, manual, "alice", active, before), "manual")
            self.assertEqual(issue_pr.decision(None, manual, "alice", active, None), "keep")

    def test_lost_response_requires_new_bot_event_and_matching_membership(self):
        empty = issue_pr.snapshot([], [], "alice")
        intent = dict(intent="add", before=empty)
        event = dict(event="assigned", id=1, actor=dict(login="alice"), assignee=dict(login="alice"),
                     assigner=dict(login="easydict-bot[bot]"))
        added = issue_pr.snapshot(["alice"], [event], "alice")
        for state in (empty, issue_pr.snapshot([], [event], "alice"), issue_pr.snapshot(["alice"], [], "alice")):
            self.assertEqual(issue_pr.decision(intent, state, "alice", True, empty), "uncertain")
        self.assertEqual(issue_pr.decision(intent, added, "alice", True, empty), "keep")
        self.assertEqual(issue_pr.decision(intent, added, "alice", False, empty), "remove")
        self.assertEqual(issue_pr.decision(added, added, "alice", True, None), "keep")
        delete = dict(intent="remove", before=added)
        self.assertEqual(issue_pr.decision(delete, added, "alice", False, None), "uncertain")
        removed = issue_pr.snapshot([], [event, dict(event, id=2, event="unassigned")], "alice")
        self.assertEqual(issue_pr.decision(delete, removed, "alice", False, None), "keep")
        for who in (None, dict(login="tisfeng")):
            changed = issue_pr.snapshot(["alice"], [event, dict(event, id=3, assigner=who)], "alice")
            for owner in (added, True, intent, delete):
                self.assertEqual(issue_pr.decision(owner, changed, "alice", False, None), "manual")

    def test_first_assignment_interrupted_before_close_or_unlink(self):
        inbox.kv_put(self.db, "prAdmitted:11", dict(reason="trusted"))
        plan = dict(issue=2, pr=11, login="alice", active=True, event="opened", generation=1,
                    signature=issue_pr.signature(self.pr, True), coverage="direct", receipt="verified")
        issue_pr.stage_link(self.db, plan)
        old = inbox.kv_get(self.db, "issuePR:2:11")
        self.assertEqual(old["receipt"], "verified")
        for pr, coverage, expected in [(self.pr, "direct", "unchanged"),
                                       (dict(self.pr, state="CLOSED"), "direct", "closed"),
                                       (dict(self.pr, body=""), "reference", "removed")]:
            inbox._upsert_item(self.db, pr)
            self.assertEqual(next(issue_pr.pending(self.db))["issue"], 2)
            self.assertEqual(issue_pr.transition(pr, old, coverage), expected)

    def test_deleted_and_same_second_comments(self):
        row = dict(login="alice")
        note = dict(id="a", createdAt="2026-12-29T10:00:00Z", author={"__typename": "User", "login": "alice"})
        comments = self.issue["comments"]
        comments.extend([dict(note, id="old", createdAt="2026-12-28T10:00:00Z"), note])
        issue_pr.checkpoint(row, self.issue, issue_pr.PENDING)
        comments.pop()
        self.assertFalse(issue_pr.due(row, self.issue, False))
        issue_pr.checkpoint(row, self.issue, issue_pr.PENDING)
        comments.append(dict(note, id="b"))
        self.assertTrue(issue_pr.due(row, self.issue, False))
        issue_pr.checkpoint(row, self.issue, issue_pr.PENDING)
        comments.append(note)
        self.assertFalse(issue_pr.due(row, self.issue, False))

    def test_backoff_persists_across_events_and_caps_until_full_scan(self):
        row = dict(login="alice")
        for attempt in range(4):
            issue_pr.defer(row, "deferred")
            inbox.kv_put(self.db, "row", row)
            row = inbox.kv_get(self.db, "row")
            self.assertFalse(issue_pr.due(row, self.issue, True))
            row["assignmentRetry"] = 1
            self.assertEqual(issue_pr.due(row, self.issue, False), attempt < 3)
        row["assignmentChecked"] = "2000-01-01"
        self.assertTrue(issue_pr.due(row, self.issue, True))
        issue_pr.checkpoint(row, self.issue, issue_pr.PENDING)
        self.assertNotIn("assignmentRetry", row)
        self.assertFalse(inbox._retry_response(204, None))
        self.assertTrue(inbox._retry_response(200, None))

    def test_assignment_wait_ends_when_link_or_issue_ends(self):
        row = dict(issue=2, pr=11, login="alice", active=True, coverage="direct", assignment=issue_pr.PENDING)
        inbox.kv_put(self.db, "issuePR:2:11", row)
        self.assertEqual(len(issue_pr.assignment_queue(self.db)), 1)
        self.assertEqual(list(issue_pr.waiting(self.db, scope=[11])), [])
        self.assertEqual(list(issue_pr.waiting(self.db, scope=[2, 2])), [row])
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
