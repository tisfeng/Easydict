from __future__ import annotations

import argparse
import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

SPEC = importlib.util.spec_from_file_location("prepare_pr", Path(__file__).resolve().parents[1] / "scripts" / "prepare_pr.py")
assert SPEC and SPEC.loader
prep = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = prep
SPEC.loader.exec_module(prep)


def git(cwd: Path, *args: str) -> str:
    return subprocess.run(["git", "-c", "commit.gpgsign=false", *args], cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()


class PreparePRTests(unittest.TestCase):
    def _seed(self, root: Path, *, conflict: bool = False) -> tuple[Path, str, Path]:
        seed, base_bare, fork_bare, wt = root / "seed", root / "base.git", root / "fork.git", root / "wt"
        seed.mkdir()
        git(seed, "init", "-b", "main")
        git(seed, "config", "user.name", "Test")
        git(seed, "config", "user.email", "t@example.invalid")
        (seed / "app.txt").write_text("base\n", encoding="utf-8")
        git(seed, "add", "app.txt")
        git(seed, "commit", "-m", "chore: base")
        git(seed, "checkout", "-b", "feat/pr")
        (seed / "app.txt").write_text("pr\n", encoding="utf-8")
        git(seed, "add", "app.txt")
        git(seed, "commit", "-m", "feat: pr")
        head_oid = git(seed, "rev-parse", "HEAD")
        git(root, "clone", "--bare", str(seed), str(fork_bare))
        git(fork_bare, "branch", "-f", "main", head_oid)

        git(seed, "checkout", "main")
        git(seed, "branch", "-D", "feat/pr")
        (seed / ("app.txt" if conflict else "other.txt")).write_text("upstream\n", encoding="utf-8")
        git(seed, "add", "-A")
        git(seed, "commit", "-m", "chore: base advance")
        git(root, "clone", "--bare", str(seed), str(base_bare))

        git(root, "clone", str(base_bare), str(wt))
        git(wt, "config", "user.name", "Test")
        git(wt, "config", "user.email", "t@example.invalid")
        git(wt, "remote", "add", "contrib", str(fork_bare))
        return wt, head_oid, root

    def _run(self, wt: Path, head_oid: str, *, head_branch: str = "feat/pr", **kw: object) -> dict:
        pj = wt.parent / f"pr-{head_branch.replace('/', '_')}.json"
        pj.write_text(json.dumps({"baseRefOid": kw.get("tip"), "pr": {
            "baseRefOid": kw.get("metadata"), "mergeable": kw.get("mergeable"),
            "number": 42, "url": "https://github.com/owner/repo/pull/42", "baseRefName": "main",
            "headRefName": head_branch, "headRefOid": head_oid, "author": {"login": "contrib"},
            "headRepository": {"name": "repo", "nameWithOwner": "contrib/repo"}, "headRepositoryOwner": {"login": "contrib"},
        }}), encoding="utf-8")
        args = argparse.Namespace(
            pr_ref="owner/repo#42", pr_json=str(pj), expected_head=head_oid,
            expected_base_sha=kw.get("expected_base_sha"), worktree=bool(kw.get("worktree")),
            merge_latest=bool(kw.get("merge_latest")), reuse_branch=kw.get("reuse_branch"),
        )
        orig_cwd = Path.cwd()
        os.chdir(wt)
        try:
            same = lambda u, o, r: (o == "owner" and u.endswith("base.git")) or (o == "contrib" and u.endswith("fork.git"))
            with patch.object(prep, "same_github_repo_url", side_effect=same):
                return prep.prepare(args)
        finally:
            os.chdir(orig_cwd)

    def test_live_tip_conflict_and_drift_before_checkout(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            wt, head, _ = self._seed(Path(tmp), conflict=True)
            tip = git(wt, "rev-parse", "main")
            common = git(wt, "rev-parse", "main^")
            with self.assertRaisesRegex(prep.SnapshotDrift, "base moved"):
                self._run(wt, head, tip=common)
            with self.assertRaisesRegex(prep.SnapshotDrift, "head moved"):
                self._run(wt, common, tip=tip)
            saved = wt.parent / "pr-feat_pr.json"
            with self.assertRaises(prep.PrepareError) as mismatch:
                prep.load_pr_metadata("owner/repo", "42", head, str(saved))
            self.assertNotIsInstance(mismatch.exception, prep.SnapshotDrift)
            response = subprocess.CompletedProcess(["gh"], 0, stdout=json.dumps(json.loads(saved.read_text())["pr"]))
            with patch.object(prep, "run", return_value=response), self.assertRaises(prep.SnapshotDrift):
                prep.load_pr_metadata("owner/repo", "42", head, None)
            self.assertEqual(git(wt, "branch", "--show-current"), "main")
            self.assertFalse(git(wt, "branch", "--list", "feat/pr"))
            result = self._run(wt, head, tip=tip, metadata=common, mergeable="CONFLICTING")
            self.assertEqual((result["base_sha"], result["merge_base_sha"], result["behind_base"]), (tip, common, 1))
            self.assertEqual(result["mergeable"], "CONFLICTING")
            self.assertEqual(git(wt, "rev-parse", "HEAD"), head)
            self.assertEqual(git(wt, "rev-parse", "--abbrev-ref", "@{u}"), "contrib/feat/pr")
            git(wt, "commit", "--allow-empty", "-m", "local")
            local = git(wt, "rev-parse", "HEAD")
            git(wt, "push", "contrib", "main:refs/heads/feat/pr", "--force")
            with self.assertRaisesRegex(prep.PrepareError, "diverged"):
                self._run(wt, tip, tip=tip)
            self.assertEqual(git(wt, "rev-parse", "HEAD"), local)

    def test_dirty_base_guard_git_objects_and_worktree_conflict(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            wt, head_oid, _ = self._seed(Path(tmp))
            # Dirty checkout fails before switching; explicit worktree preserves dirty source.
            (wt / "dirty.txt").write_text("keep\n", encoding="utf-8")
            with self.assertRaises(prep.PrepareError):
                self._run(wt, head_oid)
            wt_res = self._run(wt, head_oid, worktree=True, merge_latest=True)
            self.assertEqual(wt_res["review"]["mode"], "integration")
            self.assertEqual((wt / "dirty.txt").read_text(encoding="utf-8"), "keep\n")
            # Extra local commit on top of the merged review worktree must fail exact-parent verification.
            review_wt = Path(wt_res["checkout"]["path"])
            (review_wt / "extra.txt").write_text("local fix\n", encoding="utf-8")
            git(review_wt, "add", "extra.txt")
            git(review_wt, "commit", "-m", "chore: extra local commit")
            with self.assertRaisesRegex(prep.PrepareError, "exact head/base merge"):
                self._run(wt, head_oid, worktree=True, merge_latest=True)
            (wt / "dirty.txt").unlink()

            # Stale --expected-base-sha aborts before mutating branch.
            before_head = git(wt, "rev-parse", "HEAD")
            with self.assertRaisesRegex(prep.PrepareError, "PR base moved"):
                self._run(wt, head_oid, expected_base_sha="0" * 40, merge_latest=True)
            self.assertEqual((git(wt, "branch", "--show-current"), git(wt, "rev-parse", "HEAD")), ("main", before_head))

            # Local prepare -> unpushed local commit triggers git_objects mode via --reuse-branch.
            r1 = self._run(wt, head_oid)
            self.assertEqual((r1["checkout"]["branch"], r1["review"]["mode"]), ("feat/pr", "checkout"))
            (wt / "local.txt").write_text("wip\n", encoding="utf-8")
            git(wt, "add", "local.txt")
            git(wt, "commit", "-m", "wip: local")
            r2 = self._run(wt, head_oid, reuse_branch="feat/pr")
            self.assertEqual((r2["review"]["mode"], r2["checkout"]["head_sha"]), ("git_objects", git(wt, "rev-parse", "HEAD")))

        # Protected branch 'main' falls back to review/pr-42-...; merge conflict exits with code 2.
        with tempfile.TemporaryDirectory() as tmp2:
            wt2, head_oid2, _ = self._seed(Path(tmp2), conflict=True)
            with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(prep.PrepareError) as ctx:
                self._run(wt2, head_oid2, head_branch="main", merge_latest=True)
            self.assertEqual(ctx.exception.exit_code, 2)
            self.assertEqual(git(wt2, "branch", "--show-current"), f"review/pr-42-{head_oid2[:10]}")


if __name__ == "__main__":
    unittest.main()
