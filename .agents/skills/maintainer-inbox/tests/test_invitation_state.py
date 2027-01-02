"""Issue scheduling after a verified contributor invitation."""
from datetime import datetime, timedelta, timezone
import os
import sqlite3
import unittest

from test_inbox import inbox, make_item
import invitation_state as handoff
import pr_admission
import workflow


class InvitationStateTests(unittest.TestCase):
    def setUp(self):
        self.db = sqlite3.connect(":memory:")
        inbox.init_db(self.db)
        self.addCleanup(self.db.close)
        self.item = make_item(2)
        self.item["title"] = "Word text selection"
        self.now = datetime.now(timezone.utc).replace(microsecond=0)
        self.invite(12, "alice")
        self.labels("investigating", inbox.UI_LABEL)

    def labels(self, *names):
        self.item["labels"] = [dict(name=n) for n in ("P1", "bug", *names)]
        inbox._upsert_item(self.db, self.item)

    def invite(self, uid, user):
        at = self.now.strftime("%Y-%m-%dT%H:%M:%SZ")
        command = f"IC_{uid}"
        self.item["comments"].append(dict(id=command, authorAssociation="OWNER", body="/invite @" + user,
                                          createdAt=at, updatedAt=at, author=dict(login="tisfeng", __typename="User")))
        inbox.kv_put(self.db, f"prGrant:2:{uid}", dict(command=command, uid=uid, login=user, op="invite", at=at))
        inbox.kv_put(self.db, "prCommand:" + command, "https://github.com/tisfeng/Easydict/issues/2#issuecomment-1")

    def test_owner_delivery_recovers_only_the_matching_invitation(self):
        note = self.item["comments"][0]
        note.update(url=self.item["url"] + "#issuecomment-42", body="我们先提交 PR，请帮忙校对。\n/invite @alice",
                    bodyHTML="<p>我们先提交 PR，请帮忙校对。<br>/invite @alice</p>")
        self.labels(inbox.AWAITING_PR)
        handoff.record(self.db, self.item, handoff.projection(self.db, self.item, self.now))
        inbox.coord.record_direction(self.db, self.item, dict(action="accepted", source=note["url"],
                                                             ownerGoal="deliver-pr"), False)
        self.assertEqual(pr_admission.refresh_invitations(self.db), [2])
        plan = handoff.projection(self.db, self.item, self.now)
        self.assertEqual(plan["target"], "needs triage")
        self.labels(plan["target"])
        handoff.record(self.db, self.item, plan)
        self.assertEqual(pr_admission.refresh_invitations(self.db), [])
        self.assertFalse(inbox.awaiting_pr(self.db, self.item))
        inbox.end_owner_goal(self.db, self.item, "delivered")
        self.assertEqual(pr_admission.refresh_invitations(self.db), [])
        self.assertEqual(inbox.kv_get(self.db, "prGrant:2:12")["command"], "IC_12")
        self.invite(13, "bob")
        other = handoff.projection(self.db, self.item, self.now)
        self.assertEqual([t["uid"] for t in other["invitations"]], [13])
        note["body"] = "/invite @alice"
        self.assertEqual(len(handoff.projection(self.db, self.item, self.now)["invitations"]), 2)

    def test_partial_handoff_and_expiration(self):
        inbox.kv_put(self.db, "uiPending:2", dict(reason="Word", evidence="paste"))
        self.assertEqual(pr_admission.refresh_invitations(self.db), [2])
        self.assertNotIn(2, list(inbox.verification_candidates(self.db)))
        self.labels("investigating", inbox.AWAITING_PR, inbox.UI_LABEL)
        plan = handoff.projection(self.db, self.item, self.now)
        with self.assertRaises(ValueError):
            handoff.record(self.db, self.item, plan)
        self.labels(inbox.AWAITING_PR)
        handoff.record(self.db, self.item, plan)
        self.assertEqual(pr_admission.refresh_invitations(self.db), [])
        self.assertEqual(workflow.issue_progress(self.db)[2]["action"], "await_pr")
        self.assertIsNone(inbox.kv_get(self.db, "uiPending:2"))
        self.assertEqual(inbox.latest_decision(self.db, 2)["previousUI"]["evidence"], "paste")
        self.assertIn(2, workflow.digest(self.db)["invitedIssues"])
        expired = handoff.projection(self.db, self.item, self.now + timedelta(days=30))
        self.assertEqual(expired["target"], "needs triage")
        self.labels("needs triage")
        handoff.record(self.db, self.item, expired)
        self.assertIsNone(inbox.kv_get(self.db, "uiPending:2"))

    def test_multi_invitee_withdrawal_usage_and_close(self):
        self.invite(13, "bob")
        plan = handoff.projection(self.db, self.item, self.now, decline="IC_12")
        self.assertEqual([t["uid"] for t in plan["invitations"]], [13])
        inbox.kv_put(self.db, "prGrant:2:12", dict(command="revoked", op="revoke"))
        self.labels(inbox.AWAITING_PR)
        handoff.record(self.db, self.item, plan)
        inbox.kv_put(self.db, "prUsed:IC_13", 11)
        inbox.kv_put(self.db, "issuePR:2:11", dict(coverage="direct"))
        pr = make_item(11, kind="pullRequest")
        inbox._upsert_item(self.db, pr)
        linked = handoff.projection(self.db, self.item, self.now)
        self.assertEqual(linked["target"], "in progress")
        self.labels("in progress")
        handoff.record(self.db, self.item, linked)
        inbox._upsert_item(self.db, dict(pr, state="CLOSED"))
        previous = os.environ.get("EASYDICT_MAINTENANCE_TRIGGER")
        self.addCleanup(os.environ.pop if previous is None else os.environ.__setitem__,
                        "EASYDICT_MAINTENANCE_TRIGGER", previous)
        os.environ["EASYDICT_MAINTENANCE_TRIGGER"] = "webhook"
        inbox.kv_put(self.db, "patrol", dict(realtime=True, numbers=[11]))
        self.assertEqual(pr_admission.refresh_invitations(self.db), [])
        for key in ("prHandoffPending", "prInvitationPending"):
            self.assertIn(2, inbox.kv_get(self.db, key))
        self.assertEqual(handoff.projection(self.db, self.item, self.now)["target"], "needs triage")
        inbox._upsert_item(self.db, dict(pr, state="MERGED"))
        self.assertEqual(handoff.projection(self.db, self.item, self.now)["merged"], [11])

    def test_merged_before_handoff_ends_wait(self):
        self.labels(inbox.AWAITING_PR)
        handoff.record(self.db, self.item, handoff.projection(self.db, self.item, self.now))
        inbox.kv_put(self.db, "prUsed:IC_12", 11)
        inbox.kv_put(self.db, "issuePR:2:11", dict(coverage="direct"))
        inbox._upsert_item(self.db, dict(make_item(11, kind="pullRequest"), state="MERGED"))
        plan = handoff.projection(self.db, self.item, self.now)
        self.assertEqual(plan["merged"], [11])
        self.labels("in progress")
        handoff.record(self.db, self.item, plan)
        self.assertFalse(handoff.changed(self.db, self.item, plan))
        changes = handoff.daily(self.db, inbox.today())[2]["changes"]
        self.assertEqual(len(changes), 2)
        self.assertEqual(changes[-1]["previous"], changes[0]["current"])
        self.assertEqual(changes[-1]["current"], [])

    def test_trusted_pr_merged_without_consuming_ticket(self):
        pr = dict(make_item(11, kind="pullRequest"), state="MERGED",
                  body="## 关联 Issue / Linked Issues\n- #2", mergedAt=self.now.strftime("%Y-%m-%dT%H:%M:%SZ"))
        inbox._upsert_item(self.db, pr)
        inbox.kv_put(self.db, "prAdmitted:11", dict(reason="trusted"))
        self.assertIsNone(handoff.projection(self.db, self.item, self.now))
        inbox.kv_put(self.db, "issuePR:2:11", dict(coverage="direct"))
        plan = handoff.projection(self.db, self.item, self.now)
        self.assertEqual(plan["target"], "in progress")
        self.assertEqual(plan["merged"], [11])
        self.assertEqual(plan["invitations"], [])

    def test_existing_work_and_protection_win(self):
        for label in ("no bot", "in progress", "fixed in next release"):
            self.labels(label)
            self.assertIsNone(handoff.projection(self.db, self.item, self.now))
        self.labels("investigating")
        inbox.kv_put(self.db, "heavy", [2])
        self.assertIsNone(handoff.projection(self.db, self.item, self.now))
        inbox.kv_put(self.db, "heavy", [])
        pr = make_item(11, kind="pullRequest")
        pr["body"] = "## 关联 Issue / Linked Issues\n- #2"
        inbox._upsert_item(self.db, pr)
        self.assertIsNone(handoff.projection(self.db, self.item, self.now))
