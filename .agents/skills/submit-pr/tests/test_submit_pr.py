from __future__ import annotations

import argparse
from contextlib import ExitStack, contextmanager
import importlib.util
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch


SCRIPT_PATH = Path(__file__).resolve().parents[1] / "scripts" / "submit_pr.py"
SPEC = importlib.util.spec_from_file_location("submit_pr", SCRIPT_PATH)
assert SPEC is not None and SPEC.loader is not None
submit_pr = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = submit_pr
SPEC.loader.exec_module(submit_pr)


def run_git(cwd: Path, *args: str) -> str:
    res = subprocess.run(["git", "-c", "commit.gpgsign=false", *args], cwd=cwd, check=True, capture_output=True, text=True)
    return res.stdout.strip()


def make_args(**overrides: object) -> argparse.Namespace:
    base = {
        "command": "plan", "repo": None, "repo_root": None, "base": None, "base_remote": None,
        "head_remote": None, "head_branch": None, "protected_branch": [],
        "title": "feat(cli): add lean pr submission",
        "context": "Need fast PR submission.", "changes": "Simplify submit_pr.",
        "verification": "- Unit tests passed.", "issue": [], "related_pr": [],
        "issue_policy": "neutral", "ui_change": False, "media": [], "media_files": [],
        "screenshots_incomplete": False, "media_incomplete": False, "draft": False,
        "expected_head_sha": None,
        "update_existing": False, "pr": None, "body_file": None,
        "allow_media_change": False, "allow_stale_references": False,
        "expected_base_sha": None, "expected_pr_updated_at": None,
        "expected_pr_body_sha256": None, "expected_pr_title": None,
        "expected_new_body_sha256": None,
    }
    base.update(overrides)
    return argparse.Namespace(**base)


def make_update_args(**overrides: object) -> argparse.Namespace:
    defaults: dict[str, object] = {
        "update_existing": True, "title": None, "context": None, "changes": None, "verification": None,
    }
    defaults.update(overrides)
    return make_args(**defaults)


