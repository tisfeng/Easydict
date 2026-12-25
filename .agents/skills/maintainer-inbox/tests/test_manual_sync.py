import os
from pathlib import Path
import tempfile
import unittest

from test_inbox import inbox
import conflict


class ManualSyncTests(unittest.TestCase):
    def test_exact_merge_rejects_unrelated_tree_and_dirty_whitespace(self):
        with tempfile.TemporaryDirectory() as folder:
            original = os.getcwd()
            try:
                os.chdir(folder)
                git = conflict.git
                git("init", "--bare", "-q")

                def commit(name, parent=None, content=None):
                    blob = git("hash-object", "-w", "--stdin", input=content or name.encode()).strip()
                    entries = git("ls-tree", parent) if parent else b""
                    filename = b"README-" + name.encode() + b".md"
                    tree = git("mktree", input=entries + b"100644 blob " + blob + b"\t" + filename + b"\n").decode().strip()
                    parents = ["-p", parent] if parent else []
                    return git("-c", "user.name=Test", "-c", "user.email=test@example.org",
                               "-c", "commit.gpgSign=false", "commit-tree", tree, *parents, "-m", name).decode().strip()

                ancestor = commit("original")
                head, base = commit("feature", ancestor), commit("dev", ancestor)
                tree = git("merge-tree", "--write-tree", head, base).decode().strip()
                dirty = commit("dirty", ancestor, b"bad whitespace  \n")
                with self.assertRaisesRegex(ValueError, "README-dirty"):
                    conflict.validate(dirty, base, conflict.automatic_merge(dirty, base)[0])
                self.assertEqual(conflict.validate(head, base, tree, "automatic")["tree"], tree)
                self.assertEqual(conflict.validate(head, base, tree, mechanical=True)["resolution"], "automatic")
                with self.assertRaises(ValueError):
                    conflict.validate(head, base, git("rev-parse", base + "^{tree}").decode().strip(), "automatic")
            finally:
                os.chdir(original)

    def test_conflict_resolution_rejects_unresolved_markers_and_unsafe_paths(self):
        original = os.getcwd()
        with tempfile.TemporaryDirectory() as folder:
            os.chdir(folder)
            try:
                git = conflict.git
                git("init", "-q")
                git("config", "user.name", "Test")
                git("config", "user.email", "test@example.org")
                git("config", "commit.gpgSign", "false")
                src = Path("Easydict/App.swift")
                src.parent.mkdir()
                src.write_text("let a = 1\n")
                git("add", ".")
                git("commit", "-qm", "original")
                src.write_text("let a = 2\n")
                git("commit", "-qam", "feature")
                head = git("rev-parse", "HEAD").decode().strip()
                git("switch", "--detach", "HEAD~1")
                src.write_text("let a = 3\n")
                git("commit", "-qam", "dev")
                base = git("rev-parse", "HEAD").decode().strip()
                # Clean resolution succeeds
                src.write_text("let a = 23\n")
                git("add", ".")
                clean_tree = git("write-tree").decode().strip()
                self.assertEqual(conflict.validate(head, base, clean_tree)["tree"], clean_tree)
                # mechanical=True rejects custom edits when automatic merge fails
                with self.assertRaisesRegex(ValueError, "Mechanical-only"):
                    conflict.validate(head, base, clean_tree, mechanical=True)
                # Unresolved conflict markers rejected
                src.write_text("<<<<<<< HEAD\nlet a = 2\n=======\nlet a = 3\n>>>>>>> dev\n")
                git("add", ".")
                bad_tree = git("write-tree").decode().strip()
                with self.assertRaisesRegex(ValueError, "Unresolved conflict markers"):
                    conflict.validate(head, base, bad_tree)
                # Unsafe workflow path rejected (even on clean automatic merge)
                git("switch", "--detach", base)
                wf = Path(".github/ci.yml")
                wf.parent.mkdir()
                wf.write_text("evil: true\n")
                git("add", ".")
                git("commit", "-qm", "touch workflow")
                wf_head = git("rev-parse", "HEAD").decode().strip()
                auto_tree, _ = conflict.automatic_merge(wf_head, base)
                self.assertIsNotNone(auto_tree)
                with self.assertRaisesRegex(ValueError, "Unsafe path"):
                    conflict.validate(wf_head, base, auto_tree)
            finally:
                os.chdir(original)

    def test_deleted_or_pbxproj_conflict_requires_port_paths(self):
        original = os.getcwd()
        with tempfile.TemporaryDirectory() as folder:
            os.chdir(folder)
            try:
                git = conflict.git
                git("init", "-q")
                git("config", "user.name", "Test")
                git("config", "user.email", "test@example.org")
                git("config", "commit.gpgSign", "false")
                old = Path("Easydict/Old.swift")
                old.parent.mkdir()
                old.write_text("let x = 1\n")
                git("add", ".")
                git("commit", "-qm", "original")
                old.write_text("let x = 2\n")
                git("commit", "-qam", "feature")
                head = git("rev-parse", "HEAD").decode().strip()
                git("switch", "--detach", "HEAD~1")
                old.unlink()
                Path("Easydict/New.swift").write_text("let y = 1\n")
                git("add", "-A")
                git("commit", "-qm", "dev delete")
                base = git("rev-parse", "HEAD").decode().strip()
                Path("Easydict/New.swift").write_text("let y = 2\n")
                git("add", ".")
                resolved_tree = git("write-tree").decode().strip()
                with self.assertRaisesRegex(ValueError, "portPaths"):
                    conflict.validate(head, base, resolved_tree)
                # Fake / unchanged portPaths must be rejected
                with self.assertRaisesRegex(ValueError, "portPaths must reference changed files"):
                    conflict.validate(head, base, resolved_tree, port_paths=["Easydict/NonExistent.swift"])
                res = conflict.validate(head, base, resolved_tree, port_paths=["Easydict/New.swift"])
                self.assertEqual(res["portPaths"], ["Easydict/New.swift"])
            finally:
                os.chdir(original)

    def test_verified_merge_finishes_only_unchanged_checkout(self):
        original = os.getcwd()
        with tempfile.TemporaryDirectory() as folder:
            try:
                os.chdir(folder)
                git = conflict.git
                git("init", "-q", "-b", "feature")
                git("config", "user.name", "Test")
                git("config", "user.email", "test@example.org")
                git("config", "commit.gpgSign", "false")
                file = Path("README.md")
                file.write_text("initial\n")
                git("add", ".")
                git("commit", "-qm", "start")
                git("switch", "-c", "dev")
                file.write_text("base\n")
                git("commit", "-qam", "base")
                base = git("rev-parse", "HEAD").decode().strip()
                git("switch", "feature")
                Path("feature.md").write_text("feature\n")
                git("add", ".")
                git("commit", "-qm", "feature")
                head = git("rev-parse", "HEAD").decode().strip()
                git("merge", "--no-commit", "--no-ff", base)
                tree = git("write-tree").decode().strip()
                new = git("commit-tree", tree, "-p", head, "-p", base, "-m", "merge").decode().strip()
                record = dict(branch="feature", status="updated", head=head, base=base, parents=[head, base],
                              mergeable="MERGEABLE", commit=new, newHead=new, tree=tree,
                              workspace=conflict.merge_workspace())
                for key in ("worktree", "gitDir"):
                    rebound = dict(record["workspace"], **{key: "/other"})
                    with self.assertRaisesRegex(ValueError, "Original merge workspace"):
                        conflict.finalize_merge(dict(record, workspace=rebound))
                with self.assertRaises(ValueError):
                    conflict.finalize_merge(dict(record, status="pending"))
                file.write_text("local\n")
                with self.assertRaises(ValueError):
                    conflict.finalize_merge(record)
                self.assertEqual(file.read_text(), "local\n")
                self.assertEqual(git("rev-parse", "HEAD").decode().strip(), head)
                git("restore", "README.md")
                conflict.finalize_merge(record)
                conflict.finalize_merge(record)
                self.assertEqual(git("rev-parse", "HEAD").decode().strip(), new)
                self.assertFalse(Path(".git/MERGE_HEAD").exists())
                self.assertEqual(git("status", "--porcelain"), b"")
            finally:
                os.chdir(original)
