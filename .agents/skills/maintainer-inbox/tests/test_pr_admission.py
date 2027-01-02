import os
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

    def test_patrol_cannot_ack_unprocessed_invitation_and_recovers_without_delivery(self):
        db = self.db
        inbox.kv_put(db, "prDiscovery", self.policy)
        event = dict(ids=["delivery"], numbers=[2], scan=False, wake="wake")
        inbox.kv_put(db, "webhook", event)
        run = workflow.patrol(db, dict(op="begin", wake="wake"))
        self.assertEqual(run["prInvitations"], [])
        inbox._upsert_item(db, self.issue)
        self.assertEqual(inbox.sync_result(db, [2], [], {2})["prInvitations"], [2])
        self.assertEqual(workflow.status(db)["prInvitations"], [2])
        end = workflow.patrol(db, dict(op="end", id=run["id"], completed=True, handled=[2]))
        self.assertEqual(end["status"], "blocked")
        self.assertFalse(inbox.kv_get(db, "webhook").get("completed"))
        self.assertIsNone(inbox.kv_get(db, "patrol"))
        inbox.kv_put(db, "webhook", None)
        self.assertTrue(inbox.kv_get(db, "prInvitationPending"))
        retry = workflow.patrol(db, dict(op="begin"))
        self.assertEqual(retry["prInvitations"], [2])
        inbox.kv_put(db, "prCommand:IC_1", "receipt")
        end = workflow.patrol(db, dict(op="end", id=retry["id"], completed=True))
        self.assertEqual(end["prInvitations"], [])
        self.assertFalse(inbox.kv_get(db, "prInvitationPending"))

    def test_legacy_invitation_requires_refresh_not_authorization(self):
        comment = dict(self.command, body="> Example\n/invite @alice")
        self.issue["comments"] = [comment]
        inbox._upsert_item(self.db, self.issue)
        self.assertEqual(gate.queue(self.db, self.policy), [2])
        self.assertFalse(list(gate.commands(self.issue, self.policy["since"])))
        comment["bodyHTML"] = "<blockquote><p>Example<br>/invite @alice</p></blockquote>"
        inbox._upsert_item(self.db, self.issue)
        self.assertEqual(gate.queue(self.db, self.policy), [])

    def test_invalid_target_allows_correction_without_replaying_grant(self):
        inbox.kv_put(self.db, "prCommand:IC_1", dict(invalidTarget=self.command["body"]))
        self.assertFalse(gate.needs_invitation(self.db, self.issue, self.policy))
        self.command["body"] = "/invite @bob"
        self.assertTrue(gate.needs_invitation(self.db, self.issue, self.policy))
        inbox.kv_put(self.db, "prCommand:IC_1", "receipt")
        self.assertFalse(gate.needs_invitation(self.db, self.issue, self.policy))

    def test_invitation_discovery_respects_protection_and_policy(self):
        inbox._upsert_item(self.db, self.issue)
        inbox.kv_put(self.db, "prDiscovery", dict(mode="open"))
        self.assertEqual(gate.invitations(self.db), [])
        inbox.kv_put(self.db, "prDiscovery", self.policy)
        self.assertEqual(gate.invitations(self.db), [2])
        inbox._upsert_item(self.db, dict(self.issue, labels=[dict(name="no bot")]))
        self.assertEqual(gate.invitations(self.db), [])

    def test_realtime_invitation_refresh_preserves_other_posts(self):
        previous = os.environ.get("EASYDICT_MAINTENANCE_TRIGGER")
        self.addCleanup(os.environ.pop if previous is None else os.environ.__setitem__,
                        "EASYDICT_MAINTENANCE_TRIGGER", previous)
        os.environ["EASYDICT_MAINTENANCE_TRIGGER"] = "webhook"
        inbox.kv_put(self.db, "prDiscovery", self.policy)
        inbox.kv_put(self.db, "prInvitationPending", [7])
        inbox.kv_put(self.db, "patrol", dict(realtime=True, numbers=[2]))
        inbox._upsert_item(self.db, self.issue)
        self.assertEqual(gate.refresh_invitations(self.db), [2])
        self.assertEqual(inbox.kv_get(self.db, "prInvitationPending"), [2, 7])
        inbox.kv_put(self.db, "prCommand:IC_1", "receipt")
        self.assertEqual(gate.refresh_invitations(self.db), [])
        self.assertEqual(inbox.kv_get(self.db, "prInvitationPending"), [7])

    def test_commands_allow_edited_human_comment_and_reject_quotes_or_bots(self):
        def parse(body, **values):
            self.issue["comments"] = [dict(self.command, body=body, **values)]
            return [(op, name) for _, op, name in gate.commands(self.issue, self.policy["since"])]

        self.assertEqual(parse("/invite"), [("invite", None)])
        self.assertEqual(parse("/revoke @alice"), [("revoke", "alice")])
        # Edited human comment (e.g., typo fix) is now accepted
        self.assertEqual(parse("/invite", updatedAt="2026-12-02T00:00:00Z"), [("invite", None)])
        for body in ("> /invite", "    /invite", "```\n/invite\n```", "/accept", "text\n/invite"):
            self.assertFalse(parse(body))
        self.assertFalse(parse("/invite", author={"__typename": "Bot"}))

    def test_invitation_line_requires_visible_markdown_and_one_command(self):
        def parse(body, html):
            comment = dict(self.command, body=body, bodyHTML=html)
            return [(op, name) for _, op, name in gate.commands(dict(self.issue, comments=[comment]),
                                                               self.policy["since"])]

        mention = '<a class="user-mention notranslate">@alice</a>'
        self.assertEqual(parse("谢谢！\r\n\r\n/invite @alice\r\n欢迎贡献",
                               f"<p>谢谢！</p>\n<p>/invite {mention}<br>\n欢迎贡献</p>"), [("invite", "alice")])
        self.assertEqual(parse("可以的\n/invite", "<p>可以的<br>\n/invite</p>"), [("invite", None)])
        self.assertEqual(parse("> /invite @bob\n\n/invite", "<blockquote><p>/invite @bob</p></blockquote><p>/invite</p>"),
                         [("invite", None)])
        for body, html in [
            ("~~~\n/invite\n~~~\n\n\\/invite", "<pre><code>/invite\n</code></pre><p>/invite</p>"),
            ("> 示例\n/invite\n\n\\/invite", "<blockquote><p>示例<br>/invite</p></blockquote><p>/invite</p>"),
            ("> 示例\n/invite\n\n&#47;invite", "<blockquote><p>示例<br>/invite</p></blockquote><p>/invite</p>"),
            ("/invite\n /revoke", "<p>/invite<br>/revoke</p>"),
            ("/invite\n/accept", "<p>/invite<br>/accept</p>"),
            ("> 示例\n/invite", "<blockquote><p>示例<br>\n/invite</p></blockquote>"),
            ("~~~swift\n/invite", "<pre><code>/invite\n</code></pre>"),
            ("示例\n\n    /invite", "<pre><code>/invite</code></pre>"),
            ("示例`\n/invite\n`", "<p>示例<code>/invite</code></p>"),
            ("/invite\n/invite @alice", f"<p>/invite<br>/invite {mention}</p>"),
            ("谢谢\n/revoke", "<p>谢谢<br>/revoke</p>"),
            ("请 /invite", "<p>请 /invite</p>"),
        ]:
            with self.subTest(body=body):
                self.assertFalse(parse(body, html))
        self.assertIsNone(gate.comment_command(dict(body="谢谢\n/accept", bodyHTML="<p>谢谢<br>/accept</p>")))

    def test_only_direct_owner_label_events_can_invite(self):
        owner = dict(login="tisfeng", id=25194972, type="User")
        event = dict(actor=owner, event="labeled", id=17, label={"name": "PR invited"}, created_at=self.issue["createdAt"])
        since = self.policy["since"]
        self.assertEqual(gate.label_invitation(event, since)["id"], "label:17")
        for change in (dict(actor=dict(owner, id=42)), dict(actor=dict(owner, type="Bot")),
                       dict(performed_via_github_app={"id": 1}), dict(event="unlabeled"),
                       dict(label={"name": "good first issue"}), dict(created_at="2025-01-01T00:00:00Z")):
            self.assertIsNone(gate.label_invitation(dict(event, **change), since))

    def test_removed_label_after_notification_releases_pending_without_grant(self):
        plan = dict(command="label:17", op="invite", at=self.issue["createdAt"], uid=33)
        pending = dict(item=self.issue, plan=plan, token="t", body="Welcome")
        inbox.kv_put(self.db, "prPending:2", pending)
        comment = dict(body="Welcome\n\n<!-- pr-admission:t -->", url="receipt",
                       author={"login": "easydict-bot", "__typename": "Bot"})
        live = dict(self.issue, comments=[comment])
        result = gate.reconcile(self.db, live, pending)
        self.assertEqual(result["op"], "superseded")
        self.assertEqual(inbox.kv_get(self.db, "prCommand:label:17"), "receipt")
        for key in ("prPending:2", "prGrant:2:33", "prLabelChecked:2"):
            self.assertIsNone(inbox.kv_get(self.db, key))

    def test_label_queue_is_independent_of_recognition_and_comment_commands(self):
        self.issue.update(comments=[], labels=[dict(name="good first issue")])
        inbox._upsert_item(self.db, self.issue)
        self.assertEqual(gate.queue(self.db, self.policy), [])
        self.issue["labels"].append(dict(name="PR invited"))
        inbox._upsert_item(self.db, self.issue)
        self.assertEqual(gate.queue(self.db, self.policy), [2])
        for op in ("label", "unlabel"):
            with self.assertRaisesRegex(ValueError, "admission"):
                inbox.guard(self.db, self.issue, dict(op=op, value="PR invited"))
        inbox.kv_put(self.db, "prLabelChecked:2", self.issue["updatedAt"])
        self.assertEqual(gate.queue(self.db, self.policy), [])
        self.issue.update(labels=[], updatedAt="2026-12-05T00:00:00Z")
        inbox.kv_put(self.db, "prGrant:2:33", dict(command="label:17", op="invite", at=self.issue["createdAt"]))
        self.assertIsNone(gate.grant(self.db, self.issue, 33, datetime(2026, 12, 5, tzinfo=timezone.utc)))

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
