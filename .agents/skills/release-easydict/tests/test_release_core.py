"""Tests for core credentials, bash 3.2 release-auth.sh, re-entrant flock, active publication, and StateStore."""
from __future__ import annotations
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from helpers import SCRIPTS, run_cmd  # noqa: E402
from release_pkg.core import (  # noqa: E402
    ReleaseError, StateStore, check_active_publication, clear_active_publication,
    configure_release_auth_env, file_lock, set_active_publication, validate_private_file,
    validate_remote_url_matches_repository,
)

class ReleaseCoreTests(unittest.TestCase):
    def test_credential_permissions_symlinks_and_git_exclusion(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            sec = Path(td) / "sec"
            sec.mkdir(mode=0o700)
            key = sec / "AuthKey.p8"
            key.write_text("secret\n", encoding="utf-8")
            os.chmod(key, 0o600)
            validate_private_file(key)
            os.chmod(key, 0o644)
            with self.assertRaises(ReleaseError):
                validate_private_file(key)
            os.chmod(key, 0o600)
            os.chmod(sec, 0o755)
            with self.assertRaises(ReleaseError):
                validate_private_file(key)
            os.chmod(sec, 0o700)
            sym = sec / "link.p8"
            sym.symlink_to(key)
            with self.assertRaises(ReleaseError):
                validate_private_file(sym)
            git_dir = Path(td) / "repo"
            git_dir.mkdir(mode=0o700)
            run_cmd(["git", "init", str(git_dir)])
            in_git = git_dir / "bad.key"
            in_git.write_text("x", encoding="utf-8")
            os.chmod(in_git, 0o600)
            with self.assertRaises(ReleaseError):
                validate_private_file(in_git)
    def test_release_auth_source_in_macos_bash_mutates_caller_env(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            sec = Path(td) / "auth"
            sec.mkdir(mode=0o700)
            p8 = sec / "AuthKey.p8"
            p8.write_text("PRIVATE\n", encoding="utf-8")
            os.chmod(p8, 0o600)
            cfg = sec / "asc-config.json"
            cfg.write_text(json.dumps({"keys": [{"name": "Easydict Release", "key_id": "K1", "issuer_id": "I1", "private_key_path": str(p8)}]}), encoding="utf-8")
            os.chmod(cfg, 0o600)
            skey = sec / "sparkle.key"
            skey.write_text("sparkle-key", encoding="utf-8")
            os.chmod(skey, 0o600)
            env = {**os.environ, "EASYDICT_RELEASE_ASC_CONFIG": str(cfg), "SPARKLE_PRIVATE_KEY_FILE": str(skey), "ASC_KEY_ID": "stale"}
            cmd = f'source "{SCRIPTS}/release-auth.sh"; configure_sparkle_signing; printf "%s|%s|%s|%s" "$ASC_CONFIG_PATH" "$ASC_BYPASS_KEYCHAIN" "$ASC_KEY_ID" "$SPARKLE_PRIVATE_KEY_FILE"'
            out = subprocess.run(["/bin/bash", "-c", cmd], env=env, text=True, capture_output=True, check=True).stdout
            self.assertEqual(out, f"{cfg}|1||{skey.resolve()}")
            env_map = dict(env)
            configure_release_auth_env(env_map)
            self.assertNotIn("ASC_KEY_ID", env_map)
            self.assertEqual(env_map["ASC_STRICT_AUTH"], "1")
    def test_reentrant_lock_cross_process_exclusion_and_active_publication(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            lock_root = root / ".tmp/release/locks"
            with file_lock(lock_root, "7.8.9", {"version": "7.8.9", "action": "draft"}):
                with file_lock(lock_root, "7.8.9", {"version": "7.8.9", "action": "nested"}):
                    probe = subprocess.run(
                        [sys.executable, "-c", f"import sys; sys.path.insert(0, {str(SCRIPTS)!r}); from pathlib import Path; from release_pkg.core import file_lock\nwith file_lock(Path({str(lock_root)!r}), '7.8.9'): pass"],
                        capture_output=True, text=True, check=False,
                    )
                    self.assertNotEqual(probe.returncode, 0)
            set_active_publication(root, "7.8.9", "publishing", release_id=101)
            with self.assertRaises(ReleaseError):
                check_active_publication(root, "7.9.0")
            with self.assertRaises(ReleaseError):
                check_active_publication(root, "7.8.9", release_id=202)
            clear_active_publication(root, "7.8.9")
            check_active_publication(root, "7.9.0")
            # Symlinked lock file must be rejected BEFORE .resolve()
            real_target = root / "real.lock"
            real_target.write_text("", encoding="utf-8")
            sym_lock = lock_root / "8.8.8.lock"
            sym_lock.symlink_to(real_target)
            with self.assertRaises(ReleaseError):
                with file_lock(lock_root, "8.8.8"):
                    pass
            sym_lock.unlink()
    def test_remote_url_validation_and_state_store(self) -> None:
        validate_remote_url_matches_repository("git@github.com:tisfeng/Easydict.git", "tisfeng/Easydict", "ssh")
        validate_remote_url_matches_repository("https://github.com/tisfeng/Easydict", "tisfeng/Easydict", "https")
        with self.assertRaises(ReleaseError):
            validate_remote_url_matches_repository("https://github.com/other/Easydict", "tisfeng/Easydict", "wrong")
        with tempfile.TemporaryDirectory() as td:
            st = StateStore(Path(td) / "state.json")
            st.section("release")["build_number"] = "42"
            st.save()
            self.assertEqual(StateStore(Path(td) / "state.json").section("release")["build_number"], "42")
if __name__ == "__main__":
    unittest.main()
