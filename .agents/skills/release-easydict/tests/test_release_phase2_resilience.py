#!/usr/bin/env python3
"""Phase 2 resilience, concurrency, failure-injection, and security tests (M05)."""

from __future__ import annotations

import base64
from contextlib import contextmanager
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import shutil
import signal
import subprocess
import tempfile
import time
import unittest
from unittest.mock import patch
import zipfile


ROOT = Path(__file__).resolve().parents[4]
SCRIPTS = ROOT / ".agents/skills/release-easydict/scripts"
COMMON = SCRIPTS / "release-common.sh"
ENTRY = SCRIPTS / "release-easydict.sh"
BRANCH_SYNC = SCRIPTS / "release-branch-sync.sh"
PUBLISH_GIT = SCRIPTS / "release-publish-git.sh"
CLEANUP = SCRIPTS / "release-cleanup.py"
COMPLETION = SCRIPTS / "release-completion.py"
LOCK_SCRIPT = SCRIPTS / "release_lock.py"
MANIFEST_SCRIPT = SCRIPTS / "release_manifest.py"
NOTES_SYNC = SCRIPTS / "release-notes-sync.py"
APPCAST_SCRIPT = SCRIPTS / "release-appcast.py"
NOTES_SCRIPT = SCRIPTS / "release_notes.py"
SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"


def load_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


release_lock = load_module("release_lock", LOCK_SCRIPT)
release_manifest = load_module("release_manifest", MANIFEST_SCRIPT)
release_notes_sync = load_module("release_notes_sync", NOTES_SYNC)
release_content = load_module("release_content", SCRIPTS / "release_content.py")
release_issues = load_module("release_issues", SCRIPTS / "release_issues.py")
release_completion = load_module("release_completion", COMPLETION)


def run(command: list[str], *, cwd: Path | None = None, env: dict[str, str] | None = None, check: bool = True) -> subprocess.CompletedProcess[str]:
    result = subprocess.run(
        command,
        cwd=cwd,
        env=env,
        check=False,
        text=True,
        capture_output=True,
    )
    if check and result.returncode != 0:
        raise AssertionError(
            f"command failed ({result.returncode}): {command}\nstdout:\n{result.stdout}\nstderr:\n{result.stderr}"
        )
    return result


def configure_repo(repository: Path) -> None:
    run(["git", "config", "user.name", "Release Test"], cwd=repository)
    run(["git", "config", "user.email", "release@example.com"], cwd=repository)
    run(["git", "config", "commit.gpgsign", "false"], cwd=repository)


def find_openssl() -> str:
    for candidate in (
        os.environ.get("OPENSSL_BIN", "").strip(),
        "/opt/homebrew/opt/openssl@3/bin/openssl",
        "/opt/homebrew/bin/openssl",
        shutil.which("openssl") or "",
    ):
        if candidate and Path(candidate).is_file():
            return candidate
    raise RuntimeError("openssl is required for signed appcast fixtures")


OPENSSL_BIN = find_openssl()


def generate_keypair(directory: Path) -> tuple[Path, str]:
    priv = directory / "ed25519-priv.pem"
    pub = directory / "ed25519-pub.der"
    run([OPENSSL_BIN, "genpkey", "-algorithm", "ED25519", "-out", str(priv)])
    run([OPENSSL_BIN, "pkey", "-in", str(priv), "-pubout", "-outform", "DER", "-out", str(pub)])
    return priv, base64.b64encode(pub.read_bytes()[-32:]).decode("ascii")


