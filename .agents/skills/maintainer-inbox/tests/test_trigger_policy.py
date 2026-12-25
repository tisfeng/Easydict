import json
import os
import sqlite3
import unittest

from test_inbox import inbox, make_item
import coordination
import policy
import workflow


class TriggerPolicyTests(unittest.TestCase):
    def setUp(self):
        self.db = sqlite3.connect(":memory:")
        inbox.init_db(self.db)
        self.addCleanup(self.db.close)
        for key in ("EASYDICT_MAINTENANCE_TRIGGER", "EASYDICT_MAINTENANCE_SCOPE"):
            if key in os.environ:
                self.addCleanup(os.environ.__setitem__, key, os.environ[key])
            else:
                self.addCleanup(os.environ.pop, key, None)
        self.pr = make_item(1, kind="pullRequest")
        self.pr.update(labels=[dict(name=coordination.MANUAL)])
        inbox._upsert_item(self.db, self.pr, fetched=True)
        self.db.commit()
        os.environ["EASYDICT_MAINTENANCE_TRIGGER"] = "manual"
        os.environ["EASYDICT_MAINTENANCE_SCOPE"] = "1:threads"

    def test_scope_is_not_a_persistent_unlock(self):
        self.assertIsNone(inbox.restriction(self.db, self.pr, "threads"))
        self.assertTrue(inbox.protected(self.db, self.pr))
        self.assertTrue(inbox.restriction(self.db, self.pr, "close"))
        self.assertTrue(inbox.restriction(self.db, dict(self.pr, number=2), "threads"))
        for trigger in ("scheduled", "webhook", "auto", "daily", ""):
            os.environ["EASYDICT_MAINTENANCE_TRIGGER"] = trigger
            self.assertTrue(inbox.restriction(self.db, self.pr, "threads"))

    def test_failed_operation_keeps_decision_but_rolls_back_work(self):
        inbox.kv_put(self.db, "manualHold:1", True)
        self.db.commit()
        with self.assertRaises(ValueError):
            with policy.audit(self.db, "threads"):
                inbox.kv_put(self.db, "partial", True)
                inbox.guard(self.db, self.pr, {}, operation="threads")
        self.assertFalse(inbox.kv_get(self.db, "partial"))
        row = json.loads(self.db.execute("SELECT entry_json FROM maintenance_log").fetchone()[0])
        self.assertEqual((row["trigger"], row["result"], row["reason"]), ("manual", "blocked", "no bot/manualHold"))

    def test_preview_requires_new_manual_scope_even_after_sync(self):
        os.environ["EASYDICT_MAINTENANCE_SCOPE"] = "1:comment"
        entry = dict(number=1, op="comment", value="已修复缓存问题。", purpose="result",
                     version=inbox.fingerprint(self.pr, True))
        token = inbox.preview(self.db, [entry])[0]["action"]["token"]
        inbox._upsert_item(self.db, self.pr, fetched=True)
        os.environ["EASYDICT_MAINTENANCE_TRIGGER"] = "webhook"
        with self.assertRaisesRegex(ValueError, "matching authority"):
            inbox.apply_one(self.db, token)

    def test_automatic_task_cannot_take_manual_reservation(self):
        os.environ["EASYDICT_MAINTENANCE_SCOPE"] = "1:development"
        req = dict(number=1, role="development")
        self.assertFalse(workflow.run(self.db, dict(req, op="reserve"))["mechanicalOnly"])
        os.environ["EASYDICT_MAINTENANCE_TRIGGER"] = "scheduled"
        with self.assertRaisesRegex(ValueError, "take over"):
            workflow.run(self.db, dict(req, op="cancel-reservation", confirmed_not_started=True))

    def test_settling_does_not_hide_human_pause(self):
        inbox.kv_put(self.db, "settling", {"1": 9999999999})
        self.assertIsNone(inbox.restriction(self.db, self.pr, "threads"))
        inbox.kv_put(self.db, "direction:1", dict(action="paused", snapshot=inbox.digest([])))
        self.assertEqual(inbox.restriction(self.db, self.pr, "threads"), "paused")
        self.pr["comments"].append(dict(author=dict(login="tisfeng", __typename="User"),
                                        body="暂停", url="owner", updatedAt=inbox.now_iso()))
        self.assertEqual(inbox.restriction(self.db, self.pr, "threads"), "owner-review")

    def test_conflict_label_does_not_borrow_thread_scope(self):
        with self.assertRaisesRegex(ValueError, "outside manual scope"):
            inbox.guard(self.db, self.pr, dict(op="label", value=inbox.CONFLICT))
