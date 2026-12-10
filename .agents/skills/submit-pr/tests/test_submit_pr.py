from __future__ import annotations

import argparse
import importlib.util
import json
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
    }
    base.update(overrides)
    return argparse.Namespace(**base)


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


class SubmitPRGitTests(unittest.TestCase):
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

            # Detached HEAD creates branch ref without switching checkout.
            created_prs.clear()
            run_git(repo, "checkout", "--detach", "HEAD")
            res3 = submit_pr.apply_command(make_args(command="apply", head_branch="feat/detached-branch"), repo)
            self.assertEqual(res3["branch_action"], "created")
            self.assertEqual(run_git(repo, "branch", "--show-current"), "")


if __name__ == "__main__":
    unittest.main()
