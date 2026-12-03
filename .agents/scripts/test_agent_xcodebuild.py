#!/usr/bin/env python3
"""Sandbox unit tests for agent-xcodebuild.py and prewarm-source-packages.py."""

from __future__ import annotations

import contextlib
import ctypes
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

SCRIPTS_DIR = Path(__file__).resolve().parent


def _load_module(name: str, filename: str):
    spec = importlib.util.spec_from_file_location(name, SCRIPTS_DIR / filename)
    module = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    spec.loader.exec_module(module)
    return module


packages = _load_module("prewarm_source_packages", "prewarm-source-packages.py")
agent_xcodebuild = _load_module("agent_xcodebuild", "agent-xcodebuild.py")


def _run_git(repo: Path, *args: str) -> str:
    return subprocess.check_output(
        ["git", "--no-optional-locks", "-C", str(repo), *args],
        text=True,
        stderr=subprocess.DEVNULL,
    ).strip()


def _init_git_repo(repo: Path, filename: str = "Package.swift", content: str = "// pkg\n") -> str:
    repo.mkdir(parents=True, exist_ok=True)
    _run_git(repo, "init")
    _run_git(repo, "config", "user.name", "Test")
    _run_git(repo, "config", "user.email", "test@example.com")
    (repo / filename).write_text(content, encoding="utf-8")
    _run_git(repo, "add", filename)
    _run_git(repo, "commit", "-m", "init")
    return _run_git(repo, "rev-parse", "HEAD")


def _write_lockfile(lockfile: Path, revision: str, *, identity: str = "demo-pkg", location: str = "https://example.com/demo.git") -> None:
    payload = {
        "pins": [
            {
                "identity": identity,
                "kind": "remoteSourceControl",
                "location": location,
                "state": {
                    "revision": revision,
                    "version": "1.0.0",
                },
            }
        ],
        "version": 3,
    }
    lockfile.write_text(json.dumps(payload, indent=2), encoding="utf-8")


def _set_tree_mtime(root: Path, mtime: float) -> None:
    for dirpath, dirnames, filenames in os.walk(root, topdown=False, followlinks=False):
        current = Path(dirpath)
        for name in filenames:
            os.utime(current / name, (mtime, mtime), follow_symlinks=False)
        for name in dirnames:
            os.utime(current / name, (mtime, mtime), follow_symlinks=False)
        os.utime(current, (mtime, mtime), follow_symlinks=False)


def _create_seed_dir(
    directory: Path,
    *,
    revision: str,
    repo_root: Path | None = None,
    worktree_path: Path | None = None,
    with_lock: bool = True,
    with_remote_artifact: bool = False,
    create_remote_artifact_file: bool = True,
    alternate_target: str | None = None,
    mtime: float | None = None,
    identity: str = "demo-pkg",
    location: str = "https://example.com/demo.git",
) -> Path:
    directory.mkdir(parents=True, exist_ok=True)
    sp = directory / "SourcePackages"
    checkout = sp / "checkouts" / identity
    actual_rev = _init_git_repo(checkout)

    artifacts = []
    if with_remote_artifact:
        artifact_path = sp / "artifacts" / identity / "Demo.xcframework"
        if create_remote_artifact_file:
            artifact_path.mkdir(parents=True, exist_ok=True)
            (artifact_path / "Info.plist").write_text("<plist/>", encoding="utf-8")
        artifacts.append(
            {
                "packageRef": {"identity": identity, "kind": "remoteSourceControl", "location": location, "name": identity},
                "path": str(artifact_path),
                "source": {"type": "remote", "url": "https://example.com/demo.zip"},
                "targetName": "Demo",
            }
        )

    if alternate_target is not None:
        alt_file = checkout / ".git" / "objects" / "info" / "alternates"
        alt_file.parent.mkdir(parents=True, exist_ok=True)
        alt_file.write_text(alternate_target + "\n", encoding="utf-8")

    state_payload = {
        "object": {
            "artifacts": artifacts,
            "dependencies": [
                {
                    "packageRef": {
                        "identity": identity,
                        "kind": "remoteSourceControl",
                        "location": location,
                        "name": identity,
                    },
                    "state": {
                        "name": "revision",
                        "checkoutState": {
                            "revision": revision,
                            "version": "1.0.0",
                        },
                    },
                    "subpath": identity,
                }
            ],
        },
        "version": 7,
    }
    (sp / "workspace-state.json").write_text(json.dumps(state_payload, indent=2), encoding="utf-8")

    if with_lock:
        (directory / packages.LOCK_FILENAME).write_text("", encoding="utf-8")
    if repo_root is not None:
        meta = {
            "worktree": str(worktree_path or (repo_root.parent / "missing-worktree")),
            "git_common_dir": packages.git_common_dir(repo_root),
        }
        (directory / packages.META_FILENAME).write_text(json.dumps(meta), encoding="utf-8")

    if mtime is not None:
        _set_tree_mtime(directory, mtime)
    return Path(actual_rev) if False else checkout


class PrewarmAndPruneTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.repo = self.root / "repo"
        _init_git_repo(self.repo, "README.md", "repo\n")
        self.dd_root = self.root / "DerivedData"
        self.agent_root = self.dd_root / "Easydict-Agent"
        self.agent_root.mkdir(parents=True)
        self.lockfile = self.root / "Package.resolved"

        # Generate a canonical commit hash for pinned dependencies.
        template_repo = self.root / "template-pkg"
        self.pinned_rev = _init_git_repo(template_repo)
        _write_lockfile(self.lockfile, self.pinned_rev)
        self.now = 1_800_000_000.0
        self.old_mtime = self.now - 10 * 86400
        self.newer_old_mtime = self.now - 5 * 86400

    def _make_clean_candidate(self, name: str, mtime: float, **kwargs) -> tuple[Path, Path]:
        entry = self.agent_root / name
        checkout = _create_seed_dir(
            entry,
            revision=self.pinned_rev,
            repo_root=self.repo,
            with_lock=True,
            mtime=mtime,
            **kwargs,
        )
        # Align checkout HEAD with pinned_rev by resetting or creating matching commit.
        _run_git(checkout, "fetch", str(self.root / "template-pkg"), self.pinned_rev)
        _run_git(checkout, "checkout", "--detach", self.pinned_rev)
        _set_tree_mtime(entry, mtime)
        return entry, checkout

    def test_prune_spares_older_clean_seed_when_newer_has_untracked_file(self) -> None:
        older, _ = self._make_clean_candidate("older-clean-000000000001", self.old_mtime)
        newer, newer_co = self._make_clean_candidate("newer-dirty-000000000002", self.newer_old_mtime)
        (newer_co / "untracked.txt").write_text("dirty\n", encoding="utf-8")
        _set_tree_mtime(newer, self.newer_old_mtime)

        pruned = packages.prune_derived_data(
            self.agent_root, self.repo, max_age_days=3.0, now=self.now, lockfile=self.lockfile
        )
        self.assertEqual(pruned, [newer.name])
        self.assertFalse(newer.exists())
        self.assertTrue(older.exists())

    def test_prune_spares_older_clean_seed_when_newer_has_mismatched_head(self) -> None:
        older, _ = self._make_clean_candidate("older-clean-000000000001", self.old_mtime)
        newer, newer_co = self._make_clean_candidate("newer-head-000000000002", self.newer_old_mtime)
        (newer_co / "Package.swift").write_text("// changed\n", encoding="utf-8")
        _run_git(newer_co, "add", "Package.swift")
        _run_git(newer_co, "commit", "-m", "ahead")
        _set_tree_mtime(newer, self.newer_old_mtime)

        pruned = packages.prune_derived_data(
            self.agent_root, self.repo, max_age_days=3.0, now=self.now, lockfile=self.lockfile
        )
        self.assertEqual(pruned, [newer.name])
        self.assertFalse(newer.exists())
        self.assertTrue(older.exists())

    def test_prune_spares_older_clean_seed_when_newer_has_modified_tracked_file(self) -> None:
        older, _ = self._make_clean_candidate("older-clean-000000000001", self.old_mtime)
        newer, newer_co = self._make_clean_candidate("newer-mod-000000000002", self.newer_old_mtime)
        (newer_co / "Package.swift").write_text("// modified\n", encoding="utf-8")
        _set_tree_mtime(newer, self.newer_old_mtime)

        pruned = packages.prune_derived_data(
            self.agent_root, self.repo, max_age_days=3.0, now=self.now, lockfile=self.lockfile
        )
        self.assertEqual(pruned, [newer.name])
        self.assertFalse(newer.exists())
        self.assertTrue(older.exists())

    def test_prune_spares_older_clean_seed_when_newer_missing_remote_artifact(self) -> None:
        older, _ = self._make_clean_candidate("older-clean-000000000001", self.old_mtime)
        newer, _ = self._make_clean_candidate(
            "newer-noart-000000000002",
            self.newer_old_mtime,
            with_remote_artifact=True,
            create_remote_artifact_file=False,
        )

        pruned = packages.prune_derived_data(
            self.agent_root, self.repo, max_age_days=3.0, now=self.now, lockfile=self.lockfile
        )
        self.assertEqual(pruned, [newer.name])
        self.assertFalse(newer.exists())
        self.assertTrue(older.exists())

    def test_prune_spares_older_clean_seed_when_newer_has_broken_alternates(self) -> None:
        older, _ = self._make_clean_candidate("older-clean-000000000001", self.old_mtime)
        newer_sp = self.agent_root / "newer-alt-000000000002" / "SourcePackages"
        newer, _ = self._make_clean_candidate(
            "newer-alt-000000000002",
            self.newer_old_mtime,
            alternate_target=str(newer_sp / "missing-objects"),
        )

        pruned = packages.prune_derived_data(
            self.agent_root, self.repo, max_age_days=3.0, now=self.now, lockfile=self.lockfile
        )
        self.assertEqual(pruned, [newer.name])
        self.assertFalse(newer.exists())
        self.assertTrue(older.exists())

    def test_prune_spares_clean_candidate_when_kept_peer_seed_is_dirty(self) -> None:
        active_name = packages.checkout_dir_name(self.repo)
        kept, kept_co = self._make_clean_candidate(active_name, self.now - 60, worktree_path=self.repo)
        (kept_co / "untracked.txt").write_text("dirty\n", encoding="utf-8")
        _set_tree_mtime(kept, self.now - 60)

        candidate, _ = self._make_clean_candidate("idle-clean-000000000001", self.old_mtime)

        pruned = packages.prune_derived_data(
            self.agent_root, self.repo, max_age_days=3.0, now=self.now, lockfile=self.lockfile
        )
        self.assertEqual(pruned, [])
        self.assertTrue(candidate.exists())

    def test_prune_spares_clean_candidate_when_ide_seed_is_dirty(self) -> None:
        ide_dir = self.dd_root / "Easydict-aaaaaaaaaaaa"
        ide_co = _create_seed_dir(
            ide_dir,
            revision=self.pinned_rev,
            with_lock=False,
        )
        _run_git(ide_co, "fetch", str(self.root / "template-pkg"), self.pinned_rev)
        _run_git(ide_co, "checkout", "--detach", self.pinned_rev)
        (ide_co / "untracked.txt").write_text("dirty\n", encoding="utf-8")

        candidate, _ = self._make_clean_candidate("idle-clean-000000000001", self.old_mtime)

        pruned = packages.prune_derived_data(
            self.agent_root, self.repo, max_age_days=3.0, now=self.now, lockfile=self.lockfile
        )
        self.assertEqual(pruned, [])
        self.assertTrue(candidate.exists())

    def test_prune_recognizes_exclusively_locked_current_directory_as_valid_seed(self) -> None:
        current_name = packages.checkout_dir_name(self.repo)
        current_dir, _ = self._make_clean_candidate(current_name, self.now - 60, worktree_path=self.repo)
        candidate, _ = self._make_clean_candidate("idle-clean-000000000001", self.old_mtime)

        with packages.checkout_lock(current_dir):
            pruned = packages.prune_derived_data(
                self.agent_root,
                self.repo,
                current_directory=current_dir,
                max_age_days=3.0,
                now=self.now,
                lockfile=self.lockfile,
            )

        self.assertEqual(pruned, [candidate.name])
        self.assertFalse(candidate.exists())
        self.assertTrue(current_dir.exists())

    def test_prune_skips_exclusively_locked_peer_and_spares_unlocked_clean_candidate(self) -> None:
        active_name = packages.checkout_dir_name(self.repo)
        locked_peer, _ = self._make_clean_candidate(active_name, self.now - 60, worktree_path=self.repo)
        unlocked_candidate, _ = self._make_clean_candidate("idle-clean-000000000001", self.old_mtime)

        with packages.checkout_lock(locked_peer):
            pruned = packages.prune_derived_data(
                self.agent_root, self.repo, max_age_days=3.0, now=self.now, lockfile=self.lockfile
            )

        self.assertEqual(pruned, [])
        self.assertTrue(unlocked_candidate.exists())

    def test_prune_spares_newest_clean_candidate_and_prunes_older_clean_candidate(self) -> None:
        older, _ = self._make_clean_candidate("older-clean-000000000001", self.old_mtime)
        newer, _ = self._make_clean_candidate("newer-clean-000000000002", self.newer_old_mtime)

        pruned = packages.prune_derived_data(
            self.agent_root, self.repo, max_age_days=3.0, now=self.now, lockfile=self.lockfile
        )
        self.assertEqual(pruned, [older.name])
        self.assertFalse(older.exists())
        self.assertTrue(newer.exists())

    def test_clone_and_publish_accepts_clean_seed_and_rejects_dirty_seed(self) -> None:
        libc = ctypes.CDLL(None, use_errno=True)
        seed_dir, seed_co = self._make_clean_candidate(
            "seed-000000000001",
            self.now - 100,
            with_remote_artifact=True,
            create_remote_artifact_file=True,
        )
        # Add an internal alternates pointing inside the seed's own git objects dir.
        objects_dir = seed_co / ".git" / "objects"
        (objects_dir / "info" / "alternates").write_text(str(objects_dir) + "\n", encoding="utf-8")

        dest_dd = self.agent_root / "dest-000000000002"
        dest_dd.mkdir(parents=True)
        pins = packages.resolved_pins(self.lockfile)

        ok = packages._clone_and_publish(
            seed_dir / "SourcePackages", dest_dd, dest_dd / "SourcePackages", pins, libc
        )
        self.assertTrue(ok)
        self.assertTrue((dest_dd / "SourcePackages" / "workspace-state.json").is_file())

        # Now dirty the seed and confirm a fresh publish fails.
        (seed_co / "untracked.txt").write_text("dirty\n", encoding="utf-8")
        dest_dd2 = self.agent_root / "dest-000000000003"
        dest_dd2.mkdir(parents=True)
        ok2 = packages._clone_and_publish(
            seed_dir / "SourcePackages", dest_dd2, dest_dd2 / "SourcePackages", pins, libc
        )
        self.assertFalse(ok2)
        self.assertFalse((dest_dd2 / "SourcePackages").exists())


class AgentXcodebuildTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.derived_data = self.root / "DerivedData"
        self.cas_path = self.root / "CAS"
        self.orig_cwd = os.getcwd()
        self.addCleanup(os.chdir, self.orig_cwd)

    def test_validate_cas_limit_and_percent(self) -> None:
        self.assertEqual(agent_xcodebuild.validate_cas_limit("0"), "0")
        self.assertEqual(agent_xcodebuild.validate_cas_limit("16G"), "16G")
        self.assertEqual(agent_xcodebuild.validate_cas_limit("", allow_empty=True), "")
        with self.assertRaises(ValueError):
            agent_xcodebuild.validate_cas_limit("")
        with self.assertRaises(ValueError):
            agent_xcodebuild.validate_cas_limit("16g")
        with self.assertRaises(ValueError):
            agent_xcodebuild.validate_cas_limit(f"{1 << 63}")

        for valid in ("0", "1", "50", "100"):
            self.assertEqual(agent_xcodebuild.validate_cas_percent(valid), valid)
        for invalid in ("", "-1", "101", "05", "50%", "abc"):
            with self.assertRaises(ValueError):
                agent_xcodebuild.validate_cas_percent(invalid)

    def _run_main(self, argv: list[str], extra_env: dict[str, str] | None = None) -> tuple[int, list[str] | None, str]:
        captured_cmd: list[str] | None = None

        class FakePopen:
            def __init__(self, cmd, **kwargs):
                nonlocal captured_cmd
                captured_cmd = list(cmd)
                self.stdout = [b"note: 1 hits / 1 cacheable tasks (100%)\n"]

            def __enter__(self):
                return self

            def __exit__(self, exc_type, exc, tb):
                return False

            def wait(self) -> int:
                return 0

        env = {
            "PATH": os.environ.get("PATH", ""),
            "HOME": os.environ.get("HOME", ""),
            "EASYDICT_AGENT_DERIVED_DATA_PATH": str(self.derived_data),
            "EASYDICT_AGENT_CAS_PATH": str(self.cas_path),
            "EASYDICT_AGENT_DISABLE_PRUNE": "1",
        }
        if extra_env:
            env.update(extra_env)

        stderr = io.StringIO()
        stdout_buf = io.BytesIO()
        fake_stdout = mock.Mock()
        fake_stdout.buffer = stdout_buf

        with mock.patch.dict(os.environ, env, clear=True):
            with mock.patch.object(packages, "prewarm"), mock.patch.object(
                packages, "record_checkout_metadata"
            ), mock.patch.object(
                agent_xcodebuild, "_load_packages_module", return_value=packages
            ), mock.patch.object(
                agent_xcodebuild.subprocess, "Popen", side_effect=FakePopen
            ), contextlib.redirect_stderr(stderr), mock.patch.object(sys, "stdout", fake_stdout):
                code = agent_xcodebuild.main(argv)
        return code, captured_cmd, stderr.getvalue()

    def test_default_injects_16g_limit(self) -> None:
        code, cmd, _ = self._run_main(["build"])
        self.assertEqual(code, 0)
        assert cmd is not None
        self.assertIn("COMPILATION_CACHE_LIMIT_SIZE=16G", cmd)

    def test_explicit_empty_size_and_percent_passes_through(self) -> None:
        code, cmd, _ = self._run_main(
            ["build", "COMPILATION_CACHE_LIMIT_SIZE=", "COMPILATION_CACHE_LIMIT_PERCENT=50"]
        )
        self.assertEqual(code, 0)
        assert cmd is not None
        self.assertNotIn("COMPILATION_CACHE_LIMIT_SIZE=16G", cmd)
        self.assertIn("COMPILATION_CACHE_LIMIT_SIZE=", cmd)
        self.assertIn("COMPILATION_CACHE_LIMIT_PERCENT=50", cmd)

    def test_percent_alone_auto_clears_size_limit(self) -> None:
        code, cmd, _ = self._run_main(["build", "COMPILATION_CACHE_LIMIT_PERCENT=50"])
        self.assertEqual(code, 0)
        assert cmd is not None
        self.assertNotIn("COMPILATION_CACHE_LIMIT_SIZE=16G", cmd)
        self.assertIn("COMPILATION_CACHE_LIMIT_SIZE=", cmd)
        self.assertIn("COMPILATION_CACHE_LIMIT_PERCENT=50", cmd)

    def test_empty_size_alone_passes_through(self) -> None:
        code, cmd, _ = self._run_main(["build", "COMPILATION_CACHE_LIMIT_SIZE="])
        self.assertEqual(code, 0)
        assert cmd is not None
        self.assertNotIn("COMPILATION_CACHE_LIMIT_SIZE=16G", cmd)
        self.assertIn("COMPILATION_CACHE_LIMIT_SIZE=", cmd)

    def test_invalid_percent_rejected_before_popen(self) -> None:
        for arg in ("COMPILATION_CACHE_LIMIT_PERCENT=101", "COMPILATION_CACHE_LIMIT_PERCENT="):
            code, cmd, stderr = self._run_main(["build", arg])
            self.assertEqual(code, 2)
            self.assertIsNone(cmd)
            self.assertIn("Invalid COMPILATION_CACHE_LIMIT_PERCENT", stderr)

    def test_empty_env_limit_handling(self) -> None:
        code_ok, cmd_ok, _ = self._run_main(
            ["build", "COMPILATION_CACHE_LIMIT_PERCENT=50"],
            extra_env={"EASYDICT_AGENT_CAS_LIMIT_SIZE": ""},
        )
        self.assertEqual(code_ok, 0)
        assert cmd_ok is not None
        self.assertIn("COMPILATION_CACHE_LIMIT_SIZE=", cmd_ok)

        code_err, cmd_err, stderr = self._run_main(
            ["build"],
            extra_env={"EASYDICT_AGENT_CAS_LIMIT_SIZE": ""},
        )
        self.assertEqual(code_err, 2)
        self.assertIsNone(cmd_err)
        self.assertIn("Invalid COMPILATION_CACHE_LIMIT_SIZE", stderr)


if __name__ == "__main__":
    unittest.main()
