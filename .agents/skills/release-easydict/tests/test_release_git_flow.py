#!/usr/bin/env python3
"""Integration tests for Git branch sync, isolated draft/publish refs, main reconciliation, and redraft."""

from __future__ import annotations

import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

TESTS_DIR = Path(__file__).resolve().parent
SCRIPTS_DIR = TESTS_DIR.parent / "scripts"
for p in (str(TESTS_DIR), str(SCRIPTS_DIR)):
    if p not in sys.path:
        sys.path.insert(0, p)

import helpers  # noqa: E402
from release_pkg import appcast, git_flow  # noqa: E402
from release_pkg.core import ReleaseContext, ReleaseError, atomic_write_env, atomic_write_json, release_branch_name  # noqa: E402
from release_pkg.locks import acquire_python_version_writer  # noqa: E402


class ReleaseGitFlowTests(unittest.TestCase):
    _tpl_dir: tempfile.TemporaryDirectory[str]
    _tpl_repo: Path
    _tpl_remote: Path
    _pub_b64: str
    _priv_pem: Path

    @classmethod
    def setUpClass(cls) -> None:
        cls._tpl_dir = tempfile.TemporaryDirectory(prefix="easydict-gitflow-")
        tmp = Path(cls._tpl_dir.name)
        cls._priv_pem, cls._pub_b64 = helpers.cached_ed25519_keypair()
        cls._tpl_repo, cls._tpl_remote, _ = helpers.create_template_repo(tmp / "tpl")

    @classmethod
    def tearDownClass(cls) -> None:
        cls._tpl_dir.cleanup()

    def _ctx(self, repo: Path, version: str, *, draft_mode: str = "normal", extra_env: dict[str, str] | None = None) -> ReleaseContext:
        env = {"RELEASE_SOURCE_ROOT": str(repo), "VERSION": version, "CHANNEL": "beta", "DRAFT_MODE": draft_mode, "RELEASE_SPARKLE_PUBLIC_KEY": self._pub_b64}
        if extra_env:
            env.update(extra_env)
        return ReleaseContext.from_env(env, runner=lambda cmd, **kw: self._git_url_runner(cmd, **kw))

    @staticmethod
    def _git_url_runner(cmd: list[str], **kw) -> subprocess.CompletedProcess[str]:
        if len(cmd) >= 3 and cmd[0] == "git" and "remote" in cmd and "get-url" in cmd:
            return subprocess.CompletedProcess(cmd, 0, "https://github.com/tisfeng/Easydict.git\n", "")
        return subprocess.run(cmd, **kw)

    def test_release_branch_naming_validation(self) -> None:
        self.assertEqual(release_branch_name("2.25.0"), "release/sync-2.25.0")
        self.assertEqual(release_branch_name("2.25.0-beta.1"), "release/sync-2.25.0-beta.1")
        with self.assertRaises(ReleaseError):
            release_branch_name("../main")

    def test_dev_sync_conflict_resume_and_draft_push(self) -> None:
        version = "7.8.9"
        with tempfile.TemporaryDirectory() as d:
            tmp = Path(d)
            repo, remote = helpers.clone_template_repo(self._tpl_repo, self._tpl_remote, tmp)
            notes = repo / f"changelog/{version}.md"
            notes.parent.mkdir(parents=True, exist_ok=True)
            notes.write_text("## What's Changed\n\n* Test release\n", encoding="utf-8")
            (repo / "shared.txt").write_text("base\n", encoding="utf-8")
            helpers.run_cmd(["git", "add", "."], cwd=repo)
            helpers.run_cmd(["git", "commit", "-m", "base notes"], cwd=repo)
            helpers.run_cmd(["git", "branch", "-f", "main", "HEAD"], cwd=repo)
            helpers.run_cmd(["git", "push", "origin", "dev", "main"], cwd=repo)
            main_base = helpers.run_cmd(["git", "rev-parse", "HEAD"], cwd=repo).stdout.strip()

            helpers.commit_remote_branch(remote, "dev", {"shared.txt": "remote-change\n"}, "remote dev change")
            (repo / "shared.txt").write_text("local-change\n", encoding="utf-8")
            helpers.run_cmd(["git", "commit", "-am", "local dev change"], cwd=repo)
            local_orig = helpers.run_cmd(["git", "rev-parse", "HEAD"], cwd=repo).stdout.strip()

            ctx = self._ctx(repo, version)
            with self.assertRaisesRegex(ReleaseError, "resolve the conflict and commit in"):
                git_flow.step_sync_local_dev(ctx)

            dev_sync = repo / f".tmp/release/{version}/dev-sync"
            (dev_sync / "shared.txt").write_text("resolved-change\n", encoding="utf-8")
            helpers.run_cmd(["git", "add", "shared.txt"], cwd=dev_sync)
            helpers.run_cmd(["git", "commit", "--no-edit"], cwd=dev_sync)
            git_flow.step_sync_local_dev(ctx)
            src_ref = helpers.run_cmd(["git", "rev-parse", f"refs/easydict-release/{version}/source"], cwd=repo).stdout.strip()
            self.assertEqual(helpers.run_cmd(["git", "merge-base", "--is-ancestor", local_orig, src_ref], cwd=repo).returncode, 0)

            git_flow.step_prepare_release_worktree(ctx)
            wt = repo / f".tmp/release/{version}/worktree"
            (wt / "release.txt").write_text("bump\n", encoding="utf-8")
            helpers.run_cmd(["git", "add", "release.txt"], cwd=wt)
            helpers.run_cmd(["git", "commit", "-m", f"build(release): bump {version}"], cwd=wt)
            vc = helpers.run_cmd(["git", "rev-parse", "HEAD"], cwd=wt).stdout.strip()
            ctx.write_release_metadata("42", vc)

            # Unstaged notes drift aborts draft push before touching remote refs
            wt_notes = wt / f"changelog/{version}.md"
            orig_notes = wt_notes.read_text(encoding="utf-8")
            wt_notes.write_text("## Drifted\n", encoding="utf-8")
            with self.assertRaisesRegex(ReleaseError, "unstaged release notes differ"):
                git_flow.step_push_draft_refs(ctx)
            self.assertNotEqual(helpers.run_cmd(["git", "--git-dir", str(remote), "show-ref", "--verify", f"refs/heads/release/sync-{version}"], check=False).returncode, 0)
            wt_notes.write_text(orig_notes, encoding="utf-8")

            # Add signed zip + candidate appcast and commit appcast (fixing executable mode -> 100644)
            rel_dir = repo / f".tmp/release/{version}"
            (rel_dir / "artifacts").mkdir(parents=True, exist_ok=True)
            zip_path = rel_dir / "artifacts/Easydict.zip"
            sig_b64, _ = helpers.build_signed_zip(zip_path, version=version, build="42")
            (wt / "appcast.xml").write_text(
                helpers.appcast_document(
                    helpers.appcast_item_xml(version, "42", "beta", str(zip_path.stat().st_size), sig_b64),
                    helpers.appcast_item_xml("7.8.8", "40", "", "10", "prev"),
                ),
                encoding="utf-8",
            )
            appcast.set_release_notes_link(wt / "appcast.xml", version, "42", f"https://github.com/tisfeng/Easydict/releases/tag/{version}", wt_notes, SCRIPTS_DIR)
            helpers.run_cmd(["git", "add", "appcast.xml"], cwd=wt)
            helpers.run_cmd(["git", "update-index", "--chmod=+x", "appcast.xml"], cwd=wt)
            helpers.run_cmd(["git", "commit", "-m", "chore: executable mode test"], cwd=wt)
            helpers.run_cmd(["git", "update-index", "--chmod=-x", "appcast.xml"], cwd=wt)
            helpers.run_cmd(["git", "commit", "-m", f"build(release): add {version} appcast"], cwd=wt)
            appcast_commit = helpers.run_cmd(["git", "rev-parse", "HEAD"], cwd=wt).stdout.strip()

            git_flow.step_push_draft_refs(ctx)
            self.assertEqual(helpers.run_cmd(["git", "--git-dir", str(remote), "rev-parse", f"refs/heads/release/sync-{version}"]).stdout.strip(), appcast_commit)
            self.assertEqual(helpers.run_cmd(["git", "--git-dir", str(remote), "rev-parse", f"refs/tags/{version}^{{commit}}"]).stdout.strip(), vc)
            self.assertEqual(helpers.run_cmd(["git", "--git-dir", str(remote), "rev-parse", "refs/heads/main"]).stdout.strip(), main_base)

    def test_publish_preflight_main_reconciliation_and_cleanup(self) -> None:
        version = "7.8.9"
        with tempfile.TemporaryDirectory() as d:
            tmp = Path(d)
            repo, remote = helpers.clone_template_repo(self._tpl_repo, self._tpl_remote, tmp)
            rel_dir = repo / f".tmp/release/{version}"
            wt = rel_dir / "worktree"
            (rel_dir / "artifacts").mkdir(parents=True, exist_ok=True)
            notes = repo / f"changelog/{version}.md"
            notes.parent.mkdir(parents=True, exist_ok=True)
            notes.write_text("## What's Changed\n\n* Publish reconcile test\n", encoding="utf-8")
            helpers.run_cmd(["git", "add", "."], cwd=repo)
            helpers.run_cmd(["git", "commit", "-m", "base notes"], cwd=repo)
            helpers.run_cmd(["git", "branch", "-f", "main", "HEAD"], cwd=repo)
            helpers.run_cmd(["git", "push", "origin", "dev", "main"], cwd=repo)
            src_ref = helpers.run_cmd(["git", "rev-parse", "HEAD"], cwd=repo).stdout.strip()

            ctx = self._ctx(repo, version)
            ctx.ensure_layout()
            ctx.write_source_metadata(src_ref, src_ref, src_ref, local_base=src_ref)
            helpers.run_cmd(["git", "worktree", "add", "-b", f"release/sync-{version}", str(wt), src_ref], cwd=repo)
            (wt / "release.txt").write_text("bump\n", encoding="utf-8")
            helpers.run_cmd(["git", "add", "release.txt"], cwd=wt)
            helpers.run_cmd(["git", "commit", "-m", f"build(release): bump {version}"], cwd=wt)
            vc = helpers.run_cmd(["git", "rev-parse", "HEAD"], cwd=wt).stdout.strip()
            ctx.write_release_metadata("42", vc)
            import release_notes
            atomic_write_json(ctx.notes_metadata_path, release_notes.notes_metadata(wt / f"changelog/{version}.md", version))

            zip_path = rel_dir / "artifacts/Easydict.zip"
            sig_b64, _ = helpers.build_signed_zip(zip_path, version=version, build="42")
            (wt / "appcast.xml").write_text(
                helpers.appcast_document(
                    helpers.appcast_item_xml(version, "42", "beta", str(zip_path.stat().st_size), sig_b64),
                    helpers.appcast_item_xml("7.8.8", "40", "", "10", "prev"),
                ),
                encoding="utf-8",
            )
            appcast.set_release_notes_link(wt / "appcast.xml", version, "42", f"https://github.com/tisfeng/Easydict/releases/tag/{version}", wt / f"changelog/{version}.md", SCRIPTS_DIR)
            helpers.run_cmd(["git", "add", "appcast.xml"], cwd=wt)
            helpers.run_cmd(["git", "commit", "-m", f"build(release): add {version} appcast"], cwd=wt)
            git_flow.step_push_draft_refs(ctx)

            # Post-draft unpushed local dev commit guard
            (repo / "local.txt").write_text("unpushed\n", encoding="utf-8")
            helpers.run_cmd(["git", "add", "local.txt"], cwd=repo)
            helpers.run_cmd(["git", "commit", "-m", "unpushed local commit"], cwd=repo)
            with acquire_python_version_writer(repo, version, "publish", global_publish=True) as held:
                pub_ctx = self._ctx(repo, version, extra_env=held["child_env"])
                with self.assertRaisesRegex(ReleaseError, "unpushed commits added after Draft approval"):
                    git_flow.step_prepare_publish_git(pub_ctx)

                # Reset local dev to approved src_ref and switch main repo to unrelated dirty feature branch (must stay intact!)
                helpers.run_cmd(["git", "reset", "--hard", src_ref], cwd=repo)
                helpers.run_cmd(["git", "switch", "-c", "feature/in-progress"], cwd=repo)
                (repo / "uncommitted.txt").write_text("keep\n", encoding="utf-8")
                feat_head = helpers.run_cmd(["git", "rev-parse", "HEAD"], cwd=repo).stdout.strip()

                git_flow.step_prepare_publish_git(pub_ctx)
                git_flow.verify_publish_baseline(pub_ctx)

                # Compatible post-PATCH main divergence (prior changelog/) reconciles cleanly
                helpers.commit_remote_branch(remote, "main", {"changelog/7.8.8.md": "## 7.8.8\n"}, "prior changelog")
                with self.assertRaisesRegex(ReleaseError, "remote main moved after publish preflight"):
                    git_flow.verify_publish_baseline(pub_ctx)

                # Tampered historical appcast entry on origin/dev must fail closed instead of self-comparing
                dev_sha_before = helpers.run_cmd(["git", "--git-dir", str(remote), "rev-parse", "refs/heads/dev"]).stdout.strip()
                pub_wt_before = helpers.run_cmd(["git", "rev-parse", "HEAD"], cwd=pub_ctx.publish_integration_worktree).stdout.strip()
                bad_xml = (wt / "appcast.xml").read_text(encoding="utf-8").replace('length="10"', 'length="999"')
                helpers.run_cmd(["git", "--git-dir", str(remote), "update-ref", "refs/heads/dev", pub_wt_before])
                helpers.commit_remote_branch(remote, "dev", {"appcast.xml": bad_xml}, "tamper historical appcast")
                with self.assertRaisesRegex(ReleaseError, "unexpected change to old appcast item"):
                    git_flow.step_push_published_refs(pub_ctx)
                helpers.run_cmd(["git", "--git-dir", str(remote), "update-ref", "refs/heads/dev", dev_sha_before])
                helpers.run_cmd(["git", "reset", "--hard", pub_wt_before], cwd=pub_ctx.publish_integration_worktree)

                git_flow.step_push_published_refs(pub_ctx)
                self.assertIn(f"<title>{version}</title>", (rel_dir / "state/published-appcast.xml").read_text(encoding="utf-8"))
                self.assertEqual(pub_ctx.load_publish_git_metadata().get("PUBLISH_LOCAL_DEV_UPDATE_MODE"), "update-ref")
                self.assertEqual(helpers.run_cmd(["git", "--git-dir", str(remote), "cat-file", "-e", "refs/heads/main:changelog/7.8.8.md"], check=False).returncode, 0)
                self.assertEqual(helpers.run_cmd(["git", "rev-parse", "HEAD"], cwd=repo).stdout.strip(), feat_head)
                self.assertTrue((repo / "uncommitted.txt").is_file())

                # Resumed step_prepare_release_worktree verifies existing notes snapshot instead of silently overwriting
                wt_clean_sha = helpers.run_cmd(["git", "rev-parse", "HEAD"], cwd=wt).stdout.strip()
                (wt / f"changelog/{version}.md").write_text("## Modified\n\n* Edited\n", encoding="utf-8")
                helpers.run_cmd(["git", "add", f"changelog/{version}.md"], cwd=wt)
                helpers.run_cmd(["git", "commit", "-m", "tamper notes"], cwd=wt)
                with self.assertRaisesRegex(ReleaseError, "changed after snapshot"):
                    git_flow.step_prepare_release_worktree(pub_ctx)
                helpers.run_cmd(["git", "reset", "--hard", wt_clean_sha], cwd=wt)

                git_flow.step_cleanup_remote_release_branch(pub_ctx)
                git_flow.step_cleanup_release_worktree(pub_ctx)
                self.assertNotEqual(helpers.run_cmd(["git", "--git-dir", str(remote), "show-ref", "--verify", f"refs/heads/release/sync-{version}"], check=False).returncode, 0)
                self.assertFalse(wt.exists())

    def test_redraft_archive_replacement_push_stale_lease_and_cleanup(self) -> None:
        version = "3.2.2"
        with tempfile.TemporaryDirectory() as d:
            tmp = Path(d)
            repo, remote = helpers.clone_template_repo(self._tpl_repo, self._tpl_remote, tmp)
            notes = repo / f"changelog/{version}.md"
            notes.parent.mkdir(parents=True, exist_ok=True)
            notes.write_text("## What's Changed\n\n* Replacement\n", encoding="utf-8")
            helpers.run_cmd(["git", "add", "."], cwd=repo)
            helpers.run_cmd(["git", "commit", "-m", "old release"], cwd=repo)
            old_c = helpers.run_cmd(["git", "rev-parse", "HEAD"], cwd=repo).stdout.strip()
            helpers.run_cmd(["git", "branch", "-f", "main", "HEAD"], cwd=repo)
            helpers.run_cmd(["git", "tag", "-a", version, "-m", version], cwd=repo)
            old_tag = helpers.run_cmd(["git", "rev-parse", f"refs/tags/{version}"], cwd=repo).stdout.strip()
            helpers.run_cmd(["git", "push", "origin", "dev", "main", f"refs/tags/{version}"], cwd=repo)

            rel_dir = repo / f".tmp/release/{version}"
            wt = rel_dir / "worktree"
            wt.parent.mkdir(parents=True)
            helpers.run_cmd(["git", "worktree", "add", "-b", f"release/sync-{version}", str(wt), old_c], cwd=repo)
            (rel_dir / "state").mkdir()
            (rel_dir / "artifacts").mkdir()
            (rel_dir / "attempt.env").write_text("RELEASE_ATTEMPT_ID=att-redraft-keep\n", encoding="utf-8")
            (rel_dir / "state/release.env").write_text("old state\n", encoding="utf-8")
            (rel_dir / "artifacts/old.zip").write_bytes(b"old")
            helpers.run_cmd(["git", "branch", f"release/replaced-{version}0-keep", old_c], cwd=repo)
            atomic_write_env(rel_dir / "replacement/metadata.env", {
                "REPLACEMENT_VERSION": version, "REPLACEMENT_CHANNEL": "beta",
                "REPLACEMENT_DRAFT_ID": "500", "REPLACEMENT_OLD_BUILD": "20",
                "REPLACEMENT_OLD_VERSION_COMMIT": old_c, "REPLACEMENT_OLD_TAG_OID": old_tag,
                "REPLACEMENT_OLD_TAG_COMMIT": old_c, "REPLACEMENT_OLD_RELEASE_BRANCH_OID": "missing",
            })

            ctx = self._ctx(repo, version, draft_mode="replace")
            git_flow.step_archive_replaced_local_state(ctx)
            self.assertTrue((rel_dir / "attempt.env").is_file())
            self.assertTrue((rel_dir / "replacement/backup/worktree").is_dir())
            self.assertTrue((rel_dir / "replacement/backup/state/release.env").is_file())
            self.assertTrue((rel_dir / "replacement/local-archived.complete").is_file())
            self.assertEqual(helpers.run_cmd(["git", "branch", "--show-current"], cwd=repo).stdout.strip(), "dev")

            # Prepare new worktree commit and push replacement refs idempotently
            helpers.run_cmd(["git", "worktree", "add", "-b", f"release/sync-{version}", str(wt), old_c], cwd=repo)
            (wt / "new.txt").write_text("new\n", encoding="utf-8")
            helpers.run_cmd(["git", "add", "new.txt"], cwd=wt)
            helpers.run_cmd(["git", "commit", "-m", "replacement commit"], cwd=wt)
            new_c = helpers.run_cmd(["git", "rev-parse", "HEAD"], cwd=wt).stdout.strip()
            ctx.write_release_metadata("21", new_c)
            import release_notes
            atomic_write_json(rel_dir / "state/release-notes.json", release_notes.notes_metadata(wt / f"changelog/{version}.md", version))

            # Independently altered (or lightweight) local tag must fail before remote lease check or local tag overwrite
            for tag_args in (["tag", "-af", version, "-m", "tampered", old_c], ["tag", "-f", version, new_c]):
                helpers.run_cmd(["git", *tag_args], cwd=wt)
                with self.assertRaisesRegex(ReleaseError, "changed independently"):
                    git_flow.step_push_draft_refs(ctx)
            helpers.run_cmd(["git", "update-ref", f"refs/tags/{version}", old_tag], cwd=wt)

            # Missing or stale remote tag lease must fail closed before push
            helpers.run_cmd(["git", "--git-dir", str(remote), "update-ref", "-d", f"refs/tags/{version}"])
            with self.assertRaisesRegex(ReleaseError, "changed externally or disappeared"):
                git_flow.step_push_draft_refs(ctx)
            helpers.run_cmd(["git", "--git-dir", str(remote), "update-ref", f"refs/tags/{version}", old_c])
            with self.assertRaisesRegex(ReleaseError, "changed externally or disappeared"):
                git_flow.step_push_draft_refs(ctx)

            helpers.run_cmd(["git", "--git-dir", str(remote), "update-ref", f"refs/tags/{version}", old_tag])
            git_flow.step_push_draft_refs(ctx)
            (rel_dir / "replacement/refs-replaced.complete").unlink()
            git_flow.step_push_draft_refs(ctx)  # idempotent even before refs-replaced marker was written
            self.assertEqual(helpers.run_cmd(["git", "--git-dir", str(remote), "rev-parse", f"refs/tags/{version}^{{commit}}"]).stdout.strip(), new_c)
            self.assertTrue((rel_dir / "replacement/refs-replaced.complete").is_file())

            # Replace cleanup deletes only exact recorded backup branch, never release/replaced-3.2.20-keep
            ctx.mark_replacement_complete("draft-deleted")
            ctx.mark_replacement_complete("new-draft-created")
            git_flow.step_cleanup_draft_replacement(ctx)
            self.assertFalse((rel_dir / "replacement").exists())
            self.assertTrue((rel_dir / "state/release.env").is_file())
            branches_out = helpers.run_cmd(["git", "branch", "--list"], cwd=repo).stdout
            self.assertNotIn(f"release/replaced-{version}-", branches_out)
            self.assertIn(f"release/replaced-{version}0-keep", branches_out)


if __name__ == "__main__":
    unittest.main()
