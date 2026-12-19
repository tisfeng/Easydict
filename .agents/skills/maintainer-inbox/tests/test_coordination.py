import json
import sqlite3
import time
import unittest

from test_inbox import inbox, make_item
import coordination as coord
import webhook_listener as listener
import webhook_relay as relay
import workflow


class CoordinationTests(unittest.TestCase):
    def setUp(self):
        self.db = sqlite3.connect(":memory:")
        inbox.init_db(self.db)
        self.addCleanup(self.db.close)

    def test_relay_independent_deadlines_and_cap(self):
        with relay.connect(":memory:") as db:
            for key, n, stamp, delay in [(1, 2, 0, 180), (2, 1, 0, 180), (3, 2, 160, 120),
                                         (4, 1, 10, 30), (5, 1, 15, 120)]:
                db.execute("INSERT INTO queue VALUES (?, 'issues', ?, ?, 0)", (key, json.dumps([n]), stamp))
                db.execute("INSERT INTO timing VALUES (?, 'edited', ?)", (key, delay))
            result = relay.schedule(db, 50)
            self.assertEqual(result["waiting"], {"2": 280})
            self.assertEqual(len(result["ready"]), 3)
            db.execute("UPDATE timing SET delay=60 WHERE id='4'")
            self.assertEqual(relay.schedule(db, 50)["waiting"]["1"], 70)
            db.execute("UPDATE queue SET created=550 WHERE id='3'")
            self.assertEqual(relay.schedule(db, 599)["waiting"], {"2": 600})
            self.assertEqual(len(relay.schedule(db, 600)["ready"]), 5)

    def test_codex_requires_current_head_and_bot_and_expires(self):
        pr = make_item(2, kind="pullRequest")
        data = dict(code_review=dict(commit_sha="abc123", status="completed", has_unresolved_findings=False))
        note = dict(author={"login":coord.CODEX, "__typename":"User"},
                    body="<!-- codex-review-state:v1 " + json.dumps(data) + " -->")
        pr["comments"].append(note)
        self.assertEqual(coord.codex_summary(pr), "missing")
        note["author"]["__typename"] = "Bot"
        inbox._upsert_item(self.db, pr, True)
        self.assertEqual(inbox.codex_state(self.db, pr), "clear")
        pr["headRefOid"] = "next"
        inbox._upsert_item(self.db, pr, True)
        self.assertEqual(inbox.pause_reason(self.db, pr), "await-codex")
        self.assertTrue(listener.due(self.db, time.time() + 1801))
        inbox.kv_put(self.db, "codex:2", dict(head="next", deadline=0, waiting=True))
        self.assertEqual(workflow.patrol(self.db, dict(op="begin", fullAfter=60))["codexDue"], [2])
        inbox._upsert_item(self.db, pr, True)
        self.assertEqual(inbox.codex_state(self.db, pr), "timeout")
        self.assertFalse(listener.due(self.db, time.time()))

    def test_owner_edit_and_removal_require_reassessment(self):
        issue = make_item(3, comments=[dict(author={"login":"tisfeng", "__typename":"User"},
                                            url="comment", updatedAt="1")])
        self.assertEqual(inbox.attention(self.db, issue), "owner-review")
        inbox.kv_put(self.db, "direction:3", dict(snapshot=inbox.digest(coord.signals(issue)), action="accepted"))
        self.assertEqual(inbox.attention(self.db, issue), "accepted")
        issue["comments"][0]["updatedAt"] = "2"
        self.assertEqual(inbox.attention(self.db, issue), "owner-review")
        issue["comments"].clear()
        self.assertEqual(inbox.attention(self.db, issue), "human-review")

    def test_request_in_body_and_hold_block_public_actions(self):
        issue = make_item(9)
        issue["author"]["__typename"] = "User"
        issue["body"] = "请人工介入"
        inbox._upsert_item(self.db, issue, True)
        self.assertEqual(inbox.attention(self.db, issue), "human-review")
        workflow.run(self.db, dict(op="direction", number=9, version=inbox.fingerprint(issue, True),
                                   action="human-hold", reason="请求人工", next="等待回应", source=issue["url"]))
        for op in ("comment", "title", "label", "close"):
            with self.assertRaisesRegex(ValueError, "human-hold"):
                inbox.guard(self.db, issue, dict(op=op, value="investigating"))
        issue["body"] += "，请复核"
        self.assertEqual(inbox.attention(self.db, issue), "human-review")

    def test_translation_candidate_excludes_human_quote(self):
        msg = dict(id="1", from_="github-actions[bot] <notifications@github.com>",
                   subject="Re: [tisfeng/Easydict] Title (Issue #4)",
                   snippet="github-actions[bot] left a comment (tisfeng/Easydict#4) Bot automatically translated this content.")
        inbox.mail_events(self.db, [msg, dict(msg, id="2", from_="Alice <notifications@github.com>")])
        self.assertEqual(workflow.coordination_status(self.db)["translationCandidates"], ["1"])
