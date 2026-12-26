from __future__ import annotations

import importlib.util
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SPEC = importlib.util.spec_from_file_location("collect_integration_facts", Path(__file__).resolve().parents[1] / "scripts" / "collect-integration-facts.py")
assert SPEC and SPEC.loader
facts = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = facts
SPEC.loader.exec_module(facts)


def git(cwd: Path, *args: str) -> str:
    return subprocess.run(["git", "-c", "commit.gpgsign=false", *args], cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()


class CollectIntegrationFactsTests(unittest.TestCase):
    def test_modes_dirty_target_detached_and_live_remote_guard(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            main_wt, feat_wt, remote = root / "main", root / "feature", root / "remote.git"
            main_wt.mkdir()
            git(main_wt, "init", "-b", "main")
            git(main_wt, "config", "user.name", "Test")
            git(main_wt, "config", "user.email", "test@example.invalid")
            (main_wt / "base.txt").write_text("base\n", encoding="utf-8")
            git(main_wt, "add", "base.txt")
            git(main_wt, "commit", "-m", "chore: seed")
            git(root, "clone", "--bare", str(main_wt), str(remote))
            git(main_wt, "remote", "add", "origin", str(remote))
            git(main_wt, "worktree", "add", "-b", "feat/demo", str(feat_wt), "main")
            (feat_wt / "feat.txt").write_text("feat\n", encoding="utf-8")
            (feat_wt / "\nleadnl.txt").write_text("nl\n", encoding="utf-8")
            git(feat_wt, "add", "-A")
            git(feat_wt, "commit", "-m", "feat: add")

            self.assertEqual(facts.collect(main_wt, "main", None)["mode"], "direct-commit")
            rm = facts.collect(feat_wt, None, None)
            self.assertEqual((rm["mode"], rm["range"]["paths"]), ("rebase-merge", ["\nleadnl.txt", "feat.txt"]))
            self.assertEqual(Path(rm["target"]["selected"]).resolve(), main_wt.resolve())

            # Dirty target is excluded; detached candidate reuses matching branch.
            (main_wt / "dirty.txt").write_text("dirty\n", encoding="utf-8")
            git(feat_wt, "checkout", "--detach", "HEAD")
            dirty = facts.collect(feat_wt, "main", "feat/demo")
            self.assertIsNone(dirty["target"]["selected"])
            self.assertEqual(dirty["source_branch"], {"name": "feat/demo", "action": "reuse"})

            # Broken remote must not silently trust cached origin/HEAD.
            git(main_wt, "update-ref", "refs/remotes/origin/main", "HEAD")
            git(main_wt, "remote", "set-head", "origin", "main")
            git(main_wt, "remote", "set-url", "origin", str(root / "missing.git"))
            with self.assertRaisesRegex(facts.InspectionError, "cached candidate"):
                facts.collect(feat_wt, None, None)


if __name__ == "__main__":
    unittest.main()
