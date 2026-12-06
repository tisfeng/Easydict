from __future__ import annotations

import argparse
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch


SKILL_ROOT = Path(__file__).resolve().parents[1]
REPOSITORY_ROOT = SKILL_ROOT.parents[2]
SCRIPT_PATH = SKILL_ROOT / "scripts" / "release_issues.py"
PR_TEMPLATE_PATH = REPOSITORY_ROOT / ".github" / "pull_request_template.md"
SUBMIT_PR_TEMPLATE_PATH = (
    REPOSITORY_ROOT
    / ".agents"
    / "skills"
    / "submit-pr"
    / "assets"
    / "pull_request_template.md"
)
SPEC = importlib.util.spec_from_file_location("release_issues", SCRIPT_PATH)
assert SPEC is not None and SPEC.loader is not None
release_issues = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(release_issues)


def issue_payload(
    number: int,
    state: str = "open",
    *,
    marker: bool = False,
) -> dict[str, object]:
    comments: list[dict[str, object]] = []
    if marker:
        comments.append(
            {
                "id": 1000 + number,
                "author": "tisfeng",
                "body": release_issues.marker_for("2.22.0"),
                "created_at": "2026-08-23T01:00:00Z",
                "url": f"https://github.com/tisfeng/Easydict/issues/{number}#issuecomment-1",
            }
        )
    return {
        "number": number,
        "title": f"Issue {number}",
        "body": "Expected release behavior",
        "state": state,
        "state_reason": "completed" if state == "closed" else None,
        "url": f"https://github.com/tisfeng/Easydict/issues/{number}",
        "created_at": "2026-07-01T00:00:00Z",
        "updated_at": "2026-08-23T00:00:00Z",
        "closed_at": None,
        "labels": [],
        "comments": comments,
    }


def release_payload() -> dict[str, object]:
    return {
        "database_id": 9001,
        "tag_name": "2.22.0",
        "url": "https://github.com/tisfeng/Easydict/releases/tag/2.22.0",
        "name": "2.22.0 release",
        "channel": "beta",
        "body_sha256": "deadbeef" * 8,
    }


