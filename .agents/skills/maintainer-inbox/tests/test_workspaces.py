"""Real disposable repositories exercise the release and retry path."""
import os
from pathlib import Path
import sqlite3
import tempfile
import unittest
from unittest.mock import patch

from test_inbox import inbox, make_item
import workflow
import workspaces
from workspaces import git


@unittest.skipUnless(Path("/usr/sbin/lsof").is_file(), "macOS process inventory")
class WorkspaceLifecycle(unittest.TestCase):
    def test_release_and_retry_only_owned_recoverable_workspace(self):
        with tempfile.TemporaryDirectory() as directory, sqlite3.connect(":memory:") as db:
            home = Path(directory).resolve()
            repo = home / "repo"
            repo.mkdir()
            git(repo, "init", "-b", "dev")
            git(repo, "-c", "user.email=test@example.org", "-c", "user.name=Test",
                "commit", "--allow-empty", "-m", "base")
            folder = home / ".codex/automations/paused"
            folder.mkdir(parents=True)
            config = folder / "automation.toml"
            config.write_text('status = "PAUSED"\ntarget_thread_id = "timer"')
            inbox.init_db(db)
            inbox._upsert_item(db, dict(make_item(1), author=dict(login="tisfeng")))
            with (patch.dict(os.environ, HOME=str(home), EASYDICT_MAINTENANCE_TRIGGER="webhook"),
                  patch.object(inbox, "ROOT", home / "inbox"), patch.object(workspaces, "REPO", repo)):
                workflow.run(db, dict(op="reserve", number=1))
                job = workflow.run(db, dict(op="bind", number=1, temporary=True, thread="worker", branch="fix/example"))
                tree = Path(job["worktree"])
                retry = dict(op="cleanup", token=job["workspace"])
                with self.assertRaises(ValueError):
                    workflow.run(db, retry)
                with sqlite3.connect(home / ".codex/state_5.sqlite") as state:
                    state.execute("CREATE TABLE threads(id, cwd)")
                    state.execute("INSERT INTO threads VALUES('timer', ?)", (str(tree),))
                result = workflow.run(db, dict(op="finish", number=1, result="done"))
                self.assertIn("blocked", result["cleanup"])
                resumed = workflow.run(db, dict(op="reserve", number=1))
                self.assertEqual(resumed["worktree"], str(tree))
                workflow.run(db, dict(op="bind", number=1, thread="worker"))
                workflow.run(db, dict(op="finish", number=1, result="done"))
                config.write_text(f'status = "PAUSED"\ncwds = ["{repo}"]\nprompt = "Run in {tree}"')
                self.assertIn("blocked", workflow.run(db, retry))
                config.unlink()
                folder.rmdir()
                git(repo, "worktree", "lock", str(tree))
                self.assertIn("blocked", workflow.run(db, retry))
                git(repo, "worktree", "unlock", str(tree))
                (tree / "unsaved").touch()
                self.assertIn("blocked", workflow.run(db, retry))
                (tree / "unsaved").unlink()
                self.assertIn("kib", workflow.run(db, retry))
                self.assertFalse(tree.exists())
                self.assertNotIn("workspace", inbox.kv_get(db, "task:1"))
                self.assertFalse(git(repo, "branch", "--list", "fix/example"))
                self.assertEqual(git(repo, "branch", "--show-current"), "dev")

                pr = dict(make_item(2, kind="pullRequest"), author=dict(login="tisfeng"), headRefOid=git(repo, "rev-parse", "HEAD"))
                inbox._upsert_item(db, pr)
                workflow.run(db, dict(op="reserve", number=2))
                review = workflow.run(db, dict(op="bind", number=2, temporary=True, thread="review"))
                checkout = Path(review["worktree"])
                (checkout / "unsaved").touch()
                workflow.run(db, dict(op="finish", number=2, thread="review", result="pass", stage="manual"))
                (checkout / "unsaved").unlink()
                workflow.run(db, dict(op="reserve", number=2, lane="static"))
                workflow.run(db, dict(op="cancel-reservation", number=2))
                self.assertFalse(checkout.exists())
                self.assertEqual(inbox.kv_get(db, "task:2")["result"], "pass")
                self.assertNotIn("workspace", workflow.run(db, dict(op="reserve", number=2)))
