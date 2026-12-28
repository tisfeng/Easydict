"""Tests for Issue/PR follow-up collection, schema-v3 validation, 4-heading summary, and idempotent apply."""
from __future__ import annotations
from copy import deepcopy
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from release_pkg import issues  # noqa: E402

class ReleaseIssuesTests(unittest.TestCase):
    def test_only_visible_same_repo_links_count(self):
        body = ("<details>\n## Linked Issues\n#1\n</details>\n#2\n"
                "## Linked Issues\n~~~md\n#3\n~~~\n<!-- #4 -->\n"
                "- other/repo#5\n- tisfeng/Easydict#6\n> #7\n"
                "- [#8](https://github.com/other/repo/issues/8)\n"
                "- [#9](https://github.com/tisfeng/Easydict/issues/10)\n")
        refs = issues.extract_text_references(body, "tisfeng/Easydict", "pr_body")
        self.assertEqual([v["issue_number"] for v in refs if v["kind"] == "linked_issue"], [10, 6])

    def test_pr_linked_issues_exclude_history_and_next_section(self):
        for heading, summary in (
            ("关联 Issue / Linked Issues", "<details>\n<summary>历史背景与相关 PR</summary>"),
            ("关联 Issue 与 PR / Related Issues & PRs", "<details><summary>历史参考 / History</summary>"),
        ):
            with self.subTest(heading=heading):
                body = (
                    f"## {heading}\n\n- https://github.com/tisfeng/Easydict/issues/1\n\n"
                    f"{summary}\n\n- https://github.com/tisfeng/Easydict/pull/7 — 参考 #2\n\n"
                    "</details>\n\n- #3\n\n## Other\n#4"
                ).replace("\n", "\r\n")
                refs = issues.extract_text_references(body, "tisfeng/Easydict", "pr_body")
                self.assertEqual(
                    [(ref["issue_number"], ref["kind"]) for ref in refs],
                    [(1, "linked_issue"), (2, "local_number"), (3, "linked_issue"), (4, "local_number")],
                )

    def test_release_receipts_only_accept_verified_bot_and_channel(self):
        marker = issues.marker_for("2.30.0", "issue", 3, "beta")
        def confirmed(login, kind, channel="beta"):
            notes = issues._norm_comments([dict(user=dict(login=login, type=kind), body="notice\n" + marker)])
            return issues.find_marker_comment(notes, "2.30.0", "issue", 3, {"tisfeng"}, channel)
        self.assertTrue(confirmed("easydict-bot[bot]", "Bot"))
        self.assertFalse(confirmed("easydict-bot[bot]", "User"))
        self.assertFalse(confirmed("github-actions[bot]", "Bot"))
        self.assertFalse(confirmed("easydict-bot[bot]", "Bot", "stable"))
        self.assertTrue(confirmed("tisfeng", "User"))

    def test_channel_deduplication_with_normalized_legacy_comments(self):
        old = "已随 [2.30.0 Beta](https://github.com/tisfeng/Easydict/releases/tag/2.30.0) 发布。\n<!-- easydict-release-notification:2.30.0:pr:1468 -->"
        comments = issues._norm_comments([{"user": {"login": "tisfeng"}, "body": old}])
        def find(channel):
            return issues.find_marker_comment(comments, "2.30.0", "pr", 1468, {"tisfeng"}, channel)
        self.assertTrue(find("beta"))
        self.assertIsNone(find("stable"))
        comments[0]["body"] = old.replace(" Beta", "测试版已发布")
        self.assertTrue(find("beta"))
        self.assertIsNone(find("stable"))
        comments.append({"author": "github-actions[bot]", "body": issues.marker_for("2.30.0", "pr", 1468, "stable")})
        self.assertIsNone(find("stable"))
        comments.append({"author": "tisfeng", "body": old.replace("Beta", "正式版") + "无需开启 Beta 更新。"})
        self.assertTrue(find("stable"))

    def test_only_reviewed_pre_release_reopen_can_close(self):
        repo, version = "tisfeng/Easydict", "2.31.0"
        url = f"https://github.com/{repo}/issues/1#issuecomment-7"
        merged, reopened, explained, published = [f"2026-12-2{day}T00:00:00Z" for day in range(4)]
        pr = dict(number=10, title="Fix crash", body="## Linked Issues\n#1", mergedAt=merged,
                  commits=[{"oid": "abc"}], author={"login": "alice"})
        note = dict(author="easydict-bot[bot]", author_type="Bot", url=url, created_at=explained,
                    updated_at=explained, body="提前关闭，已重开等待发布。<!-- maintainer-inbox:review -->")
        issue = dict(number=1, state="open", state_reason="reopened", labels=[issues.FIXED_IN_NEXT_RELEASE],
                     comments=[note], transitions=[
                         dict(id=1, event="closed", at=merged, commit="abc"),
                         dict(id=2, event="reopened", at=reopened, actor="tisfeng")])
        cands = issues.build_candidates(repo, version, [pr], issue_loader=lambda *_: deepcopy(issue))
        decision = dict(issue_number=1, source_prs=[10], resolution="resolved", outcome="fixed",
                        reason="Commit closed the issue before release", language="zh-Hans",
                        associations=[dict(pr_number=10, relationship="fixes",
                                           evidence=[dict(url=url, summary="Crash fixed")])])
        decisions = dict(schema_version=3, source_sha256=cands["source_sha256"], decisions=[decision])
        release = dict(channel="beta", url=f"https://github.com/{repo}/releases/tag/{version}", published_at=published)

        def plan(**changes):
            return issues.build_plan(cands, decisions, release, issue_loader=lambda *_: dict(issue, **changes))["items"][0]

        self.assertFalse(plan()["close_needed"])
        decision["premature_reopen_comment"] = url
        self.assertTrue(plan()["close_needed"])
        receipt = dict(author=note["author"], author_type="Bot", created_at=published, updated_at=published,
                       body=issues.marker_for(version, "issue", 1, "beta"))
        retry = plan(comments=[note, receipt])
        self.assertTrue(retry["close_needed"])
        self.assertFalse(retry["comment_needed"])
        report = dict(author="tisfeng", created_at=published, updated_at=published,
                      body=f"{version} Beta 仍可复现 {release['url']}")
        translation = dict(author="issues-translate-bot[bot]", author_type="Bot", updated_at=published,
                           body="<!-- issues-translate-action:issue-comment:7 -->")
        self.assertTrue(plan(comments=[note, translation])["close_needed"])
        for change in (dict(comments=[note, report]), dict(comments=[note, dict(translation, body="CI failed")]),
                       dict(labels=[]), dict(comments=[dict(note, body="Still broken")]),
                       dict(comments=[note, receipt, dict(author="alice", updated_at=published)]),
                       dict(transitions=issue["transitions"] * 2)):
            with self.subTest(change=change):
                self.assertFalse(plan(**change)["close_needed"])
        self.assertTrue(issues.protect_reopen(cands, decision, issue, release, required_receipt=url))
        for timestamp in (None, reopened):
            release["published_at"] = timestamp
            self.assertFalse(plan()["close_needed"])

    @patch.object(issues, "latest_issue_transition", return_value=10)
    def test_collection_validation_summary_and_idempotent_execute(self, transition) -> None:
        prs = [
            {"number": 10, "title": "Fix crash", "body": "## 关联 Issue / Linked Issues\n#1", "mergedAt": "2026-12-01T00:00:00Z", "url": "https://github.com/tisfeng/Easydict/pull/10", "author": {"login": "alice", "is_bot": False}, "comments": []},
            {"number": 11, "title": "Bot deps", "body": "#2", "mergedAt": "2026-12-01T00:00:00Z", "url": "https://github.com/tisfeng/Easydict/pull/11", "author": {"login": "dependabot[bot]", "is_bot": True}, "comments": []},
            {"number": 12, "title": "优化设置界面", "body": "", "mergedAt": "2026-12-01T00:00:00Z", "url": "https://github.com/tisfeng/Easydict/pull/12", "author": {"login": "bob", "is_bot": False}, "comments": []},
        ]
        issue_db = {
            1: {"number": 1, "title": "App crash", "body": "", "state": "open", "state_reason": None, "url": "https://github.com/tisfeng/Easydict/issues/1", "comments": []},
        }
        provenance = {"database_id": 99, "body_sha256": "abc"}
        cands = issues.build_candidates("tisfeng/Easydict", "2.28.0", prs, provenance=provenance, issue_loader=lambda _, n: deepcopy(issue_db.get(n)))
        self.assertEqual([c["issue_number"] for c in cands["candidates"]], [1])
        self.assertEqual([p["number"] for p in cands["ignored_prs"]], [11])
        decs = {
            "schema_version": 3, "source_sha256": cands["source_sha256"],
            "decisions": [{
                "issue_number": 1, "source_prs": [10],
                "associations": [{"pr_number": 10, "relationship": "fixes", "evidence": [{"url": "https://github.com/tisfeng/Easydict/pull/10", "summary": "Fixes crash"}]}],
                "resolution": "resolved", "outcome": "fixed", "language": "zh-Hans", "negative_evidence": [], "reason": "Fixed in #10",
            }],
        }
        dec_map = issues.validate_decisions(cands, decs)
        # not_resolved without negative_evidence must fail
        bad_decs = json.loads(json.dumps(decs))
        bad_decs["decisions"][0]["resolution"] = "not_resolved"
        with self.assertRaises(issues.ReleaseIssueError):
            issues.validate_decisions(cands, bad_decs)
        rel = {"database_id": 99, "tag_name": "2.28.0", "url": "https://github.com/tisfeng/Easydict/releases/tag/2.28.0", "name": "2.28.0", "channel": "beta", "body_sha256": "abc"}
        plan = issues.build_plan(cands, decs, rel, issue_loader=lambda _, n: issue_db.get(n))
        for flag in ("fixed_in_next_release", "beta_notified"):
            rejected, decisions = deepcopy(cands), deepcopy(decs)
            rejected["candidates"][0][flag] = True
            rejected["source_sha256"] = decisions["source_sha256"] = issues.stable_hash(rejected)
            decision = decisions["decisions"][0]
            decision.update(resolution="not_applicable", outcome="not_applicable")
            decision["associations"][0]["relationship"] = "rejected"
            self.assertEqual(issues.build_plan(rejected, decisions, rel, issue_loader=lambda _, n: issue_db[n])["items"], [])
            decision["associations"][0]["relationship"] = "related"
            related = issues.build_plan(rejected, decisions, rel, issue_loader=lambda _, n: issue_db[n])
            self.assertEqual(related["items"][0]["category"], issues.UNRESOLVED_RELATED)
        summary_md = issues.render_summary(plan)
        for h in ("## 关闭 issue 并已通知", "## 仅发通知", "## 未关闭的相关 issue", "## PR 通知"):
            self.assertIn(h, summary_md)
        with tempfile.TemporaryDirectory() as td:
            tp = Path(td)
            state_p, plan_p, sum_p = tp / "actions.json", tp / "plan.json", tp / "summary.md"
            posted, closed = [], []
            def fake_post(_repo: str, num: int, body: str) -> dict[str, object]:
                posted.append(num)
                if num == 1:
                    issue_db[1]["comments"].append({"id": 501, "author": {"login": "tisfeng"}, "body": body, "url": "c1"})
                return {"id": 500 + num, "url": f"https://github.com/tisfeng/Easydict/issues/{num}#issuecomment-1"}
            def fake_close(_repo: str, num: int) -> None:
                closed.append(num)
                issue_db[num].update(state="closed", state_reason="completed")
            with self.assertRaisesRegex(issues.ReleaseIssueError, "integrity"):
                issues.validate_decisions(dict(cands, candidates=[]), decs)
            for repo, version in (("tisfeng/Easydict", "2.28.1"), ("other/repo", "2.28.0")):
                with self.assertRaisesRegex(issues.ReleaseIssueError, "candidate source"):
                    issues.execute_plan(repo, version, plan, dec_map, cands, decs, state_p, plan_p, sum_p,
                                        issue_loader=lambda *_: self.fail("accessed wrong issue"))
            self.assertFalse(state_p.exists())
            def protect_before_close(repo, num):
                raise issues.outreach.Protected("Manual-only thread")

            import copy
            protected_plan = copy.deepcopy(plan)
            issues.execute_plan("tisfeng/Easydict", "2.28.0", protected_plan, dec_map, cands, decs,
                                tp / "protected.json", tp / "protected-plan.json", tp / "protected.md",
                                issue_loader=lambda _, n: issue_db.get(n),
                                comment_poster=lambda *args: {"id": 42, "url": "receipt-link"},
                                comments_loader=lambda *_: [], issue_closer=protect_before_close)
            summary = (tp / "protected.md").read_text()
            self.assertIn("已发布版本通知，未执行关闭 [评论](receipt-link)", summary)
            # Spoofed marker comment from untrusted author must be ignored
            spoof = [{"id": 999, "author": {"login": "stranger"}, "body": issues.marker_for("2.28.0", "pr", 12, "beta"), "url": "s12"}]
            self.assertIsNone(issues.find_marker_comment(spoof, "2.28.0", "pr", 12, issues.default_trusted_authors("tisfeng/Easydict"), "beta"))
            issues.execute_plan("tisfeng/Easydict", "2.28.0", plan, dec_map, cands, decs, state_p, plan_p, sum_p,
                                issue_loader=lambda _, n: issue_db.get(n), comment_poster=fake_post,
                                comments_loader=lambda _, n: [{"id": 512, "author": {"login": "tisfeng"}, "body": issues.marker_for("2.28.0", "pr", 12, "beta"), "url": "c12"}] if n == 12 else [],
                                issue_closer=fake_close)
            self.assertEqual(posted, [1, 10])  # PR #12 skipped due to existing marker
            self.assertEqual(closed, [1])
            # Manual reopen after release close must NOT re-close on resume
            issue_db[1]["state"] = "open"
            closed.clear()
            plan2 = issues.build_plan(cands, decs, rel, issue_loader=lambda _, n: issue_db.get(n))
            issues.execute_plan("tisfeng/Easydict", "2.28.0", plan2, dec_map, cands, decs, state_p, plan_p, sum_p,
                                issue_loader=lambda _, n: issue_db.get(n), comment_poster=fake_post,
                                comments_loader=lambda _, n: [{"id": 512, "author": {"login": "tisfeng"}, "body": issues.marker_for("2.28.0", "pr", 12, "beta"), "url": "c12"}],
                                issue_closer=fake_close)
            self.assertEqual(closed, [])
            self.assertIn("重开保护生效", sum_p.read_text(encoding="utf-8"))
            # A successful server-side close can time out before local acknowledgement.
            def timeout_after_close(repo, num):
                fake_close(repo, num)
                raise TimeoutError
            def retry():
                pending_plan = issues.build_plan(cands, decs, rel, issue_loader=lambda _, n: issue_db[n])
                issues.execute_plan("tisfeng/Easydict", "2.28.0", pending_plan, dec_map, cands, decs,
                                    tp / "pending.json", plan_p, sum_p, issue_loader=lambda _, n: issue_db[n],
                                    comment_poster=fake_post, comments_loader=lambda *_: [], issue_closer=timeout_after_close)
            with self.assertRaisesRegex(issues.ReleaseIssueError, "TimeoutError"):
                retry()
            issue_db[1].update(state="open", state_reason="reopened")
            transition.return_value = 12
            retry()
            self.assertEqual(closed, [1])
            self.assertEqual(issue_db[1]["state"], "open")
            # --release-json refused with apply --execute
            rc = issues.issues_cli([
                "apply", "--repo", "tisfeng/Easydict", "--version", "2.28.0",
                "--candidates", str(tp / "missing.json"), "--decisions", str(tp / "missing.json"),
                "--plan", str(plan_p), "--summary", str(sum_p), "--state", str(state_p),
                "--release-json", str(plan_p), "--execute",
            ])
            self.assertEqual(rc, 1)
            # Labeled `fixed in next release` issue without PR requires release_evidence and skips close if label removed before apply
            labeled_db = {20: {"number": 20, "title": "Manual fix", "body": "", "state": "open", "state_reason": None, "url": "https://github.com/tisfeng/Easydict/issues/20", "labels": [issues.FIXED_IN_NEXT_RELEASE], "comments": []}}
            c2 = issues.build_candidates("tisfeng/Easydict", "2.28.1", [], provenance=provenance, issue_loader=lambda _, n: deepcopy(labeled_db.get(n)), labeled_issue_numbers=[20])
            self.assertTrue(c2["candidates"][0]["fixed_in_next_release"])
            d2 = {"schema_version": 3, "source_sha256": c2["source_sha256"], "decisions": [{"issue_number": 20, "source_prs": [], "associations": [], "resolution": "resolved", "outcome": "fixed", "language": "zh-Hans", "release_evidence": [{"url": "https://github.com/tisfeng/Easydict/pull/99", "summary": "already shipped"}], "negative_evidence": [], "reason": "labeled release fix"}]}
            missing = deepcopy(d2)
            missing["decisions"][0].update(release_evidence=[], resolution="not_applicable", outcome="not_applicable")
            self.assertEqual(issues.build_plan(c2, missing, rel, issue_loader=lambda _, n: labeled_db[n])["items"], [])
            dm2 = issues.validate_decisions(c2, d2)
            p2 = issues.build_plan(c2, d2, dict(rel, tag_name="2.28.1"), issue_loader=lambda _, n: labeled_db.get(n))
            labeled_db[20]["labels"] = []  # removed before apply
            issues.execute_plan("tisfeng/Easydict", "2.28.1", p2, dm2, c2, d2, tp / "s2.json", tp / "p2.json", tp / "sum2.md", issue_loader=lambda _, n: labeled_db.get(n), comment_poster=fake_post, issue_closer=fake_close)
            self.assertEqual(p2["items"][0]["result"]["close"], "label_removed")
if __name__ == "__main__":
    unittest.main()
