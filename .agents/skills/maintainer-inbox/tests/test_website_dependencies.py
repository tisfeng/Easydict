import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from test_inbox import make_item
import workflow
from website_dependencies import ci_passed


class WebsiteDependencies(unittest.TestCase):
    def test_website_ci_is_required_even_when_branch_protection_omits_it(self):
        job = dict(workflow="Website", name="Website CI", state="SUCCESS")
        self.assertTrue(ci_passed([job]))
        for jobs in ([], [dict(job, workflow="Other")], [dict(job, state="SKIPPED")],
                     [job, dict(job, state="FAILURE")]):
            self.assertFalse(ci_passed(jobs))

    def test_only_reviewed_bot_upgrades_pass_the_file_gate(self):
        with tempfile.TemporaryDirectory() as folder:
            site = Path(folder, "website")
            site.mkdir()

            def git(*args):
                return subprocess.check_output(["git", "-C", folder, "-c", "user.name=Test",
                    "-c", "user.email=test@example.org", "-c", "commit.gpgsign=false", *args]).decode().strip()

            def commit(version, *, scripts=None, **fields):
                root = {"dependencies": {"astro": "^7.5.2"}}
                manifest = dict(root, scripts=scripts or {"build": "astro build"})
                package = dict(version=version, integrity="sha512-" + "A" * 86 + "==",
                               resolved=f"https://registry.npmjs.org/astro/-/astro-{version}.tgz")
                lock = dict(lockfileVersion=3, packages={"": root, "node_modules/astro": {**package, **fields}})
                (site / "package.json").write_text(json.dumps(manifest))
                (site / "package-lock.json").write_text(json.dumps(lock))
                git("add", "website")
                git("commit", "-qm", "update")
                return git("rev-parse", "HEAD")

            git("init", "-q")
            base = commit("7.5.2")
            pr = dict(make_item(1, kind="pullRequest"), author=dict(login="dependabot", __typename="Bot"),
                      baseRefOid=base, headRefOid=commit("7.6.0"), files=[dict(path="website/package-lock.json")])
            with patch.dict(os.environ, GIT_DIR=str(Path(folder, ".git")), GIT_WORK_TREE=folder):
                def allowed(**changes):
                    return workflow.safe_files({**pr, **changes}, {"risk": "dependency"})

                self.assertTrue(allowed())
                self.assertFalse(allowed(author={"login": "dependabot", "__typename": "User"}))
                self.assertFalse(allowed(files=[dict(path="README.md")]))
                self.assertFalse(allowed(headRefOid="0" * 40))
                for head in (commit("8.0.0"), commit("7.4.0"), commit("7.6.0", hasInstallScript=True),
                             commit("7.6.0", resolved="https://example.org/astro.tgz")):
                    self.assertFalse(allowed(headRefOid=head))
                head = commit("7.6.0", scripts={"postinstall": "echo changed"})
                self.assertFalse(allowed(headRefOid=head, files=pr["files"] + [dict(path="website/package.json")]))
