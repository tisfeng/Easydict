from pathlib import Path
import sqlite3
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from test_inbox import inbox, make_item
import pr_review


class BaseSync(unittest.TestCase):
    def test_localization_registration_is_not_a_build_setting_change(self):
        before = 'knownRegions = (\n  en,\n  "zh-Hans",\n);\n'
        after = before.replace(");", "  th,\n);")
        self.assertTrue(pr_review.region_only(before, after))
        self.assertFalse(pr_review.region_only(before, after + "shellScript = test;"))
        self.assertFalse(pr_review.region_only(before, after.replace("en,", "fr,")))

    def test_only_exact_automatic_merges_reuse_review(self):
        with tempfile.TemporaryDirectory() as folder:
            def git(*args):
                return subprocess.check_output(["git", "-C", folder, "-c", "user.name=Test",
                    "-c", "user.email=test@example.org", "-c", "commit.gpgsign=false", *args]).decode().strip()

            def commit(text):
                Path(folder, "shared").write_text(text)
                git("add", "shared")
                git("commit", "-qm", "change")
                return git("rev-parse", "HEAD")

            git("init", "-q")
            source = "one\ntwo\nthree\nfour\nfive\n"
            base = commit(source)
            for i in range(14):
                head = commit(source + f"feature {i}\n")
            git("checkout", "-q", "--detach", base)
            first = commit("prefix\n" + source)
            git("checkout", "-q", "--detach", base)
            Path(folder, "other").write_text("independent")
            git("add", "other")
            git("commit", "-qm", "unrelated")
            unrelated = git("rev-parse", "HEAD")
            git("checkout", "-q", "--detach", first)
            second = commit("another\nprefix\n" + source)
            git("checkout", "-q", "--detach", head)
            git("merge", "-q", "--no-edit", first)
            parent = git("rev-parse", "HEAD")
            git("merge", "-q", "--no-edit", second)
            clean = git("rev-parse", "HEAD")
            # Same parents, but the merge silently discards the base update.
            edited = git("commit-tree", parent + "^{tree}", "-p", parent, "-p", second, "-m", "edited")
            author = commit("another\nprefix\n" + source + "feature \n")
            with patch.dict("os.environ", GIT_DIR=str(Path(folder, ".git")), GIT_WORK_TREE=folder):
                self.assertEqual(pr_review.incremental(head, base, clean, second), "impact_review")
                proof = dict(pr_review.integration(head, unrelated), impact="unrelated", verification="checked")
                pr_review.verify_integration(head, unrelated, proof)
                with self.assertRaises(ValueError):
                    pr_review.verify_integration(head, unrelated, dict(proof, tree="wrong"))
                overlap = dict(pr_review.integration(head, first), impact="reviewed", verification="checked")
                with self.assertRaisesRegex(ValueError, "Update branch"):
                    pr_review.verify_integration(head, first, overlap)
                for change in (edited, author, "0" * 40):
                    self.assertFalse(pr_review.incremental(head, base, change, second))
                self.assertFalse(pr_review.incremental(head, base, clean, first))
                self.assertFalse(pr_review.many_commits(parent, first, 15))
                db = sqlite3.connect(":memory:")
                self.addCleanup(db.close)
                inbox.init_db(db)
                owner = dict(login="tisfeng", __typename="User")
                order = dict(body="同意，做最后检查，没问题就合并。", author=owner, url="order", updatedAt="now")
                item = dict(make_item(5, kind="pullRequest"), author=owner, comments=[order],
                            headRefOid=clean, baseRefOid=second)
                proof = dict(url="order", head=clean, orderHead=head, updatedAt="now", quote=order["body"],
                             basis="explicit", conditionsMet=True, impact="reviewed")
                req = dict(action="accepted", source="order", ownerGoal="merge")
                with self.assertRaises(ValueError):
                    inbox.coord.record_direction(db, item, req, False)
                inbox.coord.record_direction(db, item, dict(req, orderHead=head, orderBase=base), False)
                inbox.coord.record_direction(db, item, dict(req, orderHead=clean, orderBase=second), False)
                self.assertTrue(pr_review.approved(item, dict(approval=proof), db=db))
                for new in (edited, author):
                    self.assertFalse(pr_review.approved(dict(item, headRefOid=new),
                                     dict(approval=dict(proof, head=new)), db=db))
                order["body"] = "暂缓合并"
                self.assertFalse(pr_review.approved(item, dict(approval=proof), db=db))
                self.assertFalse(pr_review.many_commits(clean, second, 16))
                self.assertTrue(pr_review.many_commits(clean, second, 17))
                self.assertTrue(pr_review.many_commits(edited, second, 16))
                self.assertTrue(pr_review.many_commits(author, second, 17))


