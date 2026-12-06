from __future__ import annotations

import importlib.util
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

SKILL_ROOT = Path(__file__).resolve().parents[1]
SCRIPT_PATH = SKILL_ROOT / "scripts" / "release_content.py"
import sys
sys.path.insert(0, str(SKILL_ROOT / "scripts"))
from release_pr_policy import classify_release_pr  # noqa: E402

SPEC = importlib.util.spec_from_file_location("release_content", SCRIPT_PATH)
assert SPEC is not None and SPEC.loader is not None
release_content = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(release_content)


class ReleaseContentTests(unittest.TestCase):
    def test_capture_keeps_pr_metadata_for_issue_followup(self) -> None:
        fixture = json.loads(
            (Path(__file__).parent / "fixtures" / "release.json").read_text(
                encoding="utf-8"
            )
        )
        captured = release_content.capture_payload(
            "tisfeng/Easydict", "2.22.0", fixture
        )
        self.assertEqual(captured["schema_version"], 2)
        self.assertEqual(
            [entry["pr_number"] for entry in captured["entries"]],
            [1203, 1212],
        )

    def test_accepts_version_only_release_title(self) -> None:
        release_content.validate_release_title("2.22.0", "2.22.0")

    def test_rejects_legacy_decorated_and_mismatched_titles(self) -> None:
        for bad_title in (
            "2.22.0 ✨ feat: add a global translation toggle",
            "2.22.0 ✨ feat: 增加全局翻译开关",
            "2.21.0",
            "",
        ):
            with self.subTest(title=bad_title):
                with self.assertRaisesRegex(
                    release_content.ReleaseContentError,
                    "release title must equal version '2.22.0'",
                ):
                    release_content.validate_release_title("2.22.0", bad_title)

    def test_draft_body_must_equal_canonical_notes(self) -> None:
        notes = "## What's Changed\n\n* Fix one thing\n"
        release = {
            "tagName": "2.22.0",
            "isDraft": True,
            "body": notes.replace("\n", "\r\n").rstrip("\r\n"),
        }
        release_content.validate_draft(release, "2.22.0", notes)

        release["body"] += "\r\n* Different"
        with self.assertRaisesRegex(
            release_content.ReleaseContentError,
            "differs from canonical",
        ):
            release_content.validate_draft(release, "2.22.0", notes)

    def test_release_must_remain_a_draft(self) -> None:
        with self.assertRaisesRegex(
            release_content.ReleaseContentError,
            "expected Draft",
        ):
            release_content.validate_draft(
                {"tagName": "2.22.0", "isDraft": False, "body": "notes"},
                "2.22.0",
                "notes",
            )

    def test_parse_change_entries_accepts_short_markdown_pr_links(self) -> None:
        entries = release_content.parse_change_entries(
            "## What's Changed\n"
            "* fix: restore selection by @author in [#1285](https://github.com/tisfeng/Easydict/pull/1285)\n"
        )
        self.assertEqual(entries[0]["pr_number"], 1285)
        self.assertEqual(
            entries[0]["pr_url"],
            "https://github.com/tisfeng/Easydict/pull/1285",
        )

    def test_parse_change_entries_rejects_mismatched_short_link_label(self) -> None:
        with self.assertRaisesRegex(
            release_content.ReleaseContentError,
            "does not match URL",
        ):
            release_content.parse_change_entries(
                "## What's Changed\n"
                "* fix: restore selection by @author in [#1284](https://github.com/tisfeng/Easydict/pull/1285)\n"
            )

    def test_bot_pr_is_excluded_by_shared_release_policy(self) -> None:
        decision = classify_release_pr(
            {
                "title": "chore(star-history): update generated assets",
                "author": {"login": "app/github-actions", "is_bot": True},
            }
        )
        self.assertEqual(decision["decision"], "ignored")

    def test_human_pr_is_included_by_shared_release_policy(self) -> None:
        decision = classify_release_pr(
            {
                "title": "fix: restore query focus",
                "author": {"login": "tisfeng", "is_bot": False},
            }
        )
        self.assertEqual(decision["decision"], "included")

    def test_validate_pr_policy_rejects_ignored_entries(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            notes = Path(directory) / "2.23.0.md"
            notes.write_text(
                "## What's Changed\n"
                "* chore(star-history): update generated assets by @app/github-actions in "
                "https://github.com/tisfeng/Easydict/pull/1280\n",
                encoding="utf-8",
            )
            args = type(
                "Args",
                (),
                {"repo": "tisfeng/Easydict", "version": "2.23.0", "notes": notes},
            )()
            with (
                patch.object(
                    release_content,
                    "fetch_pr_policy",
                    return_value={
                        "decision": "ignored",
                        "reason": "generated star-history assets by a bot",
                    },
                ),
                self.assertRaisesRegex(
                    release_content.ReleaseContentError,
                    "ignored bot PRs",
                ),
            ):
                release_content.validate_pr_policy_command(args)

    def test_validate_pr_policy_scans_new_contributors_links(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            notes = Path(directory) / "2.23.0.md"
            notes.write_text(
                "## What's Changed\n* Fix one by @author in "
                "https://github.com/tisfeng/Easydict/pull/1201\n\n"
                "## New Contributors\n* @app/github-actions made their first contribution in "
                "https://github.com/tisfeng/Easydict/pull/1280\n",
                encoding="utf-8",
            )
            args = type(
                "Args",
                (),
                {"repo": "tisfeng/Easydict", "version": "2.23.0", "notes": notes},
            )()
            def classify(number: int) -> dict[str, str]:
                return (
                    {"decision": "ignored", "reason": "bot"}
                    if number == 1280
                    else {"decision": "included", "reason": "human"}
                )
            with (
                patch.object(
                    release_content,
                    "fetch_pr_policy",
                    side_effect=lambda _repo, number: classify(number),
                ),
                self.assertRaisesRegex(
                    release_content.ReleaseContentError,
                    "#1280",
                ),
            ):
                release_content.validate_pr_policy_command(args)

    def test_content_repo_binding_unmerged_non_ancestor_and_direct_commits(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            for cmd in (
                ["git", "init", "-b", "main", str(repo)],
                ["git", "config", "user.name", "Release Test"],
                ["git", "config", "user.email", "release@example.com"],
                ["git", "config", "commit.gpgsign", "false"],
            ):
                subprocess.run(cmd, cwd=(repo if cmd[1] != "init" else None), check=True, capture_output=True)
            (repo / "a.txt").write_text("1\n", encoding="utf-8")
            subprocess.run(["git", "add", "a.txt"], cwd=repo, check=True, capture_output=True)
            subprocess.run(["git", "commit", "-m", "initial"], cwd=repo, check=True, capture_output=True)
            base_sha = subprocess.run(["git", "rev-parse", "HEAD"], cwd=repo, capture_output=True, text=True, check=True).stdout.strip()
            (repo / "b.txt").write_text("2\n", encoding="utf-8")
            subprocess.run(["git", "add", "b.txt"], cwd=repo, check=True, capture_output=True)
            subprocess.run(["git", "commit", "-m", "included commit"], cwd=repo, check=True, capture_output=True)
            included_sha = subprocess.run(["git", "rev-parse", "HEAD"], cwd=repo, capture_output=True, text=True, check=True).stdout.strip()
            subprocess.run(["git", "tag", "2.50.0"], cwd=repo, check=True, capture_output=True)
            subprocess.run(["git", "checkout", "-b", "side", base_sha], cwd=repo, check=True, capture_output=True)
            (repo / "side.txt").write_text("side\n", encoding="utf-8")
            subprocess.run(["git", "add", "side.txt"], cwd=repo, check=True, capture_output=True)
            subprocess.run(["git", "commit", "-m", "unrelated commit"], cwd=repo, check=True, capture_output=True)
            side_sha = subprocess.run(["git", "rev-parse", "HEAD"], cwd=repo, capture_output=True, text=True, check=True).stdout.strip()

            with self.assertRaisesRegex(release_content.ReleaseContentError, "expected target repository"):
                release_content.parse_release_notes_entries("## What's Changed\n* fix: x by @a in https://github.com/evil/other/pull/9\n", "tisfeng/Easydict")

            direct_body = f"## What's Changed\n\n* feat: direct by @tisfeng in https://github.com/tisfeng/Easydict/commit/{included_sha}\n"
            parsed = release_content.parse_release_notes_entries(direct_body, "tisfeng/Easydict")
            self.assertEqual((len(parsed["entries"]), len(parsed["direct_commits"])), (0, 1))
            release = {"databaseId": 1001, "tagName": "2.50.0", "name": "2.50.0", "body": direct_body, "isDraft": True, "isPrerelease": True, "url": "https://github.com/tisfeng/Easydict/releases/tag/2.50.0", "publishedAt": "", "createdAt": "2026-12-06T00:00:00Z", "targetCommitish": "dev"}
            payload = release_content.capture_payload("tisfeng/Easydict", "2.50.0", release, version_commit=included_sha, git_dir=repo, release_ref="refs/tags/2.50.0")
            self.assertEqual(payload["direct_commits"][0]["commit_sha"], included_sha)

            unmerged_proc = subprocess.CompletedProcess(["gh"], 0, stdout=json.dumps({"number": 99, "title": "fix: unmerged", "state": "OPEN", "mergedAt": None, "url": "https://github.com/tisfeng/Easydict/pull/99", "author": {"login": "a"}}), stderr="")
            with patch.object(release_content.subprocess, "run", return_value=unmerged_proc):
                with self.assertRaisesRegex(release_content.ReleaseContentError, "is not merged"):
                    release_content.fetch_pr_policy("tisfeng/Easydict", 99)

            with self.assertRaisesRegex(release_content.ReleaseContentError, "not an ancestor"):
                release_content.capture_payload("tisfeng/Easydict", "2.50.0", dict(release, body=f"## What's Changed\n\n* bad by @tisfeng in https://github.com/tisfeng/Easydict/commit/{side_sha}\n"), version_commit=included_sha, git_dir=repo, release_ref="refs/tags/2.50.0")


if __name__ == "__main__":
    unittest.main()
