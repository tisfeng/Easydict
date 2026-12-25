"""Review evidence and reminder lifecycle through the local inbox."""
import sqlite3
import unittest
from unittest.mock import patch

from test_inbox import inbox, make_item
import workflow


class ClosureChecks(unittest.TestCase):
    def setUp(self):
        self.db = sqlite3.connect(":memory:")
        inbox.init_db(self.db)
        self.addCleanup(self.db.close)
        self.pr = dict(make_item(9, kind="pullRequest"), title="Styles", body="Refs #8", commits={"totalCount": 1})
        self.sync()

    def sync(self, **changes):
        self.pr.update(changes)
        inbox._upsert_item(self.db, self.pr)
        self.version = inbox.fingerprint(self.pr, True)

    def request(self, op, **fields):
        return workflow.run(self.db, dict(number=9, version=self.version, op=op, **fields))

    def check(self, message="Styles", **changes):
        def page(nodes):
            return dict(totalCount=len(nodes), nodes=nodes, pageInfo={"hasNextPage": False})
        remote = dict(self.pr, commits=page([dict(commit=dict(oid=self.pr["headRefOid"], message=message))]),
                      closingIssuesReferences=page(self.pr["closingIssuesReferences"]))
        with patch.object(inbox, "query", return_value={"pullRequest": dict(remote, **changes)}):
            return self.request("closure-check")

    def status(self):
        return workflow.audit(self.db)["issueClosureChecks"].get(9)

    def test_edit_push_dedup_and_recurrence(self):
        self.assertEqual(self.status(), "check")
        self.assertEqual(self.check()["action"], "clear")
        self.assertIsNone(self.status())
        self.sync(body="Fixes #8")
        self.assertEqual(self.status(), "check")
        self.assertEqual(self.check()["action"], "notice")
        self.sync(body="Refs #8", headRefOid="deadbeef")
        evidence = self.check("Styles\n\nCloses #8")
        self.assertEqual(evidence["matches"][0]["line"], 3)
        notes = inbox.human_inputs(self.db, self.pr)
        inbox.kv_put(self.db, "direction:9", dict(action="assessed", snapshot=inbox.digest(notes)))
        action = self.request("closure-notice", targets=evidence["unnotified"])[0]["action"]
        self.assertEqual(action["sender"], "easydict-bot")
        self.assertIn("deadbeef", action["value"])
        self.assertEqual(self.request("closure-notice", targets=evidence["unnotified"])[0]["action"]["token"], action["token"])
        comment = dict(body=action["value"], author={"login":"alice"}, url="reply")
        self.sync(comments=[comment])
        self.assertEqual(self.status(), "notice")
        comment["author"] = {"login":"easydict-bot", "__typename":"Bot"}
        self.sync(comments=[comment], headRefOid="cafe")
        self.assertEqual(self.check("Closes #8")["action"], "notified")
        with self.assertRaisesRegex(ValueError, "No actionable"):
            self.request("closure-notice", targets=evidence["unnotified"])
        self.sync(headRefOid="abcd")
        self.assertEqual(self.check()["action"], "clear")
        self.sync(title="Fixes #8")
        self.assertEqual(self.check()["action"], "notice")

    def test_only_reviewed_targets_are_included(self):
        self.sync(body="Fixes #8 and resolves Other/Project#5")
        evidence = self.check()
        local, foreign = evidence["unnotified"]
        notes = inbox.human_inputs(self.db, self.pr)
        inbox.kv_put(self.db, "direction:9", dict(action="assessed", snapshot=inbox.digest(notes)))
        for invalid in ([], ["other/project#77"]):
            with self.assertRaisesRegex(ValueError, "Select verified"):
                self.request("closure-notice", targets=invalid)
        action = self.request("closure-notice", targets=[foreign])[0]["action"]
        body = action["value"]
        self.assertIn("other/project/issues/5", body)
        self.assertNotIn("issues/8", body)
        self.assertNotIn("正式版", body)
        self.sync(comments=[dict(body=body, author={"login": "easydict-bot", "__typename": "Bot"}, url="receipt")])
        self.assertEqual(self.check()["unnotified"], [local])

    def test_protected_stale_incomplete_and_examples(self):
        with self.assertRaisesRegex(ValueError, "changed"):
            self.check(title="New title")
        self.assertEqual(self.status(), "check")
        self.assertEqual(self.check(None)["action"], "incomplete")
        self.sync(body="Example: `Closes #8`")
        self.assertEqual(self.check()["action"], "review")
        self.sync(closingIssuesReferences=[dict(id="id", number=8, repository=dict(nameWithOwner=inbox.REPO),
                                               url="https://github.com/tisfeng/Easydict/issues/8")])
        self.assertEqual(self.check()["action"], "notice")
        self.sync(labels=[dict(name="manual review")])
        self.assertIsNone(self.status())
        for op in ("closure-notice", "closure-check"):
            with self.assertRaisesRegex(ValueError, "unprotected"):
                self.request(op)
