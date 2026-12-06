#!/usr/bin/env python3
"""In-process behavior tests for release-worktree changelog freezing and drift detection."""

from __future__ import annotations

from pathlib import Path
import sys
import tempfile
import unittest

TESTS_DIR = Path(__file__).resolve().parent
SCRIPTS_DIR = TESTS_DIR.parent / "scripts"
for p in (str(TESTS_DIR), str(SCRIPTS_DIR)):
    if p not in sys.path:
        sys.path.insert(0, p)

import helpers  # noqa: E402
import release_notes  # noqa: E402
from release_pkg.core import ReleaseContext, ReleaseError, atomic_write_json  # noqa: E402


class ReleaseNotesWorktreeTests(unittest.TestCase):
    version = "7.8.9"
    original_notes = "## What's Changed\n\n* Test release\n"

    def _make_ctx(self, d: Path, *, tracked: bool) -> tuple[ReleaseContext, Path]:
        repo = d / "repository"
        wt = repo / f".tmp/release/{self.version}/worktree"
        notes = wt / f"changelog/{self.version}.md"
        notes.parent.mkdir(parents=True)
        helpers.run_cmd(["git", "init", "-b", "release", str(wt)])
        helpers.configure_git_repo(wt)
        notes.write_text(self.original_notes, encoding="utf-8")
        if tracked:
            helpers.run_cmd(["git", "add", str(notes.relative_to(wt))], cwd=wt)
            helpers.run_cmd(["git", "commit", "-m", "release notes"], cwd=wt)
        ctx = ReleaseContext.from_env({"RELEASE_SOURCE_ROOT": str(repo), "VERSION": self.version, "CHANNEL": "beta"})
        return ctx, notes

    def test_snapshot_rejects_untracked_and_staged_unstaged_drift(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            ctx, _ = self._make_ctx(Path(d), tracked=False)
            with self.assertRaisesRegex(ReleaseError, "release notes are not tracked"):
                ctx.verify_notes_worktree()

        for staged in (False, True):
            with self.subTest(staged=staged), tempfile.TemporaryDirectory() as d:
                ctx, notes = self._make_ctx(Path(d), tracked=True)
                atomic_write_json(ctx.notes_metadata_path, release_notes.notes_metadata(notes, self.version))
                ctx.verify_notes_snapshot()
                notes.write_text("## Drifted\n", encoding="utf-8")
                if staged:
                    helpers.run_cmd(["git", "add", str(notes)], cwd=notes.parents[1])
                with self.assertRaisesRegex(ReleaseError, "release notes differ"):
                    ctx.verify_notes_snapshot()

    def test_snapshot_rejects_staged_drift_hidden_by_worktree(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            ctx, notes = self._make_ctx(Path(d), tracked=True)
            notes.write_text("## Staged drift\n", encoding="utf-8")
            helpers.run_cmd(["git", "add", str(notes)], cwd=notes.parents[1])
            notes.write_text(self.original_notes, encoding="utf-8")
            with self.assertRaisesRegex(ReleaseError, "staged release notes differ from the frozen release commit"):
                ctx.verify_notes_worktree()


if __name__ == "__main__":
    unittest.main()
