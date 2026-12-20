import sqlite3
import os
import tempfile
import unittest

from test_inbox import inbox, make_item
import conflict
import repair
import workflow


class RepairTests(unittest.TestCase):
    def test_repair_stays_in_pr_and_requires_synchronized_parent(self):
        with tempfile.TemporaryDirectory() as repo:
            original = os.getcwd()
            os.chdir(repo)
            try:
                git = conflict.git
                git("init", "-q")
                os.mkdir("Easydict")

                def change(path, text):
                    with open("Easydict/" + path, "w") as stream:
                        stream.write(text)
                    git("add", "Easydict")
                    return git("write-tree").decode().strip()

                def commit(tree, *args):
                    return git("-c", "user.name=Test", "-c", "user.email=test@example.org",
                               "commit-tree", tree, *args, "-m", "test").decode().strip()

                change("Other.swift", "original")
                base = commit(change("View.swift", "before"))
                head = commit(change("View.swift", "after"), "-p", base)
                tree = change("View.swift", "fixed")
                self.assertEqual(repair.candidate(head, base, tree)["paths"], ["Easydict/View.swift"])
                with self.assertRaises(ValueError):
                    repair.candidate(head, commit(tree, "-p", base), tree)
                with self.assertRaises(ValueError):
                    repair.candidate(head, base, change("Other.swift", "unrelated"))
            finally:
                os.chdir(original)

    def test_pending_ui_cannot_be_waived_by_request(self):
        with self.assertRaisesRegex(ValueError, "Pending UI"):
            repair.require_evidence({"uiRequired": False}, True)

    def test_old_author_label_requires_reassessment(self):
        db = sqlite3.connect(":memory:")
        self.addCleanup(db.close)
        inbox.init_db(db)
        pr = dict(make_item(2, kind="pullRequest"), isDraft=False, labels=[dict(name="needs author")])
        inbox._upsert_item(db, pr)
        self.assertEqual(workflow.next_action(db, pr), ("assess_repair", "bot"))
        with self.assertRaisesRegex(ValueError, "author is required"):
            inbox.record(db, "decide", [dict(number=2, state="author", reason="missing translation",
                         progress="unchanged", version=inbox.fingerprint(pr, True))])
