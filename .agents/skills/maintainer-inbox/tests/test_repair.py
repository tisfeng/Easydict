import sqlite3
import os
import tempfile
import unittest

from unittest import mock

from test_inbox import inbox, make_item
import conflict
import repair
import workflow


class RepairTests(unittest.TestCase):
    def test_repair_allows_source_edits_and_new_tests_and_blocks_unsafe_paths(self):
        with tempfile.TemporaryDirectory() as repo:
            original = os.getcwd()
            os.chdir(repo)
            try:
                git = conflict.git
                git("init", "-q")
                os.mkdir("Easydict")
                os.mkdir("EasydictTests")
                os.mkdir(".github")

                def change(relpath, text):
                    with open(relpath, "w") as stream:
                        stream.write(text)
                    git("add", relpath)
                    return git("write-tree").decode().strip()

                def commit(tree, *args):
                    return git("-c", "user.name=Test", "-c", "user.email=test@example.org",
                               "commit-tree", tree, *args, "-m", "test").decode().strip()

                change("Easydict/Other.swift", "original")
                base = commit(change("Easydict/View.swift", "before"))
                head = commit(change("Easydict/View.swift", "after"), "-p", base)
                tree = change("Easydict/View.swift", "fixed")
                self.assertEqual(repair.candidate(head, base, tree)["paths"], ["Easydict/View.swift"])
                # Unsynchronized parent still blocked
                with self.assertRaises(ValueError):
                    repair.candidate(head, commit(tree, "-p", base), tree)
                # Companion source file and new test file are now allowed
                tree_companion = change("Easydict/Other.swift", "updated")
                self.assertIn("Easydict/Other.swift", repair.candidate(head, base, tree_companion)["paths"])
                tree_test = change("EasydictTests/NewRepairTests.swift", "import XCTest\n")
                self.assertIn("EasydictTests/NewRepairTests.swift", repair.candidate(head, base, tree_test)["paths"])
                # Security / workflow paths remain blocked
                with self.assertRaises(ValueError):
                    repair.candidate(head, base, change(".github/ci.yml", "evil: true\n"))
            finally:
                os.chdir(original)

    def test_pending_ui_cannot_be_waived_by_request(self):
        os.environ["EASYDICT_MAINTENANCE_TRIGGER"] = "webhook"
        self.addCleanup(os.environ.pop, "EASYDICT_MAINTENANCE_TRIGGER", None)
        with self.assertRaisesRegex(ValueError, "Pending UI"):
            repair.require_evidence({"uiRequired": False}, True)
        os.environ["EASYDICT_MAINTENANCE_TRIGGER"] = "manual"
        req = dict(uiRequired=False, risk="low", riskReason="logic only", validation="unit tests",
                   independentReview="reviewed", reproduction="reproduced", build="passed")
        self.assertFalse(repair.require_evidence(req, True)["uiRequired"])
        with self.assertRaisesRegex(ValueError, "uiVerification"):
            repair.require_evidence(dict(req, uiRequired=True), True)

    def test_quiet_hours_allows_non_ui_repair_and_blocks_ui_repair(self):
        base_req = dict(
            risk="low",
            riskReason="small fix",
            validation="unit tests pass",
            independentReview="reviewed",
            reproduction="reproduced",
            build="xcodebuild ok",
        )
        with mock.patch.object(repair, "mode", return_value="quiet"):
            res = repair.require_evidence(dict(base_req, uiRequired=False), False)
            self.assertFalse(res["uiRequired"])
            with self.assertRaisesRegex(ValueError, "normal mode"):
                repair.require_evidence(dict(base_req, uiRequired=True, uiVerification="checked"), False)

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
