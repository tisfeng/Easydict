import sqlite3
import unittest

from test_inbox import inbox, make_item
import workflow


class RefactorTests(unittest.TestCase):
    def test_conflict_wave_and_revisions(self):
        db = sqlite3.connect(":memory:")
        self.addCleanup(db.close)
        inbox.init_db(db)
        rows = []
        for n in range(1, 6):
            row = dict(make_item(n, kind="pullRequest"), headRefOid=str(n) * 40, baseRefName="dev",
                       baseRef=dict(target=dict(oid="a" * 40)), mergeable="CONFLICTING")
            inbox._upsert_item(db, row)
            rows.append(row)

        def scan():
            group = [dict(number=r["number"], head=r["headRefOid"], base=r["baseRef"]["target"]["oid"],
                          version=inbox.summary(db, r["number"])["version"]) for r in rows]
            return workflow.refactor_report(db, rows, {"conflict": group})["pending"]

        self.assertEqual(len(scan()), 5)
        req = dict(scan()[0], route="port", reason="new controller")
        workflow.record_refactor(db, 1, req)
        for row in rows:
            row["baseRef"] = dict(target=dict(oid="c" * 40))
        self.assertEqual(len(scan()), 4)
        state = inbox.kv_get(db, "refactorPatrol")
        self.assertEqual(state["fromBase"], "a" * 40 + "~5")
        self.assertEqual(state["reviewed"]["1"]["route"], "port")
        rows[1]["mergeable"] = "MERGEABLE"
        self.assertEqual(len(scan()), 4)
        rows[0]["headRefOid"] = "b" * 40
        self.assertEqual(len(scan()), 5)
        with self.assertRaises(ValueError):
            workflow.record_refactor(db, 1, req)
