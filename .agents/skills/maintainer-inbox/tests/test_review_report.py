import sqlite3
import unittest
from unittest.mock import patch

from test_inbox import inbox, make_item
import pr_review
import review_report as report
import reviewer_invites
import workflow


class ReviewReport(unittest.TestCase):
    def setUp(self):
        self.ev = dict(scores=dict(need=5, approach=4, implementation=4, verification=4),
                       risk="complex-fix", reason="scope", alternative="other", blockers=[],
                       scenarios=[dict(input="start", expected="cursor", actual="cursor", status="pass")],
                       before="arrow", after="cursor", **dict.fromkeys(pr_review.WEIGHTS, "internal"))
        self.check = dict(name="截图", status="pass", detail="a|b\n<details> @other")
        self.public = dict(checks=[self.check] * 5, conclusion="复核通过", fix="重测并修复",
                           **dict.fromkeys(pr_review.WEIGHTS, "公开评语"))
        self.decision = dict(overview="增加离线朗读", checked="播放与回退通过", advice="merge",
                             points=[dict(name="模型", impact="增加体积", recommendation="保留内置模型")],
                             reason="首次使用无需联网", suggestion="提示回退条件")
        self.commits = dict(nodes=[dict(commit=dict(statusCheckRollup=dict(state="SUCCESS")))])

    def test_summary_is_public_and_folds_only_long_lists(self):
        body = report.render(self.ev, self.public)
        self.assertIn("**4.2/5** | ✅", body)
        self.assertIn("a&#124;b &lt;details&gt; &#64;other", body)
        self.assertNotIn("internal", body)
        self.assertNotIn("<details>", body)
        self.public["checks"].append(dict(self.check, status="optional"))
        body = report.render(self.ev, self.public)
        self.assertIn("<details>", body)
        self.assertIn("⚪", body)
        self.assertIn("技术评审通过", body)

    def test_no_false_pass(self):
        for status, icon in [("pending", "⏳"), ("risk", "⚠️"), ("fail", "❌")]:
            self.assertIn("**4.2/5** | " + icon,
                          report.render(self.ev, dict(self.public, checks=[self.check, dict(self.check, status=status)])))
        self.ev["scores"]["approach"] = 3
        self.assertIn("处理方案 | 3/5 | ❌", report.render(self.ev, self.public))
        self.ev["scores"]["approach"] = None
        self.assertIn("处理方案 | — | ⏳", report.render(self.ev, self.public))
        self.ev["scenarios"][0]["status"] = "fail"
        self.assertIn("需要修改后重新评审", report.render(self.ev, self.public))

    def test_half_scores_and_cutoffs(self):
        self.ev["scores"].update(need=5.0, approach=4.5, verification=4.5)
        body = report.render(self.ev, self.public)
        self.assertIn("需求价值 | 5/5", body)
        self.assertIn("处理方案 | 4.5/5 | ✅", body)
        self.assertIn("**4.45/5** | ✅", body)
        for value, route in [(2, "reassess"), (2.5, "improve"), (3.5, "improve"), (4, "approval"),
                             (4.1, "complete_report"), (True, "complete_report"), (5.5, "complete_report")]:
            self.ev["scores"]["approach"] = value
            self.assertEqual(pr_review.assess(self.ev)["route"], route, value)
        self.ev["scores"]["approach"] = 3.5
        self.assertIn("处理方案 | 3.5/5 | ❌", report.render(self.ev, self.public))

    def test_owner_feature_separates_approval_from_technical_review(self):
        pr = dict(make_item(5, kind="pullRequest"), author=dict(login="tisfeng"), commits=self.commits)
        self.ev.update(risk="feature", tradeoff="cost", recommendation="keep",
                       head=pr["headRefOid"], base=pr["baseRefOid"], signal=inbox.pr_signal(pr))
        product = dict.fromkeys(report.PRODUCT, dict(status="pass", detail="适用"))
        product.update(维护成本=dict(status="risk", detail="安装包增大"), recommendation="保留内置模型")
        self.public["product"] = product
        self.public["decision"] = self.decision
        with self.assertRaisesRegex(ValueError, "product assessment"):
            report.current(pr, self.ev, dict(self.public, product=None), automatic=True)
        body = report.current(pr, self.ev, self.public, automatic=True)
        summary, details = body.split("<details>")
        self.assertLess(summary.index("增加离线朗读"), summary.index("播放与回退通过"))
        self.assertLess(summary.index("播放与回退通过"), summary.index("增加体积"))
        self.assertIn("✅ 建议合并", summary)
        self.assertIn("非阻塞建议", summary)
        self.assertIn("评审结果", details)
        self.assertEqual(details.count("复核通过"), 1)
        for text in ("产品评估", "安装包增大", "保留内置模型", "✅ | **技术评审通过**", "等待合并授权",
                     "<!-- easydict-outcome:risk -->"):
            self.assertIn(text, body)
        for text in ("@tisfeng", "维护者批准", "A. 接受", "自动合并"):
            self.assertNotIn(text, body)
        product["dispute"] = "默认回退可能联网"
        self.decision["advice"] = "adjust"
        body = report.current(pr, self.ev, self.public, automatic=True)
        self.assertIn("产品决策摘要", body)
        self.assertIn("建议调整后合并", body)
        self.assertIn("⚠️ | **存在产品分歧**", body)
        self.assertIn("等待产品决策", body)
        self.assertNotIn("@tisfeng", body)
        self.ev["scores"]["need"] = 3.5
        failed = report.current(pr, self.ev, self.public, automatic=True)
        self.assertIn("需要修改后重新评审", failed)
        self.assertNotIn("决策摘要", failed)
        self.assertEqual(failed.count("复核通过"), 1)

    def test_summary_requires_current_review_and_explicit_advice(self):
        pr = dict(make_item(5, kind="pullRequest"), isDraft=False, labels=[dict(name="needs decision")],
                  commits=self.commits)
        self.ev.update(head=pr["headRefOid"], base=pr["baseRefOid"], signal=inbox.pr_signal(pr))
        with self.assertRaisesRegex(ValueError, "decision summary"):
            report.current(pr, self.ev, self.public, automatic=True)
        self.public["decision"] = dict(self.decision, points=[])
        pending = dict(pr, commits={})
        with self.assertRaisesRegex(ValueError, "outstanding checks"):
            report.current(pending, dict(self.ev, signal=inbox.pr_signal(pending)), self.public, automatic=True)
        body = report.current(pr, self.ev, self.public, automatic=True)
        self.assertIn("未发现需要额外权衡", body)
        pr["comments"].append(dict(url="report", body=body, author=dict(login="easydict-bot", __typename="Bot")))
        db = sqlite3.connect(":memory:")
        self.addCleanup(db.close)
        inbox.init_db(db)
        inbox._upsert_item(db, pr)
        self.ev.update(number=5, version=inbox.discussion_version(pr))
        inbox.record(db, "evidence", [self.ev])
        db.execute("UPDATE items SET decision_state='shown',wake=0 WHERE number=5")
        summary = workflow.progress(db)[5]["decisionSummary"]
        self.assertEqual(summary["url"], "report")
        self.assertIn("建议合并", summary["markdown"])
        self.assertNotIn("详细评分", summary["markdown"])
        db.execute("UPDATE items SET decision_state='deferred' WHERE number=5")
        self.assertNotIn("decisionSummary", workflow.progress(db)[5])
        db.execute("UPDATE items SET decision_state='shown',wake=0 WHERE number=5")
        inbox.record(db, "evidence", [dict(self.ev, blockers=["播放中断"])])
        self.assertNotIn("decisionSummary", workflow.progress(db)[5])
        pr["body"] += "改变默认行为"
        self.assertIsNone(report.published_summary(pr))

    def test_feature_and_preview_deduplication(self):
        self.ev.update(risk="feature", tradeoff="cost", recommendation="simplify")
        self.public["product"] = dict.fromkeys(report.PRODUCT, dict(status="pass", detail="适用"))
        self.public["decision"] = dict(self.decision, advice="defer", reason="先减少入口")
        pr = dict(make_item(5, kind="pullRequest"), commits=self.commits)
        db = sqlite3.connect(":memory:")
        self.addCleanup(db.close)
        inbox.init_db(db)
        inbox._upsert_item(db, pr)
        version = inbox.discussion_version(pr)
        self.ev.update(number=5, head=pr["headRefOid"], base=pr["baseRefOid"], version=version)
        inbox.record(db, "evidence", [self.ev])
        entry = dict(number=5, version=version, op="comment", purpose="answer", report=self.public)
        with patch.dict("os.environ", EASYDICT_MAINTENANCE_TRIGGER="webhook"):
            body = inbox.preview(db, [entry])[0]["action"]["value"]
        self.assertEqual(body.count("@tisfeng"), 1)
        self.assertIn("✅ | **技术评审通过**", body)
        self.assertIn("<!-- easydict-outcome:risk -->", body)
        self.assertIn("当前状态", body)
        self.assertIn("建议暂缓合并", body)
        self.assertIn("先减少入口", body)
        self.assertNotIn("A. 接受", body)
        prior = dict(status="pending", question="请确认范围。", report=body)
        self.assertIn("评审结果", reviewer_invites.invitation_body(["bob"], prior, pr))
        pr["comments"].append(dict(body=body, author=dict(login="easydict-bot", __typename="Bot")))
        resumed = reviewer_invites.invitation_body(["bob"], prior, pr)
        self.assertNotIn("评审结果", resumed)
        self.assertIn("@bob", resumed)
        self.assertIn(prior["question"], resumed)
        with self.assertRaises(ValueError):
            report.current(pr, pr_review.evidence(db, 5), self.public)
        ev = pr_review.evidence(db, 5)
        with self.assertRaises(ValueError):
            report.current(pr, ev, self.public, automatic=True)
        body = report.current(pr, dict(ev, risk="docs"), self.public, automatic=True)
        self.assertIn("自动合并", body)
        self.assertNotIn("@tisfeng", body)
        inbox._upsert_item(db, pr)
        version = inbox.discussion_version(pr)
        inbox.record(db, "evidence", [dict(self.ev, version=version, risk="docs")])
        with patch.dict("os.environ", EASYDICT_MAINTENANCE_TRIGGER="webhook"):
            action = inbox.preview(db, [dict(entry, version=version)])[0]["action"]
            with patch.object(inbox, "fetch", return_value=iter([pr])), \
                 patch.object(inbox.comment_bot, "installation_token", side_effect=RuntimeError("before send")):
                with self.assertRaisesRegex(RuntimeError, "before send"):
                    inbox.apply_one(db, action["token"])
        pending = dict(self.public, checks=[dict(self.check, status="pending")])
        self.assertNotIn("自动合并", report.current(pr, ev, pending, automatic=True))
