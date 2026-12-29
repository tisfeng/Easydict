import unittest
from unittest.mock import patch

from test_inbox import inbox, make_item
import pr_review


class ReviewDecision(unittest.TestCase):
    def setUp(self):
        self.pr = make_item(5, kind="pullRequest")
        self.ev = dict(scores=dict.fromkeys(pr_review.WEIGHTS, 5), risk="isolated-fix",
                       reason="single parser", alternative="rewrite", blockers=[], before="lost", after="kept",
                       scenarios=[dict(input="partial", expected="kept", actual="kept", status="pass")],
                       **dict.fromkeys(pr_review.WEIGHTS, "checked"))

    def test_average_cannot_hide_blocker_or_weak_dimension(self):
        for score, route in ((3, "improve"), (2, "reassess"), (True, "complete_report"), (4, "candidate")):
            self.ev["scores"]["verification"] = score
            self.assertEqual(pr_review.assess(self.ev)["route"], route)
        self.assertEqual(pr_review.assess(self.ev)["total"], 4.8)
        for changes, route in ((dict(blockers=["regression"]), "improve"), (dict(before=""), "validate"),
                               (dict(scenarios=[]), "validate"), (dict(risk="security"), "manual")):
            self.assertEqual(pr_review.assess(dict(self.ev, **changes))["route"], route)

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