def build_signed_archive(archive_path: Path, priv_key: Path, pub_b64: str, version: str, build: str) -> str:
    plist_bytes = plistlib.dumps(
        {
            "CFBundleShortVersionString": version,
            "CFBundleVersion": build,
            "LSMinimumSystemVersion": "13.0",
            "SUPublicEDKey": pub_b64,
        }
    )
    archive_path.parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(archive_path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        zf.writestr("Easydict.app/Contents/Info.plist", plist_bytes)
        zf.writestr("Easydict.app/Contents/MacOS/Easydict", b"binary")
    sig_path = archive_path.with_suffix(".sig")
    run([OPENSSL_BIN, "pkeyutl", "-sign", "-rawin", "-inkey", str(priv_key), "-in", str(archive_path), "-out", str(sig_path)])
    return base64.b64encode(sig_path.read_bytes()).decode("ascii")


def install_git_remote_shim(temporary: Path, env: dict[str, str]) -> None:
    bin_dir = temporary / "git-shim"
    bin_dir.mkdir(exist_ok=True)
    real_git = shutil.which("git")
    shim = bin_dir / "git"
    shim.write_text(
        f"""#!/usr/bin/env python3
import os
import sys

real_git = {real_git!r}
args = sys.argv[1:]
for idx in range(len(args) - 1):
    if args[idx] == "remote" and args[idx + 1] == "get-url":
        print("https://github.com/tisfeng/Easydict.git")
        raise SystemExit(0)
os.execv(real_git, [real_git, *args])
""",
        encoding="utf-8",
    )
    shim.chmod(0o755)
    env["PATH"] = f"{bin_dir}:{env['PATH']}"


def appcast_item_xml(version: str, build: str, channel: str, length: str, signature: str) -> str:
    channel_tag = f"<sparkle:channel>{channel}</sparkle:channel>" if channel else ""
    return (
        f"    <item>\n"
        f"      <title>{version}</title>\n"
        f"      {channel_tag}\n"
        f"      <pubDate>Mon, 24 Aug 2026 00:00:00 +0800</pubDate>\n"
        f"      <sparkle:version>{build}</sparkle:version>\n"
        f"      <sparkle:shortVersionString>{version}</sparkle:shortVersionString>\n"
        f"      <sparkle:minimumSystemVersion>13.0</sparkle:minimumSystemVersion>\n"
        f'      <enclosure url="https://github.com/tisfeng/Easydict/releases/download/{version}/Easydict.zip" '
        f'length="{length}" type="application/octet-stream" sparkle:edSignature="{signature}" />\n'
        f"    </item>"
    )


def setup_git_publish_fixture(temporary: Path, version: str = "7.9.0", build: str = "50") -> dict[str, object]:
    repository = temporary / "repository"
    remote = temporary / "origin.git"
    priv_key, pub_b64 = generate_keypair(temporary)

    run(["git", "init", "--bare", str(remote)])
    run(["git", "init", "-b", "dev", str(repository)])
    configure_repo(repository)
    (repository / ".gitignore").write_text(".tmp/\n", encoding="utf-8")
    (repository / "base.txt").write_text("base\n", encoding="utf-8")
    info_plist = repository / "Easydict/App/Info.plist"
    info_plist.parent.mkdir(parents=True)
    info_plist.write_bytes(
        plistlib.dumps(
            {
                "CFBundleShortVersionString": "7.8.9",
                "CFBundleVersion": "49",
                "LSMinimumSystemVersion": "13.0",
                "SUPublicEDKey": pub_b64,
            }
        )
    )
    base_appcast = (
        f'<?xml version="1.0" encoding="UTF-8"?>\n'
        f'<rss xmlns:sparkle="{SPARKLE_NS}" version="2.0">\n'
        f"  <channel>\n    <title>Easydict</title>\n"
        f"{appcast_item_xml('7.8.9', '49', '', '10', 'prev')}\n"
        f"  </channel>\n</rss>\n"
    )
    (repository / "appcast.xml").write_text(base_appcast, encoding="utf-8")
    notes = repository / f"changelog/{version}.md"
    notes.parent.mkdir()
    notes_text = "## What's Changed\n\n* Phase 2 test change\n"
    notes.write_text(notes_text, encoding="utf-8")
    run(["git", "add", "."], cwd=repository)
    run(["git", "commit", "-m", "base"], cwd=repository)
    base_commit = run(["git", "rev-parse", "HEAD"], cwd=repository).stdout.strip()
    run(["git", "branch", "main"], cwd=repository)
    run(["git", "remote", "add", "origin", str(remote)], cwd=repository)
    run(["git", "push", "origin", "dev", "main"], cwd=repository)

    release_dir = repository / f".tmp/release/{version}"
    release_worktree = release_dir / "worktree"
    release_worktree.parent.mkdir(parents=True)
    run(["git", "worktree", "add", "-b", f"release/sync-{version}", str(release_worktree), base_commit], cwd=repository)
    (release_worktree / "release.txt").write_text("bump\n", encoding="utf-8")
    run(["git", "add", "release.txt"], cwd=release_worktree)
    run(["git", "commit", "-m", f"build(release): bump {version}"], cwd=release_worktree)
    version_commit = run(["git", "rev-parse", "HEAD"], cwd=release_worktree).stdout.strip()

    archive_path = release_dir / "artifacts/Easydict.zip"
    sig_b64 = build_signed_archive(archive_path, priv_key, pub_b64, version, build)
    appcast_file = release_worktree / "appcast.xml"
    appcast_file.write_text(
        f'<?xml version="1.0" encoding="UTF-8"?>\n'
        f'<rss xmlns:sparkle="{SPARKLE_NS}" version="2.0">\n'
        f"  <channel>\n    <title>Easydict</title>\n"
        f"{appcast_item_xml(version, build, 'beta', str(archive_path.stat().st_size), sig_b64)}\n"
        f"{appcast_item_xml('7.8.9', '49', '', '10', 'prev')}\n"
        f"  </channel>\n</rss>\n",
        encoding="utf-8",
    )
    run(
        [
            str(APPCAST_SCRIPT),
            "set-link",
            "--appcast",
            str(appcast_file),
            "--version",
            version,
            "--build",
            build,
            "--url",
            f"https://github.com/tisfeng/Easydict/releases/tag/{version}",
            "--notes-file",
            str(release_worktree / f"changelog/{version}.md"),
        ]
    )
    run(["git", "add", "appcast.xml"], cwd=release_worktree)
    run(["git", "commit", "-m", f"build(release): add {version} appcast entry"], cwd=release_worktree)
    appcast_commit = run(["git", "rev-parse", "HEAD"], cwd=release_worktree).stdout.strip()

    state = release_dir / "state"
    state.mkdir()
    (state / "release.env").write_text(
        "\n".join(
            [
                f"RELEASE_SAVED_VERSION={version}",
                f"RELEASE_SAVED_BUILD={build}",
                "RELEASE_SAVED_CHANNEL=beta",
                f"RELEASE_VERSION_COMMIT={version_commit}",
            ]
        )
        + "\n",
        encoding="utf-8",
    )
    run(
        [
            "python3",
            str(NOTES_SCRIPT),
            "snapshot",
            "--file",
            str(release_worktree / f"changelog/{version}.md"),
            "--version",
            version,
            "--state",
            str(state / "release-notes.json"),
        ]
    )
    env = os.environ.copy()
    env.update(
        {
            "RELEASE_SOURCE_ROOT": str(repository),
            "VERSION": version,
            "CHANNEL": "beta",
            "DRAFT_MODE": "normal",
        }
    )
    install_git_remote_shim(temporary, env)
    return {
        "repository": repository,
        "remote": remote,
        "release_dir": release_dir,
        "release_worktree": release_worktree,
        "base_commit": base_commit,
        "version_commit": version_commit,
        "appcast_commit": appcast_commit,
        "env": env,
    }


class ReleaseLockAndSignalTests(unittest.TestCase):
    def test_orphan_fd_lock_retention_and_stale_token_fail_closed(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            (repo / ".git").mkdir()
            lock_root = release_lock.resolve_lock_root(repo)
            lock_root.mkdir(parents=True)
            stage_lock, _ = release_lock.lock_files(lock_root, "2.30.0.stage")
            version_lock, _ = release_lock.lock_files(lock_root, "2.30.0")

            # Spawn a wrapper that opens stage.lock on fd 7, acquires standalone stage+version lock,
            # spawns a detached `cat` inheriting fd 7 & 9 and reading from pipe, then wrapper exits.
            read_fd, write_fd = os.pipe()
            orphan_pid_file = repo / "orphan.pid"
            wrapper = (
                "import os, subprocess, sys\n"
                "sys.path.insert(0, sys.argv[1])\n"
                "import release_lock\n"
                "from pathlib import Path\n"
                "repo = Path(sys.argv[2])\n"
                "lr = release_lock.resolve_lock_root(repo)\n"
                "s_path, _ = release_lock.lock_files(lr, '2.30.0.stage')\n"
                "v_path, _ = release_lock.lock_files(lr, '2.30.0')\n"
                "sfd = release_lock.open_lock_file(s_path)\n"
                "vfd = release_lock.open_lock_file(v_path)\n"
                "release_lock.acquire_stage_on_open_fds(lr, '2.30.0', 'stage', sfd, vfd)\n"
                "child = subprocess.Popen(['cat'], stdin=int(sys.argv[3]), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, pass_fds=(sfd, vfd), close_fds=True, start_new_session=True)\n"
                "Path(sys.argv[4]).write_text(str(child.pid))\n"
            )
            try:
                res = subprocess.run(
                    ["python3", "-c", wrapper, str(SCRIPTS), str(repo), str(read_fd), str(orphan_pid_file)],
                    pass_fds=(read_fd,),
                    capture_output=True,
                    text=True,
                    check=True,
                )
                self.assertEqual(res.returncode, 0)
                os.close(read_fd)
                read_fd = -1
                orphan_pid = int(orphan_pid_file.read_text().strip())

                # Parent wrapper exited, yet orphan holds flock -> coordinator acquire MUST fail.
                self.assertTrue(release_lock.is_exclusively_locked(version_lock))
                self.assertTrue(release_lock.is_exclusively_locked(stage_lock))
                blocked = run(
                    ["/bin/bash", "-c", 'exec 8>>"$1"; python3 "$2" coordinator-acquire --source-root "$3" --version 2.30.0 --action test --version-fd 8',
                     "bash", str(version_lock), str(LOCK_SCRIPT), str(repo)],
                    check=False,
                )
                self.assertNotEqual(blocked.returncode, 0)

                # Close orphan stdin so orphan exits cleanly -> locks release immediately.
                os.close(write_fd)
                write_fd = -1
                for _ in range(50):
                    try:
                        os.kill(orphan_pid, 0)
                        time.sleep(0.05)
                    except ProcessLookupError:
                        break
                self.assertFalse(release_lock.is_exclusively_locked(version_lock))
                self.assertFalse(release_lock.is_exclusively_locked(stage_lock))

                # Stale/wrong token must fail closed on verify-inherited-stage.
                stale_env = os.environ.copy()
                stale_env.update(
                    {
                        release_lock.ENV_TOKEN: "bad-token",
                        release_lock.ENV_VERSION: "2.30.0",
                    }
                )
                stale = run(
                    ["/bin/bash", "-c", 'exec 7>>"$1"; python3 "$2" verify-inherited-stage --source-root "$3" --version 2.30.0 --stage-fd 7',
                     "bash", str(stage_lock), str(LOCK_SCRIPT), str(repo)],
                    env=stale_env,
                    check=False,
                )
                self.assertNotEqual(stale.returncode, 0)
            finally:
                if read_fd >= 0:
                    os.close(read_fd)
                if write_fd >= 0:
                    os.close(write_fd)

    def test_global_publish_lock_active_publication_and_python_writer_contention(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            (repo / ".git").mkdir()
            lock_root = release_lock.resolve_lock_root(repo)
            with release_lock.acquire_python_version_writer(repo, "2.31.0", "publish", global_publish=True) as ctx:
                env = os.environ.copy()
                env.update(ctx["child_env"])
                env.pop(release_lock.ENV_STAGE_FD, None)

                # Concurrent coordinator for another version asking for --global-publish must fail.
                blocked_global = run(
                    ["/bin/bash", "-c", 'exec 8>>"$1/2.32.0.lock"; exec 6>>"$1/publish-global.lock"; python3 "$2" coordinator-acquire --source-root "$3" --version 2.32.0 --action publish --version-fd 8 --global-publish --global-fd 6',
                     "bash", str(lock_root), str(LOCK_SCRIPT), str(repo)],
                    check=False,
                )
                self.assertNotEqual(blocked_global.returncode, 0)
                self.assertIn("global publication lock is held", blocked_global.stderr)

                # Same-version coordinator must fail while Python holds version + stage locks.
                blocked_same = run(
                    ["/bin/bash", "-c", 'exec 8>>"$1/2.31.0.lock"; python3 "$2" coordinator-acquire --source-root "$3" --version 2.31.0 --action cleanup --version-fd 8',
                     "bash", str(lock_root), str(LOCK_SCRIPT), str(repo)],
                    check=False,
                )
                self.assertNotEqual(blocked_same.returncode, 0)

                payload = json.dumps({"version": "2.31.0", "status": "in_progress", "release_id": 999})
                run(["python3", str(LOCK_SCRIPT), "active-publication", "set", "--source-root", str(repo), "--version", "2.31.0", "--payload-json", payload], env=env)
                other_check = run(["python3", str(LOCK_SCRIPT), "active-publication", "check", "--source-root", str(repo), "--version", "2.32.0"], check=False)
                self.assertNotEqual(other_check.returncode, 0)
                self.assertIn("2.31.0", other_check.stderr)
                run(["python3", str(LOCK_SCRIPT), "active-publication", "clear", "--source-root", str(repo), "--version", "2.31.0"], env=env)

            # Once released, 2.32.0 passes active-publication check.
            run(["python3", str(LOCK_SCRIPT), "active-publication", "check", "--source-root", str(repo), "--version", "2.32.0"])

    def test_common_exit_dispatcher_runs_hook_and_persists_timing_on_failure(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            run(["git", "init", "-b", "dev", str(repo)])
            marker = repo / "hook-ran.flag"
            env = os.environ.copy()
            env.update({"VERSION": "2.33.0", "RELEASE_SOURCE_ROOT": str(repo)})
            script = (
                'set -euo pipefail; source "$1"; HOOK_MARKER="$2"; '
                'ensure_release_layout; release_set_step "fail_step"; '
                'cleanup_hook() { touch "$HOOK_MARKER"; }; '
                'release_register_exit_hook cleanup_hook; '
                'exit 42'
            )
            result = run(["/bin/bash", "-c", script, "bash", str(COMMON), str(marker)], cwd=repo, env=env, check=False)
            self.assertEqual(result.returncode, 42, f"stderr={result.stderr}")
            self.assertTrue(marker.exists())
            timings = json.loads((repo / ".tmp/release/2.33.0/state/timings.json").read_text(encoding="utf-8"))
            self.assertGreaterEqual(len(timings.get("events") or []), 1)
            self.assertEqual(timings["events"][-1]["step"], "fail_step")


class ReleaseManifestAndLifecycleTests(unittest.TestCase):
    def test_extract_run_id_and_verify_resume_drift_checks(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            (repo / ".git").mkdir()
            state_dir = repo / ".tmp/release/2.34.0/state"
            runtime_dir = repo / ".tmp/release/asc"
            runs_dir = runtime_dir / "runs"
            runtime_dir.mkdir(parents=True)
            runs_dir.mkdir(parents=True)

            progress = repo / "progress.jsonl"
            progress.write_text('{"event":"workflow.started","runId":"publish-20261206-9001"}\n', encoding="utf-8")
            extracted = run(["python3", str(MANIFEST_SCRIPT), "extract-run-id", "--progress", str(progress)]).stdout.strip()
            self.assertEqual(extracted, "publish-20261206-9001")

            attempt = run(["python3", str(MANIFEST_SCRIPT), "ensure-attempt", "--state-dir", str(state_dir), "--mode", "fresh"]).stdout.strip()
            wf_file = runtime_dir / "asc-workflow-2.34.0-test.json"
            wf_file.write_text('{"name":"publish"}\n', encoding="utf-8")
            (runs_dir / "publish-20261206-9001.json").write_text(
                json.dumps(
                    {
                        "run_id": "publish-20261206-9001",
                        "workflow": "publish",
                        "status": "failed",
                        "workflow_file": str(wf_file),
                        "params": {"VERSION": "2.34.0", "CHANNEL": "beta", "DRAFT_MODE": "normal"},
                        "steps": {"step1": {"name": "step1", "status": "ok"}},
                    }
                ),
                encoding="utf-8",
            )
            run(
                [
                    "python3", str(MANIFEST_SCRIPT), "save-manifest",
                    "--source-root", str(repo), "--script-dir", str(SCRIPTS),
                    "--run-id", "publish-20261206-9001", "--version", "2.34.0",
                    "--workflow", "publish", "--channel", "beta", "--draft-mode", "normal",
                    "--attempt-id", attempt, "--workflow-file", str(wf_file),
                    "--asc-version", "7.13.0", "--repository", "tisfeng/Easydict",
                    "--remote", "origin", "--dev-branch", "dev", "--main-branch", "main",
                ]
            )
            run(
                [
                    "python3", str(MANIFEST_SCRIPT), "verify-resume",
                    "--source-root", str(repo), "--script-dir", str(SCRIPTS),
                    "--run-id", "publish-20261206-9001", "--asc-version", "7.13.0",
                    "--repository", "tisfeng/Easydict", "--remote", "origin",
                    "--dev-branch", "dev", "--main-branch", "main",
                ]
            )

            # Workflow tamper must block resume.
            wf_file.write_text('{"name":"tampered"}\n', encoding="utf-8")
            drifted_wf = run(
                [
                    "python3", str(MANIFEST_SCRIPT), "verify-resume",
                    "--source-root", str(repo), "--script-dir", str(SCRIPTS),
                    "--run-id", "publish-20261206-9001", "--asc-version", "7.13.0",
                    "--repository", "tisfeng/Easydict", "--remote", "origin",
                    "--dev-branch", "dev", "--main-branch", "main",
                ],
                check=False,
            )
            self.assertNotEqual(drifted_wf.returncode, 0)
            self.assertIn("workflow digest drifted", drifted_wf.stderr)

            # Restore workflow; test new attempt generation mismatch.
            wf_file.write_text('{"name":"publish"}\n', encoding="utf-8")
            run(["python3", str(MANIFEST_SCRIPT), "ensure-attempt", "--state-dir", str(state_dir), "--mode", "fresh"])
            drifted_attempt = run(
                [
                    "python3", str(MANIFEST_SCRIPT), "verify-resume",
                    "--source-root", str(repo), "--script-dir", str(SCRIPTS),
                    "--run-id", "publish-20261206-9001", "--asc-version", "7.13.0",
                    "--repository", "tisfeng/Easydict", "--remote", "origin",
                    "--dev-branch", "dev", "--main-branch", "main",
                ],
                check=False,
            )
            self.assertNotEqual(drifted_attempt.returncode, 0)
            self.assertIn("artifact attempt changed", drifted_attempt.stderr)

    def test_entrypoint_rejects_publish_with_build_number(self) -> None:
        rejected = run([str(ENTRY), "publish", "2.35.0", "--build-number", "99"], check=False)
        self.assertNotEqual(rejected.returncode, 0)
        self.assertIn("--build-number is supported only with prepare, draft, or release", rejected.stderr)

    def test_cleanup_and_completion_generation_audit_and_replay(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            run(["git", "init", "-b", "dev", str(repo)])
            configure_repo(repo)
            (repo / ".gitignore").write_text(".tmp/\n", encoding="utf-8")
            (repo / "README.md").write_text("hi\n", encoding="utf-8")
            run(["git", "add", "."], cwd=repo)
            run(["git", "commit", "-m", "init"], cwd=repo)

            version = "2.36.0"
            release_root = repo / ".tmp/release"
            vdir = release_root / version
            state_dir = vdir / "state"
            followup_dir = state_dir / "issue-followup"
            runs_dir = release_root / "asc/runs"
            manifests_dir = release_root / "asc/manifests"
            followup_dir.mkdir(parents=True)
            runs_dir.mkdir(parents=True)
            manifests_dir.mkdir(parents=True)

            wt = vdir / "worktree"
            run(["git", "worktree", "add", "-b", f"release/sync-{version}", str(wt), "HEAD"], cwd=repo)
            wf = release_root / "asc/asc-workflow-2.36.0-1.json"
            wf.write_text('{"name":"publish"}\n', encoding="utf-8")
            (vdir / "attempt.env").write_text("RELEASE_ATTEMPT_ID=att-1\n", encoding="utf-8")
            (state_dir / "timings.json").write_text('{"steps":[{"step":"verify","elapsed_s":1}]}\n', encoding="utf-8")
            (state_dir / "published-release.json").write_text(
                json.dumps({"version": version, "release_id": 777, "channel": "beta", "body_sha256": "abc"}),
                encoding="utf-8",
            )
            candidates_payload = {"schema_version": 3, "repository": "tisfeng/Easydict", "version": version, "generated_at": "2026-12-06T00:00:00Z", "prs": [], "candidates": []}
            candidates_payload["source_sha256"] = release_issues.stable_hash(candidates_payload)
            decisions_payload = {"schema_version": 3, "source_sha256": candidates_payload["source_sha256"], "decisions": []}
            plan_payload = {
                "schema_version": 3,
                "repository": "tisfeng/Easydict",
                "version": version,
                "channel": "beta",
                "initial_channel": "beta",
                "source_sha256": candidates_payload["source_sha256"],
                "decision_sha256": release_issues.stable_hash(decisions_payload),
                "release": {"database_id": 777, "url": f"https://github.com/tisfeng/Easydict/releases/tag/{version}", "name": version, "channel": "beta"},
                "items": [],
                "audit": [],
                "unresolved_related": [],
                "pr_notifications": [],
                "executed": True,
            }
            plan_payload["plan_sha256"] = release_issues.stable_hash(plan_payload)
            (followup_dir / "candidates.json").write_text(json.dumps(candidates_payload), encoding="utf-8")
            (followup_dir / "decisions.json").write_text(json.dumps(decisions_payload), encoding="utf-8")
            (followup_dir / "plan.json").write_text(json.dumps(plan_payload), encoding="utf-8")
            (followup_dir / "actions.json").write_text(json.dumps({"issues": {}, "prs": {}}), encoding="utf-8")

            good_run_id = "publish-20261206-100"
            (runs_dir / f"{good_run_id}.json").write_text(
                json.dumps(
                    {
                        "run_id": good_run_id,
                        "workflow": "publish",
                        "status": "ok",
                        "created_at": "2026-12-06T01:00:00Z",
                        "workflow_file": str(wf),
                        "params": {"VERSION": version, "CHANNEL": "beta"},
                        "steps": {
                            "s1": {"name": "verify_remote_release", "status": "ok"},
                            "s2": {"name": "cleanup_release_worktree", "status": "ok"},
                        },
                    }
                ),
                encoding="utf-8",
            )
            # Later failed or terminal runs: "terminal" runs do NOT block good_run_id --run-id cleanup.
            (runs_dir / "publish-20261206-101.json").write_text(
                json.dumps(
                    {
                        "run_id": "publish-20261206-101",
                        "workflow": "publish",
                        "status": "terminal",
                        "created_at": "2026-12-06T02:00:00Z",
                        "params": {"VERSION": version, "CHANNEL": "beta"},
                        "steps": {},
                    }
                ),
                encoding="utf-8",
            )
            wf_sha = release_manifest.file_sha256(wf)
            valid_manifest = {
                "run_id": good_run_id,
                "version": version,
                "workflow": "publish",
                "channel": "beta",
                "draft_mode": "normal",
                "build_number": "",
                "force_clean": "0",
                "attempt_id": "att-mismatch",
                "workflow_file": str(wf),
                "workflow_sha256": wf_sha,
                "tooling_sha256": "unused",
                "asc_version": "1.0.0",
                "source_root": str(repo.resolve()),
                "repository": "tisfeng/Easydict",
                "remote": "origin",
                "dev_branch": "dev",
                "main_branch": "main",
            }
            (manifests_dir / f"{good_run_id}.json").write_text(json.dumps(valid_manifest), encoding="utf-8")
            env = os.environ.copy()
            env["RELEASE_SOURCE_ROOT"] = str(repo)

            # Attempt mismatch blocks cleanup.
            mismatch = run(["python3", str(CLEANUP), version, "--run-id", good_run_id], env=env, check=False)
            self.assertNotEqual(mismatch.returncode, 0)
            self.assertIn("artifact attempt changed", mismatch.stderr)

            # P2#1 / Round 3 P2#2: workflow, draft_mode, and repository mismatch block standalone cleanup & completion.
            (manifests_dir / f"{good_run_id}.json").write_text(
                json.dumps(dict(valid_manifest, attempt_id="att-1", workflow="release")),
                encoding="utf-8",
            )
            wf_mismatch = run(["python3", str(CLEANUP), version, "--run-id", good_run_id], env=env, check=False)
            self.assertNotEqual(wf_mismatch.returncode, 0)
            self.assertIn("manifest workflow", wf_mismatch.stderr)

            (manifests_dir / f"{good_run_id}.json").write_text(
                json.dumps(dict(valid_manifest, attempt_id="att-1", draft_mode="replace")),
                encoding="utf-8",
            )
            dm_mismatch = run(["python3", str(CLEANUP), version, "--run-id", good_run_id], env=env, check=False)
            self.assertNotEqual(dm_mismatch.returncode, 0)
            self.assertIn("manifest draft_mode", dm_mismatch.stderr)

            (manifests_dir / f"{good_run_id}.json").write_text(
                json.dumps(dict(valid_manifest, attempt_id="att-1", repository="evil/other")),
                encoding="utf-8",
            )
            cl_repo_mismatch = run(["python3", str(CLEANUP), version, "--run-id", good_run_id], env=env, check=False)
            self.assertNotEqual(cl_repo_mismatch.returncode, 0)
            self.assertIn("manifest repository", cl_repo_mismatch.stderr)

            with self.assertRaisesRegex(release_completion.ReleaseIssueError, "manifest repository"):
                with patch.dict(os.environ, {"RELEASE_SOURCE_ROOT": str(repo)}):
                    release_completion.complete(good_run_id, "tisfeng/Easydict")

            # Fix full manifest -> preview passes despite later failed run!
            (manifests_dir / f"{good_run_id}.json").write_text(
                json.dumps(dict(valid_manifest, attempt_id="att-1")),
                encoding="utf-8",
            )
            preview = run(["python3", str(CLEANUP), version, "--run-id", good_run_id], env=env)
            self.assertIn(good_run_id, preview.stdout)

            # Inject failure on cleanup execution during first completion call -> receipt saved BEFORE cleanup!
            with patch.dict(os.environ, {"RELEASE_SOURCE_ROOT": str(repo)}), patch.object(
                release_completion, "run_locked", side_effect=RuntimeError("injected cleanup crash")
            ):
                with self.assertRaises(RuntimeError):
                    release_completion.complete(good_run_id, "tisfeng/Easydict")
            receipt_path = release_root / "asc/completion" / f"{good_run_id}.json"
            receipt = json.loads(receipt_path.read_text(encoding="utf-8"))
            self.assertFalse(receipt["cleanup_completed"])
            self.assertEqual(receipt["audit"]["published_release"]["release_id"], 777)

            # Replay completion normally -> executes cleanup, removes vdir + run + manifest + wf, keeps receipt!
            run(["python3", str(COMPLETION), good_run_id, "--repo", "tisfeng/Easydict"], env=env)
            finished = json.loads(receipt_path.read_text(encoding="utf-8"))
            self.assertTrue(finished["cleanup_completed"])
            self.assertTrue(finished["cleanup"]["verified"])
            self.assertFalse(vdir.exists())
            self.assertFalse((runs_dir / f"{good_run_id}.json").exists())
            self.assertFalse(wf.exists())

            # Replaying after full cleanup remains idempotent!
            replay = run(["python3", str(COMPLETION), good_run_id, "--repo", "tisfeng/Easydict"], env=env)
            self.assertIn("发布完成", replay.stdout)


class ReleaseNotesSyncAndGitReconcileTests(unittest.TestCase):
    def test_notes_sync_journal_recovery_and_pre_patch_drift_abort(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory) / "repo"
            run(["git", "init", "-b", "dev", str(repo)])
            configure_repo(repo)
            notes_path = repo / "changelog/2.40.0.md"
            notes_path.parent.mkdir(parents=True)
            new_notes = "## What's Changed\n\n* synced release item\n"
            notes_path.write_text(new_notes, encoding="utf-8")
            run(["git", "add", "."], cwd=repo)
            run(["git", "commit", "-m", "notes"], cwd=repo)
            run(["git", "branch", "main"], cwd=repo)
            state_path = repo / ".tmp/release/2.40.0/state/notes-sync.json"
            state_path.parent.mkdir(parents=True)

            # Pre-PATCH body drift aborts before any PATCH call.
            patch_calls: list[str] = []
            release_snapshot = {
                "id": 55,
                "tag_name": "2.40.0",
                "draft": False,
                "prerelease": True,
                "html_url": "https://github.com/tisfeng/Easydict/releases/tag/2.40.0",
                "body": "old body",
            }
            stale_snapshot = dict(release_snapshot, body="concurrently edited on web UI")
            with patch.object(release_notes_sync, "fetch_release_by_id", return_value=stale_snapshot), patch.object(
                release_notes_sync, "run_command", side_effect=lambda *a, **kw: patch_calls.append("PATCH")
            ):
                with self.assertRaisesRegex(release_notes_sync.NotesSyncError, "drifted before PATCH"):
                    release_notes_sync.update_release_body(
                        "tisfeng/Easydict",
                        release_snapshot,
                        release_notes_sync.sha256_text(release_notes_sync.normalize_body("old body")),
                        new_notes,
                    )
            self.assertEqual(patch_calls, [])

            # Partial journal (Git remote + local already synced, github_release failed earlier):
            # Preview preserves unfinished journal!
            state_path.write_text(
                json.dumps(
                    {
                        "schema_version": 3,
                        "version": "2.40.0",
                        "repo": "tisfeng/Easydict",
                        "status": "failed",
                        "failed_stage": "github_release",
                        "after_body_sha256": release_notes_sync.sha256_text(release_notes_sync.normalize_body(new_notes)),
                        "stages": {
                            "git_prepare": "completed",
                            "remote_git": "completed",
                            "local_git": "pending_manual_ff",
                            "github_release": "failed",
                            "verification": "pending",
                        },
                    }
                ),
                encoding="utf-8",
            )
            args = release_notes_sync.argparse.Namespace(
                version="2.40.0",
                repo="tisfeng/Easydict",
                notes_file=notes_path,
                state=state_path,
                execute=False,
            )
            # Preview without remote network by patching remote inspection helpers:
            fake_appcast_bytes = b"<rss><channel><item><title>2.40.0</title><description>old</description></item></channel></rss>"
            fake_snap = {
                "branch": "main",
                "head": "a" * 40,
                "appcast_sha": release_notes_sync.git_blob_sha1(fake_appcast_bytes),
                "appcast_content": fake_appcast_bytes,
                "appcast_content_sha256": hashlib.sha256(fake_appcast_bytes).hexdigest(),
            }
            prev_cwd = os.getcwd()
            os.chdir(repo)
            try:
                with (
                    patch.dict(os.environ, {"RELEASE_SOURCE_ROOT": str(repo)}),
                    patch.object(release_notes_sync, "fetch_release", return_value=(release_snapshot, "2.40.0")),
                    patch.object(release_notes_sync, "fetch_branch_snapshot", side_effect=lambda _r, b: dict(fake_snap, branch=b)),
                    patch.object(release_notes_sync, "build_preview", return_value={"version": "2.40.0", "branches": {}}),
                ):
                    release_notes_sync.sync_notes(args)
            finally:
                os.chdir(prev_cwd)
            preserved = json.loads(state_path.read_text(encoding="utf-8"))
            self.assertEqual(preserved["stages"]["remote_git"], "completed")
            self.assertEqual(preserved["stages"]["github_release"], "failed")

    def test_publish_git_verify_baseline_and_main_divergence_reconciliation(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            temporary = Path(directory)
            fx = setup_git_publish_fixture(temporary, version="7.9.0", build="50")
            repository: Path = fx["repository"]  # type: ignore[assignment]
            remote: Path = fx["remote"]  # type: ignore[assignment]
            env: dict[str, str] = fx["env"]  # type: ignore[assignment]
            release_dir: Path = fx["release_dir"]  # type: ignore[assignment]

            # Push version first so Draft refs match.
            run([str(BRANCH_SYNC), "push-version"], cwd=repository, env=env)
            run([str(PUBLISH_GIT), "prepare"], cwd=repository, env=env)

            # Advance remote main BEFORE PATCH -> verify-baseline MUST abort!
            worker = temporary / "worker"
            run(["git", "clone", "--branch", "main", str(remote), str(worker)])
            configure_repo(worker)
            (worker / "changelog/7.8.8.md").write_text("## 7.8.8\n", encoding="utf-8")
            run(["git", "add", "changelog/7.8.8.md"], cwd=worker)
            run(["git", "commit", "-m", "docs(release): prior changelog"], cwd=worker)
            run(["git", "push", "origin", "main"], cwd=worker)

            baseline_fail = run([str(PUBLISH_GIT), "verify-baseline"], cwd=repository, env=env, check=False)
            self.assertNotEqual(baseline_fail.returncode, 0)
            self.assertIn("remote main moved after publish preflight", baseline_fail.stderr)

            # Reset remote main back and re-prepare, verify-baseline succeeds, then simulate
            # compatible post-PATCH divergence on main -> push reconciles main & records published appcast!
            run(["git", "--git-dir", str(remote), "update-ref", "refs/heads/main", fx["base_commit"]])  # type: ignore[arg-type]
            run([str(PUBLISH_GIT), "prepare"], cwd=repository, env=env)
            run([str(PUBLISH_GIT), "verify-baseline"], cwd=repository, env=env)
            run(["git", "push", "origin", "main"], cwd=worker)

            run([str(PUBLISH_GIT), "push"], cwd=repository, env=env)
            published_appcast = (release_dir / "state/published-appcast.xml").read_text(encoding="utf-8")
            self.assertIn("<title>7.9.0</title>", published_appcast)
            remote_main_changelog = run(
                ["git", "--git-dir", str(remote), "cat-file", "-e", "refs/heads/main:changelog/7.8.8.md"],
                check=False,
            )
            self.assertEqual(remote_main_changelog.returncode, 0)

    def test_publish_git_rejects_disallowed_post_patch_main_divergence(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            temporary = Path(directory)
            fx = setup_git_publish_fixture(temporary, version="7.9.1", build="51")
            repository: Path = fx["repository"]  # type: ignore[assignment]
            remote: Path = fx["remote"]  # type: ignore[assignment]
            env: dict[str, str] = fx["env"]  # type: ignore[assignment]

            run([str(BRANCH_SYNC), "push-version"], cwd=repository, env=env)
            run([str(PUBLISH_GIT), "prepare"], cwd=repository, env=env)
            run([str(PUBLISH_GIT), "verify-baseline"], cwd=repository, env=env)

            worker = temporary / "worker"
            run(["git", "clone", "--branch", "main", str(remote), str(worker)])
            configure_repo(worker)
            (worker / "README.md").write_text("disallowed main change\n", encoding="utf-8")
            run(["git", "add", "README.md"], cwd=worker)
            run(["git", "commit", "-m", "docs: unrelated change"], cwd=worker)
            run(["git", "push", "origin", "main"], cwd=worker)

            rejected = run([str(PUBLISH_GIT), "push"], cwd=repository, env=env, check=False)
            self.assertNotEqual(rejected.returncode, 0)
            self.assertIn("non-reconcilable changes", rejected.stderr)

    def test_branch_sync_dev_sync_conflict_resume_and_stage_sparkle_tools(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            temporary = Path(directory)
            repository = temporary / "repo"
            remote = temporary / "origin.git"
            run(["git", "init", "--bare", str(remote)])
            run(["git", "init", "-b", "dev", str(repository)])
            configure_repo(repository)
            (repository / ".gitignore").write_text(".tmp/\n", encoding="utf-8")
            (repository / "shared.txt").write_text("base\n", encoding="utf-8")
            run(["git", "add", "."], cwd=repository)
            run(["git", "commit", "-m", "base"], cwd=repository)
            run(["git", "branch", "main"], cwd=repository)
            run(["git", "remote", "add", "origin", str(remote)], cwd=repository)
            run(["git", "push", "origin", "dev", "main"], cwd=repository)

            # Diverge origin/dev on shared.txt vs local dev.
            worker = temporary / "worker"
            run(["git", "clone", "--branch", "dev", str(remote), str(worker)])
            configure_repo(worker)
            (worker / "shared.txt").write_text("remote-change\n", encoding="utf-8")
            run(["git", "add", "shared.txt"], cwd=worker)
            run(["git", "commit", "-m", "remote dev change"], cwd=worker)
            run(["git", "push", "origin", "dev"], cwd=worker)

            (repository / "shared.txt").write_text("local-change\n", encoding="utf-8")
            run(["git", "add", "shared.txt"], cwd=repository)
            run(["git", "commit", "-m", "local dev change"], cwd=repository)
            local_dev_orig = run(["git", "rev-parse", "HEAD"], cwd=repository).stdout.strip()

            env = os.environ.copy()
            env.update({"RELEASE_SOURCE_ROOT": str(repository), "VERSION": "7.9.2", "CHANNEL": "beta", "DRAFT_MODE": "normal"})
            install_git_remote_shim(temporary, env)

            # First sync-dev hits conflict cleanly.
            conflict = run([str(BRANCH_SYNC), "sync-dev"], cwd=repository, env=env, check=False)
            self.assertNotEqual(conflict.returncode, 0)
            self.assertIn("resolve the conflict and commit in", conflict.stderr)

            dev_sync_wt = repository / ".tmp/release/7.9.2/dev-sync"
            (dev_sync_wt / "shared.txt").write_text("resolved-change\n", encoding="utf-8")
            run(["git", "add", "shared.txt"], cwd=dev_sync_wt)
            run(["git", "commit", "--no-edit"], cwd=dev_sync_wt)

            # Re-running sync-dev after conflict resolution succeeds and preserves source anchor ref!
            run([str(BRANCH_SYNC), "sync-dev"], cwd=repository, env=env)
            source_ref = run(
                ["git", "rev-parse", "refs/easydict-release/7.9.2/source"],
                cwd=repository,
            ).stdout.strip()
            self.assertEqual(
                run(["git", "merge-base", "--is-ancestor", local_dev_orig, source_ref], cwd=repository, check=False).returncode,
                0,
            )

            # M03: resolve_generate_appcast prefers staged tools/sparkle/generate_appcast (with .staged-commit) without Xcode DerivedData.
            sparkle_bin = repository / ".tmp/release/7.9.2/tools/sparkle/generate_appcast"
            sparkle_bin.parent.mkdir(parents=True)
            sparkle_bin.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            sparkle_bin.chmod(0o755)
            (sparkle_bin.parent / ".staged-commit").write_text("legacy\n", encoding="utf-8")
            resolved = run(
                ["/bin/bash", "-c", 'source "$1"; ensure_release_layout; resolve_generate_appcast', "bash", str(COMMON)],
                cwd=repository,
                env=env,
            ).stdout.strip()
            self.assertEqual(resolved, str(sparkle_bin))


class ReleaseContentAndIssuesSecurityTests(unittest.TestCase):
    def test_content_repo_binding_unmerged_non_ancestor_and_direct_commits(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            run(["git", "init", "-b", "main", str(repo)])
            configure_repo(repo)
            (repo / "a.txt").write_text("1\n", encoding="utf-8")
            run(["git", "add", "a.txt"], cwd=repo)
            run(["git", "commit", "-m", "initial"], cwd=repo)
            base_sha = run(["git", "rev-parse", "HEAD"], cwd=repo).stdout.strip()

            (repo / "b.txt").write_text("2\n", encoding="utf-8")
            run(["git", "add", "b.txt"], cwd=repo)
            run(["git", "commit", "-m", "included commit"], cwd=repo)
            included_sha = run(["git", "rev-parse", "HEAD"], cwd=repo).stdout.strip()
            run(["git", "tag", "2.50.0"], cwd=repo)

            # Unrelated branch commit NOT an ancestor of tag 2.50.0
            run(["git", "checkout", "-b", "side", base_sha], cwd=repo)
            (repo / "side.txt").write_text("side\n", encoding="utf-8")
            run(["git", "add", "side.txt"], cwd=repo)
            run(["git", "commit", "-m", "unrelated commit"], cwd=repo)
            side_sha = run(["git", "rev-parse", "HEAD"], cwd=repo).stdout.strip()

            # Foreign PR URL rejected at parse time
            foreign_body = "## What's Changed\n* fix: x by @a in https://github.com/evil/other/pull/9\n"
            with self.assertRaisesRegex(release_content.ReleaseContentError, "expected target repository"):
                release_content.parse_release_notes_entries(foreign_body, "tisfeng/Easydict")

            # Direct-commit-only release notes work end-to-end when commit is an ancestor of tag 2.50.0!
            direct_body = (
                "## What's Changed\n\n"
                f"* feat: direct change by @tisfeng in https://github.com/tisfeng/Easydict/commit/{included_sha}\n"
            )
            parsed = release_content.parse_release_notes_entries(direct_body, "tisfeng/Easydict")
            self.assertEqual(len(parsed["entries"]), 0)
            self.assertEqual(len(parsed["direct_commits"]), 1)

            release = {
                "databaseId": 1001,
                "tagName": "2.50.0",
                "name": "2.50.0",
                "body": direct_body,
                "isDraft": True,
                "isPrerelease": True,
                "url": "https://github.com/tisfeng/Easydict/releases/tag/2.50.0",
                "publishedAt": "",
                "createdAt": "2026-12-06T00:00:00Z",
                "targetCommitish": "dev",
            }
            payload = release_content.capture_payload(
                "tisfeng/Easydict",
                "2.50.0",
                release,
                version_commit=included_sha,
                git_dir=repo,
                release_ref="refs/tags/2.50.0",
            )
            self.assertEqual(payload["direct_commits"][0]["commit_sha"], included_sha)

            # Unmerged PR metadata must fail validate_pr_policy.
            notes_md = repo / "2.50.0.md"
            notes_md.write_text("## What's Changed\n* fix: unmerged by @a in https://github.com/tisfeng/Easydict/pull/99\n", encoding="utf-8")
            unmerged_proc = subprocess.CompletedProcess(
                ["gh"], 0, stdout=json.dumps({"number": 99, "title": "fix: unmerged", "state": "OPEN", "mergedAt": None, "url": "https://github.com/tisfeng/Easydict/pull/99", "author": {"login": "a"}}), stderr=""
            )
            with patch.object(release_content.subprocess, "run", return_value=unmerged_proc):
                with self.assertRaisesRegex(release_content.ReleaseContentError, "is not merged"):
                    release_content.fetch_pr_policy("tisfeng/Easydict", 99)

            # Non-ancestor direct commit must fail capture_payload!
            bad_direct_body = (
                "## What's Changed\n\n"
                f"* feat: unreached by @tisfeng in https://github.com/tisfeng/Easydict/commit/{side_sha}\n"
            )
            bad_release = dict(release, body=bad_direct_body)
            with self.assertRaisesRegex(release_content.ReleaseContentError, "not an ancestor"):
                release_content.capture_payload(
                    "tisfeng/Easydict",
                    "2.50.0",
                    bad_release,
                    version_commit=included_sha,
                    git_dir=repo,
                    release_ref="refs/tags/2.50.0",
                )

    def test_issues_pagination_trusted_markers_reopen_guard_and_provenance(self) -> None:
        # 1. Paginated REST comments (>100 across 2 pages via --paginate --slurp)
        page1 = [{"id": i, "body": f"c{i}", "user": {"login": "user"}, "created_at": "2026-12-06T00:00:00Z", "html_url": f"u/{i}"} for i in range(1, 101)]
        page2 = [{"id": 101, "body": release_issues.marker_for("2.51.0"), "user": {"login": "tisfeng"}, "created_at": "2026-12-06T00:01:00Z", "html_url": "u/101"}]
        slurp_proc = subprocess.CompletedProcess(["gh"], 0, stdout=json.dumps([page1, page2]), stderr="")
        with patch.object(release_issues.subprocess, "run", return_value=slurp_proc):
            comments = release_issues.fetch_issue_comments("tisfeng/Easydict", 888)
        self.assertEqual(len(comments), 101)

        # 2. Untrusted spoofed marker ignored vs trusted actor marker reused
        spoofed = [{"id": 1, "author": "attacker", "body": release_issues.marker_for("2.51.0"), "created_at": "2026-12-06T00:00:00Z", "url": "u/1"}]
        trusted_authors = release_issues.build_trusted_authors("tisfeng/Easydict", actor="release-bot")
        self.assertIsNone(release_issues.find_trusted_marker_comment(spoofed, "2.51.0", "issue", 888, trusted_authors=trusted_authors))
        real = [{"id": 2, "author": "release-bot", "body": f"Done\n\n{release_issues.marker_for('2.51.0')}\n", "created_at": "2026-12-06T00:02:00Z", "url": "u/2"}]
        found = release_issues.find_trusted_marker_comment(spoofed + real, "2.51.0", "issue", 888, trusted_authors=trusted_authors)
        self.assertIsNotNone(found)
        self.assertEqual(found["id"], 2)

        # 3. Post-write comment verification fails if comment missing on re-fetch
        with patch.object(release_issues, "run_json", return_value={"id": 999, "html_url": "u/999"}), patch.object(
            release_issues, "fetch_issue_comments", return_value=[]
        ):
            with self.assertRaisesRegex(release_issues.ReleaseIssueError, "failed post-write verification"):
                release_issues.post_comment_and_verify("tisfeng/Easydict", "issue", 888, "2.51.0", f"Done\n{release_issues.marker_for('2.51.0')}", trusted_authors, None)

        # 3b. Previously closed issue that was manually reopened must NOT be re-closed (`reopened_after_release_close`).
        with tempfile.TemporaryDirectory() as rtmp:
            rdir = Path(rtmp)
            run(["git", "init", "-b", "dev", str(rdir)])
            cand_p = rdir / "candidates.json"
            dec_p = rdir / "decisions.json"
            plan_p = rdir / "plan.json"
            sum_p = rdir / "summary.md"
            state_p = rdir / "actions.json"
            reopen_issue = {
                "number": 1201, "title": "Issue 1201", "body": "B", "state": "open", "state_reason": None,
                "url": "https://github.com/tisfeng/Easydict/issues/1201", "created_at": "2026-07-01T00:00:00Z",
                "updated_at": "2026-08-23T00:00:00Z", "closed_at": None, "labels": [],
                "comments": [{"id": 7, "author": "tisfeng", "body": release_issues.marker_for("2.51.0"), "created_at": "2026-08-23T01:00:00Z", "url": "u/7"}],
            }
            cand_d = {
                "schema_version": 3, "repository": "tisfeng/Easydict", "version": "2.51.0",
                "generated_at": "2026-08-23T00:00:00Z",
                "provenance": {"release_id": 42, "initial_channel": "beta", "body_sha256": "deadbeef" * 8},
                "prs": [{"number": 1212, "title": "T", "body": "Fixes #1201", "merged_at": "2026-08-01T00:00:00Z", "url": "https://github.com/tisfeng/Easydict/pull/1212", "commits": [], "files": [], "references": []}],
                "candidates": [{"issue_number": 1201, "source_prs": [1212], "references": [], "issue": reopen_issue}],
            }
            cand_d["source_sha256"] = release_issues.stable_hash(cand_d)
            dec_d = {
                "schema_version": 3, "source_sha256": cand_d["source_sha256"],
                "decisions": [{"issue_number": 1201, "source_prs": [1212], "associations": [{"pr_number": 1212, "relationship": "fixes", "evidence": [{"url": "https://github.com/tisfeng/Easydict/pull/1212", "summary": "Fixes #1201"}]}], "resolution": "resolved", "language": "en", "outcome": "fixed", "negative_evidence": [], "reason": "r"}],
            }
            cand_p.write_text(json.dumps(cand_d), encoding="utf-8")
            dec_p.write_text(json.dumps(dec_d), encoding="utf-8")
            state_p.write_text(json.dumps({"schema_version": 3, "repository": "tisfeng/Easydict", "version": "2.51.0", "source_sha256": cand_d["source_sha256"], "decision_sha256": release_issues.stable_hash(dec_d), "issues": {"1201": {"closed": True, "commented": True, "comment_id": 7}}, "prs": {}}), encoding="utf-8")
            reopen_args = release_issues.argparse.Namespace(
                repo="tisfeng/Easydict", version="2.51.0", channel="beta", candidates=cand_p, decisions=dec_p,
                plan=plan_p, summary=sum_p, state=state_p, release_json=None, execute=True,
                published_evidence=None, notes_sync_state=None, appcast_file=None, promotion_transition=None,
                trusted_author=[], git_dir=None, release_ref=None,
            )
            closed_calls: list[list[str]] = []
            with (
                patch.dict(os.environ, {"RELEASE_SOURCE_ROOT": str(rdir)}),
                patch.object(release_issues, "resolve_authenticated_actor", return_value="tisfeng"),
                patch.object(release_issues, "load_published_release", return_value={"database_id": 42, "tag_name": "2.51.0", "url": "https://github.com/tisfeng/Easydict/releases/tag/2.51.0", "name": "2.51.0", "channel": "beta", "body_sha256": "deadbeef" * 8}),
                patch.object(release_issues, "fetch_issue", return_value=reopen_issue),
                patch.object(release_issues, "run_command", side_effect=lambda c: closed_calls.append(c)),
            ):
                release_issues.apply_command(reopen_args)
            self.assertEqual(closed_calls, [])
            saved_plan = json.loads(plan_p.read_text(encoding="utf-8"))
            self.assertEqual(saved_plan["items"][0]["result"]["close"], "reopened_after_release_close")

        # 4. Beta -> stable promotion requires verified evidence; stable -> beta blocked
        cand = {
            "schema_version": 3,
            "repository": "tisfeng/Easydict",
            "version": "2.51.0",
            "provenance": {"release_id": 42, "initial_channel": "beta", "body_sha256": "deadbeef"},
        }
        live_stable = {"database_id": 42, "tag_name": "2.51.0", "channel": "stable", "body_sha256": "deadbeef"}
        with tempfile.TemporaryDirectory() as tmp:
            tpath = Path(tmp)
            beta_appcast = tpath / "beta-appcast.xml"
            beta_appcast.write_text(
                f'<?xml version="1.0"?><rss xmlns:sparkle="{SPARKLE_NS}" version="2.0"><channel><item><sparkle:shortVersionString>2.51.0</sparkle:shortVersionString><sparkle:channel>beta</sparkle:channel></item></channel></rss>',
                encoding="utf-8",
            )
            with self.assertRaisesRegex(release_issues.ReleaseIssueError, "without verified promotion evidence"):
                release_issues.verify_release_provenance(
                    "tisfeng/Easydict", "2.51.0", cand, live_stable, appcast_file=beta_appcast, state_root=tpath
                )

            pub_ev = tpath / "published-release.json"
            pub_ev.write_text(
                json.dumps(
                    {
                        "repository": "tisfeng/Easydict",
                        "version": "2.51.0",
                        "release_id": 42,
                        "initial_channel": "beta",
                        "channel": "stable",
                        "body_sha256": "deadbeef",
                    }
                ),
                encoding="utf-8",
            )
            prom_env = tpath / "promotion-transition.env"
            prom_env.write_text("RELEASE_PREVIOUS_BETA_VERSION=2.51.0\n", encoding="utf-8")
            appcast_xml = tpath / "appcast.xml"
            appcast_xml.write_text(
                f'<?xml version="1.0"?><rss xmlns:sparkle="{SPARKLE_NS}" version="2.0"><channel><item><sparkle:shortVersionString>2.51.0</sparkle:shortVersionString></item></channel></rss>',
                encoding="utf-8",
            )
            verified_channel = release_issues.verify_release_provenance(
                "tisfeng/Easydict",
                "2.51.0",
                cand,
                live_stable,
                published_evidence_path=pub_ev,
                appcast_file=appcast_xml,
                promotion_transition=prom_env,
                state_root=tpath,
                execute=True,
            )
            self.assertEqual(verified_channel, "beta")

            # Stable -> beta downgrade must be rejected.
            stable_cand = dict(cand, provenance={"release_id": 42, "initial_channel": "stable", "body_sha256": "deadbeef"})
            live_beta = dict(live_stable, channel="beta")
            with self.assertRaisesRegex(release_issues.ReleaseIssueError, "cannot downgrade verified stable"):
                release_issues.verify_release_provenance(
                    "tisfeng/Easydict", "2.51.0", stable_cand, live_beta, state_root=tpath
                )


class ReleaseCodexAuditRegressionTests(unittest.TestCase):
    def _write_fake_asc_config(self, directory: Path) -> Path:
        auth_dir = directory / "asc-auth"
        auth_dir.mkdir(parents=True, exist_ok=True)
        auth_dir.chmod(0o700)
        key_file = auth_dir / "key.p8"
        key_file.write_text("dummy-key\n", encoding="utf-8")
        key_file.chmod(0o600)
        cfg = auth_dir / "asc-config.json"
        cfg.write_text(
            json.dumps(
                {
                    "keys": [
                        {
                            "name": "Easydict Release",
                            "key_id": "K123",
                            "issuer_id": "I123",
                            "private_key_path": str(key_file),
                        }
                    ]
                }
            ),
            encoding="utf-8",
        )
        cfg.chmod(0o600)
        return cfg

    def _stage_isolated_skill_repo(self, directory: Path) -> tuple[Path, Path]:
        repo = directory / "repo"
        run(["git", "init", "-b", "dev", str(repo)])
        configure_repo(repo)
        (repo / ".gitignore").write_text(".tmp/\n", encoding="utf-8")
        skill_dst = repo / ".agents/skills/release-easydict"
        shutil.copytree(SCRIPTS, skill_dst / "scripts")
        assets_src = SCRIPTS.parent / "assets"
        if assets_src.is_dir():
            shutil.copytree(assets_src, skill_dst / "assets")
        branch_helper_src = SCRIPTS.parents[1] / "git-commit/scripts/branch_name.py"
        if branch_helper_src.is_file():
            branch_helper_dst = repo / ".agents/skills/git-commit/scripts/branch_name.py"
            branch_helper_dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(branch_helper_src, branch_helper_dst)
        run(["git", "add", "."], cwd=repo)
        run(["git", "commit", "-m", "init"], cwd=repo)
        return repo, skill_dst / "scripts"

    def test_p1_1_and_p3_1_live_manifest_bound_on_sigterm_and_tee_releases_locks(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory)
            repo, iso_scripts = self._stage_isolated_skill_repo(tmp)
            bin_dir = tmp / "bin"
            bin_dir.mkdir()
            started_flag = tmp / "asc-started.flag"
            tee_ready_flag = tmp / "tee-started.flag"

            # Fake asc emits runId immediately into --progress-file, touches started_flag, then waits on stdin until killed.
            fake_asc = bin_dir / "asc"
            fake_asc.write_text(
                "#!/usr/bin/env python3\n"
                "import json, os, pathlib, sys, time\n"
                "if sys.argv[1:2] == ['--version']:\n"
                "    print('7.13.0'); sys.exit(0)\n"
                "if sys.argv[1:3] == ['workflow', 'validate']:\n"
                "    sys.exit(0)\n"
                "prog = None\n"
                "for idx, a in enumerate(sys.argv):\n"
                "    if a == '--progress-file':\n"
                "        prog = pathlib.Path(sys.argv[idx + 1])\n"
                "assert prog is not None\n"
                "prog.write_text(json.dumps({'event': 'run.started', 'runId': 'draft-20261206-777'}) + '\\n', encoding='utf-8')\n"
                "# Write run record too as asc does on start\n"
                "runs_dir = pathlib.Path(os.environ['RELEASE_SOURCE_ROOT']) / '.tmp/release/asc/runs'\n"
                "runs_dir.mkdir(parents=True, exist_ok=True)\n"
                "wf_file = sys.argv[sys.argv.index('--file') + 1]\n"
                "(runs_dir / 'draft-20261206-777.json').write_text(json.dumps({'run_id': 'draft-20261206-777', 'workflow': 'draft', 'status': 'cancelled', 'workflow_file': wf_file, 'params': {'VERSION': '2.60.0', 'CHANNEL': 'beta', 'DRAFT_MODE': 'normal'}, 'steps': {}}))\n"
                "# Leak an ordinary non-writer stdout message and linger briefly on stderr? Instead emit marker and pause\n"
                "sys.stderr.write('asc running\\n'); sys.stderr.flush()\n"
                "pathlib.Path(os.environ['ASC_STARTED_FLAG']).touch()\n"
                "time.sleep(30)\n",
                encoding="utf-8",
            )
            fake_asc.chmod(0o755)
            fake_gh = bin_dir / "gh"
            fake_gh.write_text(
                "#!/usr/bin/env python3\nimport sys\n"
                "if sys.argv[1:3] == ['auth', 'status']: sys.exit(0)\n"
                "if sys.argv[1:3] == ['release', 'view']: sys.stderr.write('HTTP 404 Not Found\\n'); sys.exit(1)\n"
                "sys.exit(0)\n",
                encoding="utf-8",
            )
            fake_gh.chmod(0o755)

            asc_cfg = self._write_fake_asc_config(tmp)
            env = os.environ.copy()
            env.update(
                {
                    "PATH": f"{bin_dir}:{env['PATH']}",
                    "RELEASE_SOURCE_ROOT": str(repo),
                    "ASC_STARTED_FLAG": str(started_flag),
                    "EASYDICT_RELEASE_ASC_CONFIG": str(asc_cfg),
                    "SPARKLE_ED_PRIVATE_KEY": "dummy",
                    "DEVELOPER_ID_APPLICATION": "Developer ID Application: Test",
                    "APPLE_ID": "test@example.com",
                    "APPLE_APP_SPECIFIC_PASSWORD": "pw",
                    "APPLE_TEAM_ID": "TEAM123",
                }
            )
            proc = subprocess.Popen(
                [str(iso_scripts / "release-easydict.sh"), "draft", "2.60.0"],
                cwd=repo,
                env=env,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                start_new_session=True,
            )
            try:
                manifest_path = repo / ".tmp/release/asc/manifests/draft-20261206-777.json"
                for _ in range(100):
                    if started_flag.exists() and manifest_path.is_file():
                        break
                    time.sleep(0.05)
                self.assertTrue(manifest_path.is_file(), "manifest must bind live while asc runs")
                os.killpg(proc.pid, signal.SIGTERM)
                proc.wait(timeout=10)
            finally:
                if proc.poll() is None:
                    os.killpg(proc.pid, signal.SIGKILL)
                    proc.wait()
                if proc.stdout:
                    proc.stdout.close()
                if proc.stderr:
                    proc.stderr.close()

            # Locks must be released immediately after process exit; P1#2 attempt.env lives at version root.
            lock_root = release_lock.resolve_lock_root(repo)
            self.assertFalse(release_lock.is_exclusively_locked(lock_root / "2.60.0.lock"))
            self.assertTrue((repo / ".tmp/release/2.60.0/attempt.env").is_file())

    def test_p1_2_p1_3_p2_1_attempt_durability_pipe_delimiter_and_draft_reuse_fail_closed(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory)
            repo, iso_scripts = self._stage_isolated_skill_repo(tmp)
            remote = tmp / "origin.git"
            run(["git", "init", "--bare", str(remote)])
            run(["git", "remote", "add", "origin", str(remote)], cwd=repo)
            run(["git", "push", "origin", "dev"], cwd=repo)
            version = "2.61.0"
            vdir = repo / f".tmp/release/{version}"
            state_dir = vdir / "state"
            asc_dir = repo / ".tmp/release/asc"
            (asc_dir / "runs").mkdir(parents=True)
            (asc_dir / "manifests").mkdir(parents=True)

            # P2#1: Bash 3.2 IFS='|' read preserves empty middle global_token on non-publish coordinator-acquire!
            lock_root = release_lock.resolve_lock_root(repo)
            lock_root.mkdir(parents=True)
            read_test = run(
                [
                    "/bin/bash",
                    "-c",
                    'exec 8>>"$1/2.61.0.lock"; '
                    'out="$(python3 "$2" coordinator-acquire --source-root "$3" --version 2.61.0 --action draft --version-fd 8)"; '
                    'IFS="|" read -r tok gtok root <<<"$out"; '
                    'printf "%s:%s:%s" "$tok" "${gtok:-EMPTY}" "$root"',
                    "bash",
                    str(lock_root),
                    str(LOCK_SCRIPT),
                    str(repo),
                ]
            )
            parts = read_test.stdout.strip().split(":", 2)
            self.assertEqual(parts[1], "EMPTY")
            self.assertEqual(Path(parts[2]).resolve(), lock_root.resolve())

            # P1#2: ensure-attempt writes <version>/attempt.env outside state/, survives state archival.
            attempt = run(["python3", str(MANIFEST_SCRIPT), "ensure-attempt", "--version-dir", str(vdir), "--mode", "fresh"]).stdout.strip()
            self.assertTrue((vdir / "attempt.env").is_file())
            self.assertFalse((state_dir / "attempt.env").exists())

            wf = asc_dir / f"asc-workflow-{version}-1.json"
            wf.write_text('{"name":"draft"}\n', encoding="utf-8")
            (asc_dir / f"runs/draft-run-1.json").write_text(
                json.dumps(
                    {
                        "run_id": "draft-run-1",
                        "workflow": "draft",
                        "status": "failed",
                        "workflow_file": str(wf),
                        "params": {"VERSION": version, "CHANNEL": "beta", "DRAFT_MODE": "normal"},
                        "steps": {},
                    }
                ),
                encoding="utf-8",
            )
            run(
                [
                    "python3", str(MANIFEST_SCRIPT), "save-manifest",
                    "--source-root", str(repo), "--script-dir", str(iso_scripts),
                    "--run-id", "draft-run-1", "--version", version, "--workflow", "draft",
                    "--channel", "beta", "--draft-mode", "normal", "--attempt-id", attempt,
                    "--workflow-file", str(wf), "--asc-version", "7.13.0",
                    "--repository", "tisfeng/Easydict", "--remote", "origin",
                    "--dev-branch", "dev", "--main-branch", "main",
                ]
            )
            # Channel drift between ASC run record and manifest must fail verify-resume!
            (asc_dir / f"runs/draft-run-1.json").write_text(
                json.dumps(
                    {
                        "run_id": "draft-run-1", "workflow": "draft", "status": "failed", "workflow_file": str(wf),
                        "params": {"VERSION": version, "CHANNEL": "stable", "DRAFT_MODE": "normal"}, "steps": {},
                    }
                ),
                encoding="utf-8",
            )
            bad_chan = run(
                [
                    "python3", str(MANIFEST_SCRIPT), "verify-resume",
                    "--source-root", str(repo), "--script-dir", str(iso_scripts),
                    "--run-id", "draft-run-1", "--asc-version", "7.13.0",
                    "--repository", "tisfeng/Easydict", "--remote", "origin",
                    "--dev-branch", "dev", "--main-branch", "main",
                ],
                check=False,
            )
            self.assertNotEqual(bad_chan.returncode, 0)
            self.assertIn("manifest channel", bad_chan.stderr)

            # Remove attempt.env -> verify-resume must reject missing current attempt identity!
            (vdir / "attempt.env").unlink()
            (asc_dir / f"runs/draft-run-1.json").write_text(
                json.dumps(
                    {
                        "run_id": "draft-run-1", "workflow": "draft", "status": "failed", "workflow_file": str(wf),
                        "params": {"VERSION": version, "CHANNEL": "beta", "DRAFT_MODE": "normal"}, "steps": {},
                    }
                ),
                encoding="utf-8",
            )
            missing_att = run(
                [
                    "python3", str(MANIFEST_SCRIPT), "verify-resume",
                    "--source-root", str(repo), "--script-dir", str(iso_scripts),
                    "--run-id", "draft-run-1", "--asc-version", "7.13.0",
                    "--repository", "tisfeng/Easydict", "--remote", "origin",
                    "--dev-branch", "dev", "--main-branch", "main",
                ],
                check=False,
            )
            self.assertNotEqual(missing_att.returncode, 0)
            self.assertIn("attempt identity is missing", missing_att.stderr)

            # P1#3: release-easydict.sh draft MUST fail (never print reused) if remote Draft tag drifted!
            state_dir.mkdir(parents=True)
            vcommit = run(["git", "rev-parse", "HEAD"], cwd=repo).stdout.strip()
            (state_dir / "release.env").write_text(
                f"RELEASE_SAVED_VERSION={version}\nRELEASE_SAVED_BUILD=10\nRELEASE_SAVED_CHANNEL=beta\nRELEASE_VERSION_COMMIT={vcommit}\n",
                encoding="utf-8",
            )
            (state_dir / "draft-refs.env").write_text(
                f"DRAFT_REFS_VERSION={version}\nDRAFT_RELEASE_BRANCH=release/sync-{version}\nDRAFT_VERSION_COMMIT={vcommit}\nDRAFT_APPCAST_COMMIT={vcommit}\nDRAFT_TAG_OID={'0'*40}\n",
                encoding="utf-8",
            )
            (iso_scripts / "release-verify.sh").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            (iso_scripts / "release-github.sh").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            bin_dir = tmp / "bin"
            bin_dir.mkdir()
            fake_gh = bin_dir / "gh"
            fake_gh.write_text(
                f"""#!/usr/bin/env python3
import json, sys
if sys.argv[1:3] == ['auth', 'status']: raise SystemExit(0)
if sys.argv[1:3] == ['release', 'view']:
    print(json.dumps({{'databaseId': 1, 'tagName': {version!r}, 'name': {version!r}, 'isDraft': True, 'isPrerelease': True, 'url': 'https://github.com/tisfeng/Easydict/releases/tag/{version}'}}))
    raise SystemExit(0)
""",
                encoding="utf-8",
            )
            fake_gh.chmod(0o755)
            fake_asc = bin_dir / "asc"
            fake_asc.write_text("#!/bin/sh\necho 7.13.0\n", encoding="utf-8")
            fake_asc.chmod(0o755)
            asc_cfg_p3 = self._write_fake_asc_config(tmp)
            draft_env = os.environ.copy()
            draft_env.update(
                {
                    "PATH": f"{bin_dir}:{draft_env['PATH']}",
                    "EASYDICT_RELEASE_ASC_CONFIG": str(asc_cfg_p3),
                    "SPARKLE_ED_PRIVATE_KEY": "dummy",
                    "DEVELOPER_ID_APPLICATION": "Dev",
                    "APPLE_ID": "a@b.c",
                    "APPLE_APP_SPECIFIC_PASSWORD": "pw",
                    "APPLE_TEAM_ID": "T1",
                }
            )
            install_git_remote_shim(tmp, draft_env)
            reused = run([str(iso_scripts / "release-easydict.sh"), "draft", version], cwd=repo, env=draft_env, check=False)
            self.assertNotEqual(reused.returncode, 0)
            self.assertNotIn("已复用并通过只读校验的 Draft", reused.stdout)
            self.assertIn("remote Tag OID differs from Draft metadata", reused.stderr)

    def test_p1_4_p2_5_p2_6_p2_9_publish_routing_build_guard_dev_sync_and_tools_archive(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            temporary = Path(tmpdir)
            fx = setup_git_publish_fixture(temporary, version="7.9.5", build="55")
            repository: Path = fx["repository"]  # type: ignore[assignment]
            remote: Path = fx["remote"]  # type: ignore[assignment]
            env: dict[str, str] = fx["env"]  # type: ignore[assignment]
            release_dir: Path = fx["release_dir"]  # type: ignore[assignment]
            release_worktree: Path = fx["release_worktree"]  # type: ignore[assignment]

            # Push version refs and prepare publish baseline while main is still at base_commit.
            run([str(BRANCH_SYNC), "push-version"], cwd=repository, env=env)
            run([str(PUBLISH_GIT), "prepare"], cwd=repository, env=env)
            run([str(PUBLISH_GIT), "verify-baseline"], cwd=repository, env=env)

            # P2#5: diverged main with lower version 7.9.4 but equal Sparkle build 55 must fail reconciliation!
            worker = temporary / "worker"
            run(["git", "clone", "--branch", "main", str(remote), str(worker)])
            configure_repo(worker)
            (worker / "appcast.xml").write_text(
                f'<?xml version="1.0" encoding="UTF-8"?>\n<rss xmlns:sparkle="{SPARKLE_NS}" version="2.0"><channel><title>Easydict</title>{appcast_item_xml("7.9.4", "55", "", "10", "prev")}</channel></rss>\n',
                encoding="utf-8",
            )
            run(["git", "add", "appcast.xml"], cwd=worker)
            run(["git", "commit", "-m", "chore: lower version higher build"], cwd=worker)
            run(["git", "push", "origin", "main"], cwd=worker)
            rejected_build = run([str(PUBLISH_GIT), "push"], cwd=repository, env=env, check=False)
            self.assertNotEqual(rejected_build.returncode, 0)
            self.assertIn("version or build", rejected_build.stderr)

            # P1#4: Missing publish-git.env blocks publish_release when isDraft == true,
            # yet already-published Release (isDraft == false) proceeds even if remote main advanced!
            run(["git", "--git-dir", str(remote), "update-ref", "refs/heads/main", fx["base_commit"]])  # type: ignore[arg-type]
            (release_dir / "state/publish-git.env").unlink(missing_ok=True)
            (release_dir / "appcast").mkdir(parents=True, exist_ok=True)
            shutil.copy2(release_worktree / "appcast.xml", release_dir / "appcast/appcast.xml")
            (release_dir / "state/channel-transition.env").write_text(
                "RELEASE_TRANSITION_VERSION=7.9.5\nRELEASE_TRANSITION_CHANNEL=beta\nRELEASE_PREVIOUS_BETA_VERSION=\n",
                encoding="utf-8",
            )
            bin_dir = temporary / "gh-bin"
            bin_dir.mkdir()
            snap_file = temporary / "gh-snap.json"
            zip_sha = hashlib.sha256((release_dir / "artifacts/Easydict.zip").read_bytes()).hexdigest()
            (release_dir / "artifacts/Easydict.dmg").write_text("dmg", encoding="utf-8")
            dmg_sha = hashlib.sha256((release_dir / "artifacts/Easydict.dmg").read_bytes()).hexdigest()
            (release_dir / "artifacts/SHA256SUMS.txt").write_text(f"{zip_sha}  Easydict.zip\n{dmg_sha}  Easydict.dmg\n", encoding="utf-8")
            sum_sha = hashlib.sha256((release_dir / "artifacts/SHA256SUMS.txt").read_bytes()).hexdigest()
            draft_snap = {
                "databaseId": 300,
                "tagName": "7.9.5",
                "name": "7.9.5",
                "isDraft": True,
                "isPrerelease": True,
                "body": "## What's Changed\n\n* Phase 2 test change\n",
                "assets": [
                    {"name": "Easydict.zip", "state": "uploaded", "size": (release_dir / "artifacts/Easydict.zip").stat().st_size, "contentType": "application/zip", "digest": f"sha256:{zip_sha}"},
                    {"name": "Easydict.dmg", "state": "uploaded", "size": (release_dir / "artifacts/Easydict.dmg").stat().st_size, "contentType": "application/x-apple-diskimage", "digest": f"sha256:{dmg_sha}"},
                    {"name": "SHA256SUMS.txt", "state": "uploaded", "size": (release_dir / "artifacts/SHA256SUMS.txt").stat().st_size, "contentType": "text/plain; charset=utf-8", "digest": f"sha256:{sum_sha}"},
                ],
                "url": "https://github.com/tisfeng/Easydict/releases/tag/7.9.5",
            }
            snap_file.write_text(json.dumps(draft_snap), encoding="utf-8")
            fake_gh = bin_dir / "gh"
            fake_gh.write_text(
                "#!/usr/bin/env python3\nimport os, pathlib, sys\n"
                "if 'release' in sys.argv and 'view' in sys.argv:\n"
                "    print(pathlib.Path(os.environ['GH_SNAP']).read_text())\n"
                "    raise SystemExit(0)\n"
                "raise SystemExit(0)\n",
                encoding="utf-8",
            )
            fake_gh.chmod(0o755)
            pub_env_real_key = dict(env, PATH=f"{bin_dir}:{env['PATH']}", GH_SNAP=str(snap_file))
            pub_missing = run([str(SCRIPTS / "release-github.sh"), "publish"], cwd=repository, env=pub_env_real_key, check=False)
            self.assertNotEqual(pub_missing.returncode, 0)
            self.assertIn("publish Git preflight metadata missing", pub_missing.stderr)

            # When Release is already public (isDraft=False) on retry, publish_release succeeds even without publish-git.env baseline match.
            public_snap = dict(draft_snap, isDraft=False)
            snap_file.write_text(json.dumps(public_snap), encoding="utf-8")
            run([str(SCRIPTS / "release-github.sh"), "publish"], cwd=repository, env=pub_env_real_key)
            self.assertEqual(json.loads((release_dir / "state/published-release.json").read_text(encoding="utf-8"))["status"], "published")

            # P2#9: staged Sparkle tools commit guard fails when .staged-commit mismatches version commit.
            tools_dir = release_dir / "tools/sparkle"
            tools_dir.mkdir(parents=True)
            gen_bin = tools_dir / "generate_appcast"
            gen_bin.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            gen_bin.chmod(0o755)
            (tools_dir / ".staged-commit").write_text("0" * 40 + "\n", encoding="utf-8")
            stale_tool = run(
                ["/bin/bash", "-c", 'source "$1"; ensure_release_layout; load_release_metadata; resolve_generate_appcast', "bash", str(COMMON)],
                cwd=repository,
                env=env,
                check=False,
            )
            self.assertNotEqual(stale_tool.returncode, 0)
            self.assertIn("staged Sparkle tools belong to commit", stale_tool.stderr)

            # P2#6: sync-dev reuses saved source.env + anchor even if leftover clean dev-sync worktree exists.
            dev_sync_wt = release_dir / "dev-sync"
            run(["git", "worktree", "add", "--detach", str(dev_sync_wt), "refs/heads/dev"], cwd=repository)
            src_head = run(["git", "rev-parse", "HEAD"], cwd=dev_sync_wt).stdout.strip()
            main_head = run(["git", "rev-parse", "refs/heads/main"], cwd=repository).stdout.strip()
            run(["git", "update-ref", "refs/easydict-release/7.9.5/source", src_head], cwd=repository)
            run(
                ["/bin/bash", "-c", 'source "$1"; ensure_release_layout; write_release_source_metadata "$2" "$2" "$3"', "bash", str(COMMON), src_head, main_head],
                cwd=repository,
                env=env,
            )
            # Clear release/sync-7.9.5 worktree before calling sync-dev standalone, then test sync-dev checkpoint reuse cleanly!
            run([str(BRANCH_SYNC), "sync-dev"], cwd=repository, env=env)
            self.assertFalse(dev_sync_wt.exists())

    def test_p2_3_p2_4_p2_7_p2_8_p1_5_notes_content_and_issues_hardening(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            repo = tmp / "repo"
            run(["git", "init", "-b", "main", str(repo)])
            configure_repo(repo)
            (repo / "f.txt").write_text("1\n", encoding="utf-8")
            run(["git", "add", "f.txt"], cwd=repo)
            run(["git", "commit", "-m", "base"], cwd=repo)
            base_sha = run(["git", "rev-parse", "HEAD"], cwd=repo).stdout.strip()
            run(["git", "tag", "2.70.0"], cwd=repo)

            run(["git", "checkout", "-b", "side"], cwd=repo)
            (repo / "side.txt").write_text("side\n", encoding="utf-8")
            run(["git", "add", "side.txt"], cwd=repo)
            run(["git", "commit", "-m", "side"], cwd=repo)
            side_sha = run(["git", "rev-parse", "HEAD"], cwd=repo).stdout.strip()

            # P2#8: inline non-bullet commit link must STILL be checked for ancestry!
            body_with_inline = (
                "## What's Changed\n\n"
                f"* feat: base by @tisfeng in https://github.com/tisfeng/Easydict/commit/{base_sha}\n\n"
                f"See also https://github.com/tisfeng/Easydict/commit/{side_sha}\n"
            )
            rel_payload = {
                "databaseId": 123,
                "tagName": "2.70.0",
                "name": "2.70.0",
                "body": body_with_inline,
                "isDraft": True,
                "isPrerelease": True,
                "url": "https://github.com/tisfeng/Easydict/releases/tag/2.70.0",
            }
            with self.assertRaisesRegex(release_content.ReleaseContentError, "not an ancestor"):
                release_content.capture_payload("tisfeng/Easydict", "2.70.0", rel_payload, version_commit=base_sha, git_dir=repo, release_ref="refs/tags/2.70.0")

            # P2#3: notes-sync preview must preserve completed journal and reject corrupt JSON!
            run(["git", "checkout", "main"], cwd=repo)
            run(["git", "branch", "dev"], cwd=repo)
            notes_path = repo / "changelog/2.70.0.md"
            notes_path.parent.mkdir(parents=True)
            notes_path.write_text("## What's Changed\n\n* item\n", encoding="utf-8")
            state_path = tmp / "notes-sync.json"
            state_path.write_text("{corrupt", encoding="utf-8")
            with self.assertRaisesRegex(release_notes_sync.NotesSyncError, "cannot read existing sync journal"):
                release_notes_sync.read_existing_state(state_path)

            state_path.write_text(json.dumps({"status": "completed", "after_body_sha256": "abc"}), encoding="utf-8")
            run(["git", "add", str(notes_path.relative_to(repo))], cwd=repo)
            run(["git", "commit", "-m", "notes"], cwd=repo)
            args = release_notes_sync.argparse.Namespace(version="2.70.0", repo="tisfeng/Easydict", notes_file=notes_path, state=state_path, execute=False)
            fake_snap = {"branch": "main", "head": "a"*40, "appcast_sha": "s", "appcast_content": b"<rss/>", "appcast_content_sha256": "h"}
            prev_cwd = os.getcwd()
            os.chdir(repo)
            try:
                with (
                    patch.dict(os.environ, {"RELEASE_SOURCE_ROOT": str(repo)}),
                    patch.object(release_notes_sync, "fetch_release", return_value=({"id": 9, "tag_name": "2.70.0", "draft": False, "prerelease": True, "body": "old"}, "9")),
                    patch.object(release_notes_sync, "fetch_branch_snapshot", side_effect=lambda _r, b: dict(fake_snap, branch=b)),
                    patch.object(release_notes_sync, "build_preview", return_value={"version": "2.70.0"}),
                ):
                    release_notes_sync.sync_notes(args)
            finally:
                os.chdir(prev_cwd)
            self.assertEqual(json.loads(state_path.read_text(encoding="utf-8"))["status"], "completed")

            # P1#5 / P2#4: execute provenance rejects candidate body_sha256 without positive numeric release_id,
            # and rejects missing Release ID on execute=True even without candidate body_sha256.
            cand_no_rid = {"schema_version": 3, "repository": "tisfeng/Easydict", "version": "2.70.0", "provenance": {"initial_channel": "beta", "body_sha256": "dead"}}
            with self.assertRaisesRegex(release_issues.ReleaseIssueError, "without a positive numeric release_id"):
                release_issues.verify_release_provenance("tisfeng/Easydict", "2.70.0", cand_no_rid, {"database_id": None, "tag_name": "2.70.0", "channel": "beta", "body_sha256": "dead"}, execute=False)
            cand_empty_prov = {"schema_version": 3, "repository": "tisfeng/Easydict", "version": "2.70.0", "provenance": {}}
            with self.assertRaisesRegex(release_issues.ReleaseIssueError, "positive verified GitHub Release ID"):
                release_issues.verify_release_provenance("tisfeng/Easydict", "2.70.0", cand_empty_prov, {"database_id": None, "tag_name": "2.70.0", "channel": "beta", "body_sha256": "dead"}, execute=True)
            cand = {"schema_version": 3, "repository": "tisfeng/Easydict", "version": "2.70.0", "provenance": {"release_id": 9, "initial_channel": "beta", "body_sha256": "dead"}}
            with self.assertRaisesRegex(release_issues.ReleaseIssueError, "differs from candidate snapshot"):
                release_issues.verify_release_provenance("tisfeng/Easydict", "2.70.0", cand, {"database_id": None, "tag_name": "2.70.0", "channel": "beta", "body_sha256": "dead"}, execute=True)
            bad_sync = tmp / "bad-sync.json"
            bad_sync.write_text(json.dumps({"repo": "evil/other", "version": "2.70.0", "release_id": 9, "status": "completed", "after_body_sha256": "dead"}), encoding="utf-8")
            with self.assertRaisesRegex(release_issues.ReleaseIssueError, "does not match repository, version, or Release ID"):
                release_issues.verify_release_provenance("tisfeng/Easydict", "2.70.0", cand, {"database_id": 9, "tag_name": "2.70.0", "channel": "beta", "body_sha256": "dead"}, notes_sync_state_path=bad_sync, execute=True)

            # P2#7: was_closed_after_request_and_reopened reconciles interrupted close_pending against paginated events!
            events = [
                [{"id": 1, "event": "closed", "created_at": "2026-12-06T01:00:00Z"}],
                [{"id": 2, "event": "reopened", "created_at": "2026-12-06T02:00:00Z"}],
            ]
            with patch.object(release_issues.subprocess, "run", return_value=subprocess.CompletedProcess(["gh"], 0, stdout=json.dumps(events), stderr="")):
                self.assertTrue(release_issues.was_closed_after_request_and_reopened("tisfeng/Easydict", 10, "2026-12-06T00:30:00Z"))


class ReleaseRound2AuditRegressionTests(unittest.TestCase):
    def test_p1_1_p2_1_p3_1_immutable_launch_manifest_live_stderr_and_resume(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory)
            repo = tmp / "repo"
            scripts_dir = repo / ".agents/skills/release-easydict/scripts"
            scripts_dir.mkdir(parents=True)
            helper_script = scripts_dir / "helper.sh"
            helper_script.write_text("#!/bin/sh\necho ok\n", encoding="utf-8")

            asc_dir = repo / ".tmp/release/asc"
            runs_dir = asc_dir / "runs"
            runs_dir.mkdir(parents=True)
            wf = (asc_dir / "asc-workflow-3.0.0-1.json").resolve()
            wf.write_text('{"name":"release"}\n', encoding="utf-8")
            launch_spec = asc_dir / "launch-3.0.0-spec.json"
            vdir = repo / ".tmp/release/3.0.0"
            attempt_id = release_manifest.ensure_attempt_id(vdir, mode="fresh")

            run(
                [
                    "python3",
                    str(MANIFEST_SCRIPT),
                    "prepare-launch",
                    "--output",
                    str(launch_spec),
                    "--source-root",
                    str(repo),
                    "--script-dir",
                    str(scripts_dir),
                    "--version",
                    "3.0.0",
                    "--workflow",
                    "release",
                    "--channel",
                    "beta",
                    "--draft-mode",
                    "auto",
                    "--build-number",
                    "10",
                    "--force-clean",
                    "0",
                    "--attempt-id",
                    attempt_id,
                    "--workflow-file",
                    str(wf),
                    "--asc-version",
                    "1.2.3",
                    "--repository",
                    "tisfeng/Easydict",
                    "--remote",
                    "origin",
                    "--dev-branch",
                    "dev",
                    "--main-branch",
                    "main",
                ]
            )
            frozen_spec = json.loads(launch_spec.read_text(encoding="utf-8"))
            launch_record = release_manifest.launch_record_path_for(asc_dir, "3.0.0", wf)
            self.assertTrue(launch_record.is_file())

            # Mutate script WHILE asc is running before bind-launch!
            helper_script.write_text("#!/bin/sh\necho tampered\n", encoding="utf-8")

            # bind-launch via run-isolated MUST bind the pre-launch frozen digest, NOT rehash mutated scripts.
            run_id = "release-live-001"
            progress = asc_dir / "progress.json"
            result_file = asc_dir / "result.json"
            progress.write_text(json.dumps({"run_id": run_id}), encoding="utf-8")
            result_file.write_text(json.dumps({"run_id": run_id, "status": "error"}), encoding="utf-8")
            (runs_dir / f"{run_id}.json").write_text(
                json.dumps(
                    {
                        "run_id": run_id,
                        "workflow": "release",
                        "status": "error",
                        "workflow_file": str(wf),
                        "params": {
                            "VERSION": "3.0.0",
                            "CHANNEL": "beta",
                            "DRAFT_MODE": "auto",
                            "BUILD_NUMBER": "10",
                            "FORCE_CLEAN": "0",
                        },
                        "steps": {"s1": {"name": "preflight", "status": "ok"}},
                    }
                ),
                encoding="utf-8",
            )
            run(
                [
                    "python3",
                    str(LOCK_SCRIPT),
                    "run-isolated",
                    "--launch-spec",
                    str(launch_spec),
                    "--progress-file",
                    str(progress),
                    "--result-file",
                    str(result_file),
                    "--",
                    "/bin/sh",
                    "-c",
                    "exit 0",
                ]
            )
            bound_manifest = json.loads((asc_dir / "manifests" / f"{run_id}.json").read_text(encoding="utf-8"))
            self.assertEqual(bound_manifest["tooling_sha256"], frozen_spec["tooling_sha256"])

            # verify-resume MUST reject tampered script against frozen manifest!
            verify_tampered = run(
                [
                    "python3",
                    str(MANIFEST_SCRIPT),
                    "verify-resume",
                    "--source-root",
                    str(repo),
                    "--script-dir",
                    str(scripts_dir),
                    "--run-id",
                    run_id,
                    "--asc-version",
                    "1.2.3",
                    "--repository",
                    "tisfeng/Easydict",
                    "--remote",
                    "origin",
                    "--dev-branch",
                    "dev",
                    "--main-branch",
                    "main",
                ],
                check=False,
            )
            self.assertNotEqual(verify_tampered.returncode, 0)
            self.assertIn("release tooling scripts or assets changed", verify_tampered.stderr)

            # Restore helper.sh -> verify-resume succeeds and detects build_number / force_clean drift via runs JSON!
            helper_script.write_text("#!/bin/sh\necho ok\n", encoding="utf-8")
            verify_ok = run(
                [
                    "python3",
                    str(MANIFEST_SCRIPT),
                    "verify-resume",
                    "--source-root",
                    str(repo),
                    "--script-dir",
                    str(scripts_dir),
                    "--run-id",
                    run_id,
                    "--asc-version",
                    "1.2.3",
                    "--repository",
                    "tisfeng/Easydict",
                    "--remote",
                    "origin",
                    "--dev-branch",
                    "dev",
                    "--main-branch",
                    "main",
                ]
            )
            self.assertTrue(verify_ok.stdout.strip().startswith(f"{attempt_id}|3.0.0|beta|auto|1|error|"))

            (runs_dir / f"{run_id}.json").write_text(
                json.dumps(
                    {
                        "run_id": run_id,
                        "workflow": "release",
                        "status": "error",
                        "workflow_file": str(wf),
                        "params": {
                            "VERSION": "3.0.0",
                            "CHANNEL": "beta",
                            "DRAFT_MODE": "auto",
                            "BUILD_NUMBER": "11",
                            "FORCE_CLEAN": "0",
                        },
                        "steps": {},
                    }
                ),
                encoding="utf-8",
            )
            verify_bn_drift = run(
                [
                    "python3",
                    str(MANIFEST_SCRIPT),
                    "verify-resume",
                    "--source-root",
                    str(repo),
                    "--script-dir",
                    str(scripts_dir),
                    "--run-id",
                    run_id,
                    "--asc-version",
                    "1.2.3",
                    "--repository",
                    "tisfeng/Easydict",
                    "--remote",
                    "origin",
                    "--dev-branch",
                    "dev",
                    "--main-branch",
                    "main",
                ],
                check=False,
            )
            self.assertNotEqual(verify_bn_drift.returncode, 0)
            self.assertIn("manifest build_number", verify_bn_drift.stderr)

            # Conflicting bind_launch_run_id onto existing manifest is rejected.
            bad_spec = asc_dir / "bad-spec.json"
            bad_spec.write_text(json.dumps(dict(frozen_spec, build_number="99")), encoding="utf-8")
            with self.assertRaisesRegex(release_manifest.ManifestError, "conflicts with immutable launch spec"):
                release_manifest.bind_launch_run_id(bad_spec, run_id)

            # Recovery from launches/ succeeds if manifest wasn't created before crash.
            (asc_dir / "manifests" / f"{run_id}.json").unlink()
            (runs_dir / f"{run_id}.json").write_text(
                json.dumps(
                    {
                        "run_id": run_id,
                        "workflow": "release",
                        "status": "error",
                        "workflow_file": str(wf),
                        "params": {"VERSION": "3.0.0", "CHANNEL": "beta", "DRAFT_MODE": "auto", "BUILD_NUMBER": "10", "FORCE_CLEAN": "0"},
                        "steps": {},
                    }
                ),
                encoding="utf-8",
            )
            recovered = run(
                [
                    "python3",
                    str(MANIFEST_SCRIPT),
                    "verify-resume",
                    "--source-root",
                    str(repo),
                    "--script-dir",
                    str(scripts_dir),
                    "--run-id",
                    run_id,
                    "--asc-version",
                    "1.2.3",
                    "--repository",
                    "tisfeng/Easydict",
                    "--remote",
                    "origin",
                    "--dev-branch",
                    "dev",
                    "--main-branch",
                    "main",
                ]
            )
            self.assertTrue((asc_dir / "manifests" / f"{run_id}.json").is_file())
            self.assertIn(f"{attempt_id}|3.0.0|beta|auto|0|error|", recovered.stdout)

            # P3#1: Bash 3.2 FD closing pattern `{ exec 6>&-; } 2>/dev/null || true` preserves live stderr through tee!
            log_file = tmp / "live.log"
            fd_test = run(
                [
                    "/bin/bash",
                    "-c",
                    'set -euo pipefail; { exec 6>&-; } 2>/dev/null || true; { exec 8>&-; } 2>/dev/null || true; exec 2> >(tee -a "$1" >&2); echo "live-err-line" >&2',
                    "bash",
                    str(log_file),
                ]
            )
            time.sleep(0.05)
            self.assertIn("live-err-line", fd_test.stderr)
            self.assertIn("live-err-line", log_file.read_text(encoding="utf-8"))

    def test_p1_2_publish_release_rechecks_draft_before_and_after_patch(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory)
            fx = setup_git_publish_fixture(tmp, version="8.0.0", build="100")
            repo: Path = fx["repository"]  # type: ignore[assignment]
            release_dir: Path = fx["release_dir"]  # type: ignore[assignment]
            release_worktree: Path = fx["release_worktree"]  # type: ignore[assignment]
            env: dict[str, str] = fx["env"]  # type: ignore[assignment]
            state_dir = release_dir / "state"
            artifact_dir = release_dir / "artifacts"

            run([str(BRANCH_SYNC), "push-version"], cwd=repo, env=env)
            run([str(PUBLISH_GIT), "prepare"], cwd=repo, env=env)
            (release_dir / "appcast").mkdir(parents=True, exist_ok=True)
            shutil.copy2(release_worktree / "appcast.xml", release_dir / "appcast/appcast.xml")
            (state_dir / "channel-transition.env").write_text(
                "RELEASE_TRANSITION_VERSION=8.0.0\nRELEASE_TRANSITION_CHANNEL=beta\nRELEASE_PREVIOUS_BETA_VERSION=\n",
                encoding="utf-8",
            )
            (artifact_dir / "Easydict.dmg").write_bytes(b"dmg-payload")
            zip_sha = hashlib.sha256((artifact_dir / "Easydict.zip").read_bytes()).hexdigest()
            dmg_sha = hashlib.sha256((artifact_dir / "Easydict.dmg").read_bytes()).hexdigest()
            (artifact_dir / "SHA256SUMS.txt").write_text(
                f"{zip_sha}  Easydict.zip\n{dmg_sha}  Easydict.dmg\n", encoding="utf-8"
            )
            notes_path = release_dir / "release-notes.md"
            notes_body = (release_worktree / "changelog/8.0.0.md").read_text(encoding="utf-8")
            notes_path.write_text(notes_body, encoding="utf-8")

            bin_dir = tmp / "bin"
            bin_dir.mkdir()
            calls_log = tmp / "gh-calls.log"
            mode_file = tmp / "gh-mode.txt"
            view_count_file = tmp / "gh-count.txt"
            fake_gh = bin_dir / "gh"
            fake_gh.write_text(
                "#!/usr/bin/env python3\n"
                "import json, os, pathlib, sys\n"
                "args = sys.argv[1:]\n"
                "pathlib.Path(os.environ['GH_CALLS']).open('a').write(' '.join(args) + '\\n')\n"
                "mode = pathlib.Path(os.environ['GH_MODE']).read_text().strip()\n"
                "cnt_p = pathlib.Path(os.environ['GH_COUNT'])\n"
                "cnt = int(cnt_p.read_text()) if cnt_p.exists() else 0\n"
                "base_snap = json.loads(pathlib.Path(os.environ['GH_SNAP']).read_text())\n"
                "if args[:2] == ['release', 'view']:\n"
                "    cnt += 1\n"
                "    cnt_p.write_text(str(cnt))\n"
                "    snap = dict(base_snap)\n"
                "    if mode == 'id_drift_before_patch' and cnt >= 2:\n"
                "        snap['databaseId'] = 202\n"
                "    elif mode == 'post_patch_still_draft' and cnt >= 3:\n"
                "        snap['isDraft'] = True\n"
                "    elif mode == 'post_patch_id_mismatch' and cnt >= 3:\n"
                "        snap['databaseId'] = 999\n"
                "    print(json.dumps(snap))\n"
                "    raise SystemExit(0)\n"
                "raise SystemExit(0)\n",
                encoding="utf-8",
            )
            fake_gh.chmod(0o755)
            snap_file = tmp / "snap.json"
            base_snap = {
                "databaseId": 101,
                "tagName": "8.0.0",
                "isDraft": True,
                "isPrerelease": True,
                "url": "https://github.com/tisfeng/Easydict/releases/tag/8.0.0",
                "name": "8.0.0",
                "body": notes_body,
                "assets": [
                    {"name": "Easydict.zip", "state": "uploaded", "size": (artifact_dir / "Easydict.zip").stat().st_size, "contentType": "application/zip", "digest": f"sha256:{zip_sha}"},
                    {"name": "Easydict.dmg", "state": "uploaded", "size": (artifact_dir / "Easydict.dmg").stat().st_size, "contentType": "application/x-apple-diskimage", "digest": f"sha256:{dmg_sha}"},
                    {"name": "SHA256SUMS.txt", "state": "uploaded", "size": (artifact_dir / "SHA256SUMS.txt").stat().st_size, "contentType": "text/plain; charset=utf-8", "digest": "sha256:" + hashlib.sha256((artifact_dir / "SHA256SUMS.txt").read_bytes()).hexdigest()},
                ],
            }
            snap_file.write_text(json.dumps(base_snap), encoding="utf-8")
            pub_env = dict(
                env,
                PATH=f"{bin_dir}:{env['PATH']}",
                GH_CALLS=str(calls_log),
                GH_MODE=str(mode_file),
                GH_COUNT=str(view_count_file),
                GH_SNAP=str(snap_file),
            )

            # Case A: ID changed during verify-baseline -> abort BEFORE PATCH!
            mode_file.write_text("id_drift_before_patch", encoding="utf-8")
            drift = run([str(SCRIPTS / "release-github.sh"), "publish"], cwd=repo, env=pub_env, check=False)
            self.assertNotEqual(drift.returncode, 0)
            self.assertIn("GitHub Release ID changed (101 -> 202)", drift.stderr)
            self.assertNotIn("PATCH", calls_log.read_text(encoding="utf-8"))

            # Case B: post-PATCH still draft -> fails!
            calls_log.unlink(missing_ok=True)
            view_count_file.unlink(missing_ok=True)
            (state_dir / "active-publication.json").unlink(missing_ok=True)
            mode_file.write_text("post_patch_still_draft", encoding="utf-8")
            still_draft = run([str(SCRIPTS / "release-github.sh"), "publish"], cwd=repo, env=pub_env, check=False)
            self.assertNotEqual(still_draft.returncode, 0)
            self.assertIn("remained in Draft state after PATCH", still_draft.stderr)

            # Case C: already-public recovery checks published-release.json release_id & preserves initial_channel!
            (state_dir / "active-publication.json").unlink(missing_ok=True)
            mode_file.write_text("normal", encoding="utf-8")
            public_snap = dict(base_snap, isDraft=False)
            snap_file.write_text(json.dumps(public_snap), encoding="utf-8")
            (state_dir / "published-release.json").write_text(
                json.dumps({"repository": "tisfeng/Easydict", "version": "8.0.0", "release_id": 999, "initial_channel": "beta"}),
                encoding="utf-8",
            )
            bad_rec = run([str(SCRIPTS / "release-github.sh"), "publish"], cwd=repo, env=pub_env, check=False)
            self.assertNotEqual(bad_rec.returncode, 0)
            self.assertIn("conflicts with recorded published-release evidence", bad_rec.stderr)

            (state_dir / "published-release.json").write_text(
                json.dumps({"repository": "tisfeng/Easydict", "version": "8.0.0", "release_id": 101, "initial_channel": "stable"}),
                encoding="utf-8",
            )
            run([str(SCRIPTS / "release-github.sh"), "publish"], cwd=repo, env=pub_env)
            recovered_ev = json.loads((state_dir / "published-release.json").read_text(encoding="utf-8"))
            self.assertEqual(recovered_ev["initial_channel"], "stable")

    def test_p2_2_p2_3_notes_sync_journal_status_and_branch_drift(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory)
            repo = tmp / "repo"
            run(["git", "init", "-b", "main", str(repo)])
            configure_repo(repo)
            notes_path = repo / "changelog/2.80.0.md"
            notes_path.parent.mkdir(parents=True)
            notes_path.write_text("## What's Changed\n\n* item\n", encoding="utf-8")
            run(["git", "add", "."], cwd=repo)
            run(["git", "commit", "-m", "notes"], cwd=repo)
            run(["git", "branch", "dev"], cwd=repo)
            head_sha = run(["git", "rev-parse", "HEAD"], cwd=repo).stdout.strip()

            state_path = tmp / "notes-sync.json"
            state_path.write_text(json.dumps({"status": "bogus"}), encoding="utf-8")
            with self.assertRaisesRegex(release_notes_sync.NotesSyncError, "unknown status"):
                release_notes_sync.read_existing_state(state_path)

            # Preview does NOT overwrite an existing preview journal.
            existing_preview = {"status": "preview", "release_id": 777, "notes_sha256": "preserve-me"}
            state_path.write_text(json.dumps(existing_preview), encoding="utf-8")
            fake_snap = {"branch": "main", "head": head_sha, "appcast_sha": "s", "appcast_content": b"<rss/>", "appcast_content_sha256": "h"}
            prev_args = release_notes_sync.argparse.Namespace(version="2.80.0", repo="tisfeng/Easydict", notes_file=notes_path, state=state_path, execute=False)
            prev_cwd = os.getcwd()
            os.chdir(repo)
            try:
                with (
                    patch.dict(os.environ, {"RELEASE_SOURCE_ROOT": str(repo)}),
                    patch.object(release_notes_sync, "fetch_release", return_value=({"id": 9, "tag_name": "2.80.0", "draft": False, "prerelease": True, "body": "old"}, "9")),
                    patch.object(release_notes_sync, "fetch_branch_snapshot", side_effect=lambda _r, b: dict(fake_snap, branch=b)),
                    patch.object(release_notes_sync, "build_preview", return_value={"version": "2.80.0"}),
                ):
                    release_notes_sync.sync_notes(prev_args)
            finally:
                os.chdir(prev_cwd)
            self.assertEqual(json.loads(state_path.read_text(encoding="utf-8")), existing_preview)

            # 2-branch push MUST unconditionally re-check remote main & dev heads before updating Release.
            state_path.unlink()
            exec_args = release_notes_sync.argparse.Namespace(version="2.80.0", repo="tisfeng/Easydict", notes_file=notes_path, state=state_path, execute=True)
            new_main = "b" * 40
            new_dev = "c" * 40
            main_calls = 0

            def fake_fetch_snapshot(_repo: str, branch: str) -> dict[str, Any]:
                nonlocal main_calls
                if branch == "main":
                    main_calls += 1
                    # Initial snapshot -> old; post-push drift check (2nd call) -> drifted!
                    return dict(fake_snap, branch="main", head="1" * 40 if main_calls == 1 else "9" * 40)
                return dict(fake_snap, branch=branch, head=head_sha)

            os.chdir(repo)
            try:
                with (
                    patch.dict(os.environ, {"RELEASE_SOURCE_ROOT": str(repo)}),
                    patch.object(release_notes_sync, "fetch_release", return_value=({"id": 9, "tag_name": "2.80.0", "draft": False, "prerelease": True, "body": "old"}, "9")),
                    patch.object(release_notes_sync, "fetch_branch_snapshot", side_effect=fake_fetch_snapshot),
                    patch.object(release_notes_sync, "build_preview", return_value={"version": "2.80.0", "release_update_required": True, "rendered_appcast": {"main": "sha-m", "dev": "sha-d"}, "branch_targets": {}}),
                    patch.object(release_notes_sync, "validate_origin_repository"),
                    patch.object(release_notes_sync, "prepare_git_sync", return_value={"temporary_worktrees": [], "new_heads": {"main": new_main, "dev": new_dev}, "remote_main_updated": True, "remote_dev_updated": True, "local_main_updated": False, "local_dev_updated": False}),
                    patch.object(release_notes_sync, "validate_local_fast_forward"),
                    patch.object(release_notes_sync, "fetch_git_branches"),
                    patch.object(release_notes_sync, "verify_fetched_heads"),
                    patch.object(release_notes_sync, "push_branches"),
                    patch.object(release_notes_sync, "update_local_branch", return_value="unchanged"),
                    patch.object(release_notes_sync, "update_release_body") as mock_update_release,
                ):
                    with self.assertRaisesRegex(release_notes_sync.NotesSyncError, "drifted .* before updating Release"):
                        release_notes_sync.sync_notes(exec_args)
                    mock_update_release.assert_not_called()
            finally:
                os.chdir(prev_cwd)
            saved_err_state = json.loads(state_path.read_text(encoding="utf-8"))
            self.assertEqual(saved_err_state["status"], "failed")

    def test_p2_4_p2_5_issues_url_cursor_and_final_marker_verification(self) -> None:
        # load_published_release rejects wrong tag URL.
        bad_rel = {"databaseId": 55, "tagName": "2.90.0", "isDraft": False, "isPrerelease": False, "url": "https://github.com/tisfeng/Easydict/releases/tag/other", "body": "notes"}
        with patch.object(release_issues, "run_json", return_value=bad_rel):
            with self.assertRaisesRegex(release_issues.ReleaseIssueError, "does not match expected tag URL"):
                release_issues.load_published_release("tisfeng/Easydict", "2.90.0")

        # Event-ID cursor ignores same-second prior close/reopen events (id <= before_event_id).
        prior_same_sec = [
            [{"id": 99, "event": "closed", "created_at": "2026-12-06T01:00:00Z"}],
            [{"id": 100, "event": "reopened", "created_at": "2026-12-06T01:00:00Z"}],
        ]
        with patch.object(release_issues, "fetch_issue_events", return_value=prior_same_sec[0] + prior_same_sec[1]):
            self.assertFalse(release_issues.was_closed_after_request_and_reopened("tisfeng/Easydict", 10, "2026-12-06T01:00:00Z", before_event_id=100))

        # Final verification fails if Issue marker comment disappeared or changed ID after posting.
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory)
            cand_p = tmp / "cand.json"
            dec_p = tmp / "dec.json"
            plan_p = tmp / "plan.json"
            sum_p = tmp / "sum.md"
            state_p = tmp / "state.json"
            issue_open = {
                "number": 1201, "title": "Bug", "body": "", "state": "open", "state_reason": None,
                "url": "https://github.com/tisfeng/Easydict/issues/1201", "author": "u", "created_at": "2026-08-01T00:00:00Z", "updated_at": "2026-08-01T00:00:00Z", "closed_at": None, "labels": [],
                "comments": [{"id": 7, "author": "tisfeng", "body": release_issues.marker_for("2.90.0", "issue", 1201), "created_at": "2026-08-02T00:00:00Z", "url": "u/7"}],
            }
            issue_closed_no_marker = dict(issue_open, state="closed", state_reason="completed", comments=[])
            cand_d = {
                "schema_version": 3, "repository": "tisfeng/Easydict", "version": "2.90.0", "generated_at": "2026-08-02T00:00:00Z",
                "provenance": {"release_id": 42, "initial_channel": "beta", "body_sha256": "deadbeef" * 8},
                "prs": [{"number": 1212, "title": "T", "body": "Fixes #1201", "merged_at": "2026-08-01T00:00:00Z", "url": "https://github.com/tisfeng/Easydict/pull/1212", "commits": [], "files": [], "references": []}],
                "candidates": [{"issue_number": 1201, "source_prs": [1212], "references": [], "issue": issue_open}],
            }
            cand_d["source_sha256"] = release_issues.stable_hash(cand_d)
            dec_d = {
                "schema_version": 3, "source_sha256": cand_d["source_sha256"],
                "decisions": [{"issue_number": 1201, "source_prs": [1212], "associations": [{"pr_number": 1212, "relationship": "fixes", "evidence": [{"url": "https://github.com/tisfeng/Easydict/pull/1212", "summary": "Fixes #1201"}]}], "resolution": "resolved", "language": "en", "outcome": "fixed", "negative_evidence": [], "reason": "r"}],
            }
            cand_p.write_text(json.dumps(cand_d), encoding="utf-8")
            dec_p.write_text(json.dumps(dec_d), encoding="utf-8")
            args = release_issues.argparse.Namespace(
                repo="tisfeng/Easydict", version="2.90.0", channel="beta", candidates=cand_p, decisions=dec_p,
                plan=plan_p, summary=sum_p, state=state_p, release_json=None, execute=True,
                published_evidence=None, notes_sync_state=None, appcast_file=None, promotion_transition=None,
                trusted_author=[], git_dir=None, release_ref=None,
            )
            issue_seq = [issue_open, issue_open, issue_closed_no_marker, issue_closed_no_marker]
            with (
                patch.dict(os.environ, {"RELEASE_SOURCE_ROOT": str(tmp)}),
                patch.object(release_issues, "resolve_authenticated_actor", return_value="tisfeng"),
                patch.object(release_issues, "load_published_release", return_value={"database_id": 42, "tag_name": "2.90.0", "url": "https://github.com/tisfeng/Easydict/releases/tag/2.90.0", "name": "2.90.0", "channel": "beta", "body_sha256": "deadbeef" * 8}),
                patch.object(release_issues, "fetch_issue", side_effect=lambda _r, _n: issue_seq.pop(0)),
                patch.object(release_issues, "fetch_issue_events", return_value=[]),
                patch.object(release_issues, "run_command"),
            ):
                with self.assertRaisesRegex(release_issues.ReleaseIssueError, "missing or untrusted on final verification"):
                    release_issues.apply_command(args)

    def test_p2_6_p2_7_p2_8_ancestor_main_guard_sync_dev_and_staged_tools(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory)
            remote_bare = tmp / "origin.git"
            repo = tmp / "repo"
            run(["git", "init", "--bare", str(remote_bare)])
            run(["git", "clone", str(remote_bare), str(repo)])
            run(["git", "checkout", "-b", "main"], cwd=repo)
            configure_repo(repo)
            (repo / "README.md").write_text("base\n", encoding="utf-8")
            (repo / "appcast.xml").write_text("<rss/>", encoding="utf-8")
            run(["git", "add", "."], cwd=repo)
            run(["git", "commit", "-m", "main-base"], cwd=repo)
            main_base = run(["git", "rev-parse", "HEAD"], cwd=repo).stdout.strip()
            run(["git", "push", "-u", "origin", "main"], cwd=repo)

            # Advance remote main with a disallowed non-allowlist file (appcast_head == main_base is ancestor of remote_main!).
            (repo / "sneaky.txt").write_text("x\n", encoding="utf-8")
            run(["git", "add", "sneaky.txt"], cwd=repo)
            run(["git", "commit", "-m", "other-main-change"], cwd=repo)
            run(["git", "push", "origin", "main"], cwd=repo)
            remote_main_new = run(["git", "rev-parse", "HEAD"], cwd=repo).stdout.strip()
            run(["git", "reset", "--hard", main_base], cwd=repo)
            run(["git", "checkout", "-b", "dev"], cwd=repo)
            run(["git", "push", "-u", "origin", "dev"], cwd=repo)

            # P2#8: resolve_generate_appcast fails closed when RELEASE_VERSION_COMMIT is set and .staged-commit is missing!
            release_dir = repo / ".tmp/release/9.1.0"
            (release_dir / "state").mkdir(parents=True)
            (release_dir / "tools/sparkle").mkdir(parents=True)
            (release_dir / "tools/sparkle/generate_appcast").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            (release_dir / "tools/sparkle/generate_appcast").chmod(0o755)
            (release_dir / "state/release.env").write_text(
                f"RELEASE_SAVED_VERSION=9.1.0\nRELEASE_SAVED_BUILD=200\nRELEASE_SAVED_CHANNEL=beta\nRELEASE_VERSION_COMMIT={main_base}\n",
                encoding="utf-8",
            )
            env = dict(
                os.environ,
                RELEASE_SOURCE_ROOT=str(repo),
                VERSION="9.1.0",
                CHANNEL="beta",
                DRAFT_MODE="normal",
                RELEASE_REPOSITORY="tisfeng/Easydict",
            )
            install_git_remote_shim(tmp, env)
            missing_marker = run(
                ["/bin/bash", "-c", 'source "$1"; ensure_release_layout; load_release_metadata; resolve_generate_appcast', "bash", str(COMMON)],
                cwd=repo,
                env=env,
                check=False,
            )
            self.assertNotEqual(missing_marker.returncode, 0)
            self.assertIn("staged Sparkle tools lack .staged-commit provenance marker", missing_marker.stderr)

            # P2#6: check_diff_allowlist_and_appcast_ceiling enforces diff allowlist on ancestor remote main!
            ancestor_bad = run(
                [
                    "/bin/bash",
                    "-c",
                    'set -euo pipefail; source "$1"; ensure_release_layout; load_release_metadata; eval "$(sed -n "/^check_diff_allowlist_and_appcast_ceiling()/,/^}/p" "$2")"; check_diff_allowlist_and_appcast_ceiling "$3" "$4" 0',
                    "bash",
                    str(COMMON),
                    str(PUBLISH_GIT),
                    main_base,
                    "origin/main",
                ],
                cwd=repo,
                env=env,
                check=False,
            )
            self.assertNotEqual(ancestor_bad.returncode, 0)
            self.assertIn("non-reconcilable changes", ancestor_bad.stderr)

            # P2#7: sync-dev rejects saved checkpoint when origin/main moved AND merges newer origin/dev into saved source anchor!
            anchor_sha = main_base
            run(["git", "update-ref", "refs/easydict-release/9.1.0/source", anchor_sha], cwd=repo)
            # First test remote/main drift vs saved remote_main_commit.
            stale_main = run(
                [
                    "/bin/bash",
                    "-c",
                    'source "$1"; ensure_release_layout; write_release_source_metadata "$2" "$2" "$3" manual "$2"; exec "$4" sync-dev',
                    "bash",
                    str(COMMON),
                    anchor_sha,
                    main_base,
                    str(BRANCH_SYNC),
                ],
                cwd=repo,
                env=env,
                check=False,
            )
            self.assertNotEqual(stale_main.returncode, 0)
            self.assertIn("remote main moved", stale_main.stderr)

            # Now write matching remote_main_new, advance origin/dev, and verify sync-dev merges newer origin/dev on top of saved anchor!
            dev_work = tmp / "dev-work"
            run(["git", "clone", "-b", "dev", str(remote_bare), str(dev_work)])
            configure_repo(dev_work)
            (dev_work / "dev-only.txt").write_text("newer\n", encoding="utf-8")
            run(["git", "add", "dev-only.txt"], cwd=dev_work)
            run(["git", "commit", "-m", "newer-dev"], cwd=dev_work)
            run(["git", "push", "origin", "dev"], cwd=dev_work)
            newer_dev = run(["git", "rev-parse", "HEAD"], cwd=dev_work).stdout.strip()
            run(
                [
                    "/bin/bash",
                    "-c",
                    'source "$1"; ensure_release_layout; write_release_source_metadata "$2" "$2" "$3" manual "$2"',
                    "bash",
                    str(COMMON),
                    anchor_sha,
                    remote_main_new,
                ],
                cwd=repo,
                env=env,
            )
            run([str(BRANCH_SYNC), "sync-dev"], cwd=repo, env=env)
            updated_anchor = run(["git", "rev-parse", "refs/easydict-release/9.1.0/source"], cwd=repo).stdout.strip()
            run(["git", "merge-base", "--is-ancestor", newer_dev, updated_anchor], cwd=repo)


class ReleaseRound3AuditRegressionTests(unittest.TestCase):
    def test_p1_promoted_beta_replay_and_interrupted_cleanup_resume(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory) / "repo"
            run(["git", "init", "-b", "dev", str(repo)])
            configure_repo(repo)
            (repo / ".gitignore").write_text(".tmp/\n", encoding="utf-8")
            (repo / "README.md").write_text("hi\n", encoding="utf-8")
            run(["git", "add", "."], cwd=repo)
            run(["git", "commit", "-m", "init"], cwd=repo)

            version = "3.10.0"
            release_root = repo / ".tmp/release"
            vdir = release_root / version
            state_dir = vdir / "state"
            followup_dir = state_dir / "issue-followup"
            asc_dir = release_root / "asc"
            runs_dir = asc_dir / "runs"
            manifests_dir = asc_dir / "manifests"
            followup_dir.mkdir(parents=True)
            runs_dir.mkdir(parents=True)
            manifests_dir.mkdir(parents=True)

            wt = vdir / "worktree"
            run(["git", "worktree", "add", "-b", f"release/sync-{version}", str(wt), "HEAD"], cwd=repo)
            wf = (asc_dir / f"asc-workflow-{version}-1.json").resolve()
            wf.write_text('{"name":"publish"}\n', encoding="utf-8")
            (vdir / "attempt.env").write_text("RELEASE_ATTEMPT_ID=att-promo\n", encoding="utf-8")
            (state_dir / "published-release.json").write_text(
                json.dumps({"repository": "tisfeng/Easydict", "version": version, "release_id": 778, "initial_channel": "beta", "channel": "stable"}),
                encoding="utf-8",
            )
            candidates_payload = {"schema_version": 3, "repository": "tisfeng/Easydict", "version": version, "generated_at": "2026-12-06T00:00:00Z", "prs": [], "candidates": []}
            candidates_payload["source_sha256"] = release_issues.stable_hash(candidates_payload)
            decisions_payload = {"schema_version": 3, "source_sha256": candidates_payload["source_sha256"], "decisions": []}
            plan_payload = {
                "schema_version": 3,
                "repository": "tisfeng/Easydict",
                "version": version,
                "channel": "stable",
                "initial_channel": "beta",
                "source_sha256": candidates_payload["source_sha256"],
                "decision_sha256": release_issues.stable_hash(decisions_payload),
                "release": {"database_id": 778, "url": f"https://github.com/tisfeng/Easydict/releases/tag/{version}", "name": version, "channel": "stable"},
                "items": [],
                "audit": [],
                "unresolved_related": [],
                "pr_notifications": [],
                "executed": True,
            }
            plan_payload["plan_sha256"] = release_issues.stable_hash(plan_payload)
            (followup_dir / "candidates.json").write_text(json.dumps(candidates_payload), encoding="utf-8")
            (followup_dir / "decisions.json").write_text(json.dumps(decisions_payload), encoding="utf-8")
            (followup_dir / "plan.json").write_text(json.dumps(plan_payload), encoding="utf-8")
            (followup_dir / "actions.json").write_text(json.dumps({"issues": {}, "prs": {}}), encoding="utf-8")

            run_id = "publish-20261206-778"
            (runs_dir / f"{run_id}.json").write_text(
                json.dumps(
                    {
                        "run_id": run_id,
                        "workflow": "publish",
                        "status": "ok",
                        "created_at": "2026-12-06T01:00:00Z",
                        "workflow_file": str(wf),
                        "params": {"VERSION": version, "CHANNEL": "beta", "DRAFT_MODE": "normal", "BUILD_NUMBER": "", "FORCE_CLEAN": "0"},
                        "steps": {"s1": {"name": "verify_remote_release", "status": "ok"}, "s2": {"name": "cleanup_release_worktree", "status": "ok"}},
                    }
                ),
                encoding="utf-8",
            )
            (manifests_dir / f"{run_id}.json").write_text(
                json.dumps(
                    {
                        "run_id": run_id,
                        "version": version,
                        "workflow": "publish",
                        "channel": "beta",
                        "draft_mode": "normal",
                        "build_number": "",
                        "force_clean": "0",
                        "attempt_id": "att-promo",
                        "workflow_file": str(wf),
                        "workflow_sha256": release_manifest.file_sha256(wf),
                        "tooling_sha256": "unused",
                        "asc_version": "1.0.0",
                        "source_root": str(repo.resolve()),
                        "repository": "tisfeng/Easydict",
                        "remote": "origin",
                        "dev_branch": "dev",
                        "main_branch": "main",
                    }
                ),
                encoding="utf-8",
            )

            # Simulate crash BEFORE cleanup_completed=True after saving promoted beta receipt (initial_channel=beta, channel=stable).
            with patch.dict(os.environ, {"RELEASE_SOURCE_ROOT": str(repo)}), patch.object(
                release_completion, "run_locked", side_effect=RuntimeError("interrupted before cleanup")
            ):
                with self.assertRaises(RuntimeError):
                    release_completion.complete(run_id, "tisfeng/Easydict")
            receipt_path = asc_dir / "completion" / f"{run_id}.json"
            receipt = json.loads(receipt_path.read_text(encoding="utf-8"))
            self.assertEqual(receipt["initial_channel"], "beta")
            self.assertEqual(receipt["channel"], "stable")

            # Also simulate partial interrupted cleanup that already removed attempt.env while cleanup/<v>.json exists!
            (asc_dir / "cleanup").mkdir(parents=True)
            (asc_dir / "cleanup" / f"{version}.json").write_text(
                json.dumps(
                    {
                        "version": version,
                        "run_id": run_id,
                        "attempt_id": "att-promo",
                        "workflow": "publish",
                        "channel": "beta",
                        "draft_mode": "normal",
                        "build_number": "",
                        "force_clean": "0",
                        "repository": "tisfeng/Easydict",
                        "started_at": "2026-12-06T01:01:00+00:00",
                    }
                ),
                encoding="utf-8",
            )
            (vdir / "attempt.env").unlink()

            env = dict(os.environ, RELEASE_SOURCE_ROOT=str(repo))
            resumed = run(["python3", str(COMPLETION), run_id, "--repo", "tisfeng/Easydict"], env=env)
            self.assertIn("发布完成", resumed.stdout)
            self.assertFalse(vdir.exists())
            self.assertFalse((asc_dir / "cleanup" / f"{version}.json").exists())
            self.assertTrue(json.loads(receipt_path.read_text(encoding="utf-8"))["cleanup_completed"])

    def test_p2_1_p2_2_multi_launch_non_colliding_records_and_param_checks(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory) / "repo"
            scripts_dir = repo / ".agents/skills/release-easydict/scripts"
            scripts_dir.mkdir(parents=True)
            (scripts_dir / "s.sh").write_text("echo ok\n", encoding="utf-8")
            asc_dir = (repo / ".tmp/release/asc").resolve()
            (asc_dir / "runs").mkdir(parents=True)
            (asc_dir / "completion").mkdir(parents=True)
            vdir = repo / ".tmp/release/3.11.0"
            attempt_id = release_manifest.ensure_attempt_id(vdir, mode="fresh")

            wf_draft = (asc_dir / "asc-workflow-3.11.0-draft.json").resolve()
            wf_pub = (asc_dir / "asc-workflow-3.11.0-pub.json").resolve()
            wf_draft.write_text('{"name":"draft"}\n', encoding="utf-8")
            wf_pub.write_text('{"name":"publish"}\n', encoding="utf-8")

            for wf, wf_name, out_name in (
                (wf_draft, "draft", "spec-draft.json"),
                (wf_pub, "publish", "spec-pub.json"),
            ):
                run(
                    [
                        "python3", str(MANIFEST_SCRIPT), "prepare-launch",
                        "--output", str(asc_dir / out_name),
                        "--source-root", str(repo), "--script-dir", str(scripts_dir),
                        "--version", "3.11.0", "--workflow", wf_name,
                        "--channel", "beta", "--draft-mode", "normal",
                        "--build-number", "", "--force-clean", "0",
                        "--attempt-id", attempt_id, "--workflow-file", str(wf),
                        "--asc-version", "1.0.0", "--repository", "tisfeng/Easydict",
                        "--remote", "origin", "--dev-branch", "dev", "--main-branch", "main",
                    ]
                )
            # Distinct workflow files under the same attempt_id produce TWO non-overwriting launch records!
            draft_rec = release_manifest.launch_record_path_for(asc_dir, "3.11.0", wf_draft)
            pub_rec = release_manifest.launch_record_path_for(asc_dir, "3.11.0", wf_pub)
            self.assertNotEqual(draft_rec, pub_rec)
            self.assertTrue(draft_rec.is_file() and pub_rec.is_file())

            # Recover missing manifest for completed publish run via recover-launch!
            pub_run_id = "publish-20261206-901"
            (asc_dir / "runs" / f"{pub_run_id}.json").write_text(
                json.dumps(
                    {
                        "run_id": pub_run_id, "workflow": "publish", "status": "ok",
                        "workflow_file": str(wf_pub),
                        "params": {"VERSION": "3.11.0", "CHANNEL": "beta", "DRAFT_MODE": "normal", "BUILD_NUMBER": "", "FORCE_CLEAN": "0"},
                    }
                ),
                encoding="utf-8",
            )
            run(["python3", str(MANIFEST_SCRIPT), "recover-launch", "--source-root", str(repo), "--run-id", pub_run_id])
            manifest = json.loads((asc_dir / "manifests" / f"{pub_run_id}.json").read_text(encoding="utf-8"))
            self.assertEqual(manifest["workflow"], "publish")
            self.assertEqual(manifest["workflow_file"], str(wf_pub))

            # Completion rejects parameter drift (e.g. manifest force_clean != launch params) even if attempt_id matches.
            state_dir = vdir / "state"
            followup_dir = state_dir / "issue-followup"
            followup_dir.mkdir(parents=True)
            cand = {"schema_version": 3, "repository": "tisfeng/Easydict", "version": "3.11.0", "generated_at": "2026-12-06T00:00:00Z", "prs": [], "candidates": []}
            cand["source_sha256"] = release_issues.stable_hash(cand)
            dec = {"schema_version": 3, "source_sha256": cand["source_sha256"], "decisions": []}
            plan = {
                "schema_version": 3, "repository": "tisfeng/Easydict", "version": "3.11.0", "channel": "beta", "initial_channel": "beta",
                "source_sha256": cand["source_sha256"], "decision_sha256": release_issues.stable_hash(dec),
                "release": {"database_id": 1, "url": "https://github.com/tisfeng/Easydict/releases/tag/3.11.0", "name": "3.11.0", "channel": "beta"},
                "items": [], "audit": [], "unresolved_related": [], "pr_notifications": [], "executed": True,
            }
            plan["plan_sha256"] = release_issues.stable_hash(plan)
            (followup_dir / "candidates.json").write_text(json.dumps(cand), encoding="utf-8")
            (followup_dir / "decisions.json").write_text(json.dumps(dec), encoding="utf-8")
            (followup_dir / "plan.json").write_text(json.dumps(plan), encoding="utf-8")
            (followup_dir / "actions.json").write_text(json.dumps({"issues": {}, "prs": {}}), encoding="utf-8")
            manifest["force_clean"] = "1"
            (asc_dir / "manifests" / f"{pub_run_id}.json").write_text(json.dumps(manifest), encoding="utf-8")
            (asc_dir / "runs" / f"{pub_run_id}.json").write_text(
                json.dumps(
                    {
                        "run_id": pub_run_id, "workflow": "publish", "status": "ok",
                        "workflow_file": str(wf_pub),
                        "params": {"VERSION": "3.11.0", "CHANNEL": "beta", "DRAFT_MODE": "normal", "BUILD_NUMBER": "", "FORCE_CLEAN": "0"},
                        "steps": {"s1": {"name": "verify_remote_release", "status": "ok"}, "s2": {"name": "cleanup_release_worktree", "status": "ok"}},
                    }
                ),
                encoding="utf-8",
            )
            with self.assertRaisesRegex(release_completion.ReleaseIssueError, "manifest force_clean"):
                with patch.dict(os.environ, {"RELEASE_SOURCE_ROOT": str(repo)}):
                    release_completion.complete(pub_run_id, "tisfeng/Easydict")

    def test_p2_3_p2_4_p2_5_draft_swap_atomic_preview_and_utc_cursor(self) -> None:
        # P2#3: release-github.sh publish rejects a replacement Draft whose ID conflicts with pending published-release.json!
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory)
            fx = setup_git_publish_fixture(tmp, version="8.2.0", build="110")
            repo: Path = fx["repository"]  # type: ignore[assignment]
            release_dir: Path = fx["release_dir"]  # type: ignore[assignment]
            release_worktree: Path = fx["release_worktree"]  # type: ignore[assignment]
            env: dict[str, str] = fx["env"]  # type: ignore[assignment]
            state_dir = release_dir / "state"
            artifact_dir = release_dir / "artifacts"
            run([str(BRANCH_SYNC), "push-version"], cwd=repo, env=env)
            run([str(PUBLISH_GIT), "prepare"], cwd=repo, env=env)
            (release_dir / "appcast").mkdir(parents=True, exist_ok=True)
            shutil.copy2(release_worktree / "appcast.xml", release_dir / "appcast/appcast.xml")
            (state_dir / "channel-transition.env").write_text(
                "RELEASE_TRANSITION_VERSION=8.2.0\nRELEASE_TRANSITION_CHANNEL=beta\nRELEASE_PREVIOUS_BETA_VERSION=\n", encoding="utf-8"
            )
            (artifact_dir / "Easydict.dmg").write_bytes(b"dmg")
            zip_sha = hashlib.sha256((artifact_dir / "Easydict.zip").read_bytes()).hexdigest()
            dmg_sha = hashlib.sha256((artifact_dir / "Easydict.dmg").read_bytes()).hexdigest()
            (artifact_dir / "SHA256SUMS.txt").write_text(f"{zip_sha}  Easydict.zip\n{dmg_sha}  Easydict.dmg\n", encoding="utf-8")
            notes_body = (release_worktree / "changelog/8.2.0.md").read_text(encoding="utf-8")
            (release_dir / "release-notes.md").write_text(notes_body, encoding="utf-8")

            bin_dir = tmp / "bin"
            bin_dir.mkdir()
            fake_gh = bin_dir / "gh"
            fake_gh.write_text("#!/usr/bin/env python3\nimport os, pathlib, sys\nprint(pathlib.Path(os.environ['GH_SNAP']).read_text())\n", encoding="utf-8")
            fake_gh.chmod(0o755)
            snap_file = tmp / "snap.json"
            snap_file.write_text(
                json.dumps({"databaseId": 999, "tagName": "8.2.0", "isDraft": True, "isPrerelease": True, "url": "https://github.com/tisfeng/Easydict/releases/tag/8.2.0", "name": "8.2.0", "body": notes_body, "assets": []}),
                encoding="utf-8",
            )
            (state_dir / "published-release.json").write_text(
                json.dumps({"repository": "tisfeng/Easydict", "version": "8.2.0", "release_id": 101, "status": "publishing"}), encoding="utf-8"
            )
            pub_env = dict(env, PATH=f"{bin_dir}:{env['PATH']}", GH_SNAP=str(snap_file))
            swapped = run([str(SCRIPTS / "release-github.sh"), "publish"], cwd=repo, env=pub_env, check=False)
            self.assertNotEqual(swapped.returncode, 0)
            self.assertIn("conflicts with recorded published-release evidence", swapped.stderr)

            # release_lock.py active-publication set refuses changing release_id for the same version!
            lock_root = release_lock.resolve_lock_root(repo)
            run(["python3", str(LOCK_SCRIPT), "coordinator-run", "--source-root", str(repo), "--version", "8.2.0", "--action", "publish", "--global-publish", "--",
                 "python3", str(LOCK_SCRIPT), "active-publication", "set", "--source-root", str(repo), "--version", "8.2.0", "--payload-json", json.dumps({"version": "8.2.0", "status": "publishing", "release_id": 101})])
            swap_lock = run(
                ["python3", str(LOCK_SCRIPT), "coordinator-run", "--source-root", str(repo), "--version", "8.2.0", "--action", "publish", "--global-publish", "--",
                 "python3", str(LOCK_SCRIPT), "active-publication", "set", "--source-root", str(repo), "--version", "8.2.0", "--payload-json", json.dumps({"version": "8.2.0", "status": "publishing", "release_id": 999})],
                check=False,
            )
            self.assertNotEqual(swap_lock.returncode, 0)
            self.assertIn("already bound to Release ID 101", swap_lock.stderr)

            # P2#4: atomic create_preview_file_exclusive via temp + os.link
            p_path = tmp / "preview.json"
            self.assertTrue(release_notes_sync.create_preview_file_exclusive(p_path, {"status": "preview", "n": 1}))
            self.assertFalse(release_notes_sync.create_preview_file_exclusive(p_path, {"status": "preview", "n": 2}))
            self.assertEqual(json.loads(p_path.read_text(encoding="utf-8"))["n"], 1)

        # P2#5 / Round 4 P2#2: Legacy pending close without cursor ignores strictly earlier second (11:59:59Z -> False),
        # rejects overlapping same-second ambiguity (12:00:00Z -> ReleaseIssueError), and accepts later second (12:00:01Z -> True).
        earlier_events = [
            {"id": 10, "event": "closed", "created_at": "2026-12-06T11:59:59Z"},
            {"id": 11, "event": "reopened", "created_at": "2026-12-06T12:00:05Z"},
        ]
        with patch.object(release_issues, "fetch_issue_events", return_value=earlier_events):
            self.assertFalse(release_issues.was_closed_after_request_and_reopened("tisfeng/Easydict", 10, "2026-12-06T12:00:00.900000+00:00"))
        legacy_events = [
            {"id": 10, "event": "closed", "created_at": "2026-12-06T12:00:00Z"},
            {"id": 11, "event": "reopened", "created_at": "2026-12-06T12:00:05Z"},
        ]
        with patch.object(release_issues, "fetch_issue_events", return_value=legacy_events):
            with self.assertRaisesRegex(release_issues.ReleaseIssueError, "ambiguous same-second close/reopen"):
                release_issues.was_closed_after_request_and_reopened("tisfeng/Easydict", 10, "2026-12-06T12:00:00.900000+00:00")
        later_events = [
            {"id": 10, "event": "closed", "created_at": "2026-12-06T12:00:01Z"},
            {"id": 11, "event": "reopened", "created_at": "2026-12-06T12:00:05Z"},
        ]
        with patch.object(release_issues, "fetch_issue_events", return_value=later_events):
            self.assertTrue(release_issues.was_closed_after_request_and_reopened("tisfeng/Easydict", 10, "2026-12-06T12:00:00.900000+00:00"))

    def test_p2_6_p2_7_p2_8_renames_main_retry_local_dev_sync_and_missing_tools(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory)
            fx = setup_git_publish_fixture(tmp, version="8.3.0", build="120")
            repo: Path = fx["repository"]  # type: ignore[assignment]
            remote: Path = fx["remote"]  # type: ignore[assignment]
            env: dict[str, str] = fx["env"]  # type: ignore[assignment]
            release_dir: Path = fx["release_dir"]  # type: ignore[assignment]

            # P2#8: Phase 2 run with attempt.env/RELEASE_VERSION_COMMIT MUST fail closed when staged Sparkle executable is missing!
            (release_dir / "attempt.env").write_text("RELEASE_ATTEMPT_ID=att-83\n", encoding="utf-8")
            fake_path_bin = tmp / "path-bin"
            fake_path_bin.mkdir()
            (fake_path_bin / "generate_appcast").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            (fake_path_bin / "generate_appcast").chmod(0o755)
            no_staged = run(
                ["/bin/bash", "-c", 'source "$1"; ensure_release_layout; load_release_metadata; resolve_generate_appcast', "bash", str(COMMON)],
                cwd=repo,
                env=dict(env, PATH=f"{fake_path_bin}:{env['PATH']}"),
                check=False,
            )
            self.assertNotEqual(no_staged.returncode, 0)
            self.assertIn("staged Sparkle executable missing", no_staged.stderr)

            # P2#6 (Part 1): --no-renames catches protected file moved into changelog/*.md!
            main_work = tmp / "main-work"
            run(["git", "clone", "-b", "main", str(remote), str(main_work)])
            configure_repo(main_work)
            run(["git", "mv", "base.txt", "changelog/renamed.md"], cwd=main_work)
            run(["git", "commit", "-m", "rename protected file into changelog"], cwd=main_work)
            run(["git", "push", "origin", "main"], cwd=main_work)
            run(["git", "fetch", "origin", "main"], cwd=repo)
            rename_check = run(
                [
                    "/bin/bash", "-c",
                    'set -euo pipefail; source "$1"; ensure_release_layout; load_release_metadata; eval "$(sed -n "/^check_diff_allowlist_and_appcast_ceiling()/,/^}/p" "$2")"; check_diff_allowlist_and_appcast_ceiling "$3" "$4" 0',
                    "bash", str(COMMON), str(PUBLISH_GIT), fx["base_commit"], "origin/main",  # type: ignore[arg-type]
                ],
                cwd=repo, env=env, check=False,
            )
            self.assertNotEqual(rename_check.returncode, 0)
            self.assertIn("non-reconcilable changes", rename_check.stderr)

            # P2#7: First retry of dev-sync conflict integrates newer local dev commits!
            local_base = run(["git", "rev-parse", "refs/heads/dev"], cwd=repo).stdout.strip()
            remote_dev_base = run(["git", "rev-parse", "origin/dev"], cwd=repo).stdout.strip()
            main_head = run(["git", "rev-parse", "origin/main"], cwd=repo).stdout.strip()
            dev_sync_wt = release_dir / "dev-sync"
            run(["git", "worktree", "add", "--detach", str(dev_sync_wt), local_base], cwd=repo)
            (release_dir / "state/dev-sync.env").write_text(
                f"DEV_SYNC_VERSION=8.3.0\nDEV_SYNC_ATTEMPT_ID=manual\nDEV_SYNC_LOCAL_BASE={local_base}\nDEV_SYNC_REMOTE_DEV_BASE={remote_dev_base}\nDEV_SYNC_REMOTE_MAIN_BASE={main_head}\n",
                encoding="utf-8",
            )
            # Advance local dev AFTER dev-sync worktree was created!
            run(["git", "checkout", "dev"], cwd=repo)
            (repo / "local-fix.txt").write_text("v1\n", encoding="utf-8")
            run(["git", "add", "local-fix.txt"], cwd=repo)
            run(["git", "commit", "-m", "newer local dev during conflict"], cwd=repo)
            newer_local = run(["git", "rev-parse", "HEAD"], cwd=repo).stdout.strip()
            run([str(BRANCH_SYNC), "sync-dev"], cwd=repo, env=env)
            source_head = run(["git", "rev-parse", "refs/easydict-release/8.3.0/source"], cwd=repo).stdout.strip()
            run(["git", "merge-base", "--is-ancestor", newer_local, source_head], cwd=repo)
            run(["git", "push", "origin", "dev"], cwd=repo)

            # P2#6 (Part 2): reused publish-main-integration merges newer origin/main on real publish_git push!
            run(["git", "reset", "--hard", fx["base_commit"]], cwd=main_work)  # type: ignore[arg-type]
            run(["git", "push", "--force", "origin", "main"], cwd=main_work)
            run(["git", "fetch", "origin", "main"], cwd=repo)
            run([str(BRANCH_SYNC), "push-version"], cwd=repo, env=env)
            run([str(PUBLISH_GIT), "prepare"], cwd=repo, env=env)

            (main_work / "changelog/other1.md").write_text("c1\n", encoding="utf-8")
            run(["git", "add", "changelog/other1.md"], cwd=main_work)
            run(["git", "commit", "-m", "main c1"], cwd=main_work)
            run(["git", "push", "origin", "main"], cwd=main_work)
            run(["git", "fetch", "origin", "main"], cwd=repo)
            m1_sha = run(["git", "rev-parse", "HEAD"], cwd=main_work).stdout.strip()

            main_int_wt = release_dir / "publish-main-integration"
            run(["git", "worktree", "add", "--detach", str(main_int_wt), m1_sha], cwd=repo)
            # Advance main again with changelog/other2.md -> retry real `publish_git push`!
            (main_work / "changelog/other2.md").write_text("c2\n", encoding="utf-8")
            run(["git", "add", "changelog/other2.md"], cwd=main_work)
            run(["git", "commit", "-m", "main c2"], cwd=main_work)
            run(["git", "push", "origin", "main"], cwd=main_work)
            m2_sha = run(["git", "rev-parse", "HEAD"], cwd=main_work).stdout.strip()

            run([str(PUBLISH_GIT), "push"], cwd=repo, env=env)
            run(["git", "fetch", "origin", "main"], cwd=repo)
            published_main = run(["git", "rev-parse", "origin/main"], cwd=repo).stdout.strip()
            run(["git", "merge-base", "--is-ancestor", m2_sha, published_main], cwd=repo)
            run(["git", "merge-base", "--is-ancestor", fx["appcast_commit"], published_main], cwd=repo)  # type: ignore[arg-type]


class ReleaseRound4AuditRegressionTests(unittest.TestCase):
    def test_p1_cleanup_deletion_inventory_handles_missing_workflow_and_orphaned_manifest(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory) / "repo"
            run(["git", "init", "-b", "dev", str(repo)])
            configure_repo(repo)
            (repo / ".gitignore").write_text(".tmp/\n", encoding="utf-8")
            (repo / "README.md").write_text("hi\n", encoding="utf-8")
            run(["git", "add", "."], cwd=repo)
            run(["git", "commit", "-m", "init"], cwd=repo)

            version = "3.20.0"
            release_root = (repo / ".tmp/release").resolve()
            asc_dir = release_root / "asc"
            (asc_dir / "manifests").mkdir(parents=True)
            (asc_dir / "cleanup").mkdir(parents=True)
            (asc_dir / "completion").mkdir(parents=True)
            (asc_dir / "launches").mkdir(parents=True)

            run_id = "publish-20261206-888"
            wf = asc_dir / f"asc-workflow-{version}-1.json"
            manifest = asc_dir / "manifests" / f"{run_id}.json"
            launch = asc_dir / "launches" / f"{version}-wf1.json"
            manifest.write_text(json.dumps({"run_id": run_id, "version": version, "workflow_file": str(wf)}), encoding="utf-8")
            launch.write_text(json.dumps({"version": version}), encoding="utf-8")

            # Simulate crash DURING ASC deletion: version_dir, run_file, and wf are ALREADY deleted,
            # while orphaned manifest + launch + cleanup marker (with deleting_asc=True & inventory) remain!
            (asc_dir / "cleanup" / f"{version}.json").write_text(
                json.dumps(
                    {
                        "version": version,
                        "run_id": run_id,
                        "attempt_id": "att-inv",
                        "workflow": "publish",
                        "channel": "beta",
                        "draft_mode": "normal",
                        "build_number": "",
                        "force_clean": "0",
                        "repository": "tisfeng/Easydict",
                        "deleting_asc": True,
                        "deletion_inventory": {
                            "manifests": [str(manifest)],
                            "launches": [str(launch)],
                            "workflows": [str(wf)],
                            "runs": [str(asc_dir / "runs" / f"{run_id}.json")],
                        },
                        "started_at": "2026-12-06T01:01:00+00:00",
                    }
                ),
                encoding="utf-8",
            )
            receipt_path = asc_dir / "completion" / f"{run_id}.json"
            receipt_path.write_text(
                json.dumps(
                    {
                        "schema_version": 2,
                        "run_id": run_id,
                        "version": version,
                        "initial_channel": "beta",
                        "channel": "stable",
                        "launch_params": {"channel": "beta", "draft_mode": "normal", "build_number": "", "force_clean": "0"},
                        "repository": "tisfeng/Easydict",
                        "url": f"https://github.com/tisfeng/Easydict/releases/tag/{version}",
                        "title": version,
                        "notes": f"changelog/{version}.md",
                        "summary": "ok",
                        "cleanup_completed": False,
                    }
                ),
                encoding="utf-8",
            )
            env = dict(os.environ, RELEASE_SOURCE_ROOT=str(repo))
            resumed = run(["python3", str(COMPLETION), run_id, "--repo", "tisfeng/Easydict"], env=env)
            self.assertIn("发布完成", resumed.stdout)
            self.assertFalse(manifest.exists())
            self.assertFalse(launch.exists())
            self.assertFalse((asc_dir / "cleanup" / f"{version}.json").exists())
            self.assertTrue(json.loads(receipt_path.read_text(encoding="utf-8"))["cleanup_completed"])

    def test_p2_1_to_p2_5_id_preservation_ambiguous_utc_extra_commit_dev_sync_and_legacy_sparkle(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory)
            fx = setup_git_publish_fixture(tmp, version="8.4.0", build="130")
            repo: Path = fx["repository"]  # type: ignore[assignment]
            remote: Path = fx["remote"]  # type: ignore[assignment]
            env: dict[str, str] = fx["env"]  # type: ignore[assignment]
            release_dir: Path = fx["release_dir"]  # type: ignore[assignment]

            # P2#1: active-publication set preserves release_id when omitted and rejects malformed release_id.
            run(
                [
                    "python3", str(LOCK_SCRIPT), "coordinator-run",
                    "--source-root", str(repo), "--version", "8.4.0", "--action", "publish", "--global-publish", "--",
                    "python3", str(LOCK_SCRIPT), "active-publication", "set",
                    "--source-root", str(repo), "--version", "8.4.0",
                    "--payload-json", json.dumps({"version": "8.4.0", "status": "publishing", "release_id": 42}),
                ]
            )
            run(
                [
                    "python3", str(LOCK_SCRIPT), "coordinator-run",
                    "--source-root", str(repo), "--version", "8.4.0", "--action", "publish", "--global-publish", "--",
                    "python3", str(LOCK_SCRIPT), "active-publication", "set",
                    "--source-root", str(repo), "--version", "8.4.0",
                    "--payload-json", json.dumps({"version": "8.4.0", "status": "published-refs-pending"}),
                ]
            )
            bad_check = run(
                [
                    "python3", str(LOCK_SCRIPT), "active-publication", "check",
                    "--source-root", str(repo), "--version", "8.4.0", "--release-id", "99",
                ],
                check=False,
            )
            self.assertNotEqual(bad_check.returncode, 0)
            self.assertIn("already bound to Release ID 42", bad_check.stderr)
            malformed = run(
                [
                    "python3", str(LOCK_SCRIPT), "coordinator-run",
                    "--source-root", str(repo), "--version", "8.4.0", "--action", "publish", "--global-publish", "--",
                    "python3", str(LOCK_SCRIPT), "active-publication", "set",
                    "--source-root", str(repo), "--version", "8.4.0",
                    "--payload-json", json.dumps({"version": "8.4.0", "status": "publishing", "release_id": "bad"}),
                ],
                check=False,
            )
            self.assertNotEqual(malformed.returncode, 0)
            self.assertIn("must be a positive integer", malformed.stderr)

            # P2#2: legacy overlapping same-second close (12:00:00Z vs 12:00:00.100000+00:00) raises ReleaseIssueError instead of allowing re-close!
            overlap_events = [
                {"id": 10, "event": "closed", "created_at": "2026-12-06T12:00:00Z"},
                {"id": 11, "event": "reopened", "created_at": "2026-12-06T12:00:05Z"},
            ]
            with patch.object(release_issues, "fetch_issue_events", return_value=overlap_events):
                with self.assertRaisesRegex(release_issues.ReleaseIssueError, "ambiguous same-second close/reopen"):
                    release_issues.was_closed_after_request_and_reopened("tisfeng/Easydict", 10, "2026-12-06T12:00:00.100000+00:00")

            # P2#5: pre-Phase-2 legacy state (RELEASE_VERSION_COMMIT set, NO attempt.env/RELEASE_ATTEMPT_ID) still falls back to DerivedData cleanly!
            dd_bin = release_dir / "derived-data/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_appcast"
            dd_bin.parent.mkdir(parents=True)
            dd_bin.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            dd_bin.chmod(0o755)
            legacy_res = run(
                ["/bin/bash", "-c", 'source "$1"; ensure_release_layout; load_release_metadata; resolve_generate_appcast', "bash", str(COMMON)],
                cwd=repo,
                env=env,
            )
            self.assertEqual(Path(legacy_res.stdout.strip()).resolve(), dd_bin.resolve())

            # P2#4: Interrupted checkpoint advance (source ref > RELEASE_SOURCE_COMMIT, dev-sync absent) still recovers cleanly via sync-dev!
            local_head = run(["git", "rev-parse", "refs/heads/dev"], cwd=repo).stdout.strip()
            main_head = run(["git", "rev-parse", "origin/main"], cwd=repo).stdout.strip()
            run(
                [
                    "/bin/bash", "-c",
                    'source "$1"; ensure_release_layout; write_release_source_metadata "$2" "$2" "$3" att-84 "$2"',
                    "bash", str(COMMON), local_head, main_head,
                ],
                cwd=repo, env=env,
            )
            # Advance source ref 1 commit ahead of source.env (simulating crash before updating source.env), with dev-sync absent!
            adv_wt = tmp / "adv-wt"
            run(["git", "worktree", "add", "--detach", str(adv_wt), local_head], cwd=repo)
            configure_repo(adv_wt)
            (adv_wt / "empty-marker.txt").write_text("m\n", encoding="utf-8")
            run(["git", "add", "empty-marker.txt"], cwd=adv_wt)
            run(["git", "commit", "-m", "checkpoint advance"], cwd=adv_wt)
            adv_head = run(["git", "rev-parse", "HEAD"], cwd=adv_wt).stdout.strip()
            run(["git", "worktree", "remove", str(adv_wt)], cwd=repo)
            run(["git", "update-ref", "refs/easydict-release/8.4.0/source", adv_head], cwd=repo)
            # Also advance origin/dev so sync-dev exercises the dev-sync.env + worktree recovery path!
            dev_work = tmp / "dev-work"
            run(["git", "clone", "-b", "dev", str(remote), str(dev_work)])
            configure_repo(dev_work)
            (dev_work / "d2.txt").write_text("2\n", encoding="utf-8")
            run(["git", "add", "d2.txt"], cwd=dev_work)
            run(["git", "commit", "-m", "d2"], cwd=dev_work)
            run(["git", "push", "origin", "dev"], cwd=dev_work)
            d2_sha = run(["git", "rev-parse", "HEAD"], cwd=dev_work).stdout.strip()
            run(["git", "pull", "--ff-only", "origin", "dev"], cwd=repo)
            run([str(BRANCH_SYNC), "sync-dev"], cwd=repo, env=dict(env, RELEASE_ATTEMPT_ID="att-84"))
            final_src = run(["git", "rev-parse", "refs/easydict-release/8.4.0/source"], cwd=repo).stdout.strip()
            run(["git", "merge-base", "--is-ancestor", adv_head, final_src], cwd=repo)
            run(["git", "merge-base", "--is-ancestor", d2_sha, final_src], cwd=repo)

            # P2#3: Reused clean publish-main-integration with an extra commit modifying an unrelated file is rejected!
            run([str(BRANCH_SYNC), "push-version"], cwd=repo, env=env)
            run([str(PUBLISH_GIT), "prepare"], cwd=repo, env=env)
            main_work = tmp / "main-work"
            run(["git", "clone", "-b", "main", str(remote), str(main_work)])
            configure_repo(main_work)
            (main_work / "changelog/other.md").write_text("o\n", encoding="utf-8")
            run(["git", "add", "changelog/other.md"], cwd=main_work)
            run(["git", "commit", "-m", "main diverge"], cwd=main_work)
            run(["git", "push", "origin", "main"], cwd=main_work)
            run(["git", "fetch", "origin", "main"], cwd=repo)
            div_main = run(["git", "rev-parse", "origin/main"], cwd=repo).stdout.strip()

            main_int = release_dir / "publish-main-integration"
            run(["git", "worktree", "add", "--detach", str(main_int), div_main], cwd=repo)
            configure_repo(main_int)
            (main_int / "sneaky-extra.txt").write_text("sneaky\n", encoding="utf-8")
            run(["git", "add", "sneaky-extra.txt"], cwd=main_int)
            run(["git", "commit", "-m", "sneaky extra commit"], cwd=main_int)
            sneaky_push = run([str(PUBLISH_GIT), "push"], cwd=repo, env=env, check=False)
            self.assertNotEqual(sneaky_push.returncode, 0)
            self.assertIn("unapproved edits beyond remote main and frozen appcast commit", sneaky_push.stderr)

    def test_round5_inventory_ownership_mode_guard_and_standalone_staged_marker(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory)
            fx = setup_git_publish_fixture(tmp, version="8.5.0", build="140")
            repo: Path = fx["repository"]  # type: ignore[assignment]
            remote: Path = fx["remote"]  # type: ignore[assignment]
            env: dict[str, str] = fx["env"]  # type: ignore[assignment]
            release_dir: Path = fx["release_dir"]  # type: ignore[assignment]

            # Round 5 P2#1: cleanup refuses inventory referencing another version's manifest/run/launch!
            release_cleanup = load_module("release_cleanup_r5", CLEANUP)
            asc_dir = (repo / ".tmp/release/asc").resolve()
            (asc_dir / "runs").mkdir(parents=True)
            (asc_dir / "manifests").mkdir(parents=True)
            other_run = asc_dir / "runs/publish-other-1.json"
            other_run.write_text(json.dumps({"run_id": "publish-other-1", "params": {"VERSION": "2.0.0"}}), encoding="utf-8")
            with self.assertRaisesRegex(release_cleanup.CleanupError, "belongs to version '2.0.0'"):
                release_cleanup.validate_deletion_inventory(
                    repo / ".tmp/release", "8.5.0", "publish-850",
                    {"runs": [str(other_run)], "manifests": [], "launches": [], "workflows": []},
                )

            # Round 5 P2#3: standalone resolve_generate_appcast (without attempt/VERSION_COMMIT) rejects staged binary lacking .staged-commit!
            tools_dir = release_dir / "tools/sparkle"
            tools_dir.mkdir(parents=True)
            gen = tools_dir / "generate_appcast"
            gen.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            gen.chmod(0o755)
            missing_standalone_marker = run(
                ["/bin/bash", "-c", 'source "$1"; ensure_release_layout; resolve_generate_appcast', "bash", str(COMMON)],
                cwd=repo, env=env, check=False,
            )
            self.assertNotEqual(missing_standalone_marker.returncode, 0)
            self.assertIn("lack .staged-commit provenance marker", missing_standalone_marker.stderr)

            # Round 5 P2#2: mode change (100644 -> 100755) on diverged changelog/*.md in publish-main-integration is rejected!
            run([str(BRANCH_SYNC), "push-version"], cwd=repo, env=env)
            run([str(PUBLISH_GIT), "prepare"], cwd=repo, env=env)
            main_work = tmp / "main-work"
            run(["git", "clone", "-b", "main", str(remote), str(main_work)])
            configure_repo(main_work)
            (main_work / "changelog/old.md").write_text("old\n", encoding="utf-8")
            run(["git", "add", "changelog/old.md"], cwd=main_work)
            run(["git", "commit", "-m", "add old changelog"], cwd=main_work)
            run(["git", "push", "origin", "main"], cwd=main_work)
            run(["git", "fetch", "origin", "main"], cwd=repo)
            div_main = run(["git", "rev-parse", "origin/main"], cwd=repo).stdout.strip()
            main_int = release_dir / "publish-main-integration"
            run(["git", "worktree", "add", "--detach", str(main_int), div_main], cwd=repo)
            configure_repo(main_int)
            (main_int / "changelog/old.md").chmod(0o755)
            run(["git", "add", "changelog/old.md"], cwd=main_int)
            run(["git", "commit", "-m", "chmod changelog"], cwd=main_int)
            mode_push = run([str(PUBLISH_GIT), "push"], cwd=repo, env=env, check=False)
            self.assertNotEqual(mode_push.returncode, 0)
            self.assertIn("unapproved edits beyond remote main and frozen appcast commit", mode_push.stderr)

    def test_round6_fresh_inventory_check_trailing_space_and_appcast_mode(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory)
            fx = setup_git_publish_fixture(tmp, version="8.6.0", build="150")
            repo: Path = fx["repository"]  # type: ignore[assignment]
            remote: Path = fx["remote"]  # type: ignore[assignment]
            env: dict[str, str] = fx["env"]  # type: ignore[assignment]
            release_dir: Path = fx["release_dir"]  # type: ignore[assignment]
            asc_dir = (repo / ".tmp/release/asc").resolve()
            (asc_dir / "runs").mkdir(parents=True)
            (asc_dir / "manifests").mkdir(parents=True)
            (asc_dir / "launches").mkdir(parents=True)
            (asc_dir / "cleanup").mkdir(parents=True)
            wf = (asc_dir / "asc-workflow-8.6.0-1.json").resolve()
            wf.write_text('{"name":"publish"}\n', encoding="utf-8")
            run_id = "publish-20261206-860"
            (release_dir / "attempt.env").write_text("RELEASE_ATTEMPT_ID=att-860\n", encoding="utf-8")
            (release_dir / "state/issue-followup").mkdir(parents=True)
            cand = {"schema_version": 3, "repository": "tisfeng/Easydict", "version": "8.6.0", "generated_at": "2026-12-06T00:00:00Z", "prs": [], "candidates": []}
            cand["source_sha256"] = release_issues.stable_hash(cand)
            dec = {"schema_version": 3, "source_sha256": cand["source_sha256"], "decisions": []}
            plan = {
                "schema_version": 3, "repository": "tisfeng/Easydict", "version": "8.6.0", "channel": "beta", "initial_channel": "beta",
                "source_sha256": cand["source_sha256"], "decision_sha256": release_issues.stable_hash(dec),
                "release": {"database_id": 1, "url": "https://github.com/tisfeng/Easydict/releases/tag/8.6.0", "name": "8.6.0", "channel": "beta"},
                "items": [], "audit": [], "unresolved_related": [], "pr_notifications": [], "executed": True,
            }
            plan["plan_sha256"] = release_issues.stable_hash(plan)
            (release_dir / "state/issue-followup/plan.json").write_text(json.dumps(plan), encoding="utf-8")
            (asc_dir / "runs" / f"{run_id}.json").write_text(
                json.dumps({"run_id": run_id, "workflow": "publish", "status": "ok", "workflow_file": str(wf),
                            "params": {"VERSION": "8.6.0", "CHANNEL": "beta", "DRAFT_MODE": "normal", "BUILD_NUMBER": "", "FORCE_CLEAN": "0"},
                            "steps": {"s1": {"name": "verify_remote_release", "status": "ok"}, "s2": {"name": "cleanup_release_worktree", "status": "ok"}}}),
                encoding="utf-8",
            )
            (asc_dir / "manifests" / f"{run_id}.json").write_text(
                json.dumps({"run_id": run_id, "version": "8.6.0", "workflow": "publish", "channel": "beta", "draft_mode": "normal",
                            "build_number": "", "force_clean": "0", "attempt_id": "att-860", "workflow_file": str(wf),
                            "workflow_sha256": release_manifest.file_sha256(wf), "tooling_sha256": "unused", "asc_version": "1.0.0",
                            "source_root": str(repo.resolve()), "repository": "tisfeng/Easydict", "remote": "origin", "dev_branch": "dev", "main_branch": "main"}),
                encoding="utf-8",
            )
            # Round 6 P2#1: launch file named 8.6.0-* whose JSON says version 9.9.9 must abort BEFORE deleting worktree or writing cleanup marker!
            (asc_dir / "launches" / "8.6.0-rogue.json").write_text(json.dumps({"version": "9.9.9"}), encoding="utf-8")
            fresh_abort = run(["python3", str(CLEANUP), "8.6.0", "--run-id", run_id, "--execute"], env=dict(os.environ, RELEASE_SOURCE_ROOT=str(repo)), check=False)
            self.assertNotEqual(fresh_abort.returncode, 0)
            self.assertIn("belongs to version '9.9.9'", fresh_abort.stderr)
            self.assertTrue((release_dir / "worktree").exists())
            self.assertFalse((asc_dir / "cleanup" / "8.6.0.json").exists())

            # Round 6 P2#2 & P2#3: trailing-space path in remote main / publish-main-integration & 100755 appcast.xml mode!
            run([str(BRANCH_SYNC), "push-version"], cwd=repo, env=env)
            run([str(PUBLISH_GIT), "prepare"], cwd=repo, env=env)
            main_work = tmp / "main-work"
            run(["git", "clone", "-b", "main", str(remote), str(main_work)])
            configure_repo(main_work)
            # Advance remote main to descendant of appcast_commit with appcast.xml mode 100755 (P2#3)!
            run(["git", "fetch", "origin", f"refs/heads/release/sync-8.6.0:refs/remotes/origin/rel860"], cwd=main_work)
            run(["git", "reset", "--hard", "refs/remotes/origin/rel860"], cwd=main_work)
            (main_work / "appcast.xml").chmod(0o755)
            run(["git", "add", "appcast.xml"], cwd=main_work)
            run(["git", "commit", "-m", "chmod appcast"], cwd=main_work)
            run(["git", "push", "origin", "main"], cwd=main_work)
            bad_mode_push = run([str(PUBLISH_GIT), "push"], cwd=repo, env=env, check=False)
            self.assertNotEqual(bad_mode_push.returncode, 0)
            self.assertIn("invalid file mode for appcast.xml", bad_mode_push.stderr)

            # Round 7 P2: even if a prior run recorded matching PUBLISH_MAIN_HEAD/INTEGRATION_HEAD with mode 100755, retry early-return also rejects it!
            bad_main_sha = run(["git", "rev-parse", "HEAD"], cwd=main_work).stdout.strip()
            run(["git", "update-ref", f"refs/heads/release/sync-8.6.0", fx["appcast_commit"]], cwd=main_work)  # type: ignore[arg-type]
            run(["git", "push", "origin", "release/sync-8.6.0"], cwd=main_work)
            run(["git", "push", "--force", "origin", f"{bad_main_sha}:refs/heads/dev"], cwd=main_work)
            pg_env_path = release_dir / "state/publish-git.env"
            pg_env_text = pg_env_path.read_text(encoding="utf-8")
            pg_env_path.write_text(
                pg_env_text
                + f"PUBLISH_MAIN_HEAD={bad_main_sha}\nPUBLISH_INTEGRATION_HEAD={bad_main_sha}\n",
                encoding="utf-8",
            )
            saved_retry_bad_mode = run([str(PUBLISH_GIT), "push"], cwd=repo, env=env, check=False)
            self.assertNotEqual(saved_retry_bad_mode.returncode, 0)
            self.assertIn("invalid file mode for appcast.xml", saved_retry_bad_mode.stderr)

            # Diverged remote main adding trailing-space `changelog/extra.md ` is rejected by NUL-delimited allowlist (P2#2)!
            run(["git", "reset", "--hard", fx["base_commit"]], cwd=main_work)  # type: ignore[arg-type]
            (main_work / "changelog/extra.md ").write_text("x\n", encoding="utf-8")
            run(["git", "add", "changelog/extra.md "], cwd=main_work)
            run(["git", "commit", "-m", "trailing space file"], cwd=main_work)
            run(["git", "push", "--force", "origin", "main"], cwd=main_work)
            space_push = run([str(PUBLISH_GIT), "push"], cwd=repo, env=env, check=False)
            self.assertNotEqual(space_push.returncode, 0)
            self.assertIn("non-reconcilable changes", space_push.stderr)

    def test_round8_100755_baseline_normalized_by_install_and_verified_pre_patch(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory)
            fx = setup_git_publish_fixture(tmp, version="8.7.0", build="160")
            repo: Path = fx["repository"]  # type: ignore[assignment]
            release_dir: Path = fx["release_dir"]  # type: ignore[assignment]
            release_wt: Path = fx["release_worktree"]  # type: ignore[assignment]
            env: dict[str, str] = fx["env"]  # type: ignore[assignment]

            # Save signed candidate appcast.xml and transition metadata before rewriting baseline to 100755.
            (release_dir / "appcast").mkdir(parents=True, exist_ok=True)
            shutil.copy2(release_wt / "appcast.xml", release_dir / "appcast/appcast.xml")
            (release_dir / "state/channel-transition.env").write_text(
                "RELEASE_TRANSITION_VERSION=8.7.0\nRELEASE_TRANSITION_CHANNEL=beta\nRELEASE_PREVIOUS_BETA_VERSION=\n",
                encoding="utf-8",
            )

            # Simulate current repo baseline where appcast.xml is tracked as 100755 on dev and main.
            run(["git", "checkout", "dev"], cwd=repo)
            (repo / "appcast.xml").chmod(0o755)
            run(["git", "add", "appcast.xml"], cwd=repo)
            run(["git", "commit", "-m", "baseline 100755 appcast"], cwd=repo)
            base755 = run(["git", "rev-parse", "HEAD"], cwd=repo).stdout.strip()
            run(["git", "branch", "-f", "main", base755], cwd=repo)
            run(["git", "push", "--force", "origin", "dev", "main"], cwd=repo)

            run(["git", "-C", str(repo), "worktree", "remove", "--force", str(release_wt)])
            run(["git", "branch", "-D", "release/sync-8.7.0"], cwd=repo)
            run(["git", "worktree", "add", "-b", "release/sync-8.7.0", str(release_wt), base755], cwd=repo)
            (release_wt / "bump.txt").write_text("8.7.0\n", encoding="utf-8")
            run(["git", "add", "bump.txt"], cwd=release_wt)
            run(["git", "commit", "-m", "build(release): bump 8.7.0"], cwd=release_wt)
            ver_commit = run(["git", "rev-parse", "HEAD"], cwd=release_wt).stdout.strip()
            (release_dir / "state/release.env").write_text(
                f"RELEASE_SAVED_VERSION=8.7.0\nRELEASE_SAVED_BUILD=160\nRELEASE_SAVED_CHANNEL=beta\nRELEASE_VERSION_COMMIT={ver_commit}\n",
                encoding="utf-8",
            )

            # Un-normalized 100755 Draft appcast commit MUST be blocked pre-PATCH at prepare!
            run(["git", "update-ref", "refs/heads/release/sync-8.7.0", ver_commit], cwd=repo)
            run(["git", "push", "--force", "origin", "release/sync-8.7.0"], cwd=repo)
            run(["git", "tag", "-f", "-a", "8.7.0", "-m", "tag", ver_commit], cwd=repo)
            run(["git", "push", "--force", "origin", "refs/tags/8.7.0"], cwd=repo)
            tag_oid = run(["git", "rev-parse", "refs/tags/8.7.0"], cwd=repo).stdout.strip()
            (release_dir / "state/draft-refs.env").write_text(
                f"DRAFT_REFS_VERSION=8.7.0\nDRAFT_RELEASE_BRANCH=release/sync-8.7.0\nDRAFT_VERSION_COMMIT={ver_commit}\nDRAFT_APPCAST_COMMIT={ver_commit}\nDRAFT_TAG_OID={tag_oid}\n",
                encoding="utf-8",
            )
            bad_prep = run([str(PUBLISH_GIT), "prepare"], cwd=repo, env=env, check=False)
            self.assertNotEqual(bad_prep.returncode, 0)
            self.assertIn("invalid file mode for appcast.xml", bad_prep.stderr)

            # Now run real `release-appcast.sh install` -> normalizes 100755 -> 100644 on Draft commit!
            run([str(SCRIPTS / "release-appcast.sh"), "install"], cwd=repo, env=env)
            appcast_commit = run(["git", "rev-parse", "HEAD"], cwd=release_wt).stdout.strip()
            ls_line = run(["git", "-C", str(repo), "ls-tree", appcast_commit, "--", "appcast.xml"]).stdout.strip()
            self.assertTrue(ls_line.startswith("100644 blob "), ls_line)

            # Push normalized Draft refs, then verify prepare + verify-baseline + push ALL succeed from 100755 baseline!
            (release_dir / "state/draft-refs.env").write_text(
                f"DRAFT_REFS_VERSION=8.7.0\nDRAFT_RELEASE_BRANCH=release/sync-8.7.0\nDRAFT_VERSION_COMMIT={ver_commit}\nDRAFT_APPCAST_COMMIT={appcast_commit}\nDRAFT_TAG_OID={tag_oid}\n",
                encoding="utf-8",
            )
            run(["git", "push", "origin", "--delete", "release/sync-8.7.0"], cwd=repo)
            run([str(BRANCH_SYNC), "push-version"], cwd=repo, env=env)
            run([str(PUBLISH_GIT), "prepare"], cwd=repo, env=env)
            # Round 9 P2: if origin/dev fast-forwards after prepare, verify-baseline MUST abort pre-PATCH!
            dev_worker = tmp / "dev-worker"
            run(["git", "clone", "-b", "dev", str(fx["remote"]), str(dev_worker)])  # type: ignore[arg-type]
            configure_repo(dev_worker)
            (dev_worker / "other.txt").write_text("adv\n", encoding="utf-8")
            run(["git", "add", "other.txt"], cwd=dev_worker)
            run(["git", "commit", "-m", "advance dev"], cwd=dev_worker)
            run(["git", "push", "origin", "dev"], cwd=dev_worker)
            dev_moved = run([str(PUBLISH_GIT), "verify-baseline"], cwd=repo, env=env, check=False)
            self.assertNotEqual(dev_moved.returncode, 0)
            self.assertIn("remote dev moved after publish preflight", dev_moved.stderr)
            run(["git", "push", "--force", "origin", f"{base755}:refs/heads/dev"], cwd=repo)
            run([str(PUBLISH_GIT), "verify-baseline"], cwd=repo, env=env)
            run([str(PUBLISH_GIT), "push"], cwd=repo, env=env)
            for ref in ("refs/remotes/origin/main", "refs/remotes/origin/dev"):
                mode_out = run(["git", "-C", str(repo), "ls-tree", ref, "--", "appcast.xml"]).stdout.strip()
                self.assertTrue(mode_out.startswith("100644 blob "), f"{ref}: {mode_out}")


if __name__ == "__main__":
    unittest.main()
