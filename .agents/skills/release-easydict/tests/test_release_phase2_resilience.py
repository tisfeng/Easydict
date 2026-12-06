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
RELEASE_PY = SCRIPTS / "release.py"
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
            "python3", str(RELEASE_PY), "helper", "appcast-set-link",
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
            launch_spec = runtime_dir / "launch-2.34.0.json"
            run(
                [
                    "python3", str(MANIFEST_SCRIPT), "prepare-launch",
                    "--output", str(launch_spec),
                    "--source-root", str(repo), "--script-dir", str(SCRIPTS),
                    "--version", "2.34.0", "--workflow", "publish", "--channel", "beta",
                    "--draft-mode", "normal", "--attempt-id", attempt,
                    "--workflow-file", str(wf_file), "--asc-version", "7.13.0",
                    "--repository", "tisfeng/Easydict", "--remote", "origin",
                    "--dev-branch", "dev", "--main-branch", "main",
                ]
            )
            run(["python3", str(MANIFEST_SCRIPT), "bind-launch", "--launch-spec", str(launch_spec), "--run-id", "publish-20261206-9001"])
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


class ReleasePhase2RegressionTests(unittest.TestCase):
    def test_live_manifest_recovery_and_sigterm_binding(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory).resolve()
            repo = tmp / "repo"
            run(["git", "init", "-b", "dev", str(repo)])
            configure_repo(repo)
            state_dir = repo / ".tmp/release/8.2.0/state"
            asc_dir = repo / ".tmp/release/asc"
            (asc_dir / "runs").mkdir(parents=True)
            attempt = run(
                ["python3", str(MANIFEST_SCRIPT), "ensure-attempt", "--state-dir", str(state_dir), "--mode", "fresh"]
            ).stdout.strip()
            wf_file = (asc_dir / "asc-workflow-8.2.0-test.json").resolve()
            wf_file.write_text('{"name":"publish"}\n', encoding="utf-8")
            launch_spec = asc_dir / "launch-8.2.0.json"
            run(
                [
                    "python3", str(MANIFEST_SCRIPT), "prepare-launch",
                    "--output", str(launch_spec),
                    "--source-root", str(repo), "--script-dir", str(SCRIPTS),
                    "--version", "8.2.0", "--workflow", "publish", "--channel", "beta",
                    "--draft-mode", "normal", "--attempt-id", attempt,
                    "--workflow-file", str(wf_file), "--asc-version", "7.13.0",
                    "--repository", "tisfeng/Easydict", "--remote", "origin",
                    "--dev-branch", "dev", "--main-branch", "main",
                ]
            )
            progress = asc_dir / "progress.jsonl"
            progress.write_text('{"event":"workflow.started","runId":"publish-sigterm-1"}\n', encoding="utf-8")
            started_flag = tmp / "started"
            worker_py = (
                "import pathlib, signal, sys, time; "
                "signal.signal(signal.SIGTERM, lambda *_: sys.exit(0)); "
                f"pathlib.Path({str(started_flag)!r}).write_text('1'); time.sleep(10)"
            )
            proc = subprocess.Popen(
                ["python3", str(LOCK_SCRIPT), "run-isolated", "--launch-spec", str(launch_spec), "--progress-file", str(progress), "--", "python3", "-c", worker_py]
            )
            deadline = time.monotonic() + 5.0
            while not started_flag.exists() and time.monotonic() < deadline:
                time.sleep(0.05)
            self.assertTrue(started_flag.exists())
            proc.terminate()
            proc.wait(timeout=5)
            manifest_path = asc_dir / "manifests/publish-sigterm-1.json"
            self.assertTrue(manifest_path.is_file())

            # Remove manifest, bind run record, and prove recover-launch restores from launches/.
            manifest_path.unlink()
            (asc_dir / "runs/publish-sigterm-1.json").write_text(
                json.dumps(
                    {
                        "run_id": "publish-sigterm-1",
                        "workflow": "publish",
                        "status": "failed",
                        "workflow_file": str(wf_file),
                        "params": {"VERSION": "8.2.0", "CHANNEL": "beta", "DRAFT_MODE": "normal", "BUILD_NUMBER": "", "FORCE_CLEAN": "0"},
                        "steps": {"s1": {"name": "s1", "status": "ok"}},
                    }
                ),
                encoding="utf-8",
            )
            recovered = run(["python3", str(MANIFEST_SCRIPT), "recover-launch", "--source-root", str(repo), "--run-id", "publish-sigterm-1"]).stdout.strip()
            self.assertEqual(Path(recovered).resolve(), manifest_path.resolve())
            summary = run(
                [
                    "python3", str(MANIFEST_SCRIPT), "verify-resume",
                    "--source-root", str(repo), "--script-dir", str(SCRIPTS),
                    "--run-id", "publish-sigterm-1", "--asc-version", "7.13.0",
                    "--repository", "tisfeng/Easydict", "--remote", "origin",
                    "--dev-branch", "dev", "--main-branch", "main",
                ]
            ).stdout.strip()
            fields = summary.split("|")
            self.assertEqual(len(fields), 7)
            self.assertEqual(fields[0], attempt)
            self.assertEqual(Path(fields[6]).resolve(), wf_file.resolve())

    def test_publish_release_draft_swap_and_active_publication_id_guard(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory)
            fx = setup_git_publish_fixture(tmp, version="8.2.0", build="80")
            repo = fx["repository"]  # type: ignore[assignment]
            release_dir = fx["release_dir"]  # type: ignore[assignment]
            env = dict(fx["env"])  # type: ignore[arg-type]
            (release_dir / "artifacts/Easydict.dmg").write_bytes(b"dmg")
            (release_dir / "artifacts/SHA256SUMS.txt").write_text("sum\n", encoding="utf-8")
            (release_dir / "appcast").mkdir(parents=True, exist_ok=True)
            (release_dir / "appcast/appcast.xml").write_bytes((fx["release_worktree"] / "appcast.xml").read_bytes())  # type: ignore[operator]
            (release_dir / "state/channel-transition.env").write_text(
                "RELEASE_TRANSITION_VERSION=8.2.0\nRELEASE_TRANSITION_CHANNEL=beta\nRELEASE_PREVIOUS_BETA_VERSION=\n",
                encoding="utf-8",
            )
            run([str(BRANCH_SYNC), "push-version"], cwd=repo, env=env)

            with release_lock.acquire_python_version_writer(repo, "8.2.0", "publish", global_publish=True) as ctx:
                child_env = {**env, **ctx["child_env"]}
                subprocess.run(
                    [str(PUBLISH_GIT), "prepare"],
                    cwd=repo, env=child_env, pass_fds=ctx["pass_fds"], check=True, capture_output=True, text=True,
                )
                bin_dir = tmp / "gh-bin"
                bin_dir.mkdir()
                gh_calls = tmp / "gh.calls"
                gh_exe = bin_dir / "gh"
                gh_exe.write_text(
                    f"""#!/usr/bin/env python3
import json, pathlib, sys
calls = pathlib.Path({str(gh_calls)!r})
n = len(calls.read_text().splitlines()) if calls.exists() else 0
with calls.open('a') as h: h.write(' '.join(sys.argv[1:]) + '\\n')
args = sys.argv[1:]
if args[:2] == ['release', 'view']:
    # 1st view -> databaseId 101; 2nd pre-PATCH view -> swapped databaseId 999!
    dbid = 101 if n == 0 else 999
    print(json.dumps({{"databaseId": dbid, "isDraft": True, "isPrerelease": True, "name": "8.2.0", "tagName": "8.2.0", "url": "https://github.com/tisfeng/Easydict/releases/tag/8.2.0", "body": open({str(release_dir / 'worktree/changelog/8.2.0.md')!r}).read()}}))
""",
                    encoding="utf-8",
                )
                gh_exe.chmod(0o755)
                swap_env = {**child_env, "PATH": f"{bin_dir}:{child_env['PATH']}"}
                res = subprocess.run(
                    ["python3", str(RELEASE_PY), "step", "publish_github_release"],
                    cwd=repo, env=swap_env, pass_fds=ctx["pass_fds"], capture_output=True, text=True, check=False,
                )
                self.assertNotEqual(res.returncode, 0)
                self.assertIn("GitHub Release ID changed (101 -> 999)", res.stderr)

                # active-publication refuses changing bound release_id.
                subprocess.run(
                    ["python3", str(LOCK_SCRIPT), "active-publication", "set", "--source-root", str(repo), "--version", "8.2.0", "--payload-json", '{"version":"8.2.0","status":"publishing","release_id":101}'],
                    cwd=repo, env=child_env, pass_fds=ctx["pass_fds"], check=True,
                )
                conflict = subprocess.run(
                    ["python3", str(LOCK_SCRIPT), "active-publication", "check", "--source-root", str(repo), "--version", "8.2.0", "--release-id", "999"],
                    cwd=repo, env=child_env, pass_fds=ctx["pass_fds"], capture_output=True, text=True, check=False,
                )
                self.assertNotEqual(conflict.returncode, 0)
                self.assertIn("already bound to Release ID 101", conflict.stderr)

    def test_cleanup_deletion_inventory_and_ownership_guards(self) -> None:
        release_cleanup = load_module("release_cleanup", CLEANUP)
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory)
            release_root = tmp / ".tmp/release"
            asc_dir = release_root / "asc"
            for d in ("runs", "manifests", "launches"):
                (asc_dir / d).mkdir(parents=True)
            other_manifest = asc_dir / "manifests/publish-9.9.9-1.json"
            other_manifest.write_text('{"version":"9.9.9"}', encoding="utf-8")
            with self.assertRaisesRegex(release_cleanup.CleanupError, "not owned by 8.2.0 runs"):
                release_cleanup.validate_deletion_inventory(
                    release_root, "8.2.0", "publish-8.2.0-1",
                    {"runs": [], "manifests": [str(other_manifest)], "launches": [], "workflows": []},
                )
            with self.assertRaisesRegex(release_cleanup.CleanupError, "outside"):
                release_cleanup.validate_deletion_inventory(
                    release_root, "8.2.0", "publish-8.2.0-1",
                    {"runs": [str(tmp / "evil.json")], "manifests": [], "launches": [], "workflows": []},
                )

    def test_appcast_mode_100755_normalization_and_publish_git_pre_patch(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory)
            fx = setup_git_publish_fixture(tmp, version="8.3.0", build="81")
            repo = fx["repository"]  # type: ignore[assignment]
            release_dir = fx["release_dir"]  # type: ignore[assignment]
            wt = fx["release_worktree"]  # type: ignore[assignment]
            env = dict(fx["env"])  # type: ignore[arg-type]

            # Corrupt appcast.xml to 100755 on main & dev and push base; also stage candidate in worktree.
            (repo / "appcast.xml").chmod(0o755)
            run(["git", "update-index", "--chmod=+x", "appcast.xml"], cwd=repo)
            run(["git", "commit", "-m", "mark appcast executable"], cwd=repo)
            base755 = run(["git", "rev-parse", "HEAD"], cwd=repo).stdout.strip()
            run(["git", "push", "--force", "origin", f"{base755}:refs/heads/dev", f"{base755}:refs/heads/main"], cwd=repo)
            run(["git", "fetch", "origin"], cwd=repo)

            candidate = release_dir / "appcast/appcast.xml"
            candidate.parent.mkdir(parents=True, exist_ok=True)
            candidate.write_bytes((wt / "appcast.xml").read_bytes())
            # Rebuild worktree commit on top of base755 so remote main is an ancestor of release/sync-8.3.0.
            run(["git", "reset", "--hard", base755], cwd=wt)
            (wt / "release.txt").write_text("bump\n", encoding="utf-8")
            run(["git", "add", "release.txt"], cwd=wt)
            run(["git", "commit", "-m", "build(release): bump 8.3.0"], cwd=wt)
            new_ver_commit = run(["git", "rev-parse", "HEAD"], cwd=wt).stdout.strip()
            (release_dir / "state/release.env").write_text(
                f"RELEASE_SAVED_VERSION=8.3.0\nRELEASE_SAVED_BUILD=81\nRELEASE_SAVED_CHANNEL=beta\nRELEASE_VERSION_COMMIT={new_ver_commit}\n",
                encoding="utf-8",
            )
            (wt / "appcast.xml").chmod(0o755)
            run(["python3", str(RELEASE_PY), "step", "install_appcast"], cwd=repo, env=env)
            installed_mode = run(["git", "-C", str(wt), "ls-tree", "HEAD", "--", "appcast.xml"]).stdout.strip()
            self.assertTrue(installed_mode.startswith("100644 blob "), installed_mode)
            run([str(BRANCH_SYNC), "push-version"], cwd=repo, env=env)
            (release_dir / "state/channel-transition.env").write_text(
                "RELEASE_TRANSITION_VERSION=8.3.0\nRELEASE_TRANSITION_CHANNEL=beta\nRELEASE_PREVIOUS_BETA_VERSION=\n",
                encoding="utf-8",
            )
            with release_lock.acquire_python_version_writer(repo, "8.3.0", "publish", global_publish=True) as ctx:
                child_env = {**env, **ctx["child_env"]}
                subprocess.run([str(PUBLISH_GIT), "prepare"], cwd=repo, env=child_env, pass_fds=ctx["pass_fds"], check=True)
                subprocess.run([str(PUBLISH_GIT), "verify-baseline"], cwd=repo, env=child_env, pass_fds=ctx["pass_fds"], check=True)
                subprocess.run([str(PUBLISH_GIT), "push"], cwd=repo, env=child_env, pass_fds=ctx["pass_fds"], check=True)
            for ref in ("refs/remotes/origin/main", "refs/remotes/origin/dev"):
                mode_out = run(["git", "-C", str(repo), "ls-tree", ref, "--", "appcast.xml"]).stdout.strip()
                self.assertTrue(mode_out.startswith("100644 blob "), f"{ref}: {mode_out}")

    def test_issues_reopen_cursor_ambiguous_utc_and_final_verification(self) -> None:
        with patch.object(
            release_issues,
            "fetch_issue_events",
            return_value=[
                {"id": 10, "event": "closed", "created_at": "2026-12-05T10:00:00Z"},
                {"id": 20, "event": "reopened", "created_at": "2026-12-05T10:01:00Z"},
            ],
        ):
            # Pre-existing reopen (<= before_event_id) is ignored.
            self.assertFalse(release_issues.was_closed_after_request_and_reopened("tisfeng/Easydict", 1, "2026-12-05T10:02:00Z", before_event_id=25))
            # Ambiguous legacy same-second UTC without cursor must fail closed.
            with self.assertRaisesRegex(release_issues.ReleaseIssueError, "ambiguous same-second"):
                release_issues.was_closed_after_request_and_reopened("tisfeng/Easydict", 1, "2026-12-05T10:00:00Z", before_event_id=None)

        marker = release_issues.marker_for("8.3.0", "issue", 1)
        with self.assertRaisesRegex(release_issues.ReleaseIssueError, "missing or untrusted"):
            release_issues._verify_recorded_marker_comment(
                target="issue",
                target_number=1,
                comments=[{"id": 555, "body": marker, "author": "stranger"}],
                version="8.3.0",
                trusted={"tisfeng"},
                recorded_cid=999,
            )

    def test_notes_sync_atomic_preview_and_pre_patch_branch_drift(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            preview = Path(directory) / "sync-state.json"
            self.assertTrue(release_notes_sync.create_preview_file_exclusive(preview, {"status": "preview"}))
            self.assertFalse(release_notes_sync.create_preview_file_exclusive(preview, {"status": "overwrite"}))
            self.assertEqual(json.loads(preview.read_text(encoding="utf-8"))["status"], "preview")
            self.assertIn("preview", release_notes_sync.KNOWN_STATUSES)
            with self.assertRaisesRegex(release_notes_sync.NotesSyncError, "drifted"):
                release_notes_sync.classify_resume_journal(
                    {
                        "status": "remote-git-updated",
                        "repo": "tisfeng/Easydict",
                        "version": "8.3.0",
                        "notes_sha256": "n1",
                        "html_sha256": "h1",
                        "release_id": 1,
                        "old_heads": {"main": "m0", "dev": "d0"},
                        "remote_heads": {"main": "m1", "dev": "d1"},
                        "before_body_sha256": "b0",
                        "after_body_sha256": "b1",
                    },
                    repo="tisfeng/Easydict",
                    version="8.3.0",
                    notes_digest="n1",
                    html_digest="h1",
                    release={"id": 1, "body": ""},
                    snapshots={"main": {"head": "m_rogue"}, "dev": {"head": "d1"}},
                )

            # End-to-end sync_notes(--execute) must abort before PATCH when main drifts pre-PATCH.
            sync_dir = Path(directory) / "sync"
            sync_dir.mkdir()
            fx = setup_git_publish_fixture(sync_dir, version="8.4.0", build="82")
            repo = fx["repository"]  # type: ignore[assignment]
            appcast_commit = str(fx["appcast_commit"])
            run(["git", "push", "origin", f"{appcast_commit}:refs/heads/main", f"{appcast_commit}:refs/heads/dev"], cwd=repo)
            run(["git", "fetch", "origin"], cwd=repo)
            run(["git", "reset", "--hard", appcast_commit], cwd=repo)
            notes_path = repo / "changelog/8.4.0.md"
            state_file = repo / ".tmp/release/8.4.0/state/notes-sync.json"
            main_head = appcast_commit
            dev_head = appcast_commit
            appcast_bytes = run(["git", "show", f"{main_head}:appcast.xml"], cwd=repo).stdout.encode("utf-8")
            appcast_b64 = base64.b64encode(appcast_bytes).decode("ascii")
            blob_sha = release_notes_sync.git_blob_sha1(appcast_bytes)
            patch_calls: list[list[str]] = []
            main_queries = 0

            def fake_run(cmd: list[str], input_text: str | None = None) -> subprocess.CompletedProcess[str]:
                nonlocal main_queries
                if len(cmd) >= 2 and cmd[0] == "gh" and cmd[1] == "api":
                    if "--method" in cmd and "PATCH" in cmd:
                        patch_calls.append(cmd)
                    endpoint = cmd[-1]
                    if endpoint.endswith("/releases/tags/8.4.0"):
                        return subprocess.CompletedProcess(cmd, 0, json.dumps({"id": 77, "tag_name": "8.4.0", "draft": False, "prerelease": True, "body": "old body"}), "")
                    if endpoint.endswith("/git/ref/heads/main"):
                        main_queries += 1
                        sha = main_head if main_queries == 1 else "f" * 40
                        return subprocess.CompletedProcess(cmd, 0, json.dumps({"object": {"sha": sha}}), "")
                    if endpoint.endswith("/git/ref/heads/dev"):
                        return subprocess.CompletedProcess(cmd, 0, json.dumps({"object": {"sha": dev_head}}), "")
                    if "contents/appcast.xml" in endpoint:
                        return subprocess.CompletedProcess(cmd, 0, json.dumps({"encoding": "base64", "content": appcast_b64, "sha": blob_sha}), "")
                return subprocess.run(cmd, cwd=repo, input=input_text, capture_output=True, text=True, check=True)

            ns = type("Args", (), {"version": "8.4.0", "repo": "tisfeng/Easydict", "notes_file": notes_path, "state": state_file, "execute": True})()
            with patch.object(release_notes_sync, "run_command", side_effect=fake_run), patch.object(
                release_notes_sync, "validate_origin_repository"
            ), patch.object(release_notes_sync, "fetch_git_branches"), patch.object(
                release_notes_sync, "verify_fetched_heads"
            ), patch.object(release_notes_sync, "push_branches"), patch.object(
                release_notes_sync, "update_local_branch", return_value="updated"
            ):
                with self.assertRaisesRegex(release_notes_sync.NotesSyncError, "drifted"):
                    release_notes_sync.sync_notes(ns)
            self.assertEqual(patch_calls, [])
            self.assertEqual(json.loads(state_file.read_text(encoding="utf-8"))["failed_stage"], "release")


if __name__ == "__main__":
    unittest.main()
