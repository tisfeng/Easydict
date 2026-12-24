import json
import unittest
import os
import tempfile

from test_inbox import inbox
import conflict


class ManualSyncTests(unittest.TestCase):
    def test_catalog_preserves_deletions_and_refuses_source_edits(self):
        def doc(**entries):
            return json.dumps({"strings": {k: {"localizations": v} for k, v in entries.items()}})

        old = doc(a={"en": "A"}, b={"en": "B"})
        source = doc(a={"en": "A", "tr": "T"}, b={"en": "B", "tr": "U"})
        result = conflict.catalog_merge(old, source, doc(a={"en": "A", "ja": "J"}))
        self.assertEqual(json.loads(result), json.loads(doc(a={"en": "A", "ja": "J", "tr": "T"})))
        with self.assertRaises(ValueError):
            conflict.catalog_merge(old, source, doc(a={"en": "different"}))
        with self.assertRaises(ValueError):
            conflict.catalog_merge(old, source.replace('"A"', '"edited"'), old)

    def test_exact_merge_rejects_unrelated_tree(self):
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
                    conflict.validate(head, base, tree, port_paths=["README-feature.md"])
                with self.assertRaises(ValueError):
                    conflict.validate(head, base, git("rev-parse", base + "^{tree}").decode().strip(), "automatic")
            finally:
                os.chdir(original)

    def test_port_requires_exact_manifest_and_preserves_feature(self):
        from pathlib import Path
        original = os.getcwd()
        with tempfile.TemporaryDirectory() as folder:
            os.chdir(folder)
            try:
                git = conflict.git
                git("init", "-q")
                git("config", "user.name", "Test")
                git("config", "user.email", "test@example.org")
                git("config", "commit.gpgSign", "false")
                old, new = Path("Easydict/Old.m"), Path("Easydict/New.swift")
                old.parent.mkdir()
                old.write_text("old")
                git("add", ".")
                git("commit", "-qm", "original")
                old.write_text("feature")
                git("commit", "-qam", "feature")
                head = git("rev-parse", "HEAD").decode().strip()
                git("switch", "--detach", "HEAD~1")
                old.unlink()
                new.write_text("current")
                git("add", "-A")
                git("commit", "-qm", "move")
                base = git("rev-parse", "HEAD").decode().strip()
                new.write_text("current + feature")
                git("add", ".")
                tree = git("write-tree").decode().strip()
                paths = [str(old), str(new)]
                self.assertCountEqual(conflict.validate(head, base, tree, port_paths=paths)["portPaths"], paths)
                with self.assertRaises(ValueError):
                    conflict.validate(head, base, tree, port_paths=[str(old)])
                with self.assertRaises(ValueError):
                    conflict.validate(head, base, git("rev-parse", "HEAD^{tree}").decode().strip(), port_paths=[str(old)])
                with self.assertRaises(ValueError):
                    conflict.validate(head, base, tree)
            finally:
                os.chdir(original)