class ReviewDecision(unittest.TestCase):
    def setUp(self):
        self.pr = make_item(5, kind="pullRequest")
        self.ev = dict(scores=dict.fromkeys(pr_review.WEIGHTS, 5), risk="isolated-fix",
                       reason="single parser", alternative="rewrite", blockers=[], before="lost", after="kept",
                       scenarios=[dict(input="partial", expected="kept", actual="kept", status="pass")],
                       **dict.fromkeys(pr_review.WEIGHTS, "checked"))

    def test_dependency_needs_lock_review_before_automatic_routing(self):
        ev = dict(self.ev, risk="dependency")
        self.assertEqual(pr_review.assess(ev)["route"], "validate")
        ev["dependency_tree_review"] = "Nested types removed with old bundler, existing root binding verified"
        self.assertEqual(pr_review.assess(ev)["route"], "candidate")
        ev["blockers"] = ["Unverified package source"]
        self.assertEqual(pr_review.assess(ev)["route"], "improve")

    def test_average_cannot_hide_blocker_or_weak_dimension(self):
        for score, route in ((3, "improve"), (2, "reassess"), (True, "complete_report"), (4, "candidate")):
            self.ev["scores"]["verification"] = score
            self.assertEqual(pr_review.assess(self.ev)["route"], route)
        self.assertEqual(pr_review.assess(self.ev)["total"], 4.8)
        for changes, route in ((dict(blockers=["regression"]), "improve"), (dict(before=""), "validate"),
                               (dict(scenarios=[]), "validate"), (dict(risk="security"), "manual")):
            self.assertEqual(pr_review.assess(dict(self.ev, **changes))["route"], route)

    def test_owner_approval_covers_current_product_and_implementation(self):
        review = dict(state="APPROVED", url="review", updatedAt="now",
                      author=dict(login="tisfeng", __typename="User"), commit=dict(oid="abc123"))
        proof = dict(url="review", head="abc123", updatedAt="now", basis="checked full discussion")
        self.ev.update(risk="feature", tradeoff="cost", recommendation="keep", approval=proof)
        for body in ("", "LGTM"):
            self.pr["reviews"] = [dict(review, body=body)]
            proof["quote"] = body
            self.ev["signal"] = inbox.pr_signal(self.pr)
            self.assertTrue(pr_review.candidate(self.pr, self.ev))
        for key in ("product", "implementation"):
            self.assertFalse(pr_review.approved(self.pr, dict(self.ev, approval=dict(proof, **{key: False}))))
        for change in (dict(state="DISMISSED"), dict(commit=dict(oid="old")), dict(body="LGTM if fixed"),
                       dict(author=dict(login="tisfeng", __typename="Bot")), dict(updatedAt="edited")):
            self.assertFalse(pr_review.approved(dict(self.pr, reviews=[dict(review, body="LGTM") | change]), self.ev))
        self.pr["reviews"].append(dict(review, state="CHANGES_REQUESTED", url="later"))
        self.assertFalse(pr_review.approved(self.pr, self.ev))

    def test_feature_needs_explicit_product_and_current_implementation_approval(self):
        review = dict(state="APPROVED", body="approve scope and implementation", url="review",
                      updatedAt="now", author=dict(login="maintainer", __typename="User"), commit=dict(oid="abc123"))
        self.pr["reviews"] = [review]
        proof = dict(url="review", head="abc123", updatedAt="now", implementation=True,
                     quote=review["body"], basis="both decisions explicit")
        self.ev.update(approval=proof, risk="feature", tradeoff="another option", recommendation="keep",
                       signal=inbox.pr_signal(self.pr))
        self.assertFalse(pr_review.candidate(self.pr, self.ev))
        proof["product"] = True
        with patch.object(inbox, "api", return_value=dict(permission="read")) as api:
            self.assertFalse(pr_review.candidate(self.pr, self.ev, live=True))
            api.return_value = dict(permission="write")
            self.assertTrue(pr_review.candidate(self.pr, self.ev, live=True))
        for change in (dict(state="DISMISSED"), dict(commit=dict(oid="other")), dict(updatedAt="later"),
                       dict(author=self.pr["author"]), dict(body="looks good")):
            self.assertFalse(pr_review.approved(dict(self.pr, reviews=[dict(review, **change)]), self.ev))
