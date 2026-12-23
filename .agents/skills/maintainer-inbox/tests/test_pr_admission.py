import sqlite3
import unittest
from datetime import datetime, timezone

from test_inbox import inbox, make_item
import pr_admission as gate
import workflow


class AdmissionTests(unittest.TestCase):
    def setUp(self):
        self.db = sqlite3.connect(":memory:")
        inbox.init_db(self.db)
        self.addCleanup(self.db.close)
        self.policy = dict(mode="invite-only", since="2026-11-01T00:00:00Z", **{"from": 10})
        self.issue = make_item(2)
        self.pr = make_item(11, kind="pullRequest")
        self.pr["body"] = "## 关联 Issue / Linked Issues\n- #2\n## 验证\n#7"
        self.command = dict(id="IC_1", authorAssociation="OWNER", body="/invite @alice", createdAt=self.issue["createdAt"],
                            updatedAt=self.issue["createdAt"], author={"login": "tisfeng", "__typename": "User"})
        self.issue["comments"] = [self.command]

    def test_commands_require_separate_unchanged_human_comment(self):
        def parse(body, **values):
            self.issue["comments"] = [dict(self.command, body=body, **values)]
            return [(op, name) for _, op, name in gate.commands(self.issue, self.policy["since"])]

        self.assertEqual(parse("/invite"), [("invite", None)])
        self.assertEqual(parse("/revoke @alice"), [("revoke", "alice")])
        for body in ("> /invite", "    /invite", "```\n/invite\n```", "/accept", "text\n/invite"):
            self.assertFalse(parse(body))
        self.assertFalse(parse("/invite", updatedAt="2026-12-02T00:00:00Z"))
        self.assertFalse(parse("/invite", author={"__typename": "Bot"}))

    def test_grant_scoped_to_user_issue_expiry_and_use(self):
        key = "prGrant:2:33"
        row = dict(command="IC_1", op="invite", at=self.issue["createdAt"])
        inbox.kv_put(self.db, key, row)
        now = datetime(2026, 12, 31, tzinfo=timezone.utc)
        self.assertIsNone(gate.grant(self.db, self.issue, 33, now))
        now = now.replace(day=10)
        self.assertIsNone(gate.grant(self.db, self.issue, 34, now))
        self.assertIsNone(gate.grant(self.db, dict(self.issue, state="CLOSED"), 33, now))
        inbox.kv_put(self.db, "prUsed:IC_1", 11)
        self.assertIsNone(gate.grant(self.db, self.issue, 33, now))
        inbox.kv_put(self.db, key, dict(row, op="revoke"))
        self.assertIsNone(gate.grant(self.db, self.issue, 33, now))

    def test_interrupted_admission_only_reserves_its_own_invitation(self):
        inbox.kv_put(self.db, "prPending:11", dict(plan=dict(reason="IC_1")))
        gate.check_reservation(self.db, 11, "IC_1")
        gate.check_reservation(self.db, 12, "IC_2")
        with self.assertRaises(ValueError):
            gate.check_reservation(self.db, 12, "IC_1")

    def test_invitation_expires_on_closure_or_day_thirty(self):
        now = datetime(2026, 12, 30, tzinfo=timezone.utc)
        at = self.command["createdAt"]
        self.assertTrue(gate.current_command(at, now, None))
        self.assertFalse(gate.current_command(at, now, "2026-12-12T00:00:00Z"))
        self.assertFalse(gate.current_command(at, now.replace(day=31), None))

    def test_rollout_and_link_scope(self):
        self.assertEqual(gate.linked(self.pr), [2])
        self.pr["body"] = "## Linked Issues\nother/repo#2\n<!-- #3 -->\ntisfeng/Easydict#4"
        self.assertEqual(gate.linked(self.pr), [4])
        for item in [self.issue, self.pr, make_item(9, kind="pullRequest")]:
            inbox._upsert_item(self.db, item)
        self.assertEqual(gate.queue(self.db, self.policy), [2, 11])
        self.assertFalse(gate.queue(self.db, dict(mode="open")))
        self.assertEqual(gate.queue(self.db, dict(self.policy, mode="paused")), [11])
        for op in ("label", "unlabel"):
            with self.assertRaisesRegex(ValueError, "admission"):
                inbox.guard(self.db, self.pr, dict(op=op, value="PR ADMITTED"))
        self.assertIsNone(gate.decide(self.db, make_item(9, kind="pullRequest"), self.policy))

    def test_delayed_digest_marks_only_delivered_receipts_and_skips_reopened(self):
        for n in (11, 12):
            pr = dict(self.pr, number=n, state="CLOSED")
            inbox._upsert_item(self.db, pr)
            gate.archive(self.db, pr, dict(op="close", uid=33), {"closed_at": pr["updatedAt"]}, str(n))
        gate.assess(self.db, dict(number=11, receipt="11", value="review", summary="Reproducible OCR fix"))
        report = workflow.digest(self.db)["autoClosedPRs"]
        self.assertEqual(report[0]["value"], "review")
        self.assertEqual(len(report), 2)
        workflow.run(self.db, dict(op="reported", autoClosedReceipts=["11"]))
        self.assertEqual([r["number"] for r in gate.pending_report(self.db)], [12])
        inbox._upsert_item(self.db, dict(pr, state="OPEN"))
        self.assertFalse(gate.pending_report(self.db))
