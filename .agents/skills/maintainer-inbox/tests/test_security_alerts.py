import json
import sqlite3
import unittest
from uuid import uuid4

from test_inbox import inbox
import security_alerts as security
import webhook_listener
import webhook_relay


class SecurityTests(unittest.TestCase):
    def setUp(self):
        self.db = sqlite3.connect(":memory:")
        self.addCleanup(self.db.close)
        inbox.init_db(self.db)

    def dependency(self, n, severity="high", path="website/package-lock.json"):
        return security.normalize("dependabot", dict(
            number=n, state="open", html_url="private", updated_at="2026-12-30",
            dependency=dict(package=dict(name="domutils", ecosystem="npm"), manifest_path=path, scope="runtime"),
            security_advisory=dict(severity=severity, description="excluded"),
            security_vulnerability=dict(first_patched_version=dict(identifier="4.1.0"))))

    def test_grouping_reopens_in_same_thread_and_respects_dismissal(self):
        rows = [self.dependency(50, "medium"), self.dependency(55), self.dependency(56, path="other")]
        group = rows[0]["group"]
        tasks = security.reconcile({}, rows)
        self.assertEqual(len(tasks), 2)
        self.assertEqual(tasks[group]["priority"], 1)
        inbox.kv_put(self.db, "securityLedger", dict(tasks=tasks, alerts={r["key"]: r for r in rows}))
        req = dict(group=group, revision=tasks[group]["revision"], thread=str(uuid4()),
                   step="working", evidence="build only", priority=2)
        security.run(self.db, req)
        with self.assertRaises(ValueError):
            security.run(self.db, dict(req, thread=str(uuid4())))
        saved = security.status(self.db)
        self.assertNotIn("excluded", json.dumps(saved))
        old = security.reconcile(saved["tasks"], reversed(rows))
        self.assertEqual(old[group]["priority"], 2)
        closed = security.reconcile(old, [dict(r, state="dismissed") for r in rows])
        self.assertEqual(closed[group]["step"], "closed")
        again = security.reconcile(closed, rows)
        self.assertEqual(again[group]["step"], "assess")
        self.assertEqual(again[group]["thread"], req["thread"])
        changed = security.reconcile(old, [dict(rows[0], group="new-patch")])
        self.assertEqual(changed["new-patch"]["thread"], req["thread"])
        self.assertEqual(changed["new-patch"]["step"], "assess")

    def test_pending_merge_preserves_candidates_on_update(self):
        first, second = self.dependency(1), self.dependency(2, path="other")
        tasks = security.reconcile({}, [first, second])
        for task in tasks.values():
            task.update(thread=str(uuid4()), step="working")
        together = [first, dict(second, group=first["group"])]
        merged = security.reconcile(tasks, together)
        together[0]["updated"] = "2027-01-01"
        current = security.reconcile(merged, together)[first["group"]]
        self.assertEqual(current["step"], "decision")
        self.assertCountEqual(current["candidates"], tasks.values())

    def test_security_delivery_never_becomes_issue_or_branch_work(self):
        data = dict(repository=dict(id=566323731, full_name=inbox.REPO), alert=dict(number=12))
        rows = [dict(id=str(uuid4()), event=e, numbers=webhook_relay.select(e, data))
                for e in webhook_relay.SECURITY]
        batch = webhook_listener.batch(rows)
        self.assertTrue(batch["security"])
        self.assertFalse(batch["scan"])
        self.assertEqual(batch["numbers"], [])
        rows.append(dict(id=str(uuid4()), event="issues", numbers=[12]))
        mixed = webhook_listener.batch(rows)
        self.assertTrue(mixed["security"])
        self.assertEqual(mixed["numbers"], [12])
        self.assertEqual(mixed["events"]["12"], ["issues"])
        self.assertEqual(len(mixed["ids"]), 3)
        rows.append(dict(id=str(uuid4()), event="push", numbers=[0]))
        self.assertTrue(webhook_listener.batch(rows)["scan"])
