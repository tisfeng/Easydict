#!/usr/bin/env python3
"""Focused tests for the post-release canonical notes synchronizer."""

from __future__ import annotations

import base64
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
import xml.etree.ElementTree as ET

TESTS_DIR = Path(__file__).resolve().parent
if str(TESTS_DIR) not in sys.path:
    sys.path.insert(0, str(TESTS_DIR))
import helpers  # noqa: E402


ROOT = Path(__file__).resolve().parents[4]
SCRIPT = ROOT / ".agents/skills/release-easydict/scripts/release-notes-sync.py"
APPCAST = ROOT / "appcast.xml"


def load_module():
    specification = importlib.util.spec_from_file_location(
        "release_notes_sync", SCRIPT
    )
    assert specification and specification.loader
    module = importlib.util.module_from_spec(specification)
    specification.loader.exec_module(module)
    return module


class ReleaseNotesSyncTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.module = load_module()

    def setUp(self) -> None:
        self.directory = tempfile.TemporaryDirectory()
        self.temporary = Path(self.directory.name)
        self.notes = self.temporary / "2.23.0.md"
        self.notes.write_text(
            "## What's Changed\n\n- A corrected release note\n",
            encoding="UTF-8",
        )
        self.appcast = APPCAST.read_bytes()
        self.rendered = self.module.render_markdown(self.notes.read_text())
        self.release = {
            "id": 123,
            "tag_name": "2.23.0",
            "draft": False,
            "prerelease": True,
            "body": "old body",
            "html_url": "https://github.com/tisfeng/Easydict/releases/tag/2.23.0",
        }
        self.payload = {"sha": "blob-sha"}
        self.snapshots = {
            branch: {
                "branch": branch,
                "head": f"{branch}-head",
                "appcast_sha": f"{branch}-blob-sha",
                "appcast_content": self.appcast,
                "appcast_content_sha256": self.module.hashlib.sha256(
                    self.appcast
                ).hexdigest(),
            }
            for branch in self.module.SYNC_BRANCHES
        }

    def tearDown(self) -> None:
        self.directory.cleanup()

    def test_candidate_changes_only_target_description(self) -> None:
        candidate, build = self.module.build_appcast_candidate(
            self.appcast, "2.23.0", self.rendered
        )
        self.assertEqual(build, "66")
        original_tree = self.module.parse_appcast(self.appcast)
        candidate_tree = self.module.parse_appcast(candidate)
        original_items = original_tree.getroot().findall("./channel/item")
        candidate_items = candidate_tree.getroot().findall("./channel/item")
        self.assertEqual(len(original_items), len(candidate_items))
        for original, updated in zip(original_items, candidate_items):
            old_description = original.find("description")
            new_description = updated.find("description")
            if (
                original.findtext(
                    "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
                    "shortVersionString"
                )
                == "2.23.0"
            ):
                self.assertEqual(new_description.text, self.rendered)
                if old_description is not None:
                    old_description.text = None
                new_description.text = None
            self.assertEqual(
                ET.tostring(original, encoding="UTF-8"),
                ET.tostring(updated, encoding="UTF-8"),
            )

    def test_preview_does_not_call_writers(self) -> None:
        state = self.temporary / "state.json"
        args = self.module.build_parser().parse_args(
            [
                "2.23.0",
                "--notes-file",
                str(self.notes),
                "--state",
                str(state),
            ]
        )
        with (
            mock.patch.object(
                self.module,
                "validate_notes_checkout",
                return_value=self.notes.parent.resolve(),
            ),
            mock.patch.object(
                self.module,
                "fetch_release",
                return_value=(self.release, '"etag"'),
            ),
            mock.patch.object(
                self.module,
                "fetch_branch_snapshot",
                side_effect=lambda _repo, branch: self.snapshots[branch],
            ),
            mock.patch.object(
                self.module,
                "local_branch_heads",
                return_value={"main": "main-local", "dev": "dev-head"},
            ),
            mock.patch.object(self.module, "fetch_git_branches"),
            mock.patch.object(self.module, "verify_fetched_heads"),
            mock.patch.object(self.module, "validate_local_update_ready"),
            mock.patch.object(self.module, "update_release_body") as update_release,
            mock.patch.object(self.module, "update_local_branch"),
        ):
            with mock.patch("sys.stdout", new=io.StringIO()):
                self.module.sync_notes(args)
        self.assertFalse(update_release.called)
        preview = json.loads(state.read_text(encoding="UTF-8"))["preview"]
        self.assertTrue(preview["release_update_required"])
        self.assertTrue(preview["targets"]["main"]["appcast_update_required"])

    def test_execute_records_failed_stage_for_git_preparation_error(self) -> None:
        state = self.temporary / "state.json"
        args = self.module.build_parser().parse_args(
            [
                "2.23.0",
                "--notes-file",
                str(self.notes),
                "--state",
                str(state),
                "--execute",
            ]
        )
        with (
            mock.patch.object(
                self.module,
                "validate_notes_checkout",
                return_value=self.notes.parent.resolve(),
            ),
            mock.patch.object(
                self.module,
                "fetch_release",
                return_value=(self.release, '"etag"'),
            ),
            mock.patch.object(
                self.module,
                "fetch_branch_snapshot",
                side_effect=lambda _repo, branch: self.snapshots[branch],
            ),
            mock.patch.object(
                self.module,
                "local_branch_heads",
                return_value={"main": "main-local", "dev": "dev-head"},
            ),
            mock.patch.object(
                self.module,
                "prepare_git_sync",
                side_effect=self.module.NotesSyncError("remote branch changed"),
            ),
        ):
            with self.assertRaises(self.module.NotesSyncError):
                self.module.sync_notes(args)
        saved = json.loads(state.read_text(encoding="UTF-8"))
        self.assertEqual(saved["status"], "failed")
        self.assertEqual(saved["failed_stage"], "git-preparation")

    def test_execute_stops_when_remote_branch_changes_after_preview(self) -> None:
        state = self.temporary / "state.json"
        args = self.module.build_parser().parse_args(
            [
                "2.23.0",
                "--notes-file",
                str(self.notes),
                "--state",
                str(state),
                "--execute",
            ]
        )
        with (
            mock.patch.object(
                self.module,
                "validate_notes_checkout",
                return_value=self.notes.parent.resolve(),
            ),
            mock.patch.object(
                self.module,
                "fetch_release",
                return_value=(self.release, '"etag"'),
            ),
            mock.patch.object(
                self.module,
                "fetch_branch_snapshot",
                side_effect=lambda _repo, branch: self.snapshots[branch],
            ),
            mock.patch.object(
                self.module,
                "local_branch_heads",
                return_value={"main": "main-local", "dev": "dev-head"},
            ),
            mock.patch.object(
                self.module,
                "prepare_git_sync",
                side_effect=self.module.NotesSyncError("remote branch changed"),
            ),
        ):
            with self.assertRaises(self.module.NotesSyncError):
                self.module.sync_notes(args)
        saved = json.loads(state.read_text(encoding="UTF-8"))
        self.assertEqual(saved["status"], "failed")
        self.assertEqual(saved["failed_stage"], "git-preparation")

    def test_execute_is_idempotent_when_both_targets_are_already_equal(self) -> None:
        state = self.temporary / "state.json"
        notes = APPCAST.parent / "changelog" / "2.23.0.md"
        canonical_notes = notes.read_text(encoding="UTF-8")
        release = dict(self.release, body=self.module.normalize_body(canonical_notes))
        args = self.module.build_parser().parse_args(
            [
                "2.23.0",
                "--notes-file",
                str(notes),
                "--state",
                str(state),
                "--execute",
            ]
        )
        payload = {"sha": "blob-sha"}
        with (
            mock.patch.object(
                self.module,
                "validate_notes_checkout",
                return_value=ROOT,
            ),
            mock.patch.object(
                self.module,
                "fetch_release",
                return_value=(release, '"etag"'),
            ),
            mock.patch.object(
                self.module,
                "fetch_branch_snapshot",
                side_effect=lambda _repo, branch: self.snapshots[branch],
            ),
            mock.patch.object(
                self.module,
                "local_branch_heads",
                return_value={"main": "main-local", "dev": "dev-head"},
            ),
            mock.patch.object(self.module, "fetch_git_branches"),
            mock.patch.object(self.module, "verify_fetched_heads"),
            mock.patch.object(self.module, "validate_local_update_ready"),
            mock.patch.object(self.module, "update_release_body") as update_release,
            mock.patch.object(
                self.module,
                "prepare_git_sync",
                return_value={
                    "temporary_worktrees": [],
                    "new_heads": {"main": "main-local", "dev": "dev-head"},
                    "remote_main_updated": False,
                    "remote_dev_updated": False,
                    "local_main_updated": False,
                    "local_dev_updated": False,
                },
            ),
            mock.patch.object(
                self.module,
                "push_branches",
            ),
            mock.patch.object(self.module, "verify_remote", return_value={}),
        ):
            with mock.patch("sys.stdout", new=io.StringIO()):
                self.module.sync_notes(args)
        self.assertFalse(update_release.called)
        saved = json.loads(state.read_text(encoding="UTF-8"))
        self.assertEqual(saved["status"], "completed")
        self.assertFalse(saved["release_updated"])
        self.assertFalse(saved["remote_main_updated"])
        self.assertFalse(saved["remote_dev_updated"])

    def test_validate_origin_repository_checks_push_url(self) -> None:
        repo = self.temporary / "repo"
        subprocess.run(["git", "init", "-b", "dev", str(repo)], check=True, capture_output=True)
        subprocess.run(
            ["git", "remote", "add", "origin", "https://github.com/tisfeng/Easydict.git"],
            cwd=repo,
            check=True,
        )
        self.module.validate_origin_repository(repo, "tisfeng/Easydict")

        subprocess.run(
            ["git", "remote", "set-url", "--add", "--push", "origin", "https://github.com/tisfeng/Easydict.git"],
            cwd=repo,
            check=True,
        )
        subprocess.run(
            ["git", "remote", "set-url", "--add", "--push", "origin", "https://github.com/evil/fork.git"],
            cwd=repo,
            check=True,
        )
        with self.assertRaisesRegex(self.module.NotesSyncError, "origin push remote"):
            self.module.validate_origin_repository(repo, "tisfeng/Easydict")

        # file://github.com/... is local transport in Git and must be rejected.
        subprocess.run(
            ["git", "remote", "set-url", "--delete", "--push", "origin", "https://github.com/evil/fork.git"],
            cwd=repo,
            check=True,
        )
        subprocess.run(
            ["git", "remote", "set-url", "--delete", "--push", "origin", "https://github.com/tisfeng/Easydict.git"],
            cwd=repo,
            check=True,
        )
        subprocess.run(
            ["git", "remote", "set-url", "--push", "origin", "file://github.com/tisfeng/Easydict.git"],
            cwd=repo,
            check=True,
        )
        with self.assertRaisesRegex(self.module.NotesSyncError, "HTTPS or SSH"):
            self.module.validate_origin_repository(repo, "tisfeng/Easydict")

    def test_prepare_git_sync_rejects_unpushed_local_dev_commits(self) -> None:
        version = "2.23.0"
        remote = self.temporary / "origin.git"
        repo = self.temporary / "repo"
        subprocess.run(["git", "init", "--bare", str(remote)], check=True, capture_output=True)
        subprocess.run(["git", "init", "-b", "dev", str(repo)], check=True, capture_output=True)
        subprocess.run(["git", "config", "user.name", "Release Test"], cwd=repo, check=True)
        subprocess.run(["git", "config", "user.email", "release@example.com"], cwd=repo, check=True)
        subprocess.run(["git", "config", "commit.gpgsign", "false"], cwd=repo, check=True)
        (repo / "appcast.xml").write_bytes(self.appcast)
        subprocess.run(["git", "add", "appcast.xml"], cwd=repo, check=True)
        subprocess.run(["git", "commit", "-m", "base"], cwd=repo, check=True)
        base_head = subprocess.run(
            ["git", "rev-parse", "HEAD"], cwd=repo, check=True, capture_output=True, text=True
        ).stdout.strip()
        subprocess.run(["git", "branch", "main"], cwd=repo, check=True)
        subprocess.run(["git", "remote", "add", "origin", str(remote)], cwd=repo, check=True)
        subprocess.run(["git", "push", "origin", "dev", "main"], cwd=repo, check=True)

        (repo / "unpushed.txt").write_text("wip\n", encoding="UTF-8")
        subprocess.run(["git", "add", "unpushed.txt"], cwd=repo, check=True)
        subprocess.run(["git", "commit", "-m", "chore: unrelated unpushed commit"], cwd=repo, check=True)
        local_branches = self.module.local_branch_heads(repo)
        snapshots = {
            branch: {
                "branch": branch,
                "head": base_head,
                "appcast_sha": f"{branch}-sha",
                "appcast_content": self.appcast,
                "appcast_content_sha256": self.module.hashlib.sha256(self.appcast).hexdigest(),
            }
            for branch in self.module.SYNC_BRANCHES
        }
        with self.assertRaisesRegex(
            self.module.NotesSyncError,
            "unrelated unpushed commit",
        ):
            self.module.prepare_git_sync(
                repo, version, snapshots, local_branches, self.rendered
            )

    def test_notes_sync_journal_recovery_atomic_preview_and_pre_patch_drift(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory) / "repo"
            subprocess.run(["git", "init", "-b", "dev", str(repo)], check=True, capture_output=True)
            helpers.configure_git_repo(repo)
            (repo / ".gitignore").write_text(".tmp/\n", encoding="utf-8")
            notes_path = repo / "changelog/2.40.0.md"
            notes_path.parent.mkdir(parents=True)
            new_notes = "## What's Changed\n\n* synced release item\n"
            notes_path.write_text(new_notes, encoding="utf-8")
            subprocess.run(["git", "add", "."], cwd=repo, check=True, capture_output=True)
            subprocess.run(["git", "commit", "-m", "notes"], cwd=repo, check=True, capture_output=True)
            subprocess.run(["git", "branch", "main"], cwd=repo, check=True, capture_output=True)
            state_path = repo / ".tmp/release/2.40.0/state/notes-sync.json"
            state_path.parent.mkdir(parents=True)

            # Pre-PATCH body drift aborts before any PATCH call.
            patch_calls: list[str] = []
            rel_snap = {"id": 55, "tag_name": "2.40.0", "draft": False, "prerelease": True, "html_url": "https://github.com/tisfeng/Easydict/releases/tag/2.40.0", "body": "old body"}
            stale_snap = dict(rel_snap, body="concurrently edited on web UI")
            with mock.patch.object(self.module, "fetch_release_by_id", return_value=stale_snap), mock.patch.object(
                self.module, "run_command", side_effect=lambda *a, **kw: patch_calls.append("PATCH")
            ):
                with self.assertRaisesRegex(self.module.NotesSyncError, "drifted before PATCH"):
                    self.module.update_release_body("tisfeng/Easydict", rel_snap, self.module.sha256_text(self.module.normalize_body("old body")), new_notes)
            self.assertEqual(patch_calls, [])

            # Partial journal preserved during preview + atomic exclusive preview create.
            state_path.write_text(json.dumps({
                "schema_version": 3, "version": "2.40.0", "repo": "tisfeng/Easydict", "status": "failed",
                "failed_stage": "github_release",
                "after_body_sha256": self.module.sha256_text(self.module.normalize_body(new_notes)),
                "stages": {"git_prepare": "completed", "remote_git": "completed", "local_git": "pending_manual_ff", "github_release": "failed", "verification": "pending"},
            }), encoding="utf-8")
            args = self.module.argparse.Namespace(version="2.40.0", repo="tisfeng/Easydict", notes_file=notes_path, state=state_path, execute=False)
            fake_appcast = b"<rss><channel><item><title>2.40.0</title><description>old</description></item></channel></rss>"
            fake_snap = {"branch": "main", "head": "a" * 40, "appcast_sha": self.module.git_blob_sha1(fake_appcast), "appcast_content": fake_appcast, "appcast_content_sha256": hashlib.sha256(fake_appcast).hexdigest()}
            prev_cwd = os.getcwd()
            os.chdir(repo)
            try:
                with mock.patch.dict(os.environ, {"RELEASE_SOURCE_ROOT": str(repo)}), mock.patch.object(self.module, "fetch_release", return_value=(rel_snap, "2.40.0")), mock.patch.object(self.module, "fetch_branch_snapshot", side_effect=lambda _r, b: dict(fake_snap, branch=b)), mock.patch.object(self.module, "build_preview", return_value={"version": "2.40.0", "branches": {}}):
                    self.module.sync_notes(args)
            finally:
                os.chdir(prev_cwd)
            preserved = json.loads(state_path.read_text(encoding="utf-8"))
            self.assertEqual((preserved["stages"]["remote_git"], preserved["stages"]["github_release"]), ("completed", "failed"))

            preview = Path(directory) / "sync-state.json"
            self.assertTrue(self.module.create_preview_file_exclusive(preview, {"status": "preview"}))
            self.assertFalse(self.module.create_preview_file_exclusive(preview, {"status": "overwrite"}))
            with self.assertRaisesRegex(self.module.NotesSyncError, "drifted"):
                self.module.classify_resume_journal(
                    {"status": "remote-git-updated", "repo": "tisfeng/Easydict", "version": "8.3.0", "notes_sha256": "n1", "html_sha256": "h1", "release_id": 1, "old_heads": {"main": "m0", "dev": "d0"}, "remote_heads": {"main": "m1", "dev": "d1"}, "before_body_sha256": "b0", "after_body_sha256": "b1"},
                    repo="tisfeng/Easydict", version="8.3.0", notes_digest="n1", html_digest="h1", release={"id": 1, "body": ""}, snapshots={"main": {"head": "m_rogue"}, "dev": {"head": "d1"}},
                )

            # End-to-end sync_notes(--execute) aborts before PATCH when main drifts pre-PATCH.
            appcast_bytes = helpers.appcast_document(helpers.appcast_item_xml("8.4.0", "82", "beta", "10", "sig")).encode("utf-8")
            appcast_b64 = base64.b64encode(appcast_bytes).decode("ascii")
            blob_sha = self.module.git_blob_sha1(appcast_bytes)
            (repo / "appcast.xml").write_bytes(appcast_bytes)
            notes_840 = repo / "changelog/8.4.0.md"
            notes_840.write_text("## What's Changed\n\n* item\n", encoding="utf-8")
            subprocess.run(["git", "add", "."], cwd=repo, check=True, capture_output=True)
            subprocess.run(["git", "commit", "-m", "8.4.0"], cwd=repo, check=True, capture_output=True)
            subprocess.run(["git", "branch", "-f", "main", "HEAD"], cwd=repo, check=True, capture_output=True)
            subprocess.run(["git", "update-ref", "refs/remotes/origin/main", "HEAD"], cwd=repo, check=True, capture_output=True)
            subprocess.run(["git", "update-ref", "refs/remotes/origin/dev", "HEAD"], cwd=repo, check=True, capture_output=True)
            head_sha = subprocess.run(["git", "rev-parse", "HEAD"], cwd=repo, capture_output=True, text=True, check=True).stdout.strip()
            state_840 = repo / ".tmp/release/8.4.0/state/notes-sync.json"
            patch_cmds: list[list[str]] = []
            main_q = 0

            def fake_run(cmd: list[str], input_text: str | None = None) -> subprocess.CompletedProcess[str]:
                nonlocal main_q
                if len(cmd) >= 2 and cmd[0] == "gh" and cmd[1] == "api":
                    if "--method" in cmd and "PATCH" in cmd:
                        patch_cmds.append(cmd)
                    ep = cmd[-1]
                    if ep.endswith("/releases/tags/8.4.0"):
                        return subprocess.CompletedProcess(cmd, 0, json.dumps({"id": 77, "tag_name": "8.4.0", "draft": False, "prerelease": True, "body": "old"}), "")
                    if ep.endswith("/git/ref/heads/main"):
                        main_q += 1
                        return subprocess.CompletedProcess(cmd, 0, json.dumps({"object": {"sha": head_sha if main_q == 1 else "f" * 40}}), "")
                    if ep.endswith("/git/ref/heads/dev"):
                        return subprocess.CompletedProcess(cmd, 0, json.dumps({"object": {"sha": head_sha}}), "")
                    if "contents/appcast.xml" in ep:
                        return subprocess.CompletedProcess(cmd, 0, json.dumps({"encoding": "base64", "content": appcast_b64, "sha": blob_sha}), "")
                return subprocess.run(cmd, cwd=repo, input=input_text, capture_output=True, text=True, check=True)

            ns = type("Args", (), {"version": "8.4.0", "repo": "tisfeng/Easydict", "notes_file": notes_840, "state": state_840, "execute": True})()
            prev_cwd = os.getcwd()
            os.chdir(repo)
            try:
                with mock.patch.dict(os.environ, {"RELEASE_SOURCE_ROOT": str(repo)}), mock.patch.object(self.module, "run_command", side_effect=fake_run), mock.patch.object(self.module, "validate_origin_repository"), mock.patch.object(self.module, "fetch_git_branches"), mock.patch.object(self.module, "verify_fetched_heads"), mock.patch.object(self.module, "push_branches"), mock.patch.object(self.module, "update_local_branch", return_value="updated"):
                    with self.assertRaisesRegex(self.module.NotesSyncError, "drifted"):
                        self.module.sync_notes(ns)
            finally:
                os.chdir(prev_cwd)
            self.assertEqual(patch_cmds, [])
            self.assertEqual(json.loads(state_840.read_text(encoding="utf-8"))["failed_stage"], "release")


if __name__ == "__main__":
    unittest.main()
