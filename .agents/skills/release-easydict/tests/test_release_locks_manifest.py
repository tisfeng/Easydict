#!/usr/bin/env python3
"""Tests for flock concurrency, orphan-FD locks, active-publication guards, manifest resume, and release-auth.sh."""

from __future__ import annotations

import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import unittest

TESTS_DIR = Path(__file__).resolve().parent
SCRIPTS_DIR = TESTS_DIR.parent / "scripts"
for p in (str(TESTS_DIR), str(SCRIPTS_DIR)):
    if p not in sys.path:
        sys.path.insert(0, p)

from release_pkg import locks, manifest  # noqa: E402
from release_pkg.core import ReleaseContext  # noqa: E402


class ReleaseLocksAndManifestTests(unittest.TestCase):
    def _init_repo(self, path: Path) -> None:
        subprocess.run(["git", "init", "-b", "dev", str(path)], check=True, capture_output=True)

    def test_orphan_fd_retention_cross_process_flock_and_stale_token(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            repo, version = Path(d).resolve() / "repo", "9.1.0"
            self._init_repo(repo)
            stage_lock, _ = locks.lock_files(locks.resolve_lock_root(repo), f"{version}.stage")
            script = "\n".join([
                "import os, subprocess, sys", "from pathlib import Path",
                f"sys.path.insert(0, {str(SCRIPTS_DIR)!r})", "from release_pkg import locks",
                f"with locks.acquire_python_version_writer(Path({str(repo)!r}), {version!r}, 'stage') as ctx:",
                "    p = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(2.0)'], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, pass_fds=ctx['pass_fds'])",
                "    print(p.pid, flush=True)",
            ])
            orphan_pid = int(subprocess.run([sys.executable, "-c", script], capture_output=True, text=True, check=True).stdout.strip().splitlines()[-1])
            try:
                self.assertTrue(locks.is_exclusively_locked(stage_lock))
                with self.assertRaisesRegex(locks.ReleaseLockError, "already locked|active or orphaned"):
                    with locks.acquire_coordinator_locks(repo, version, "draft"):
                        pass
            finally:
                try:
                    os.kill(orphan_pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                time.sleep(0.05)
            with locks.acquire_python_version_writer(repo, version, "publish", global_publish=True) as ctx:
                self.assertEqual(len(ctx["pass_fds"]), 2)  # stage_fd + global_fd
                bad_env = {**ctx["child_env"], locks.ENV_TOKEN: "stale-token"}
                with self.assertRaisesRegex(locks.ReleaseLockError, "stale or owned by another run"):
                    locks.verify_coordinator_token(locks.resolve_lock_root(repo), version, "stale-token")
                with self.assertRaisesRegex(locks.ReleaseLockError, "token mismatch"):
                    locks.verify_inherited_stage(locks.resolve_lock_root(repo), version, int(ctx["child_env"][locks.ENV_STAGE_FD]), "", env_map=bad_env)

            # Verify timed_step automatically propagates child_env & pass_fds through ctx.run/capture & hold_pass_fd
            ctx_auto = ReleaseContext.from_env({"RELEASE_SOURCE_ROOT": str(repo), "VERSION": "9.3.0"})
            with ctx_auto.timed_step("auto_fd"):
                with locks.acquire_build_cache_lock(repo, "9.3.0", ctx_auto.env, yield_fd=True) as (_, cfd), ctx_auto.hold_pass_fd(cfd):
                    res = ctx_auto.run([sys.executable, "-c", "import os; os.fstat(int(os.environ['EASYDICT_STAGE_LOCK_FD'])); print('ok')"])
                    self.assertEqual(res.stdout.strip(), "ok")
                    log_p = ctx_auto.capture("fd-probe", [sys.executable, "-c", f"import os; os.fstat({cfd}); print('cap')"])
                    self.assertIn("cap", log_p.read_text(encoding="utf-8"))

    def test_global_publish_lock_and_active_publication_id_guard(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            repo = Path(d).resolve() / "repo"
            self._init_repo(repo)
            with locks.acquire_python_version_writer(repo, "8.2.0", "publish", global_publish=True) as held:
                locks.set_active_publication(repo, "8.2.0", "publishing", release_id=101, env_map=held["child_env"])
                locks.check_active_publication(repo, "8.2.0", release_id=101, env_map=held["child_env"])
                for rid in (999,):
                    with self.assertRaisesRegex(locks.ReleaseLockError, "already bound to Release ID 101"):
                        locks.set_active_publication(repo, "8.2.0", "publishing", release_id=rid, env_map=held["child_env"])
                    with self.assertRaisesRegex(locks.ReleaseLockError, "already bound to Release ID 101"):
                        locks.check_active_publication(repo, "8.2.0", release_id=rid, env_map=held["child_env"])
                with self.assertRaisesRegex(locks.ReleaseLockError, "another release publication is unresolved"):
                    locks.check_active_publication(repo, "8.3.0", env_map=held["child_env"])
                locks.clear_active_publication(repo, "8.2.0", env_map=held["child_env"])

    def test_launch_manifest_binding_recovery_and_verify_resume_drift(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            repo = Path(d).resolve() / "repo"
            self._init_repo(repo)
            rel_root = repo / ".tmp/release"
            asc_dir = rel_root / "asc"
            (asc_dir / "runs").mkdir(parents=True)
            (asc_dir / "launches").mkdir(parents=True)
            wf = asc_dir / "asc-workflow-9.2.0-test.json"
            wf.write_text('{"workflows":{}}\n', encoding="utf-8")
            att = manifest.ensure_attempt_id(rel_root / "9.2.0", mode="fresh")
            manifest.prepare_launch_spec(
                output=asc_dir / "launches/9.2.0-spec.json", source_root=repo, script_dir=SCRIPTS_DIR, version="9.2.0", workflow="draft",
                channel="beta", draft_mode="normal", build_number="", force_clean="0", attempt_id=att, workflow_file=wf,
                asc_version="1.2.3", repository="tisfeng/Easydict", remote="origin", dev_branch="dev", main_branch="main",
            )
            run_id = "draft-run1"
            (asc_dir / "runs" / f"{run_id}.json").write_text(json.dumps({
                "run_id": run_id, "workflow": "draft", "status": "failed", "workflow_file": str(wf),
                "params": {"VERSION": "9.2.0", "CHANNEL": "beta", "DRAFT_MODE": "normal"}, "steps": {"s1": {"name": "sync_local_dev", "status": "ok"}},
            }), encoding="utf-8")
            self.assertIsNotNone(manifest.recover_launch_manifest(repo, run_id))
            kw = dict(source_root=repo, script_dir=SCRIPTS_DIR, run_id=run_id, repository="tisfeng/Easydict", remote="origin", dev_branch="dev", main_branch="main", asc_version="1.2.3")
            info = manifest.verify_resume(**kw)
            self.assertEqual((info["version"], info["completed_ok"]), ("9.2.0", 1))
            wf.write_text('{"workflows":{"mutated":true}}\n', encoding="utf-8")
            with self.assertRaisesRegex(manifest.ManifestError, "workflow digest drifted"):
                manifest.verify_resume(**kw)

    def test_release_auth_source_in_macos_bash_mutates_caller_env(self) -> None:
        auth_sh = SCRIPTS_DIR / "release-auth.sh"
        with tempfile.TemporaryDirectory() as d:
            priv_dir = Path(d).resolve() / "private"
            priv_dir.mkdir(mode=0o700)
            priv_dir.chmod(0o700)
            key, cfg = priv_dir / "AuthKey.p8", priv_dir / "cfg.json"
            key.write_text("-----BEGIN PRIVATE KEY-----\nTEST\n-----END PRIVATE KEY-----\n", encoding="utf-8")
            key.chmod(0o600)
            cfg.write_text(json.dumps({"keys": [{"name": "Easydict Release", "key_id": "K123", "issuer_id": "I123", "private_key_path": str(key)}]}), encoding="utf-8")
            cfg.chmod(0o600)
            out = subprocess.run([
                "/bin/bash", "-c",
                'export ASC_KEY_ID=stale ASC_PRIVATE_KEY=bad ASC_CONFIG_PATH="/ambient/ignored.json" EASYDICT_RELEASE_ASC_CONFIG="$1"; '
                'source "$2" && printf "%s|%s|%s|%s" "${ASC_KEY_ID:-unset}" "$ASC_CONFIG_PATH" "$ASC_BYPASS_KEYCHAIN" "$ASC_PROFILE"',
                "bash", str(cfg), str(auth_sh),
            ], capture_output=True, text=True, check=True)
            self.assertEqual(out.stdout, f"unset|{cfg}|1|Easydict Release")
            bad = subprocess.run(["/bin/bash", "-c", 'export EASYDICT_RELEASE_ASC_CONFIG="/nonexistent/cfg.json"; source "$1"', "bash", str(auth_sh)], capture_output=True, text=True, check=False)
            self.assertNotEqual(bad.returncode, 0)
            self.assertIn("does not exist", bad.stderr)


if __name__ == "__main__":
    unittest.main()
