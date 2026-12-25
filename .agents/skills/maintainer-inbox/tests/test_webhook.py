import hashlib
import hmac
import json
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from uuid import uuid4

from test_inbox import inbox
import webhook_relay as relay
from webhook_listener import LISTENER_FILES, authorized_event_thread, retry_slot
import workflow


class WebhookTests(unittest.TestCase):
    def test_listener_starts_from_deployed_files_only(self):
        scripts = Path(inbox.__file__).parent
        with tempfile.TemporaryDirectory() as directory:
            for name in LISTENER_FILES:
                shutil.copyfile(scripts / name, Path(directory) / name)
            subprocess.run([sys.executable, "-I", "-B", "-c", """
import sqlite3, sys
sys.path.insert(0, ".")
import webhook_listener as listener
with sqlite3.connect(":memory:") as db:
    listener.init_db(db)
    assert not listener.due(db, 0)
"""], cwd=directory, check=True)

    def test_event_dispatch_requires_separate_explicitly_authorized_thread(self):
        event, scheduled, daily, task_id = (str(uuid4()) for _ in range(4))
        config = dict(thread=event, scheduledThread=scheduled, dailyThread=daily, automation=task_id, dailyAutomation=str(uuid4()))
        report = dict(id=config["dailyAutomation"], kind="heartbeat", target_thread_id=daily)
        rule = dict(id=task_id, kind="heartbeat", status="ACTIVE", target_thread_id=scheduled,
                    prompt=f"Webhook 事件对话 ID = {event}")
        self.assertEqual(authorized_event_thread(config, rule, report), event)
        for other in (event, scheduled, str(uuid4())):
            self.assertIsNone(authorized_event_thread(config, rule, dict(report, target_thread_id=other)))
        for change in (dict(status="PAUSED"), dict(target_thread_id=event), dict(id=str(uuid4())),
                       dict(prompt=""), dict(prompt=rule["prompt"] + " revoked"),
                       dict(prompt=rule["prompt"] + f"\nWebhook 事件对话 ID = {daily}")):
            self.assertIsNone(authorized_event_thread(config, {**rule, **change}, report))
        for change in (dict(thread=str(uuid4())), dict(dailyThread=event), dict(dailyThread=scheduled)):
            self.assertIsNone(authorized_event_thread({**config, **change}, rule, report))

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

    def test_light_patrol_defers_full_until_verified_scan(self):
        db = relay.connect(":memory:")
        self.addCleanup(db.close)
        inbox.init_db(db)
        now = workflow.time.time()
        inbox.kv_put(db, "lastFullStart", int(now))
        begin = dict(op="begin", fullAfter=7200)
        scheduled = dict(begin, scheduled=True)
        light = workflow.run(db, begin)
        self.assertFalse(light["full"])
        busy = workflow.run(db, scheduled)
        slot = busy["schedule"]["pending"]
        rule = dict(rrule="FREQ=DAILY;BYHOUR=3,15;BYMINUTE=0;BYSECOND=0")
        self.assertEqual(busy["busy"], light)
        self.assertFalse(retry_slot(db, rule, now))
        workflow.run(db, dict(op="end", id=light["id"], completed=True))
        self.assertEqual(retry_slot(db, rule, now + 5), slot)
        retry = dict(begin, retrySlot=slot)
        first = workflow.run(db, retry)
        self.assertTrue(first["full"])
        self.assertEqual(workflow.run(db, scheduled)["busy"], first)
        workflow.run(db, dict(op="end", id=first["id"], completed=True))
        self.assertFalse(retry_slot(db, rule, now + 5))
        self.assertEqual(retry_slot(db, rule, now + 610), slot)
        self.assertEqual(workflow.run(db, retry)["skipped"], "cooldown")
        event = dict(ids=["a"], numbers=[10], scan=False, wake=uuid4().hex)
        inbox.kv_put(db, "webhook", event)
        ordinary = workflow.run(db, dict(begin, wake=event["wake"]))
        self.assertFalse(ordinary["full"])
        workflow.run(db, dict(op="end", id=ordinary["id"], completed=True, handled=[10]))
        self.assertFalse(retry_slot(db, rule, now + 5))
        inbox.kv_put(db, "slotCooldown", 0)
        second = workflow.run(db, retry)
        inbox.kv_put(db, "patrol", dict(second, scanned=True))
        workflow.run(db, dict(op="end", id=second["id"], completed=False))
        self.assertEqual(workflow.patrol_status(db)["pending"], slot)
        inbox.kv_put(db, "slotCooldown", 0)
        final = workflow.run(db, scheduled)
        inbox.kv_put(db, "patrol", dict(final, scanned=True))
        workflow.run(db, dict(op="end", id=final["id"], completed=True))
        self.assertEqual(workflow.run(db, retry)["skipped"], "stale")
        self.assertEqual(workflow.run(db, scheduled)["skipped"], "covered")
        self.assertIsNone(inbox.kv_get(db, "patrol"))

    def test_listener_backstop_after_sleep_and_early_heartbeat(self):
        db = relay.connect(":memory:")
        self.addCleanup(db.close)
        inbox.init_db(db)
        slot = workflow.patrol_slot(workflow.time.time())
        rule = dict(rrule="FREQ=DAILY;BYHOUR=3,15;BYMINUTE=0;BYSECOND=0")
        self.assertEqual(workflow.patrol_slot(slot - 300), slot)
        self.assertFalse(retry_slot(db, rule, slot - 1800))
        self.assertFalse(retry_slot(db, rule, slot + 599))
        self.assertEqual(retry_slot(db, rule, slot + 600), slot)
        self.assertEqual(retry_slot(db, rule, slot + 50000), slot + 43200)

    def test_full_webhook_covers_schedule_without_acknowledging_unhandled_numbers(self):
        db = relay.connect(":memory:")
        self.addCleanup(db.close)
        inbox.init_db(db)
        event = dict(ids=["a"], numbers=[10], scan=True, wake=uuid4().hex)
        inbox.kv_put(db, "webhook", event)
        begin = dict(op="begin", fullAfter=7200)
        run = workflow.run(db, dict(begin, wake=event["wake"]))
        self.assertEqual(workflow.run(db, dict(begin, scheduled=True))["busy"], run)
        inbox.kv_put(db, "patrol", dict(run, scanned=True))
        workflow.run(db, dict(op="end", id=run["id"], completed=True, handled=[]))
        self.assertFalse(inbox.kv_get(db, "webhook").get("completed"))
        self.assertEqual(workflow.run(db, dict(begin, scheduled=True))["skipped"], "covered")
