from __future__ import annotations

import contextlib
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


SCRIPT_PATH = Path(__file__).resolve().parents[1] / "scripts" / "prepare_pr.py"
SPEC = importlib.util.spec_from_file_location("prepare_pr", SCRIPT_PATH)
assert SPEC is not None and SPEC.loader is not None
prepare_pr = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = prepare_pr
SPEC.loader.exec_module(prepare_pr)


def run_git(cwd: Path, *args: str) -> str:
    res = subprocess.run(["git", "-c", "commit.gpgsign=false", *args], cwd=cwd, check=True, capture_output=True, text=True)
    return res.stdout.strip()


class PreparePRTests(unittest.TestCase):
    template_dir: tempfile.TemporaryDirectory[str]
    template_root: Path
    base_bare: Path
    conflict_bare: Path
    fork_bare: Path
    pr_head_oid: str

    @classmethod
    def setUpClass(cls) -> None:
        cls.template_dir = tempfile.TemporaryDirectory()
        cls.template_root = Path(cls.template_dir.name)
        cls.base_bare = cls.template_root / "base.git"
        cls.conflict_bare = cls.template_root / "conflict.git"
        cls.fork_bare = cls.template_root / "fork.git"

        seed = cls.template_root / "seed"
        seed.mkdir()
        run_git(seed, "init", "-b", "main")
        run_git(seed, "config", "user.name", "Test")
        run_git(seed, "config", "user.email", "test@example.invalid")
        (seed / "app.txt").write_text("base\n", encoding="utf-8")
        run_git(seed, "add", "app.txt")
        run_git(seed, "commit", "-m", "chore: base")

        run_git(seed, "checkout", "-b", "feat/pr-change")
        (seed / "app.txt").write_text("pr change\n", encoding="utf-8")
        run_git(seed, "add", "app.txt")
        run_git(seed, "commit", "-m", "feat: pr change")
        cls.pr_head_oid = run_git(seed, "rev-parse", "HEAD")

        # Fork has both feat/pr-change and main pointing to pr_head_oid.
        run_git(cls.template_root, "clone", "--bare", str(seed), str(cls.fork_bare))
        run_git(cls.fork_bare, "branch", "-f", "main", cls.pr_head_oid)

        # Clean base advances other.txt (merges cleanly).
        run_git(seed, "checkout", "main")
        run_git(seed, "branch", "-D", "feat/pr-change")
        (seed / "other.txt").write_text("upstream\n", encoding="utf-8")
        run_git(seed, "add", "other.txt")
        run_git(seed, "commit", "-m", "chore: advance main")
        run_git(cls.template_root, "clone", "--bare", str(seed), str(cls.base_bare))

        # Conflicting base modifies app.txt.
        (seed / "app.txt").write_text("conflicting main\n", encoding="utf-8")
        run_git(seed, "add", "app.txt")
        run_git(seed, "commit", "-m", "chore: conflict main")
        run_git(cls.template_root, "clone", "--bare", str(seed), str(cls.conflict_bare))

        # Pre-seed template checkout with both remotes configured.
        wt = cls.template_root / "checkout"
        run_git(cls.template_root, "clone", str(cls.base_bare), str(wt))
        run_git(wt, "config", "user.name", "Test")
        run_git(wt, "config", "user.email", "test@example.invalid")
        run_git(wt, "remote", "add", "contrib", str(cls.fork_bare))

    @classmethod
    def tearDownClass(cls) -> None:
        cls.template_dir.cleanup()

    def copy_checkout(self, *, conflict_base: bool = False) -> tuple[Path, Path]:
        tmp = Path(tempfile.mkdtemp(dir=self.template_root))
        self.addCleanup(shutil.rmtree, tmp, True)
        checkout = tmp / "repo"
        shutil.copytree(self.template_root / "checkout", checkout)
        if conflict_base:
            run_git(checkout, "remote", "set-url", "origin", str(self.conflict_bare))
        return checkout, tmp

    def pr_json_file(self, tmp: Path, *, head_branch: str = "feat/pr-change", head_owner: str = "contrib") -> Path:
        p = tmp / "pr.json"
        p.write_text(json.dumps({
            "pr": {
                "number": 42,
                "url": "https://github.com/owner/repo/pull/42",
                "baseRefName": "main",
                "headRefName": head_branch,
                "headRefOid": self.pr_head_oid,
                "headRepository": {"name": "repo", "nameWithOwner": f"{head_owner}/repo"},
                "headRepositoryOwner": {"login": head_owner},
                "author": {"login": head_owner},
            }
        }), encoding="utf-8")
        return p

    def test_pure_helpers(self) -> None:
        self.assertEqual(prepare_pr.parse_pr_ref("https://github.com/o/r/pull/12/files"), ("o/r", "12"))
        self.assertEqual(prepare_pr.parse_pr_ref("o/r#12"), ("o/r", "12"))
        self.assertEqual(prepare_pr.parse_pr_ref("12"), (None, "12"))
        self.assertTrue(prepare_pr.same_github_repo_url("git@github.com:Owner/Repo.git", "owner", "repo"))
        self.assertFalse(prepare_pr.same_github_repo_url("https://github.com/other/repo.git", "owner", "repo"))

    def run_prepare_in_dir(self, checkout: Path, pr_json: Path, *extra: str) -> tuple[int, dict]:
        orig_cwd = Path.cwd()
        os.chdir(checkout)
        self.addCleanup(os.chdir, orig_cwd)
        orig_same = prepare_pr.same_github_repo_url

        def fake_same(url: str, owner: str, repo: str) -> bool:
            if owner == "owner" and (url.endswith("base.git") or url.endswith("conflict.git")):
                return True
            if owner == "contrib" and url.endswith("fork.git"):
                return True
            return orig_same(url, owner, repo)

        prepare_pr.same_github_repo_url = fake_same
        self.addCleanup(setattr, prepare_pr, "same_github_repo_url", orig_same)
        argv = [
            "prepare_pr.py", "--json", "--expected-head", self.pr_head_oid,
            "--pr-json", str(pr_json), *extra, "owner/repo#42",
        ]
        old_argv = sys.argv
        sys.argv = argv
        out, err = io.StringIO(), io.StringIO()
        try:
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                rc = prepare_pr.main()
        finally:
            sys.argv = old_argv
        return rc, json.loads(out.getvalue())

    def test_collision_fallback_on_protected_branch_and_dirty_check(self) -> None:
        checkout, tmp = self.copy_checkout()
        pj = self.pr_json_file(tmp, head_branch="main")
        (checkout / "dirty.txt").write_text("dirty\n", encoding="utf-8")
        # Dirty check fails in 2 git calls before any fetch.
        rc_dirty, res_dirty = self.run_prepare_in_dir(checkout, pj)
        self.assertEqual(rc_dirty, 1)
        self.assertEqual(res_dirty["status"], "failed")

    def test_local_prepare_reuse_and_git_objects_mode(self) -> None:
        checkout, tmp = self.copy_checkout()
        pj = self.pr_json_file(tmp)
        rc, res = self.run_prepare_in_dir(checkout, pj)
        self.assertEqual(rc, 0, res)
        self.assertEqual(res["checkout"]["branch"], "feat/pr-change")
        self.assertEqual(res["review"]["mode"], "checkout")

        # Add a local unpushed commit -> triggers git_objects mode on the same branch.
        (checkout / "local.txt").write_text("unpushed\n", encoding="utf-8")
        run_git(checkout, "add", "local.txt")
        run_git(checkout, "commit", "-m", "wip: local")
        local_head = run_git(checkout, "rev-parse", "HEAD")

        rc2, res2 = self.run_prepare_in_dir(checkout, pj, "--reuse-branch", "feat/pr-change")
        self.assertEqual(rc2, 0, res2)
        self.assertEqual(res2["review"]["mode"], "git_objects")
        self.assertEqual(res2["checkout"]["head_sha"], local_head)

    def test_worktree_mode_and_collision_fallback_and_conflict(self) -> None:
        checkout, tmp = self.copy_checkout()
        (checkout / "dirty.txt").write_text("keep me\n", encoding="utf-8")
        pj = self.pr_json_file(tmp)
        rc, res = self.run_prepare_in_dir(checkout, pj, "--worktree", "--merge-latest")
        self.assertEqual(rc, 0, res)
        self.assertEqual(res["review"]["mode"], "integration")
        self.assertEqual((checkout / "dirty.txt").read_text(encoding="utf-8"), "keep me\n")

        # Protected PR branch 'main' on clean checkout uses collision fallback; conflict on merge-latest exits 2.
        checkout2, tmp2 = self.copy_checkout(conflict_base=True)
        pj2 = self.pr_json_file(tmp2, head_branch="main")
        rc2, res2 = self.run_prepare_in_dir(checkout2, pj2, "--merge-latest")
        self.assertEqual(rc2, 2, res2)
        self.assertEqual(res2["exit_code"], 2)
        self.assertEqual(run_git(checkout2, "branch", "--show-current"), f"review/pr-42-{self.pr_head_oid[:10]}")


if __name__ == "__main__":
    unittest.main()