class ReleaseIssueFollowupTests(unittest.TestCase):
    def candidates(self) -> dict[str, object]:
        payload: dict[str, object] = {
            "schema_version": 3,
            "repository": "tisfeng/Easydict",
            "version": "2.22.0",
            "generated_at": "2026-08-23T00:00:00Z",
            "provenance": {
                "release_id": 9001,
                "initial_channel": "beta",
                "body_sha256": "deadbeef" * 8,
            },
            "prs": [
                {
                    "number": 1212,
                    "title": "Restore input focus",
                    "body": "Related to #1201",
                    "merged_at": "2026-08-01T00:00:00Z",
                    "url": "https://github.com/tisfeng/Easydict/pull/1212",
                    "commits": [],
                    "files": [],
                    "references": [],
                }
            ],
            "candidates": [
                {
                    "issue_number": 1201,
                    "source_prs": [1212],
                    "references": [],
                    "issue": issue_payload(1201),
                }
            ],
        }
        payload["source_sha256"] = release_issues.stable_hash(payload)
        return payload

    def decision(
        self,
        candidates: dict[str, object],
        *,
        relationship: str = "fixes",
        resolution: str = "resolved",
        outcome: str = "fixed",
        negative_evidence: list[dict[str, str]] | None = None,
    ) -> dict[str, object]:
        return {
            "schema_version": 3,
            "source_sha256": candidates["source_sha256"],
            "decisions": [
                {
                    "issue_number": 1201,
                    "source_prs": [1212],
                    "associations": [
                        {
                            "pr_number": 1212,
                            "relationship": relationship,
                            "evidence": [
                                {
                                    "url": "https://github.com/tisfeng/Easydict/pull/1212",
                                    "summary": "The PR addresses the reported behavior.",
                                }
                            ],
                        }
                    ],
                    "resolution": resolution,
                    "outcome": outcome,
                    "language": "zh-Hans",
                    "negative_evidence": negative_evidence or [],
                    "reason": "The released PR resolves the reported behavior.",
                }
            ],
        }

    def test_extracts_existing_weak_reference_forms(self) -> None:
        text = """Related to #1201 and tisfeng/Easydict#1254.
See https://github.com/tisfeng/Easydict/issues/1229#issuecomment-1.
Ignore other/repo#99 and https://github.com/other/repo/issues/98.
"""

        references = release_issues.extract_text_references(
            text,
            "tisfeng/Easydict",
            "pr_body",
        )

        self.assertEqual(
            sorted(reference["issue_number"] for reference in references),
            [1201, 1229, 1254],
        )

    def test_linked_issue_section_marks_supported_reference_forms(self) -> None:
        text = """## 变更说明 / Summary

Background: #1199

## 关联 Issue / Linked Issues

- #1201
- https://github.com/tisfeng/Easydict/issues/1229
- tisfeng/Easydict#1254

### Notes

- #1206

## 验证 / Verification

Regression context: #1300
"""

        references = release_issues.extract_text_references(
            text,
            "tisfeng/Easydict",
            "pr_body",
        )
        kinds_by_issue = {
            reference["issue_number"]: reference["kind"]
            for reference in references
        }

        self.assertEqual(
            kinds_by_issue,
            {
                1199: "local_number",
                1201: "linked_issue",
                1206: "linked_issue",
                1229: "linked_issue",
                1254: "linked_issue",
                1300: "local_number",
            },
        )

    def test_linked_issue_template_placeholder_is_not_a_reference(self) -> None:
        text = """## 关联 Issue / Linked Issues

- #<issue-number>
- https://github.com/tisfeng/Easydict/issues/<issue-number>
- tisfeng/Easydict#<issue-number>
"""

        references = release_issues.extract_text_references(
            text,
            "tisfeng/Easydict",
            "pr_body",
        )

        self.assertEqual(references, [])

    def test_repository_pr_template_matches_submit_pr_structure(self) -> None:
        template = PR_TEMPLATE_PATH.read_text(encoding="utf-8")
        submit_pr_template = SUBMIT_PR_TEMPLATE_PATH.read_text(encoding="utf-8")

        references = release_issues.extract_text_references(
            template,
            "tisfeng/Easydict",
            "pr_body",
        )
        headings = [
            line for line in template.splitlines() if line.startswith("## ")
        ]
        submit_pr_headings = [
            line
            for line in submit_pr_template.splitlines()
            if line.startswith("## ")
        ]

        self.assertEqual(references, [])
        self.assertEqual(len(release_issues.linked_issue_ranges(template)), 1)
        self.assertEqual(headings, submit_pr_headings)
        self.assertNotRegex(template, r"\{\{[^{}]+\}\}")

    def test_linked_issue_formats_share_one_candidate(self) -> None:
        prs = [
            {
                "number": 1212,
                "title": "Restore focus",
                "body": """## 关联 Issue / Linked Issues

- #1201
- https://github.com/tisfeng/Easydict/issues/1201
""",
                "mergedAt": "2026-08-02T00:00:00Z",
                "url": "https://github.com/tisfeng/Easydict/pull/1212",
                "closingIssuesReferences": [],
                "commits": [],
                "files": [],
            }
        ]

        payload = release_issues.build_candidates(
            "tisfeng/Easydict",
            "2.22.0",
            prs,
            issue_loader=lambda _repository, number: issue_payload(number),
        )

        self.assertEqual(len(payload["candidates"]), 1)
        self.assertEqual(payload["candidates"][0]["issue_number"], 1201)
        self.assertEqual(
            {
                reference["kind"]
                for reference in payload["candidates"][0]["references"]
            },
            {"linked_issue"},
        )

    def test_build_candidates_aggregates_prs_and_skips_pr_entities(self) -> None:
        prs = [
            {
                "number": 1203,
                "title": "Add shortcut",
                "body": "Related: #1234 and #9999",
                "mergedAt": "2026-08-01T00:00:00Z",
                "url": "https://github.com/tisfeng/Easydict/pull/1203",
                "closingIssuesReferences": [],
                "commits": [],
                "files": [],
            },
            {
                "number": 1212,
                "title": "Restore focus",
                "body": "See tisfeng/Easydict#1234",
                "mergedAt": "2026-08-02T00:00:00Z",
                "url": "https://github.com/tisfeng/Easydict/pull/1212",
                "closingIssuesReferences": [],
                "commits": [],
                "files": [],
            },
        ]

        def loader(repository: str, number: int) -> dict[str, object] | None:
            self.assertEqual(repository, "tisfeng/Easydict")
            return None if number == 9999 else issue_payload(number)

        payload = release_issues.build_candidates(
            "tisfeng/Easydict",
            "2.22.0",
            prs,
            issue_loader=loader,
        )

        self.assertEqual(len(payload["candidates"]), 1)
        candidate = payload["candidates"][0]
        self.assertEqual(candidate["issue_number"], 1234)
        self.assertEqual(candidate["source_prs"], [1203, 1212])

    def test_fixing_pr_defaults_to_resolved_without_reopen_exception(self) -> None:
        candidates = self.candidates()
        decisions = self.decision(candidates)

        result = release_issues.validate_decisions(candidates, decisions)

        self.assertEqual(result[1201]["resolution"], "resolved")

    def test_not_resolved_requires_explicit_linked_negative_evidence(self) -> None:
        candidates = self.candidates()
        decisions = self.decision(
            candidates,
            resolution="not_resolved",
        )

        with self.assertRaisesRegex(
            release_issues.ReleaseIssueError,
            "needs explicit evidence",
        ):
            release_issues.validate_decisions(candidates, decisions)

        decisions = self.decision(
            candidates,
            resolution="not_resolved",
            negative_evidence=[
                {
                    "url": "https://github.com/tisfeng/Easydict/issues/1201#issuecomment-2",
                    "summary": "A post-merge reproduction confirms the bug remains.",
                }
            ],
        )
        result = release_issues.validate_decisions(candidates, decisions)
        self.assertEqual(result[1201]["resolution"], "not_resolved")

    def test_related_only_issue_is_not_applicable(self) -> None:
        candidates = self.candidates()
        decisions = self.decision(
            candidates,
            relationship="related",
            resolution="not_applicable",
            outcome="not_applicable",
        )

        result = release_issues.validate_decisions(candidates, decisions)

        self.assertEqual(result[1201]["resolution"], "not_applicable")

    def test_associations_must_cover_every_source_pr(self) -> None:
        candidates = self.candidates()
        candidates["prs"].append(
            {
                "number": 1222,
                "title": "Second fix",
                "url": "https://github.com/tisfeng/Easydict/pull/1222",
            }
        )
        candidates["candidates"][0]["source_prs"] = [1212, 1222]
        candidates["source_sha256"] = release_issues.stable_hash(candidates)
        decisions = self.decision(candidates)
        decisions["decisions"][0]["source_prs"] = [1212, 1222]

        with self.assertRaisesRegex(
            release_issues.ReleaseIssueError,
            "cover every source PR",
        ):
            release_issues.validate_decisions(candidates, decisions)

    def test_plan_lists_open_resolved_issue_with_markdown_links(self) -> None:
        candidates = self.candidates()
        decisions = self.decision(candidates)
        plan = release_issues.build_plan(
            candidates,
            decisions,
            release_payload(),
            issue_loader=lambda _repo, number: issue_payload(number, "open"),
        )

        self.assertEqual(plan["items"][0]["category"], "close_and_notify")
        summary = release_issues.render_summary(plan)
        self.assertIn("[#1201](https://github.com/tisfeng/Easydict/issues/1201)", summary)
        self.assertIn("[PR #1212](https://github.com/tisfeng/Easydict/pull/1212)", summary)
        self.assertLess(
            summary.index("## 关闭 issue 并已通知"),
            summary.index("## 仅发通知"),
        )
        self.assertLess(
            summary.index("## 仅发通知"),
            summary.index("## 未关闭的相关 issue"),
        )

    def test_related_issue_uses_only_the_fixed_unclosed_category(self) -> None:
        candidates = self.candidates()
        decisions = self.decision(
            candidates,
            relationship="related",
            resolution="not_applicable",
            outcome="not_applicable",
        )
        plan = release_issues.build_plan(
            candidates,
            decisions,
            release_payload(),
            issue_loader=lambda _repo, number: issue_payload(number),
        )

        self.assertEqual(plan["items"][0]["category"], "unresolved_related")
        summary = release_issues.render_summary(plan)
        self.assertEqual(summary.count("## "), 4)
        self.assertIn("未执行关闭", summary)

    def test_rejected_reference_is_machine_audit_only(self) -> None:
        candidates = self.candidates()
        decisions = self.decision(
            candidates,
            relationship="rejected",
            resolution="not_applicable",
            outcome="not_applicable",
        )
        plan = release_issues.build_plan(
            candidates,
            decisions,
            release_payload(),
            issue_loader=lambda _repo, number: issue_payload(number),
        )

        self.assertEqual(plan["items"], [])
        self.assertEqual(plan["audit"][0]["relationship"], "rejected")
        summary = release_issues.render_summary(plan)
        self.assertNotIn("#1201", summary)
        self.assertEqual(summary.count("- 无"), 3)

    def test_open_issue_with_existing_marker_still_needs_close(self) -> None:
        candidates = self.candidates()
        decisions = self.decision(candidates)
        plan = release_issues.build_plan(
            candidates,
            decisions,
            release_payload(),
            issue_loader=lambda _repo, number: issue_payload(
                number,
                "open",
                marker=True,
            ),
        )

        item = plan["items"][0]
        self.assertFalse(item["comment_needed"])
        self.assertTrue(item["close_needed"])
        self.assertEqual(item["category"], "close_and_notify")

    def test_closed_resolved_issue_only_needs_notification(self) -> None:
        candidates = self.candidates()
        decisions = self.decision(candidates)
        plan = release_issues.build_plan(
            candidates,
            decisions,
            release_payload(),
            issue_loader=lambda _repo, number: issue_payload(number, "closed"),
        )

        item = plan["items"][0]
        self.assertTrue(item["comment_needed"])
        self.assertFalse(item["close_needed"])
        self.assertEqual(item["category"], "notify_only")
        summary = release_issues.render_summary(plan)
        self.assertIn("## 仅发通知", summary)
        self.assertIn("计划发布 2.22.0 版本通知", summary)

    def test_apply_does_not_require_an_existing_plan_and_reuses_marker(self) -> None:
        candidates = self.candidates()
        decisions = self.decision(candidates)
        issue = issue_payload(1201, "open", marker=True)
        commands: list[list[str]] = []

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            candidates_path = root / "candidates.json"
            decisions_path = root / "decisions.json"
            release_path = root / "release.json"
            plan_path = root / "plan.json"
            summary_path = root / "summary.md"
            state_path = root / "actions.json"
            candidates_path.write_text(json.dumps(candidates), encoding="utf-8")
            decisions_path.write_text(json.dumps(decisions), encoding="utf-8")
            release_path.write_text(
                json.dumps(
                    {
                        "tagName": "2.22.0",
                        "isDraft": False,
                        "isPrerelease": True,
                        "url": "https://github.com/tisfeng/Easydict/releases/tag/2.22.0",
                        "name": "2.22.0 release",
                    }
                ),
                encoding="utf-8",
            )
            args = argparse.Namespace(
                repo="tisfeng/Easydict",
                version="2.22.0",
                channel=None,
                candidates=candidates_path,
                decisions=decisions_path,
                plan=plan_path,
                summary=summary_path,
                state=state_path,
                release_json=release_path,
                execute=True,
            )

            with self.assertRaisesRegex(
                release_issues.ReleaseIssueError,
                "--release-json cannot be used with apply --execute",
            ):
                release_issues.apply_command(args)

            args.release_json = None
            issue_reads = [
                issue_payload(1201, "open", marker=True),
                issue_payload(1201, "open", marker=True),
                issue_payload(1201, "closed", marker=True),
                issue_payload(1201, "closed", marker=True),
            ]
            with (
                patch.object(
                    release_issues,
                    "resolve_authenticated_actor",
                    return_value="tisfeng",
                ),
                patch.object(
                    release_issues,
                    "load_published_release",
                    return_value=release_payload(),
                ),
                patch.object(
                    release_issues,
                    "fetch_issue",
                    side_effect=lambda _repo, _num: issue_reads.pop(0),
                ),
                patch.object(
                    release_issues,
                    "fetch_issue_events",
                    return_value=[],
                ),
                patch.object(
                    release_issues,
                    "run_command",
                    side_effect=lambda command: commands.append(command),
                ),
            ):
                release_issues.apply_command(args)

            self.assertTrue(plan_path.exists())
            self.assertTrue(summary_path.exists())
            self.assertEqual(len(commands), 1)
            self.assertEqual(commands[0][1:3], ["issue", "close"])
            result_plan = json.loads(plan_path.read_text(encoding="utf-8"))
            self.assertTrue(result_plan["executed"])
            self.assertEqual(
                result_plan["items"][0]["result"]["comment"],
                "already_present",
            )
            self.assertEqual(
                result_plan["items"][0]["result"]["final_state"],
                "closed",
            )

    def test_beta_comments_include_update_setting_in_both_languages(self) -> None:
        english = release_issues.release_comment(
            "2.22.0",
            "beta",
            "https://example.com/release",
            "en",
            "fixed",
        )
        chinese = release_issues.release_comment(
            "2.22.0",
            "beta",
            "https://example.com/release",
            "zh-Hans",
            "implemented",
        )

        self.assertIn("Include Beta versions", english)
        self.assertIn("包括 Beta 版本", chinese)
        self.assertIn("easydict-release-notification:2.22.0", english)

    def test_bot_pr_is_ignored_and_recorded_for_audit(self) -> None:
        prs = [
            {
                "number": 1280,
                "title": "chore(star-history): update generated assets",
                "author": {"login": "app/github-actions", "is_bot": True},
                "body": "Related to #1201",
                "mergedAt": "2026-08-02T00:00:00Z",
                "url": "https://github.com/tisfeng/Easydict/pull/1280",
                "closingIssuesReferences": [],
                "commits": [],
                "files": [],
            }
        ]
        payload = release_issues.build_candidates(
            "tisfeng/Easydict",
            "2.22.0",
            prs,
            issue_loader=lambda _repository, _number: issue_payload(1201),
        )
        self.assertEqual(payload["candidates"], [])
        self.assertEqual(payload["ignored_prs"][0]["number"], 1280)

    def test_unlinked_human_pr_gets_separate_notification(self) -> None:
        candidates = self.candidates()
        candidates["prs"].append(
            {
                "number": 1305,
                "title": "Refactor streaming",
                "url": "https://github.com/tisfeng/Easydict/pull/1305",
                "comments": [],
                "release_decision": "included",
            }
        )
        candidates["source_sha256"] = release_issues.stable_hash(candidates)
        decisions = self.decision(candidates)
        plan = release_issues.build_plan(
            candidates,
            decisions,
            release_payload(),
            issue_loader=lambda _repo, number: issue_payload(number),
        )
        self.assertEqual([item["pr_number"] for item in plan["pr_notifications"]], [1305])
        self.assertEqual(release_issues.plan_counts(plan)["pr_notifications"], 1)
        self.assertIn("无关联 issue 的 PR 通知", release_issues.render_summary(plan))

    def test_pr_comment_uses_target_marker_and_release_wording(self) -> None:
        comment = release_issues.release_comment(
            "2.22.0",
            "beta",
            "https://example.com/release",
            "en",
            "implemented",
            target="pr",
            target_number=1305,
        )
        self.assertIn("This change has been released", comment)
        self.assertIn("easydict-release-notification:2.22.0:pr:1305", comment)

    def test_issues_pagination_trusted_markers_reopen_guard_and_provenance(self) -> None:
        page1 = [{"id": i, "body": f"c{i}", "user": {"login": "user"}, "created_at": "2026-12-06T00:00:00Z", "html_url": f"u/{i}"} for i in range(1, 101)]
        page2 = [{"id": 101, "body": release_issues.marker_for("2.51.0"), "user": {"login": "tisfeng"}, "created_at": "2026-12-06T00:01:00Z", "html_url": "u/101"}]
        with patch.object(release_issues.subprocess, "run", return_value=subprocess.CompletedProcess(["gh"], 0, stdout=json.dumps([page1, page2]), stderr="")):
            self.assertEqual(len(release_issues.fetch_issue_comments("tisfeng/Easydict", 888)), 101)

        spoofed = [{"id": 1, "author": "attacker", "body": release_issues.marker_for("2.51.0"), "created_at": "2026-12-06T00:00:00Z", "url": "u/1"}]
        trusted = release_issues.build_trusted_authors("tisfeng/Easydict", actor="release-bot")
        self.assertIsNone(release_issues.find_trusted_marker_comment(spoofed, "2.51.0", "issue", 888, trusted_authors=trusted))
        real = [{"id": 2, "author": "release-bot", "body": f"Done\n\n{release_issues.marker_for('2.51.0')}\n", "created_at": "2026-12-06T00:02:00Z", "url": "u/2"}]
        self.assertEqual(release_issues.find_trusted_marker_comment(spoofed + real, "2.51.0", "issue", 888, trusted_authors=trusted)["id"], 2)

        with patch.object(release_issues, "run_json", return_value={"id": 999, "html_url": "u/999"}), patch.object(release_issues, "fetch_issue_comments", return_value=[]):
            with self.assertRaisesRegex(release_issues.ReleaseIssueError, "failed post-write verification"):
                release_issues.post_comment_and_verify("tisfeng/Easydict", "issue", 888, "2.51.0", f"Done\n{release_issues.marker_for('2.51.0')}", trusted, None)

        with tempfile.TemporaryDirectory() as rtmp:
            rdir = Path(rtmp)
            subprocess.run(["git", "init", "-b", "dev", str(rdir)], check=True, capture_output=True)
            cand_p, dec_p, plan_p, sum_p, state_p = rdir / "candidates.json", rdir / "decisions.json", rdir / "plan.json", rdir / "summary.md", rdir / "actions.json"
            reopen_issue = {
                "number": 1201, "title": "Issue 1201", "body": "B", "state": "open", "state_reason": None,
                "url": "https://github.com/tisfeng/Easydict/issues/1201", "created_at": "2026-07-01T00:00:00Z",
                "updated_at": "2026-08-23T00:00:00Z", "closed_at": None, "labels": [],
                "comments": [{"id": 7, "author": "tisfeng", "body": release_issues.marker_for("2.51.0"), "created_at": "2026-08-23T01:00:00Z", "url": "u/7"}],
            }
            cand_d = {
                "schema_version": 3, "repository": "tisfeng/Easydict", "version": "2.51.0", "generated_at": "2026-08-23T00:00:00Z",
                "provenance": {"release_id": 42, "initial_channel": "beta", "body_sha256": "deadbeef" * 8},
                "prs": [{"number": 1212, "title": "T", "body": "Fixes #1201", "merged_at": "2026-08-01T00:00:00Z", "url": "https://github.com/tisfeng/Easydict/pull/1212", "commits": [], "files": [], "references": []}],
                "candidates": [{"issue_number": 1201, "source_prs": [1212], "references": [], "issue": reopen_issue}],
            }
            cand_d["source_sha256"] = release_issues.stable_hash(cand_d)
            dec_d = {
                "schema_version": 3, "source_sha256": cand_d["source_sha256"],
                "decisions": [{"issue_number": 1201, "source_prs": [1212], "associations": [{"pr_number": 1212, "relationship": "fixes", "evidence": [{"url": "https://github.com/tisfeng/Easydict/pull/1212", "summary": "Fixes #1201"}]}], "resolution": "resolved", "language": "en", "outcome": "fixed", "negative_evidence": [], "reason": "r"}],
            }
            cand_p.write_text(json.dumps(cand_d), encoding="utf-8")
            dec_p.write_text(json.dumps(dec_d), encoding="utf-8")
            state_p.write_text(json.dumps({"schema_version": 3, "repository": "tisfeng/Easydict", "version": "2.51.0", "source_sha256": cand_d["source_sha256"], "decision_sha256": release_issues.stable_hash(dec_d), "issues": {"1201": {"closed": True, "commented": True, "comment_id": 7}}, "prs": {}}), encoding="utf-8")
            reopen_args = argparse.Namespace(repo="tisfeng/Easydict", version="2.51.0", channel="beta", candidates=cand_p, decisions=dec_p, plan=plan_p, summary=sum_p, state=state_p, release_json=None, execute=True, published_evidence=None, notes_sync_state=None, appcast_file=None, promotion_transition=None, trusted_author=[], git_dir=None, release_ref=None)
            closed_calls: list[list[str]] = []
            with patch.dict(os.environ, {"RELEASE_SOURCE_ROOT": str(rdir)}), patch.object(release_issues, "resolve_authenticated_actor", return_value="tisfeng"), patch.object(release_issues, "load_published_release", return_value={"database_id": 42, "tag_name": "2.51.0", "url": "https://github.com/tisfeng/Easydict/releases/tag/2.51.0", "name": "2.51.0", "channel": "beta", "body_sha256": "deadbeef" * 8}), patch.object(release_issues, "fetch_issue", return_value=reopen_issue), patch.object(release_issues, "run_command", side_effect=lambda c: closed_calls.append(c)):
                release_issues.apply_command(reopen_args)
            self.assertEqual(closed_calls, [])
            self.assertEqual(json.loads(plan_p.read_text(encoding="utf-8"))["items"][0]["result"]["close"], "reopened_after_release_close")

        cand = {"schema_version": 3, "repository": "tisfeng/Easydict", "version": "2.51.0", "provenance": {"release_id": 42, "initial_channel": "beta", "body_sha256": "deadbeef"}}
        live_stable = {"database_id": 42, "tag_name": "2.51.0", "channel": "stable", "body_sha256": "deadbeef"}
        ns_sp = "http://www.andymatuschak.org/xml-namespaces/sparkle"
        with tempfile.TemporaryDirectory() as tmp:
            tpath = Path(tmp)
            beta_ac = tpath / "beta.xml"
            beta_ac.write_text(f'<?xml version="1.0"?><rss xmlns:sparkle="{ns_sp}" version="2.0"><channel><item><sparkle:shortVersionString>2.51.0</sparkle:shortVersionString><sparkle:channel>beta</sparkle:channel></item></channel></rss>', encoding="utf-8")
            with self.assertRaisesRegex(release_issues.ReleaseIssueError, "without verified promotion evidence"):
                release_issues.verify_release_provenance("tisfeng/Easydict", "2.51.0", cand, live_stable, appcast_file=beta_ac, state_root=tpath)

        with patch.object(release_issues, "fetch_issue_events", return_value=[{"id": 10, "event": "closed", "created_at": "2026-12-05T10:00:00Z"}, {"id": 20, "event": "reopened", "created_at": "2026-12-05T10:01:00Z"}]):
            self.assertFalse(release_issues.was_closed_after_request_and_reopened("tisfeng/Easydict", 1, "2026-12-05T10:02:00Z", before_event_id=25))
            with self.assertRaisesRegex(release_issues.ReleaseIssueError, "ambiguous same-second"):
                release_issues.was_closed_after_request_and_reopened("tisfeng/Easydict", 1, "2026-12-05T10:00:00Z", before_event_id=None)

        marker = release_issues.marker_for("8.3.0", "issue", 1)
        with self.assertRaisesRegex(release_issues.ReleaseIssueError, "missing or untrusted"):
            release_issues._verify_recorded_marker_comment(target="issue", target_number=1, comments=[{"id": 555, "body": marker, "author": "stranger"}], version="8.3.0", trusted={"tisfeng"}, recorded_cid=999)


if __name__ == "__main__":
    unittest.main()
