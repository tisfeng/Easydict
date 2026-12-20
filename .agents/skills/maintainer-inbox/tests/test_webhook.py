import hashlib
import hmac
import json
import unittest
from uuid import uuid4

from test_inbox import inbox
import webhook_relay as relay
import workflow


class WebhookTests(unittest.TestCase):
    def test_signed_delivery_replay_and_filter(self):
        db = relay.connect(":memory:")
        self.addCleanup(db.close)
        data = dict(repository=dict(full_name=inbox.REPO, id=566323731),
                    sender=dict(login="author"), issue=dict(number=10))
        raw = json.dumps(data).encode()
        signature = "sha256=" + hmac.new(b"test", raw, hashlib.sha256).hexdigest()
        key = str(uuid4())
        with self.assertRaises(PermissionError):
            relay.deliver(db, "issues", key, raw + b" ", signature, b"test")
        self.assertFalse(relay.pending(db))
        for _ in range(2):
            relay.deliver(db, "issues", key, raw, signature, b"test")
        self.assertEqual(relay.pending(db), [dict(id=key, event="issues", numbers=[10])])
        data["sender"]["login"] = "easydict-bot[bot]"
        self.assertFalse(relay.select("issue_comment", data))
        data["repository"]["id"] = 1
        with self.assertRaises(ValueError):
            relay.select("issues", data)

    def test_delivery_requires_matching_successful_patrol(self):
        db = relay.connect(":memory:")
        self.addCleanup(db.close)
        inbox.init_db(db)
        event = dict(ids=[str(uuid4())], numbers=[10], scan=False, wake=uuid4().hex)
        inbox.kv_put(db, "webhook", event)
        inbox.kv_put(db, "lastFullStart", int(workflow.time.time()))
        with self.assertRaises(ValueError):
            workflow.run(db, dict(op="begin", fullAfter=7200, wake="stale"))
        scheduled = workflow.run(db, dict(op="begin", fullAfter=7200))
        self.assertNotIn("deliveries", scheduled)
        workflow.run(db, dict(op="end", id=scheduled["id"], completed=True))
        for success, handled in ((False, [10]), (True, []), (True, [10])):
            run = workflow.run(db, dict(op="begin", fullAfter=7200, wake=event["wake"]))
            self.assertEqual(run["numbers"], [10])
            self.assertIn("busy", workflow.run(db, dict(op="begin", fullAfter=7200)))
            workflow.run(db, dict(op="end", id=run["id"], completed=success, handled=handled))
            self.assertEqual(bool(inbox.kv_get(db, "webhook").get("completed")), success and bool(handled))