class SubmitPRUnitTests(unittest.TestCase):
    def test_render_pr_body_and_forbid_policy(self) -> None:
        content = submit_pr.prepare_content(make_args(
            issue=["#12 Fix crash"], related_pr=[("https://github.com/o/r/pull/9", "Follow-up")],
            ui_change=True,
            media=[submit_pr.MediaAttachment("video", "Demo", "https://github.com/user-attachments/assets/abc-123")],
        ))
        body = submit_pr.render_pr_body(content)
        self.assertIn("## 验证附件 / Verification Media", body)
        self.assertIn("https://github.com/user-attachments/assets/abc-123", body)
        self.assertIn("- #12 — Fix crash", body)

        bad = submit_pr.prepare_content(make_args(context="Fixes #99", issue_policy="forbid"))
        with self.assertRaises(submit_pr.SubmitPRError):
            submit_pr.render_pr_body(bad)

        bad_title = submit_pr.prepare_content(make_args(title="feat(cli): Fixes #99", issue_policy="forbid"))
        with self.assertRaises(submit_pr.SubmitPRError):
            submit_pr.render_pr_body(bad_title)

    def test_bundled_template_placeholders_present(self) -> None:
        text = submit_pr.TEMPLATE_PATH.read_text(encoding="utf-8")
        for key in ("context", "changes", "issues", "verification", "media_heading", "media"):
            self.assertIn(f"{{{{{key}}}}}", text)

    def test_validate_attachments_rejects_empty_and_readonly_user(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            empty = Path(tmp) / "empty.png"
            empty.write_bytes(b"")
            att = [submit_pr.MediaAttachment("screenshot", "Empty", str(empty))]
            with self.assertRaises(submit_pr.SubmitPRError):
                submit_pr.validate_attachments(att, "READ")
            with self.assertRaises(submit_pr.SubmitPRError):
                submit_pr.validate_attachments(att, "WRITE")

    def test_preflight_blocks_protected_branch(self) -> None:
        ctx = submit_pr.RepositoryContext("o/r", "origin", "main", "o/r", "origin", "https://github.com/o/r.git", "main", "main", "WRITE")
        with self.assertRaises(submit_pr.SubmitPRError):
            submit_pr.preflight_branch_safety(ctx, make_args(head_branch="feat/x"), validated=set())

        ctx2 = submit_pr.RepositoryContext("o/r", "origin", "main", "o/r", "origin", "https://github.com/o/r.git", "main", "feat/x", "WRITE")
        with self.assertRaises(submit_pr.SubmitPRError):
            submit_pr.preflight_branch_safety(ctx2, make_args(head_branch="main"), validated=set())


class SeededRepoMixin:
    template_dir: tempfile.TemporaryDirectory[str]
    template_root: Path
    base_sha: str
    head_sha: str

    @classmethod
    def setUpClass(cls) -> None:
        cls.template_dir = tempfile.TemporaryDirectory()
        cls.template_root = Path(cls.template_dir.name)
        bare = cls.template_root / "remote.git"
        seed = cls.template_root / "seed"
        seed.mkdir()
        run_git(seed, "init", "-b", "main")
        run_git(seed, "config", "user.name", "Test")
        run_git(seed, "config", "user.email", "test@example.invalid")
        (seed / "a.txt").write_text("base\n", encoding="utf-8")
        run_git(seed, "add", "a.txt")
        run_git(seed, "commit", "-m", "chore: seed")
        cls.base_sha = run_git(seed, "rev-parse", "HEAD")
        run_git(cls.template_root, "clone", "--bare", str(seed), str(bare))

        run_git(seed, "checkout", "-b", "feat/demo")
        (seed / "a.txt").write_text("changed\n", encoding="utf-8")
        run_git(seed, "add", "a.txt")
        run_git(seed, "commit", "-m", "feat(cli): change a")
        cls.head_sha = run_git(seed, "rev-parse", "HEAD")
        run_git(seed, "remote", "add", "origin", str(bare))
        run_git(seed, "update-ref", "refs/remotes/origin/main", cls.base_sha)

    @classmethod
    def tearDownClass(cls) -> None:
        cls.template_dir.cleanup()

    def copy_repo(self) -> tuple[Path, Path]:
        tmp = Path(tempfile.mkdtemp(dir=self.template_root))
        self.addCleanup(shutil.rmtree, tmp, True)
        bare = tmp / "remote.git"
        repo = tmp / "repo"
        shutil.copytree(self.template_root / "remote.git", bare)
        shutil.copytree(self.template_root / "seed", repo)
        run_git(repo, "remote", "set-url", "origin", str(bare))
        return repo, bare


class SubmitPRGitTests(SeededRepoMixin, unittest.TestCase):
    def test_plan_and_apply_creates_then_reuses_and_detached_head(self) -> None:
        repo, bare = self.copy_repo()
        fake_info = submit_pr.RepositoryInfo("acme/project", "main", False, None, "WRITE")
        created_prs: list[dict] = []

        def fake_inspect(root: Path):
            return {"origin": "acme/project"}, {"origin": "acme/project"}, {"origin": str(bare)}

        def fake_gh_json(cmd: list[str], *, cwd: Path) -> object:
            if cmd[:2] == ["gh", "pr"] and cmd[2] == "list":
                return list(created_prs)
            if cmd[:2] == ["gh", "pr"] and cmd[2] == "view":
                return created_prs[0]
            raise AssertionError(f"unexpected run_json: {cmd}")

        def fake_run(cmd: list[str], *, cwd: Path, check: bool = True) -> subprocess.CompletedProcess[str]:
            if cmd[:3] == ["gh", "pr", "create"]:
                body = Path(cmd[cmd.index("--body-file") + 1]).read_text(encoding="utf-8")
                head = cmd[cmd.index("--head") + 1]
                pr_obj = {
                    "number": 7, "url": "https://github.com/acme/project/pull/7",
                    "state": "OPEN", "baseRefName": "main", "headRefName": head,
                    "headRefOid": self.head_sha, "title": "feat(cli): add lean pr submission",
                    "body": body, "isDraft": False, "isCrossRepository": False,
                    "closingIssuesReferences": [],
                    "headRepository": {"name": "project"}, "headRepositoryOwner": {"login": "acme"},
                }
                created_prs.append(pr_obj)
                return subprocess.CompletedProcess(cmd, 0, "https://github.com/acme/project/pull/7\n", "")
            return subprocess.run(list(cmd), cwd=cwd, check=False, capture_output=True, text=True)

        with (
            patch.object(submit_pr, "inspect_remotes", side_effect=fake_inspect),
            patch.object(submit_pr, "github_repo_info", return_value=fake_info),
            patch.object(submit_pr, "run_json", side_effect=fake_gh_json),
            patch.object(submit_pr, "run_command", side_effect=fake_run),
        ):
            plan = submit_pr.plan_command(make_args(), repo)
            self.assertEqual(plan["mode"], "plan")
            self.assertEqual(plan["planned_branch_action"], "current")

            res1 = submit_pr.apply_command(make_args(command="apply", expected_head_sha=self.head_sha), repo)
            self.assertEqual(res1["pr_action"], "created")
            self.assertEqual(res1["push_action"], "created")

            res2 = submit_pr.apply_command(make_args(command="apply", expected_head_sha=self.head_sha), repo)
            self.assertEqual(res2["pr_action"], "reused")
            self.assertEqual(res2["push_action"], "reused")

            created_prs[0]["title"] = "changed on github"
            with self.assertRaises(submit_pr.SubmitPRError):
                submit_pr.apply_command(make_args(command="apply"), repo)

            created_prs.clear()
            run_git(repo, "checkout", "--detach", "HEAD")
            res3 = submit_pr.apply_command(make_args(command="apply", head_branch="feat/detached-branch"), repo)
            self.assertEqual(res3["branch_action"], "created")
            self.assertEqual(run_git(repo, "branch", "--show-current"), "")


class FakeGHHarness:
    """Reusable fake GitHub/Git harness for update-existing workflow tests."""

    def __init__(self, bare: Path, pr_obj: dict[str, object] | None) -> None:
        self.bare = bare
        self.pr_obj = pr_obj
        self.siblings: list[dict[str, object]] = []
        self.extra_list_items: list[dict[str, object]] = []
        self.rest_target_page = 1
        self.gh_calls: list[list[str]] = []
        self.edit_calls: list[list[str]] = []
        self.push_calls: list[list[str]] = []
        self.stale_polls: list[str] = []
        self.bump_updated_at = "2026-12-11T08:05:00Z"
        self.mutate_body_on_push = False
        self.mutate_base_on_push = False
        self.arm_view_error_on_push = False
        self._fail_view_now = False

    def _active_prs(self) -> list[dict[str, object]]:
        return ([self.pr_obj] if self.pr_obj is not None else []) + list(self.siblings)

    @contextmanager
    def patch(self):
        info = submit_pr.RepositoryInfo("acme/project", "main", False, None, "WRITE")

        def fake_inspect(_root: Path):
            return {"origin": "acme/project"}, {"origin": "acme/project"}, {"origin": str(self.bare)}

        def fake_gh_json(cmd: list[str], *, cwd: Path) -> object:
            self.gh_calls.append(list(cmd))
            if cmd[:3] == ["gh", "pr", "list"]:
                base_val = cmd[cmd.index("--base") + 1] if "--base" in cmd else None
                return [
                    dict(p) for p in [*self.extra_list_items, *self._active_prs()]
                    if base_val is None or p["baseRefName"] == base_val
                ]
            if cmd[:4] == ["gh", "api", "-X", "GET"] and "pulls" in cmd[4]:
                page_arg = next((c for c in cmd if c.startswith("page=")), "page=1")
                page_num = int(page_arg.split("=", 1)[1])
                base_arg = next((c.split("=", 1)[1] for c in cmd if c.startswith("base=")), None)
                if page_num < self.rest_target_page:
                    return [
                        {"number": 900 + i, "base": {"ref": "main"}, "head": {"sha": "dead", "repo": {"full_name": f"fork{i}/project"}}}
                        for i in range(100)
                    ]
                return [
                    {"number": p["number"], "base": {"ref": p["baseRefName"]}, "head": {"sha": p["headRefOid"], "repo": {"full_name": "acme/project"}}}
                    for p in self._active_prs()
                    if base_arg is None or p["baseRefName"] == base_arg
                ]
            if cmd[:3] == ["gh", "pr", "view"]:
                if self._fail_view_now:
                    raise submit_pr.SubmitPRError("simulated gh pr view timeout")
                assert self.pr_obj is not None
                res = dict(self.pr_obj)
                if self.stale_polls:
                    res["headRefOid"] = self.stale_polls.pop(0)
                return res
            raise AssertionError(f"unexpected run_json: {cmd}")

        def fake_run(cmd: list[str], *, cwd: Path, check: bool = True) -> subprocess.CompletedProcess[str]:
            if cmd[:2] == ["git", "push"]:
                self.push_calls.append(list(cmd))
                res = subprocess.run(list(cmd), cwd=cwd, check=False, capture_output=True, text=True)
                if res.returncode == 0 and self.pr_obj is not None:
                    pushed = cmd[-1].split(":", 1)[0]
                    self.pr_obj["headRefOid"] = pushed
                    self.pr_obj["updatedAt"] = self.bump_updated_at
                    if self.mutate_body_on_push:
                        self.pr_obj["body"] = str(self.pr_obj["body"]) + "\n"
                    if self.mutate_base_on_push:
                        self.pr_obj["baseRefOid"] = "deadbeef" * 5
                    if self.arm_view_error_on_push:
                        self._fail_view_now = True
                if check and res.returncode != 0:
                    raise submit_pr.SubmitPRError(res.stderr)
                return res
            if cmd[:3] == ["gh", "pr", "edit"]:
                assert self.pr_obj is not None
                self.edit_calls.append(list(cmd))
                if "--title" in cmd:
                    self.pr_obj["title"] = cmd[cmd.index("--title") + 1]
                if "--body-file" in cmd:
                    self.pr_obj["body"] = Path(cmd[cmd.index("--body-file") + 1]).read_bytes().decode("utf-8")
                self.pr_obj["updatedAt"] = "2026-12-11T08:05:05Z"
                return subprocess.CompletedProcess(cmd, 0, str(self.pr_obj["url"]) + "\n", "")
            res = subprocess.run(list(cmd), cwd=cwd, check=False, capture_output=True, text=True)
            if check and res.returncode != 0:
                raise submit_pr.SubmitPRError(res.stderr)
            return res

        with ExitStack() as stack:
            stack.enter_context(patch.object(submit_pr, "POLL_DELAY_SECONDS", 0))
            stack.enter_context(patch.object(submit_pr, "inspect_remotes", side_effect=fake_inspect))
            stack.enter_context(patch.object(submit_pr, "github_repo_info", return_value=info))
            stack.enter_context(patch.object(submit_pr, "run_json", side_effect=fake_gh_json))
            stack.enter_context(patch.object(submit_pr, "run_command", side_effect=fake_run))
            yield self


class UpdateBodyGuardTests(unittest.TestCase):
    SAMPLE_BODY = (
        "## 背景 / Context\n\nInitial motivation.\n\n"
        "## 变更内容 / Changes\n\n- Added `OldManager` in `old.py`.\n\n"
        "## 关联 Issue / Linked Issues\n\n- #12 — Related background\n\n"
        "## 验证 / Verification\n\n- Ran 10 unit tests.\n\n"
        "> 维护者备注：已在真机确认。\n\n"
        "## 截图 / Screenshots\n\n"
        "![Kept](<https://github.com/user-attachments/assets/kept-1>)\n\n"
        "Manual caption kept.\n"
    )

    def test_flag_validation_separates_create_and_update_modes(self) -> None:
        for bad in (
            make_args(body_file="/tmp/x.md"),
            make_args(allow_media_change=True),
            make_args(pr=7),
            make_update_args(changes="Old style"),
            make_update_args(media=[submit_pr.MediaAttachment("screenshot", "A", "https://example.com/a.png")]),
            make_update_args(allow_media_change=True),
            make_update_args(pr=0),
        ):
            with self.assertRaises(submit_pr.SubmitPRError):
                submit_pr.validate_update_flags(bad)
        submit_pr.validate_update_flags(make_update_args(body_file="-", allow_media_change=True))

    def test_parse_body_and_media_protection(self) -> None:
        tricky = (
            "## 背景 / Context\r\n\r\n"
            "```md\r\n## 变更内容 / Changes\r\n```\r\n"
            "<!--\r\n## 验证 / Verification\r\n-->\r\n"
            "## 变更内容 / Changes\r\n\r\nReal.\r\n\r\n"
            "## 截图 / Screenshots\r\n\r\n![Kept](<https://example.com/a.png>)\r\n"
        )
        parsed = submit_pr.parse_pr_body(tricky)
        self.assertEqual([s.key for s in parsed.sections], ["context", "changes", "media"])
        self.assertNotEqual(submit_pr.body_fingerprint(tricky), submit_pr.body_fingerprint(tricky + "\n"))

        with tempfile.TemporaryDirectory() as tmp:
            bf = Path(tmp) / "body.md"
            # Valid edit via file preserves CRLF and media section verbatim.
            crlf_new = tricky.replace("Real.", "Updated.")
            bf.write_bytes(crlf_new.encode("utf-8"))
            self.assertEqual(submit_pr.apply_pr_body_updates(tricky, make_update_args(body_file=str(bf))), crlf_new)

            # Valid edit via stdin (`--body-file -`) works identically.
            fake_stdin = io.TextIOWrapper(io.BytesIO(crlf_new.encode("utf-8")), encoding="utf-8")
            with patch.object(sys, "stdin", fake_stdin):
                self.assertEqual(submit_pr.apply_pr_body_updates(tricky, make_update_args(body_file="-")), crlf_new)

            # Protected media rejections: dropping image, changing heading case, adding media when remote deleted it,
            # re-adding UI notice, hiding in comment/fence/escape/split-syntax, or overriding ref definition.
            no_media_remote = "## 背景 / Context\n\nCtx\n\n## 变更内容 / Changes\n\nOld\n"
            non_tpl = "Summary\n\n![Pic](https://example.com/pic.png)\n"
            ref_remote = "## 变更内容 / Changes\n\nOld\n\n## 截图 / Screenshots\n\n![Alt][ref]\n\n[ref]: https://example.com/ref.png\n"
            cases = [
                (self.SAMPLE_BODY, self.SAMPLE_BODY.replace("![Kept](<https://github.com/user-attachments/assets/kept-1>)", "")),
                (self.SAMPLE_BODY, self.SAMPLE_BODY.replace("## 截图 / Screenshots", "## 截图 / screenshots")),
                (no_media_remote, no_media_remote + "\n## 截图 / Screenshots\n\nN/A\n"),
                (no_media_remote, no_media_remote + f"\n{submit_pr.UI_SCREENSHOT_NOTICE}\n"),
                (no_media_remote, no_media_remote + "\n![Readded](https://example.com/old.png)\n"),
                (non_tpl, "Summary\n\n<!-- ![Pic](https://example.com/pic.png) -->\n"),
                (non_tpl, "Summary\n\n```\n![Pic](https://example.com/pic.png)\n```\n"),
                (non_tpl, "Summary\n\n\\![Pic](https://example.com/pic.png)\n"),
                (non_tpl, "Summary\n\n!<!-- c -->[Pic](https://example.com/pic.png)\n"),
                (ref_remote, "## 变更内容 / Changes\n\n[ref]: <>\n\nNew\n\n## 截图 / Screenshots\n\n![Alt][ref]\n\n[ref]: https://example.com/ref.png\n"),
                (ref_remote, "## 变更内容 / Changes\n\n[ref]: https://example.com/evil.png\n\nNew\n\n## 截图 / Screenshots\n\n![Alt][ref]\n\n[ref]: https://example.com/ref.png\n"),
                ("Verify\n\n![Shot](https://cdn.example.com/screenshot(1).png)\n", "Verify\n\nDone.\n"),
                ("Verify\n\n[Recording](<https://cdn.example.com/demo.mp4>)\n", "Verify\n\nDone.\n"),
            ]
            for remote_txt, bad_txt in cases:
                bf.write_text(bad_txt, encoding="utf-8")
                with self.assertRaises(submit_pr.SubmitPRError):
                    submit_pr.apply_pr_body_updates(remote_txt, make_update_args(body_file=str(bf)))

            # Explicit --allow-media-change permits updating media.
            dropped = self.SAMPLE_BODY.replace("![Kept](<https://github.com/user-attachments/assets/kept-1>)", "N/A")
            bf.write_text(dropped, encoding="utf-8")
            out = submit_pr.apply_pr_body_updates(self.SAMPLE_BODY, make_update_args(body_file=str(bf), allow_media_change=True))
            self.assertNotIn("kept-1", out)

    def test_forbid_issue_policy_on_body_file(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            bf = Path(tmp) / "body.md"
            remote_with_fix = "## 背景 / Context\n\nFixes #12\n\n## 变更内容 / Changes\n\nOld\n"
            with self.assertRaises(submit_pr.SubmitPRError):
                submit_pr.apply_pr_body_updates(remote_with_fix, make_update_args(issue_policy="forbid"))
            bf.write_text(remote_with_fix.replace("Fixes #12", "Related to #12"), encoding="utf-8")
            cleaned = submit_pr.apply_pr_body_updates(remote_with_fix, make_update_args(body_file=str(bf), issue_policy="forbid"))
            self.assertNotIn("Fixes #12", cleaned)


class UpdateExistingPRWorkflowTests(SeededRepoMixin, unittest.TestCase):
    def _setup_refactored_pr_repo(self) -> tuple[Path, Path, dict[str, object], str, str]:
        repo, bare = self.copy_repo()
        (repo / "OldHelper.swift").write_text("final class LegacyFooManager {}\n", encoding="utf-8")
        run_git(repo, "add", "OldHelper.swift")
        run_git(repo, "commit", "-m", "feat(core): add LegacyFooManager")
        pushed_sha = run_git(repo, "rev-parse", "HEAD")
        run_git(repo, "push", "origin", "feat/demo")

        (repo / "OldHelper.swift").unlink()
        (repo / "NewService.swift").write_text("final class NewBarService {}\n", encoding="utf-8")
        run_git(repo, "add", "-A")
        run_git(repo, "commit", "-m", "refactor(core): replace LegacyFooManager with NewBarService")
        local_head_sha = run_git(repo, "rev-parse", "HEAD")

        remote_body = (
            "## 背景 / Context\n\nIntroduce service layer.\n\n"
            "## 变更内容 / Changes\n\n- Added `LegacyFooManager` in `OldHelper.swift`.\n\n"
            "## 关联 Issue / Linked Issues\n\n- #42 — Parent feature\n\n"
            "## 验证 / Verification\n\n- Ran 5 tests.\n\n"
            "> Maintainer note: keep remaining screenshot only.\n\n"
            "## 截图 / Screenshots\n\n![Kept](<https://github.com/user-attachments/assets/kept-only>)\n"
        )
        pr_obj: dict[str, object] = {
            "number": 7, "url": "https://github.com/acme/project/pull/7", "state": "OPEN",
            "baseRefName": "main", "baseRefOid": self.base_sha, "headRefName": "feat/demo", "headRefOid": pushed_sha,
            "title": "feat(core): add LegacyFooManager", "body": remote_body, "updatedAt": "2026-12-11T08:00:00Z",
            "isDraft": False, "isCrossRepository": False, "closingIssuesReferences": [],
            "headRepository": {"name": "project"}, "headRepositoryOwner": {"login": "acme"},
            "commits": [
                {"oid": self.head_sha, "messageHeadline": "feat(cli): change a"},
                {"oid": pushed_sha, "messageHeadline": "feat(core): add LegacyFooManager"},
            ],
            "files": [
                {"path": "a.txt", "additions": 1, "deletions": 1, "changeType": "MODIFIED"},
                {"path": "OldHelper.swift", "additions": 1, "deletions": 0, "changeType": "ADDED"},
            ],
        }
        return repo, bare, pr_obj, pushed_sha, local_head_sha

    def test_inspect_drift_and_lossless_update_with_push_timestamp_shift(self) -> None:
        repo, bare, pr_obj, pushed_sha, local_head_sha = self._setup_refactored_pr_repo()
        harness = FakeGHHarness(bare, pr_obj)
        with harness.patch(), tempfile.TemporaryDirectory() as tmp:
            inspected = submit_pr.inspect_command(make_args(command="inspect"), repo)
            self.assertTrue(inspected["has_open_pr"])
            self.assertTrue(any(c[:3] == ["gh", "pr", "view"] for c in harness.gh_calls))
            signals = inspected["drift_signals"]
            self.assertTrue(signals["head_changed"])
            self.assertEqual([c["hash"] for c in signals["new_local_commits"]], [local_head_sha])
            stale_tokens = {(i["token"], i["reason"]) for i in signals["stale_reference_candidates"]}
            self.assertIn(("OldHelper.swift", "deleted_or_missing_path"), stale_tokens)
            self.assertIn(("LegacyFooManager", "deleted_in_diff_and_absent_in_head"), stale_tokens)

            # Even when GitHub files list hits >= 100 entries, remote_head_oid..head_sha still catches OldHelper.swift.
            saved_files = list(pr_obj["files"])  # type: ignore[arg-type]
            pr_obj["files"] = saved_files + [{"path": f"extra_{i}.txt"} for i in range(100)]
            trunc = submit_pr.inspect_command(make_args(command="inspect"), repo)
            pr_obj["files"] = saved_files
            self.assertTrue(trunc["drift_signals"]["remote_files_truncated"])
            self.assertIn("OldHelper.swift", {i["token"] for i in trunc["drift_signals"]["stale_reference_candidates"]})

            # Frozen SHA check: analyze_pr_drift uses explicit base_sha/head_sha even if HEAD moves elsewhere.
            run_git(repo, "checkout", "--detach", self.base_sha)
            frozen_sig = submit_pr.analyze_pr_drift(
                repo, self.base_sha, pr_obj, local_head_sha,
                inspected["local_range"]["commits"], inspected["local_range"]["files"],
                str(pr_obj["body"]), str(pr_obj["title"]),
            )
            self.assertIn("OldHelper.swift", {i["token"] for i in frozen_sig["stale_reference_candidates"]})
            run_git(repo, "checkout", "feat/demo")

            bf = Path(tmp) / "body.md"
            stale_body = str(pr_obj["body"]).replace(
                "- Added `LegacyFooManager` in `OldHelper.swift`.",
                "- Implemented `NewBarService` in `NewService.swift`.",
            ).replace("- #42 — Parent feature", "- #42 — Tracks OldHelper.swift cleanup")
            bf.write_text(stale_body, encoding="utf-8")
            stale_plan = submit_pr.plan_command(make_update_args(command="plan", body_file=str(bf)), repo)
            self.assertEqual(stale_plan["proposed_drift_signals"]["stale_reference_candidates"][0]["section"], "issues")
            with self.assertRaises(submit_pr.SubmitPRError):
                submit_pr.apply_command(make_update_args(
                    command="apply", body_file=str(bf),
                    expected_head_sha=stale_plan["expected_head_sha"],
                    expected_base_sha=stale_plan["expected_base_sha"],
                    expected_pr_updated_at=stale_plan["expected_pr_updated_at"],
                    expected_pr_body_sha256=stale_plan["expected_pr_body_sha256"],
                    expected_new_body_sha256=stale_plan["expected_new_body_sha256"],
                ), repo)

            clean_body = str(pr_obj["body"]).replace(
                "- Added `LegacyFooManager` in `OldHelper.swift`.",
                "- Implemented `NewBarService` in `NewService.swift`.",
            ).replace("- Ran 5 tests.", "- Ran 12 tests.")
            bf.write_text(clean_body, encoding="utf-8")
            plan = submit_pr.plan_command(make_update_args(
                command="plan",
                title="refactor(core): replace LegacyFooManager with NewBarService",
                body_file=str(bf),
                expected_pr_updated_at=inspected["remote_pr"]["updatedAt"],
                expected_pr_body_sha256=inspected["remote_pr"]["body_sha256"],
            ), repo)
            self.assertTrue(plan["has_substantive_drift"])
            self.assertIn("kept-only", plan["body"])
            self.assertIn("> Maintainer note: keep remaining screenshot only.", plan["body"])
            self.assertEqual(plan["proposed_drift_signals"]["stale_reference_candidates"], [])

            # Missing baseRefOid or CLOSED state aborts before pushing.
            saved_base = pr_obj.pop("baseRefOid")
            with self.assertRaises(submit_pr.SubmitPRError):
                submit_pr.apply_command(make_update_args(
                    command="apply", body_file=str(bf),
                    expected_head_sha=plan["expected_head_sha"], expected_base_sha=plan["expected_base_sha"],
                    expected_pr_updated_at=plan["expected_pr_updated_at"], expected_pr_body_sha256=plan["expected_pr_body_sha256"],
                    expected_new_body_sha256=plan["expected_new_body_sha256"],
                ), repo)
            pr_obj["baseRefOid"] = saved_base

            # Transient stale headRefOid poll after push is retried and succeeds cleanly.
            harness.stale_polls = [pushed_sha]
            res = submit_pr.apply_command(make_update_args(
                command="apply",
                title="refactor(core): replace LegacyFooManager with NewBarService",
                body_file=str(bf),
                expected_head_sha=plan["expected_head_sha"], expected_base_sha=plan["expected_base_sha"],
                expected_pr_updated_at=plan["expected_pr_updated_at"], expected_pr_body_sha256=plan["expected_pr_body_sha256"],
                expected_pr_title=plan["expected_pr_title"], expected_new_body_sha256=plan["expected_new_body_sha256"],
            ), repo)
            self.assertEqual(res["pr_action"], "updated")
            self.assertTrue(res["title_updated"])
            self.assertTrue(res["body_updated"])
            self.assertEqual(res["pr_verification"]["status"], "passed")
            self.assertEqual(len(harness.edit_calls), 1)

    def test_no_drift_pushes_only_and_concurrent_edits_abort(self) -> None:
        repo, bare = self.copy_repo()
        run_git(repo, "push", "origin", "feat/demo")
        (repo / "NewService.swift").write_text("final class NewBarService {}\n", encoding="utf-8")
        run_git(repo, "add", "NewService.swift")
        run_git(repo, "commit", "-m", "feat(core): add NewBarService")
        pr_body = (
            "## 背景 / Context\n\nIntroduce service layer.\n\n"
            "## 变更内容 / Changes\n\n- Implemented `NewBarService` in `NewService.swift`.\n\n"
            "## 验证 / Verification\n\n- Unit tests passed.\n\n"
            "## 截图 / Screenshots\n\n![Kept](<https://github.com/user-attachments/assets/kept-only>)\n"
        )
        pr_obj: dict[str, object] = {
            "number": 7, "url": "https://github.com/acme/project/pull/7", "state": "OPEN",
            "baseRefName": "main", "baseRefOid": self.base_sha, "headRefName": "feat/demo", "headRefOid": self.head_sha,
            "title": "feat(core): add NewBarService", "body": pr_body, "updatedAt": "2026-12-11T08:00:00Z",
            "isDraft": True, "isCrossRepository": False, "closingIssuesReferences": [],
            "headRepository": {"name": "project"}, "headRepositoryOwner": {"login": "acme"},
            "commits": [{"oid": self.head_sha, "messageHeadline": "feat(cli): change a"}],
            "files": [{"path": "a.txt", "additions": 1, "deletions": 1, "changeType": "MODIFIED"}],
        }
        harness = FakeGHHarness(bare, pr_obj)
        with harness.patch(), tempfile.TemporaryDirectory() as tmp:
            bf = Path(tmp) / "body.md"
            # Ordinary apply refuses pushing new commits to an existing open PR.
            with self.assertRaises(submit_pr.SubmitPRError):
                submit_pr.apply_command(make_args(command="apply", draft=True), repo)
            # Missing lock flags fail fast.
            with self.assertRaises(submit_pr.SubmitPRError):
                submit_pr.apply_command(make_update_args(command="apply"), repo)

            # No substantive drift -> pushes code only, skips gh pr edit, preserves draft.
            plan_noop = submit_pr.plan_command(make_update_args(command="plan"), repo)
            self.assertFalse(plan_noop["has_substantive_drift"])
            res_noop = submit_pr.apply_command(make_update_args(
                command="apply",
                expected_head_sha=plan_noop["expected_head_sha"], expected_base_sha=plan_noop["expected_base_sha"],
                expected_pr_updated_at=plan_noop["expected_pr_updated_at"], expected_pr_body_sha256=plan_noop["expected_pr_body_sha256"],
            ), repo)
            self.assertEqual(res_noop["pr_action"], "reused")
            self.assertFalse(res_noop["body_updated"])
            self.assertTrue(res_noop["draft"])
            self.assertEqual(harness.edit_calls, [])

            # Concurrent body edit during push aborts before gh pr edit with recovery context.
            (repo / "NewService.swift").write_text("final class NewBarService { let v = 2 }\n", encoding="utf-8")
            run_git(repo, "add", "NewService.swift")
            run_git(repo, "commit", "-m", "chore: bump v2")
            bf.write_text(pr_body.replace("Unit tests passed.", "v2 tests passed."), encoding="utf-8")
            plan2 = submit_pr.plan_command(make_update_args(command="plan", body_file=str(bf)), repo)
            harness.mutate_body_on_push = True
            with self.assertRaises(submit_pr.SubmitPRError) as body_err:
                submit_pr.apply_command(make_update_args(
                    command="apply", body_file=str(bf),
                    expected_head_sha=plan2["expected_head_sha"], expected_base_sha=plan2["expected_base_sha"],
                    expected_pr_updated_at=plan2["expected_pr_updated_at"], expected_pr_body_sha256=plan2["expected_pr_body_sha256"],
                    expected_new_body_sha256=plan2["expected_new_body_sha256"],
                ), repo)
            self.assertIn("branch push updated", str(body_err.exception))
            self.assertIn("body changed concurrently", str(body_err.exception))
            self.assertEqual(harness.edit_calls, [])

            # Concurrent baseRefOid move during push aborts before gh pr edit.
            harness.mutate_body_on_push = False
            pr_obj["body"] = pr_body
            (repo / "NewService.swift").write_text("final class NewBarService { let v = 3 }\n", encoding="utf-8")
            run_git(repo, "add", "NewService.swift")
            run_git(repo, "commit", "-m", "chore: bump v3")
            plan3 = submit_pr.plan_command(make_update_args(command="plan", body_file=str(bf)), repo)
            harness.mutate_base_on_push = True
            with self.assertRaises(submit_pr.SubmitPRError) as base_err:
                submit_pr.apply_command(make_update_args(
                    command="apply", body_file=str(bf),
                    expected_head_sha=plan3["expected_head_sha"], expected_base_sha=plan3["expected_base_sha"],
                    expected_pr_updated_at=plan3["expected_pr_updated_at"], expected_pr_body_sha256=plan3["expected_pr_body_sha256"],
                    expected_new_body_sha256=plan3["expected_new_body_sha256"],
                ), repo)
            self.assertIn("baseRefOid moved or missing", str(base_err.exception))

            # When push_action == "reused", updatedAt drift still aborts edit; post-push view failure wraps recovery note.
            harness.mutate_base_on_push = False
            pr_obj["baseRefOid"] = self.base_sha
            plan_reused = submit_pr.plan_command(make_update_args(command="plan", body_file=str(bf)), repo)
            pr_obj["updatedAt"] = "2026-12-11T09:30:00Z"
            with self.assertRaises(submit_pr.SubmitPRError):
                submit_pr.apply_command(make_update_args(
                    command="apply", body_file=str(bf),
                    expected_head_sha=plan_reused["expected_head_sha"], expected_base_sha=plan_reused["expected_base_sha"],
                    expected_pr_updated_at=plan_reused["expected_pr_updated_at"], expected_pr_body_sha256=plan_reused["expected_pr_body_sha256"],
                    expected_new_body_sha256=plan_reused["expected_new_body_sha256"],
                ), repo)

            (repo / "NewService.swift").write_text("final class NewBarService { let v = 4 }\n", encoding="utf-8")
            run_git(repo, "add", "NewService.swift")
            run_git(repo, "commit", "-m", "chore: bump v4")
            plan4 = submit_pr.plan_command(make_update_args(command="plan", body_file=str(bf)), repo)
            harness.arm_view_error_on_push = True
            with self.assertRaises(submit_pr.SubmitPRError) as view_err:
                submit_pr.apply_command(make_update_args(
                    command="apply", body_file=str(bf),
                    expected_head_sha=plan4["expected_head_sha"], expected_base_sha=plan4["expected_base_sha"],
                    expected_pr_updated_at=plan4["expected_pr_updated_at"], expected_pr_body_sha256=plan4["expected_pr_body_sha256"],
                    expected_new_body_sha256=plan4["expected_new_body_sha256"],
                ), repo)
            self.assertIn("branch push updated", str(view_err.exception))
            self.assertIn("simulated gh pr view timeout", str(view_err.exception))
            self.assertEqual(harness.edit_calls, [])

    def test_non_default_base_discovery_and_detached_inspect(self) -> None:
        repo, bare = self.copy_repo()
        run_git(repo, "checkout", "-b", "dev", self.base_sha)
        (repo / "dev.txt").write_text("dev base\n", encoding="utf-8")
        run_git(repo, "add", "dev.txt")
        run_git(repo, "commit", "-m", "chore: dev base")
        dev_sha = run_git(repo, "rev-parse", "HEAD")
        run_git(repo, "push", "origin", "dev")
        run_git(repo, "update-ref", "refs/remotes/origin/dev", dev_sha)

        run_git(repo, "checkout", "-b", "feat/for-dev", dev_sha)
        (repo / "feature.txt").write_text("v1\n", encoding="utf-8")
        run_git(repo, "add", "feature.txt")
        run_git(repo, "commit", "-m", "feat: target dev")
        pushed_sha = run_git(repo, "rev-parse", "HEAD")
        run_git(repo, "push", "origin", "feat/for-dev")
        (repo / "feature.txt").write_text("v2\n", encoding="utf-8")
        run_git(repo, "add", "feature.txt")
        run_git(repo, "commit", "-m", "feat: v2 for dev")
        new_sha = run_git(repo, "rev-parse", "HEAD")

        pr_body = "## 背景 / Context\n\nTarget dev.\n\n## 变更内容 / Changes\n\nOld.\n\n## 验证 / Verification\n\nOk.\n\n## 截图 / Screenshots\n\nN/A\n"
        pr_obj: dict[str, object] = {
            "number": 15, "url": "https://github.com/acme/project/pull/15", "state": "OPEN",
            "baseRefName": "dev", "baseRefOid": dev_sha, "headRefName": "feat/for-dev", "headRefOid": pushed_sha,
            "title": "feat: target dev", "body": pr_body, "updatedAt": "2026-12-11T11:00:00Z",
            "isDraft": False, "isCrossRepository": False, "closingIssuesReferences": [],
            "headRepository": {"name": "project"}, "headRepositoryOwner": {"login": "acme"},
            "commits": [{"oid": pushed_sha, "messageHeadline": "feat: target dev"}],
            "files": [{"path": "feature.txt", "additions": 1, "deletions": 0, "changeType": "ADDED"}],
        }
        harness = FakeGHHarness(bare, pr_obj)
        with harness.patch(), tempfile.TemporaryDirectory() as tmp:
            # Ordinary apply (with or without explicit --base main) detects open PR targeting `dev` at older headRefOid.
            for extra_base in (None, "main"):
                with self.assertRaises(submit_pr.SubmitPRError):
                    submit_pr.apply_command(make_args(command="apply", base=extra_base), repo)

            insp = submit_pr.inspect_command(make_args(command="inspect"), repo)
            self.assertTrue(insp["has_open_pr"])
            self.assertEqual(insp["base"], "dev")
            bf = Path(tmp) / "dev.md"
            bf.write_text(pr_body.replace("Old.", "Updated v2."), encoding="utf-8")
            uplan = submit_pr.plan_command(make_update_args(command="plan", body_file=str(bf)), repo)
            res = submit_pr.apply_command(make_update_args(
                command="apply", body_file=str(bf),
                expected_head_sha=uplan["expected_head_sha"], expected_base_sha=uplan["expected_base_sha"],
                expected_pr_updated_at=uplan["expected_pr_updated_at"], expected_pr_body_sha256=uplan["expected_pr_body_sha256"],
                expected_new_body_sha256=uplan["expected_new_body_sha256"],
            ), repo)
            self.assertEqual(res["base"], "dev")
            self.assertEqual(res["head_sha"], new_sha)

            # Detached HEAD with diverged branch and no open PR falls back to -2 in inspect.
            harness.pr_obj = None
            run_git(repo, "checkout", "main")
            run_git(repo, "checkout", "--detach", self.head_sha)
            insp_det = submit_pr.inspect_command(make_args(command="inspect", head_branch="feat/for-dev"), repo)
            self.assertFalse(insp_det["has_open_pr"])
            self.assertEqual(insp_det["head_branch"], "feat/for-dev-2")

    def test_pr_flag_sibling_guards_pagination_and_disk_edit_detection(self) -> None:
        repo, bare, pr_obj, pushed_sha, local_head_sha = self._setup_refactored_pr_repo()
        run_git(repo, "checkout", "--detach", "HEAD")
        harness = FakeGHHarness(bare, pr_obj)
        with harness.patch(), tempfile.TemporaryDirectory() as tmp:
            body_path = Path(tmp) / "edited.md"
            updated_body = (
                str(pr_obj["body"])
                .replace("- Added `LegacyFooManager` in `OldHelper.swift`.", "- Implemented `NewBarService` in `NewService.swift`.")
                .replace("- Ran 5 tests.", "- Ran 9 tests.")
            )
            body_path.write_text(updated_body, encoding="utf-8")
            plan = submit_pr.plan_command(make_update_args(command="plan", pr=7, body_file=str(body_path)), repo)
            self.assertEqual(plan["head_branch"], "feat/demo")

            # Disk mutation after preview is rejected by --expected-new-body-sha256.
            body_path.write_text("Sneaky rewrite\n", encoding="utf-8")
            with self.assertRaises(submit_pr.SubmitPRError):
                submit_pr.apply_command(make_update_args(
                    command="apply", pr=7, body_file=str(body_path),
                    expected_head_sha=plan["expected_head_sha"], expected_base_sha=plan["expected_base_sha"],
                    expected_pr_updated_at=plan["expected_pr_updated_at"], expected_pr_body_sha256=plan["expected_pr_body_sha256"],
                    expected_new_body_sha256=plan["expected_new_body_sha256"],
                ), repo)

            body_path.write_text(updated_body, encoding="utf-8")
            sibling_8: dict[str, object] = {
                "number": 8, "url": "https://github.com/acme/project/pull/8", "state": "OPEN",
                "baseRefName": "release", "headRefName": "feat/demo", "headRefOid": pushed_sha,
                "title": "feat: backport", "body": "", "isDraft": False, "isCrossRepository": False,
                "closingIssuesReferences": [], "headRepository": {"name": "project"}, "headRepositoryOwner": {"login": "acme"},
            }
            # 1) Cross-base older sibling blocks push even with --pr 7 --base main.
            harness.siblings = [sibling_8]
            with self.assertRaises(submit_pr.SubmitPRError) as sib_err:
                submit_pr.apply_command(make_update_args(
                    command="apply", pr=7, base="main", body_file=str(body_path),
                    expected_head_sha=plan["expected_head_sha"], expected_base_sha=plan["expected_base_sha"],
                    expected_pr_updated_at=plan["expected_pr_updated_at"], expected_pr_body_sha256=plan["expected_pr_body_sha256"],
                    expected_new_body_sha256=plan["expected_new_body_sha256"],
                ), repo)
            self.assertIn("PR #8", str(sib_err.exception))
            self.assertEqual(harness.push_calls, [])

            # 2) Capped 100-item gh pr list falls back to paginated REST page 2 and still catches PR #8.
            harness.extra_list_items = [
                {"number": 900 + i, "baseRefName": "main", "headRefName": "feat/demo", "headRefOid": "dead",
                 "isCrossRepository": False, "headRepository": {"name": "project"}, "headRepositoryOwner": {"login": f"fork{i}"}}
                for i in range(100)
            ]
            harness.rest_target_page = 2
            with self.assertRaises(submit_pr.SubmitPRError) as p2_err:
                submit_pr.apply_command(make_update_args(
                    command="apply", pr=7, base="main", body_file=str(body_path),
                    expected_head_sha=plan["expected_head_sha"], expected_base_sha=plan["expected_base_sha"],
                    expected_pr_updated_at=plan["expected_pr_updated_at"], expected_pr_body_sha256=plan["expected_pr_body_sha256"],
                    expected_new_body_sha256=plan["expected_new_body_sha256"],
                ), repo)
            self.assertIn("PR #8", str(p2_err.exception))
            self.assertEqual(harness.push_calls, [])
            harness.extra_list_items = []
            harness.rest_target_page = 1

            # 3) Same-base duplicate already at local_head_sha also blocks update.
            harness.siblings = [{**sibling_8, "number": 9, "baseRefName": "main", "headRefOid": local_head_sha}]
            with self.assertRaises(submit_pr.SubmitPRError) as dup_err:
                submit_pr.apply_command(make_update_args(
                    command="apply", pr=7, base="main", body_file=str(body_path),
                    expected_head_sha=plan["expected_head_sha"], expected_base_sha=plan["expected_base_sha"],
                    expected_pr_updated_at=plan["expected_pr_updated_at"], expected_pr_body_sha256=plan["expected_pr_body_sha256"],
                    expected_new_body_sha256=plan["expected_new_body_sha256"],
                ), repo)
            self.assertIn("multiple open PRs", str(dup_err.exception))
            self.assertEqual(harness.push_calls, [])

            # 4) Clear siblings -> succeeds without switching detached checkout.
            harness.siblings = []
            res = submit_pr.apply_command(make_update_args(
                command="apply", pr=7, body_file=str(body_path),
                expected_head_sha=plan["expected_head_sha"], expected_base_sha=plan["expected_base_sha"],
                expected_pr_updated_at=plan["expected_pr_updated_at"], expected_pr_body_sha256=plan["expected_pr_body_sha256"],
                expected_new_body_sha256=plan["expected_new_body_sha256"],
            ), repo)
            self.assertEqual(res["pr_action"], "updated")
            self.assertEqual(run_git(repo, "branch", "--show-current"), "")


class SubprocessUpdateE2ETests(SeededRepoMixin, unittest.TestCase):
    def test_cli_inspect_plan_apply_update_existing(self) -> None:
        repo, bare = self.copy_repo()
        run_git(repo, "remote", "set-url", "origin", "https://github.com/acme/project.git")
        with tempfile.TemporaryDirectory() as tmp:
            state_path = Path(tmp) / "pr.json"
            fake_bin = Path(tmp) / "bin"
            fake_bin.mkdir()
            orig_body = "## 背景 / Context\n\nCtx.\n\n## 变更内容 / Changes\n\nOld.\n\n## 验证 / Verification\n\n- Passed.\n\n## 截图 / Screenshots\n\n![Keep](<https://example.com/keep.png>)\n"
            state_path.write_text(json.dumps({
                "number": 9, "url": "https://github.com/acme/project/pull/9", "state": "OPEN",
                "baseRefName": "main", "baseRefOid": self.base_sha, "headRefName": "feat/demo", "headRefOid": self.head_sha,
                "title": "feat(cli): add lean pr submission", "body": orig_body, "updatedAt": "2026-12-11T10:00:00Z",
                "isDraft": False, "isCrossRepository": False, "closingIssuesReferences": [],
                "headRepository": {"name": "project"}, "headRepositoryOwner": {"login": "acme"},
                "commits": [{"oid": self.head_sha, "messageHeadline": "feat(cli): change a"}],
                "files": [{"path": "a.txt", "additions": 1, "deletions": 1, "changeType": "MODIFIED"}],
            }), encoding="utf-8")

            fake_gh = fake_bin / "gh"
            fake_gh.write_text(f"""#!{sys.executable}
import json, sys
from pathlib import Path
state_p = Path({str(state_path)!r})
args = sys.argv[1:]
if args[:2] == ["repo", "view"]:
    print(json.dumps({{"nameWithOwner":"acme/project","defaultBranchRef":{{"name":"main"}},"isFork":False,"parent":None,"viewerPermission":"WRITE"}}))
elif args[:2] == ["pr", "list"]:
    print(json.dumps([json.loads(state_p.read_text())]))
elif args[:2] == ["pr", "view"]:
    print(state_p.read_text())
elif args[:2] == ["pr", "edit"]:
    data = json.loads(state_p.read_text())
    if "--body-file" in args:
        data["body"] = Path(args[args.index("--body-file") + 1]).read_bytes().decode("utf-8")
    if "--title" in args:
        data["title"] = args[args.index("--title") + 1]
    data["updatedAt"] = "2026-12-11T10:05:00Z"
    state_p.write_text(json.dumps(data))
    print(data["url"])
else:
    raise SystemExit(f"unexpected gh: {{args}}")
""", encoding="utf-8")
            fake_gh.chmod(0o755)

            run_git(repo, "push", str(bare), "feat/demo")
            (repo / "a.txt").write_text("changed v2\n", encoding="utf-8")
            run_git(repo, "add", "a.txt")
            run_git(repo, "commit", "-m", "feat(cli): change a v2")
            new_sha = run_git(repo, "rev-parse", "HEAD")

            real_git = shutil.which("git")
            assert real_git is not None
            fake_git = fake_bin / "git"
            fake_git.write_text(f"""#!{sys.executable}
import json, os, subprocess, sys
from pathlib import Path
args = sys.argv[1:]
real_git = {real_git!r}
bare = {str(bare)!r}
state_p = Path({str(state_path)!r})
if args and args[0] in ("fetch", "push", "ls-remote"):
    args = [bare if a in ("origin", "https://github.com/acme/project.git") else a for a in args]
res = subprocess.run([real_git, *args])
if res.returncode == 0 and args and args[0] == "push":
    data = json.loads(state_p.read_text())
    data["headRefOid"] = {new_sha!r}
    data["updatedAt"] = "2026-12-11T10:02:00Z"
    state_p.write_text(json.dumps(data))
raise SystemExit(res.returncode)
""", encoding="utf-8")
            fake_git.chmod(0o755)

            env = {**os.environ, "PATH": f"{fake_bin}{os.pathsep}{os.environ['PATH']}"}
            def run_cli(*cli_args: str, stdin_text: str | None = None) -> dict[str, object]:
                p = subprocess.run(
                    [sys.executable, "-B", str(SCRIPT_PATH), *cli_args],
                    cwd=repo, env=env, input=stdin_text, capture_output=True, text=True, check=False,
                )
                self.assertEqual(p.returncode, 0, msg=f"stderr={p.stderr}\nstdout={p.stdout}")
                return json.loads(p.stdout)

            insp = run_cli("inspect")
            self.assertTrue(insp["has_open_pr"])
            new_body = orig_body.replace("Old.", "Updated v2 via stdin.")
            uplan = run_cli(
                "plan", "--update-existing", "--body-file", "-",
                "--expected-pr-updated-at", str(insp["remote_pr"]["updatedAt"]),
                "--expected-pr-body-sha256", str(insp["remote_pr"]["body_sha256"]),
                stdin_text=new_body,
            )
            self.assertTrue(uplan["has_body_drift"])
            self.assertIn("![Keep](<https://example.com/keep.png>)", str(uplan["body"]))

            applied = run_cli(
                "apply", "--update-existing", "--body-file", "-",
                "--expected-head-sha", str(uplan["expected_head_sha"]),
                "--expected-base-sha", str(uplan["expected_base_sha"]),
                "--expected-pr-updated-at", str(uplan["expected_pr_updated_at"]),
                "--expected-pr-body-sha256", str(uplan["expected_pr_body_sha256"]),
                "--expected-pr-title", str(uplan["expected_pr_title"]),
                "--expected-new-body-sha256", str(uplan["expected_new_body_sha256"]),
                stdin_text=new_body,
            )
            self.assertEqual(applied["pr_action"], "updated")
            self.assertEqual(applied["pr_verification"]["status"], "passed")
            saved = json.loads(state_path.read_text(encoding="utf-8"))
            self.assertIn("Updated v2 via stdin.", saved["body"])
            self.assertIn("![Keep](<https://example.com/keep.png>)", saved["body"])


if __name__ == "__main__":
    unittest.main()
