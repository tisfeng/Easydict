"""Focused tests for release timing and build-cache safety helpers."""

from __future__ import annotations

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[4]
COMMON = ROOT / ".agents/skills/release-easydict/scripts/release-common.sh"
AUTH = ROOT / ".agents/skills/release-easydict/scripts/release-auth.sh"
APPCAST_SH = ROOT / ".agents/skills/release-easydict/scripts/release-appcast.sh"
VERIFY_SH = ROOT / ".agents/skills/release-easydict/scripts/release-verify.sh"
BUILD_SCRIPT = ROOT / ".agents/skills/release-easydict/scripts/release-build.sh"
WORKFLOW = ROOT / ".agents/skills/release-easydict/scripts/asc-workflow.json"
PREWARM_SCRIPT = ROOT / ".agents/scripts/prewarm-source-packages.py"


def run(command, *, cwd=None, env=None, check=True):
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
            f"command failed: {command}\nstdout:\n{result.stdout}\nstderr:\n{result.stderr}"
        )
    return result


class ReleasePerformanceTests(unittest.TestCase):
    version = "7.8.9"

    def make_environment(self, directory: Path) -> tuple[dict[str, str], Path]:
        repository = directory / "repository"
        run(["git", "init", "-b", "dev", str(repository)])
        run(["git", "config", "user.name", "Release Test"], cwd=repository)
        run(
            ["git", "config", "user.email", "release@example.com"],
            cwd=repository,
        )
        (repository / ".agents/skills/release-easydict/scripts").mkdir(
            parents=True
        )
        (repository / ".agents/skills/release-easydict/assets").mkdir()
        (repository / "Easydict.xcodeproj").mkdir()
        (repository / "Easydict.xcworkspace/xcshareddata/swiftpm").mkdir(
            parents=True
        )
        (repository / "Easydict.xcodeproj/project.pbxproj").write_text(
            "MARKETING_VERSION = 1.0.0;\nCURRENT_PROJECT_VERSION = 1;\n",
            encoding="utf-8",
        )
        (repository / "Easydict.xcworkspace/xcshareddata/swiftpm/Package.resolved").write_text(
            "{\"pins\": []}\n", encoding="utf-8"
        )
        (repository / ".agents/skills/release-easydict/scripts/asc-workflow.json").write_text(
            "{}\n", encoding="utf-8"
        )
        for name in ("release-build.sh", "release-common.sh"):
            (repository / f".agents/skills/release-easydict/scripts/{name}").write_text(
                f"# {name}\n", encoding="utf-8"
            )
        (repository / ".agents/skills/release-easydict/assets/export-options.plist").write_text(
            "plist\n", encoding="utf-8"
        )
        run(["git", "add", "."], cwd=repository)
        run(["git", "commit", "-m", "base"], cwd=repository)
        env = os.environ.copy()
        env.update(
            {
                "RELEASE_SOURCE_ROOT": str(repository),
                "VERSION": self.version,
                "CHANNEL": "beta",
            }
        )
        return env, repository

    def invoke(self, script: str, *, cwd: Path, env: dict[str, str]):
        return run(
            ["bash", "-c", 'source "$1"; ' + script, "bash", str(COMMON)],
            cwd=cwd,
            env=env,
            check=False,
        )

    def test_timing_finish_writes_atomic_event(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            env, repository = self.make_environment(Path(directory))
            state = repository / f".tmp/release/{self.version}/state"
            result = self.invoke(
                "ensure_release_layout; release_set_step test_step; release_timing_finish 0",
                cwd=repository,
                env=env,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            timings = state / "timings.json"
            self.assertTrue(timings.is_file())
            payload = json.loads(timings.read_text(encoding="utf-8"))
            self.assertEqual(payload["schema_version"], 1)
            self.assertEqual(payload["events"][-1]["step"], "test_step")
            self.assertEqual(payload["events"][-1]["status"], "ok")

    def test_build_lock_rejects_second_owner(self) -> None:
        import time

        with tempfile.TemporaryDirectory() as directory:
            env, repository = self.make_environment(Path(directory))
            locks_dir = repository / ".tmp/release/locks"
            locks_dir.mkdir(parents=True)
            ready_file = repository / "lock-held.flag"
            holder = subprocess.Popen(
                [
                    "/bin/bash",
                    "-c",
                    'set -euo pipefail; source "$1"; ensure_release_layout; '
                    'acquire_release_build_lock; touch "$2"; cat',
                    "bash",
                    str(COMMON),
                    str(ready_file),
                ],
                cwd=repository,
                env=env,
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            try:
                for _ in range(50):
                    if ready_file.exists():
                        break
                    time.sleep(0.05)
                self.assertTrue(ready_file.exists())
                result = self.invoke(
                    "ensure_release_layout; acquire_release_build_lock",
                    cwd=repository,
                    env=env,
                )
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("release build cache is locked", result.stderr)
            finally:
                if holder.stdin is not None:
                    holder.stdin.close()
                holder.wait(timeout=5)
            self.assertEqual(holder.returncode, 0)
            reacquired = self.invoke(
                "ensure_release_layout; acquire_release_build_lock",
                cwd=repository,
                env=env,
            )
            self.assertEqual(reacquired.returncode, 0, reacquired.stderr)

    def test_read_project_version_and_build_makes_single_asc_json_call(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            temporary = Path(directory)
            asc_dir = temporary / "bin"
            asc_dir.mkdir()
            args_log = temporary / "asc-args.log"
            asc = asc_dir / "asc"
            asc.write_text(
                "#!/usr/bin/env bash\n"
                "printf '%s\\n' \"$@\" >> \"$ASC_ARGS_LOG\"\n"
                "printf '%s\\n' '' >> \"$ASC_ARGS_LOG\"\n"
                "printf '%s\\n' '{\"version\":\"1.2.3\",\"buildNumber\":\"42\"}'\n",
                encoding="utf-8",
            )
            asc.chmod(0o755)
            worktree = temporary / "release-worktree"
            worktree.mkdir()
            env = os.environ.copy()
            env.update(
                {
                    "PATH": f"{asc_dir}:{env['PATH']}",
                    "ASC_ARGS_LOG": str(args_log),
                    "RELEASE_SOURCE_ROOT": str(temporary),
                    "VERSION": "1.2.3",
                    "CHANNEL": "beta",
                }
            )
            result = run(
                [
                    "bash",
                    "-c",
                    'source "$1"; source "$2"; '
                    'RELEASE_WORKTREE="$3"; '
                    'read_project_version_and_build',
                    "bash",
                    str(COMMON),
                    str(BUILD_SCRIPT),
                    str(worktree),
                ],
                cwd=temporary,
                env=env,
                check=False,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout, "1.2.3\t42\n")

            calls = [
                line
                for line in args_log.read_text(encoding="utf-8").splitlines()
                if line
            ]
            self.assertEqual(
                calls,
                [
                    "xcode",
                    "version",
                    "view",
                    "--project",
                    str(worktree / "Easydict.xcodeproj"),
                    "--target",
                    "Easydict",
                    "--configuration",
                    "Release",
                    "--output",
                    "json",
                ],
            )

            # A failed asc that emits valid JSON must still propagate non-zero failure.
            asc.write_text(
                "#!/usr/bin/env bash\n"
                "printf '%s\\n' '{\"version\":\"1.2.3\",\"buildNumber\":\"42\"}'\n"
                "exit 1\n",
                encoding="utf-8",
            )
            asc.chmod(0o755)
            failed_asc = run(
                [
                    "/bin/bash",
                    "-c",
                    'set -euo pipefail; source "$1"; '
                    'if info="$(release_xcode_version_info "$2")"; then '
                    'printf "UNEXPECTED:%s\\n" "$info"; else exit 1; fi',
                    "bash",
                    str(COMMON),
                    str(worktree / "Easydict.xcodeproj"),
                ],
                cwd=temporary,
                env=env,
                check=False,
            )
            self.assertNotEqual(failed_asc.returncode, 0)
            self.assertNotIn("UNEXPECTED:", failed_asc.stdout)

    def test_derived_data_reset_rejects_untrusted_path(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            env, repository = self.make_environment(Path(directory))
            result = self.invoke(
                "ensure_release_layout; safe_reset_release_derived_data /tmp/not-release-cache",
                cwd=repository,
                env=env,
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("outside release cache", result.stderr)

    def test_force_clean_must_be_explicitly_validated(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            env, repository = self.make_environment(Path(directory))
            env["FORCE_CLEAN"] = "2"
            result = self.invoke(
                "require_release_version",
                cwd=repository,
                env=env,
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("FORCE_CLEAN must be 0 or 1", result.stderr)

    def test_direct_hosts_preserves_case_distinct_no_proxy_and_wildcard(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            env, repository = self.make_environment(Path(directory))
            script = (
                'source "$1"; '
                'release_run_with_direct_hosts "$TARGET_HOSTS" '
                'python3 -c "import os; print(repr(os.environ.get(\'NO_PROXY\')), repr(os.environ.get(\'no_proxy\')))"'
            )

            case_a = dict(env, TARGET_HOSTS="", NO_PROXY="upper.local", no_proxy="lower.local")
            res_a = run(["bash", "-c", script, "bash", str(COMMON)], cwd=repository, env=case_a)
            self.assertEqual(res_a.stdout.strip(), "'upper.local' 'lower.local'")

            case_b = dict(env, TARGET_HOSTS="s3.example.com", NO_PROXY="upper.local", no_proxy="lower.local")
            res_b = run(["bash", "-c", script, "bash", str(COMMON)], cwd=repository, env=case_b)
            self.assertEqual(res_b.stdout.strip(), "'upper.local,s3.example.com' 'lower.local,s3.example.com'")

            case_c = dict(env, TARGET_HOSTS="s3.example.com", NO_PROXY="*")
            case_c.pop("no_proxy", None)
            res_c = run(["bash", "-c", script, "bash", str(COMMON)], cwd=repository, env=case_c)
            self.assertEqual(res_c.stdout.strip(), "'*' None")

            case_d = dict(env, TARGET_HOSTS="s3.example.com")
            case_d.pop("NO_PROXY", None)
            case_d.pop("no_proxy", None)
            res_d = run(["bash", "-c", script, "bash", str(COMMON)], cwd=repository, env=case_d)
            self.assertEqual(res_d.stdout.strip(), "'s3.example.com' 's3.example.com'")

    def test_release_cas_setting_validation(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            env, repository = self.make_environment(Path(directory))
            for valid in ("0", "1"):
                case_env = dict(env, EASYDICT_RELEASE_ENABLE_CAS=valid)
                res = self.invoke("validate_release_cas_setting", cwd=repository, env=case_env)
                self.assertEqual(res.returncode, 0, res.stderr)
            for invalid in ("2", "yes"):
                case_env = dict(env, EASYDICT_RELEASE_ENABLE_CAS=invalid)
                res = self.invoke("validate_release_cas_setting", cwd=repository, env=case_env)
                self.assertNotEqual(res.returncode, 0)
                self.assertIn("EASYDICT_RELEASE_ENABLE_CAS must be 0 or 1", res.stderr)

    def test_sparkle_signing_credential_validation(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory)
            secret_dir = tmp / "secret"
            secret_dir.mkdir(mode=0o700)
            secret_dir.chmod(0o700)
            key_file = secret_dir / "sparkle.key"
            key_file.write_text("dummy-key-material", encoding="utf-8")
            key_file.chmod(0o600)

            def check_sparkle(path: Path):
                return run(
                    ["bash", "-c", 'source "$1"; configure_sparkle_signing && printf "%s\\n" "$SPARKLE_PRIVATE_KEY_FILE"', "bash", str(AUTH)],
                    cwd=tmp,
                    env=dict(os.environ, SPARKLE_PRIVATE_KEY_FILE=str(path)),
                    check=False,
                )

            ok_res = check_sparkle(key_file)
            self.assertEqual(ok_res.returncode, 0, ok_res.stderr)
            self.assertEqual(ok_res.stdout.strip(), str(key_file.resolve()))

            # Reject 0644 permissions
            key_file.chmod(0o644)
            self.assertNotEqual(check_sparkle(key_file).returncode, 0)
            key_file.chmod(0o600)

            # Reject symlink
            link_file = secret_dir / "sparkle-link.key"
            link_file.symlink_to(key_file)
            self.assertNotEqual(check_sparkle(link_file).returncode, 0)
            link_file.unlink()

            # Reject empty file
            empty_file = secret_dir / "empty.key"
            empty_file.write_text("", encoding="utf-8")
            empty_file.chmod(0o600)
            self.assertNotEqual(check_sparkle(empty_file).returncode, 0)

            # Reject file inside Git worktree
            _, repo = self.make_environment(tmp / "repo-wrap")
            repo_dir = repo / "creds"
            repo_dir.mkdir(mode=0o700)
            repo_dir.chmod(0o700)
            repo_key = repo_dir / "sparkle.key"
            repo_key.write_text("dummy-key-material", encoding="utf-8")
            repo_key.chmod(0o600)
            self.assertNotEqual(check_sparkle(repo_key).returncode, 0)

            # Reject macOS ACL
            run(["chmod", "+a", "everyone allow read", str(key_file)])
            self.assertNotEqual(check_sparkle(key_file).returncode, 0)

    def test_prewarm_cli_rejects_extra_args_without_mkdir_and_ignores_symlink_peer_root(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory)
            nonexistent_dd = tmp / "should-not-exist"
            extra = run(
                ["python3", str(PREWARM_SCRIPT), str(nonexistent_dd), str(tmp / "agent"), str(tmp / "lock"), str(tmp / "peer"), "extra"],
                cwd=tmp,
                check=False,
            )
            self.assertEqual(extra.returncode, 2)
            self.assertFalse(nonexistent_dd.exists())

            dd = tmp / "target-dd"
            real_peer = tmp / "real-peer"
            (real_peer / "abc/SourcePackages").mkdir(parents=True)
            symlink_peer = tmp / "symlink-peer"
            symlink_peer.symlink_to(real_peer)
            lockfile = tmp / "Package.resolved"
            lockfile.write_text('{"pins": []}\n', encoding="utf-8")
            res = run(
                ["python3", str(PREWARM_SCRIPT), str(dd), str(tmp / "agent-missing"), str(lockfile), str(symlink_peer)],
                cwd=tmp,
                check=False,
            )
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertIn("No matching package seed", res.stdout)

    def test_workflow_excludes_sentry_steps(self) -> None:
        workflow = json.loads(WORKFLOW.read_text(encoding="utf-8"))
        workflows = workflow["workflows"]
        self.assertNotIn("sentry_steps", workflows)
        for name, definition in workflows.items():
            for step in definition.get("steps", []):
                self.assertNotEqual(step.get("workflow"), "sentry_steps", name)
                self.assertNotEqual(step.get("name"), "upload_sentry_symbols", name)

    def test_clean_fallback_resets_derived_data_and_reprewarms(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory)
            env, repository = self.make_environment(tmp)
            prewarm_log = tmp / "prewarm-calls.log"
            asc_args_log = tmp / "asc-args.log"
            asc_count = tmp / "asc-count"
            asc_count.write_text("0", encoding="utf-8")

            # Add stub prewarm script in repository commit so build worktree has it
            (repository / ".agents/scripts").mkdir(parents=True, exist_ok=True)
            stub_prewarm = repository / ".agents/scripts/prewarm-source-packages.py"
            stub_prewarm.write_text(
                "import os, pathlib, sys\n"
                "with open(os.environ['PREWARM_LOG'], 'a', encoding='utf-8') as f:\n"
                "    f.write(sys.argv[1] + '\\n')\n"
                "dd = pathlib.Path(sys.argv[1])\n"
                "(dd / 'SourcePackages').mkdir(parents=True, exist_ok=True)\n",
                encoding="utf-8",
            )
            run(["git", "add", ".agents/scripts/prewarm-source-packages.py"], cwd=repository)
            run(["git", "commit", "-m", "add stub prewarm"], cwd=repository)
            version_commit = run(["git", "rev-parse", "HEAD"], cwd=repository).stdout.strip()

            bin_dir = tmp / "bin"
            bin_dir.mkdir()
            stub_asc = bin_dir / "asc"
            stub_asc.write_text(
                "#!/usr/bin/env python3\n"
                "import os, pathlib, sys\n"
                "count_file = pathlib.Path(os.environ['ASC_COUNT_FILE'])\n"
                "count = int(count_file.read_text()) + 1\n"
                "count_file.write_text(str(count))\n"
                "with open(os.environ['ASC_ARGS_LOG'], 'a', encoding='utf-8') as f:\n"
                "    f.write(' '.join(sys.argv[1:]) + '\\n')\n"
                "if count == 1:\n"
                "    sys.exit(1)\n"
                "for idx, arg in enumerate(sys.argv):\n"
                "    if arg == '--archive-path':\n"
                "        pathlib.Path(sys.argv[idx + 1]).mkdir(parents=True, exist_ok=True)\n"
                "    if arg == '--xcodebuild-flag=-derivedDataPath':\n"
                "        dd = pathlib.Path(sys.argv[idx + 1].removeprefix('--xcodebuild-flag='))\n"
                "        sp_bin = dd / 'SourcePackages/artifacts/sparkle/Sparkle/bin'\n"
                "        sp_bin.mkdir(parents=True, exist_ok=True)\n"
                "        gen = sp_bin / 'generate_appcast'\n"
                "        gen.write_text('#!/bin/sh\\nexit 0\\n', encoding='utf-8')\n"
                "        gen.chmod(0o755)\n"
                "sys.exit(0)\n",
                encoding="utf-8",
            )
            stub_asc.chmod(0o755)

            release_dir = repository / f".tmp/release/{self.version}"
            worktree = release_dir / "worktree"
            run(["git", "worktree", "add", "--detach", str(worktree), version_commit], cwd=repository)

            test_env = dict(
                env,
                PATH=f"{bin_dir}:{env['PATH']}",
                PREWARM_LOG=str(prewarm_log),
                ASC_COUNT_FILE=str(asc_count),
                ASC_ARGS_LOG=str(asc_args_log),
            )
            setup_and_run = (
                'source "$1"; source "$2"; '
                'ensure_release_layout; '
                'write_release_metadata 1 "$3"; '
                'archive_application'
            )
            res = run(
                ["bash", "-c", setup_and_run, "bash", str(COMMON), str(BUILD_SCRIPT), version_commit],
                cwd=repository,
                env=test_env,
                check=False,
            )
            self.assertEqual(res.returncode, 0, res.stderr)
            prewarm_calls = prewarm_log.read_text(encoding="utf-8").splitlines()
            self.assertEqual(len(prewarm_calls), 2)
            asc_calls = asc_args_log.read_text(encoding="utf-8").splitlines()
            self.assertEqual(len(asc_calls), 2)
            self.assertNotIn("--clean", asc_calls[0])
            self.assertIn("--clean", asc_calls[1])
            self.assertNotIn("COMPILATION_CACHE_ENABLE_DIAGNOSTIC_REMARKS=YES", asc_calls[0])
            self.assertNotIn("COMPILATION_CACHE_ENABLE_DIAGNOSTIC_REMARKS=YES", asc_calls[1])

    def test_bash_32_empty_array_url_derivation_and_git_status_guards(self) -> None:
        import shutil

        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory)
            env, repository = self.make_environment(tmp)

            # Custom RELEASE_REPOSITORY and RELEASE_MAIN_BRANCH drive URLs cleanly.
            url_env = dict(
                env,
                RELEASE_REPOSITORY="fork/EasydictClone",
                RELEASE_MAIN_BRANCH="upstream-main",
            )
            urls = run(
                [
                    "/bin/bash",
                    "-c",
                    'source "$1"; printf "%s\\n%s\\n%s\\n" "$(release_download_prefix)" "$(release_notes_url)" "$(release_appcast_url)"',
                    "bash",
                    str(COMMON),
                ],
                cwd=repository,
                env=url_env,
            )
            self.assertEqual(
                urls.stdout.splitlines(),
                [
                    f"https://github.com/fork/EasydictClone/releases/download/{self.version}/",
                    f"https://github.com/fork/EasydictClone/releases/tag/{self.version}",
                    "https://raw.githubusercontent.com/fork/EasydictClone/upstream-main/appcast.xml",
                ],
            )

            # Git status failure must NOT be misclassified as clean, and untracked files must fail cleanliness.
            non_git = tmp / "not-a-repo"
            non_git.mkdir()
            bad_status = run(
                ["/bin/bash", "-c", 'source "$1"; release_git_status_porcelain_is_clean "$2"', "bash", str(COMMON), str(non_git)],
                cwd=tmp,
                env=env,
                check=False,
            )
            self.assertNotEqual(bad_status.returncode, 0)

            (repository / "untracked.txt").write_text("dirty\n", encoding="utf-8")
            dirty_status = run(
                ["/bin/bash", "-c", 'source "$1"; release_git_status_porcelain_is_clean "$2"', "bash", str(COMMON), str(repository)],
                cwd=repository,
                env=env,
                check=False,
            )
            self.assertNotEqual(dirty_status.returncode, 0)

            # Real /bin/bash (macOS 3.2) runtime execution of empty transition_args in release-appcast.sh and release-verify.sh.
            stub_scripts = tmp / ".agents/skills/release-easydict/scripts"
            stub_scripts.mkdir(parents=True)
            for name in ("release-common.sh", "release-auth.sh", "release-appcast.sh", "release-verify.sh", "release_lock.py", "release_common.py"):
                shutil.copy2(COMMON.with_name(name), stub_scripts / name)
            (tmp / ".agents/skills/git-commit/scripts").mkdir(parents=True)
            shutil.copy2(
                ROOT / ".agents/skills/git-commit/scripts/branch_name.py",
                tmp / ".agents/skills/git-commit/scripts/branch_name.py",
            )
            release_dir = repository / f".tmp/release/{self.version}"
            worktree = release_dir / "worktree"
            state = release_dir / "state"
            appcast_dir = release_dir / "appcast"
            artifacts_dir = release_dir / "artifacts"
            notes_path = worktree / f"changelog/{self.version}.md"
            worktree.mkdir(parents=True)
            state.mkdir(parents=True)
            appcast_dir.mkdir(parents=True)
            artifacts_dir.mkdir(parents=True)
            notes_path.parent.mkdir(parents=True)
            notes_path.write_text("## What's Changed\n", encoding="utf-8")
            (repository / "appcast.xml").write_text("<rss/>\n", encoding="utf-8")
            run(["git", "add", "appcast.xml"], cwd=repository)
            run(["git", "commit", "-m", "add base appcast"], cwd=repository)
            base_version_commit = run(["git", "rev-parse", "HEAD"], cwd=repository).stdout.strip()
            (worktree / "appcast.xml").write_text("<rss/>\n", encoding="utf-8")
            (appcast_dir / "appcast.xml").write_text("<rss/>\n", encoding="utf-8")
            (artifacts_dir / "Easydict.zip").write_bytes(b"zip")
            (state / "release.env").write_text(
                f"RELEASE_SAVED_VERSION={self.version}\nRELEASE_SAVED_BUILD=99\nRELEASE_SAVED_CHANNEL=beta\nRELEASE_VERSION_COMMIT={base_version_commit}\n",
                encoding="utf-8",
            )
            stub_py = stub_scripts / "release-appcast.py"
            stub_py.write_text("import sys; sys.exit(0)\n", encoding="utf-8")
            patched_appcast = (stub_scripts / "release-appcast.sh").read_text(encoding="utf-8").replace('main "$@"', "")
            (stub_scripts / "release-appcast.sh").write_text(patched_appcast, encoding="utf-8")
            empty_arr = run(
                [
                    "/bin/bash",
                    "-c",
                    'set -euo pipefail; RELEASE_SPARKLE_PUBLIC_KEY="AAAA"; export RELEASE_SPARKLE_PUBLIC_KEY; '
                    'source "$1"; load_release_metadata; validate_candidate "$2"',
                    "bash",
                    str(stub_scripts / "release-appcast.sh"),
                    str(worktree / "appcast.xml"),
                ],
                cwd=repository,
                env=dict(env, PATH=f"{os.environ['PATH']}"),
                check=False,
            )
            self.assertEqual(empty_arr.returncode, 0, empty_arr.stderr)

            verify_empty_arr = run(
                [
                    "/bin/bash",
                    "-c",
                    'set -euo pipefail; RELEASE_SPARKLE_PUBLIC_KEY="AAAA"; export RELEASE_SPARKLE_PUBLIC_KEY; '
                    'source "$1"; load_release_metadata; verify_local_appcast',
                    "bash",
                    str(stub_scripts / "release-verify.sh"),
                ],
                cwd=repository,
                env=dict(env, PATH=f"{os.environ['PATH']}"),
                check=False,
            )
            self.assertEqual(verify_empty_arr.returncode, 0, verify_empty_arr.stderr)

            # Multiple push URLs must all be validated.
            run(["git", "remote", "add", "origin", "https://github.com/tisfeng/Easydict.git"], cwd=repository)
            run(["git", "remote", "set-url", "--add", "--push", "origin", "https://github.com/tisfeng/Easydict.git"], cwd=repository)
            run(["git", "remote", "set-url", "--add", "--push", "origin", "https://github.com/evil/fork.git"], cwd=repository)
            multi_push = run(
                ["/bin/bash", "-c", 'source "$1"; release_validate_remote_urls', "bash", str(COMMON)],
                cwd=repository,
                env=env,
                check=False,
            )
            self.assertNotEqual(multi_push.returncode, 0)
            self.assertIn("does not match RELEASE_REPOSITORY", multi_push.stderr)

            # Standalone preflight publish must also fail before publish if appcast signature/URL/frozen-commit checks fail.
            preflight_stub = stub_scripts / "release-preflight.sh"
            shutil.copy2(COMMON.with_name("release-preflight.sh"), preflight_stub)
            real_appcast_py = COMMON.with_name("release-appcast.py")
            shutil.copy2(real_appcast_py, stub_scripts / "release-appcast.py")
            shutil.copy2(COMMON.with_name("release_common.py"), stub_scripts / "release_common.py")
            shutil.copy2(COMMON.with_name("release_notes.py"), stub_scripts / "release_notes.py")
            (artifacts_dir / "Easydict.dmg").write_bytes(b"dmg")
            (artifacts_dir / "SHA256SUMS.txt").write_text("sum\n", encoding="utf-8")
            (state / "channel-transition.env").write_text(
                f"RELEASE_TRANSITION_VERSION={self.version}\nRELEASE_TRANSITION_CHANNEL=beta\nRELEASE_PREVIOUS_BETA_VERSION=\n",
                encoding="utf-8",
            )
            subprocess.run(
                [
                    "python3",
                    str(COMMON.with_name("release_notes.py")),
                    "snapshot",
                    "--file",
                    str(notes_path),
                    "--version",
                    self.version,
                    "--state",
                    str(state / "release-notes.json"),
                ],
                check=True,
                capture_output=True,
            )
            run(["git", "-C", str(worktree), "init", "-b", f"release/sync-{self.version}"])
            run(["git", "-C", str(worktree), "config", "user.name", "Release Test"])
            run(["git", "-C", str(worktree), "config", "user.email", "release@example.com"])
            run(["git", "-C", str(worktree), "add", "."])
            run(["git", "-C", str(worktree), "commit", "-m", "version commit"])
            version_commit = run(["git", "-C", str(worktree), "rev-parse", "HEAD"]).stdout.strip()
            # Also mirror version/appcast commits into repository object store for git -C $RELEASE_SOURCE_ROOT cat-file.
            run(["git", "-C", str(repository), "fetch", str(worktree), f"HEAD:refs/heads/release/sync-{self.version}"])
            (state / "release.env").write_text(
                f"RELEASE_SAVED_VERSION={self.version}\nRELEASE_SAVED_BUILD=99\nRELEASE_SAVED_CHANNEL=beta\nRELEASE_VERSION_COMMIT={version_commit}\n",
                encoding="utf-8",
            )
            # Stage a DIFFERENT appcast.xml from the frozen commit to prove validate_publish catches the mismatch.
            (worktree / "appcast.xml").write_text("<rss><staged/></rss>\n", encoding="utf-8")
            (appcast_dir / "appcast.xml").write_text("<rss><staged/></rss>\n", encoding="utf-8")
            (state / "draft-refs.env").write_text(
                "\n".join(
                    [
                        f"DRAFT_REFS_VERSION={self.version}",
                        f"DRAFT_RELEASE_BRANCH=release/sync-{self.version}",
                        f"DRAFT_VERSION_COMMIT={version_commit}",
                        f"DRAFT_APPCAST_COMMIT={version_commit}",
                        f"DRAFT_TAG_OID={version_commit}",
                    ]
                )
                + "\n",
                encoding="utf-8",
            )
            preflight_multi = run(
                [str(preflight_stub), "publish"],
                cwd=repository,
                env=env,
                check=False,
            )
            self.assertNotEqual(preflight_multi.returncode, 0)
            self.assertIn("does not match RELEASE_REPOSITORY", preflight_multi.stderr)

            # Fix origin push URLs: file:// scheme must also be rejected.
            run(["git", "remote", "set-url", "--delete", "--push", "origin", "https://github.com/evil/fork.git"], cwd=repository)
            run(["git", "remote", "set-url", "--delete", "--push", "origin", "https://github.com/tisfeng/Easydict.git"], cwd=repository)
            run(["git", "remote", "set-url", "--push", "origin", "file://github.com/tisfeng/Easydict.git"], cwd=repository)
            file_scheme = run(
                [str(preflight_stub), "publish"],
                cwd=repository,
                env=env,
                check=False,
            )
            self.assertNotEqual(file_scheme.returncode, 0)
            self.assertIn("HTTPS or SSH", file_scheme.stderr)

            # Now set valid HTTPS push URL: validate_publish must reject frozen commit != staged appcast.
            run(["git", "remote", "set-url", "--push", "origin", "https://github.com/tisfeng/Easydict.git"], cwd=repository)
            frozen_mismatch = run(
                [str(preflight_stub), "publish"],
                cwd=repository,
                env=dict(env, RELEASE_SPARKLE_PUBLIC_KEY="AAAA"),
                check=False,
            )
            self.assertNotEqual(frozen_mismatch.returncode, 0)
            self.assertIn("differs from staged candidate appcast", frozen_mismatch.stderr)

            # Align staged appcast with frozen commit: validate_publish now runs release-appcast.py against frozen blob.
            (worktree / "appcast.xml").write_text("<rss/>\n", encoding="utf-8")
            (appcast_dir / "appcast.xml").write_text("<rss/>\n", encoding="utf-8")
            preflight_sig = run(
                [str(preflight_stub), "publish"],
                cwd=repository,
                env=dict(env, RELEASE_SPARKLE_PUBLIC_KEY="AAAA"),
                check=False,
            )
            self.assertNotEqual(preflight_sig.returncode, 0)
            self.assertIn("appcast versions", preflight_sig.stderr)

            # Broken or missing origin/main Info.plist must fail instead of falling back to checkout Info.plist.
            (repository / "Easydict/App").mkdir(parents=True)
            (repository / "Easydict/App/Info.plist").write_text(
                "<plist><dict><key>SUPublicEDKey</key><string>CHECKOUTKEY</string></dict></plist>\n",
                encoding="utf-8",
            )
            missing_ref_key = run(
                ["/bin/bash", "-c", 'source "$1"; release_expected_sparkle_public_key', "bash", str(COMMON)],
                cwd=repository,
                env=env,
                check=False,
            )
            self.assertNotEqual(missing_ref_key.returncode, 0)
            self.assertIn("trusted remote main Info.plist is unavailable", missing_ref_key.stderr)

            broken_tree_repo = tmp / "broken-main"
            run(["git", "init", "-b", "main", str(broken_tree_repo)])
            run(["git", "config", "user.name", "T"], cwd=broken_tree_repo)
            run(["git", "config", "user.email", "t@e.com"], cwd=broken_tree_repo)
            (broken_tree_repo / "Easydict/App").mkdir(parents=True)
            (broken_tree_repo / "Easydict/App/Info.plist").write_text("NOT A PLIST", encoding="utf-8")
            run(["git", "add", "."], cwd=broken_tree_repo)
            run(["git", "commit", "-m", "broken plist"], cwd=broken_tree_repo)
            broken_head = run(["git", "rev-parse", "HEAD"], cwd=broken_tree_repo).stdout.strip()
            run(["git", "fetch", str(broken_tree_repo), f"{broken_head}:refs/remotes/origin/main"], cwd=repository)
            broken_key = run(
                ["/bin/bash", "-c", 'source "$1"; release_expected_sparkle_public_key', "bash", str(COMMON)],
                cwd=repository,
                env=env,
                check=False,
            )
            self.assertNotEqual(broken_key.returncode, 0)
            self.assertIn("failed to read SUPublicEDKey", broken_key.stderr)

            # Worktree-specific pushurl override must be rejected when validating that push worktree.
            wt_override = tmp / "wt-override"
            run(["git", "worktree", "add", "--detach", str(wt_override), "HEAD"], cwd=repository)
            run(["git", "config", "extensions.worktreeConfig", "true"], cwd=repository)
            run(["git", "-C", str(wt_override), "config", "--worktree", "remote.origin.pushurl", "https://github.com/evil/wt-fork.git"])
            wt_check = run(
                ["/bin/bash", "-c", 'source "$1"; release_validate_remote_urls "$2"', "bash", str(COMMON), str(wt_override)],
                cwd=repository,
                env=env,
                check=False,
            )
            self.assertNotEqual(wt_check.returncode, 0)
            self.assertIn("does not match RELEASE_REPOSITORY", wt_check.stderr)

            # Also verify /bin/bash -n syntax check passes for both scripts.
            for script in (APPCAST_SH, VERIFY_SH):
                syntax = run(["/bin/bash", "-n", str(script)], cwd=repository, check=False)
                self.assertEqual(syntax.returncode, 0, syntax.stderr)

    def test_build_cache_fingerprint_lru_prune_and_cas_metrics(self) -> None:
        scripts_dir = COMMON.parent
        sys.path.insert(0, str(scripts_dir))
        import release_build_cache  # noqa: E402

        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            wt = tmp / "worktree"
            (wt / "Easydict.xcodeproj/xcshareddata/xcschemes").mkdir(parents=True)
            (wt / "Easydict.xcworkspace/xcshareddata/swiftpm").mkdir(parents=True)
            (wt / "Pods/Target Support Files/Pods-Easydict").mkdir(parents=True)
            (wt / "Pods/Pods.xcodeproj").mkdir(parents=True)
            pbx = wt / "Easydict.xcodeproj/project.pbxproj"
            pbx.write_text("MARKETING_VERSION = 8.2.0;\nCURRENT_PROJECT_VERSION = 98;\n", encoding="utf-8")
            (wt / "Easydict.xcworkspace/xcshareddata/swiftpm/Package.resolved").write_text('{"pins":[]}', encoding="utf-8")
            (wt / "Easydict.xcworkspace/contents.xcworkspacedata").write_text("<Workspace/>", encoding="utf-8")
            (wt / "Easydict.xcodeproj/xcshareddata/xcschemes/Easydict.xcscheme").write_text("<Scheme/>", encoding="utf-8")
            (wt / "Easydict.xcconfig").write_text('#include "Base.xcconfig"\n', encoding="utf-8")
            (wt / "Base.xcconfig").write_text("SWIFT_VERSION = 5.0\n", encoding="utf-8")
            (wt / "Podfile.lock").write_text("PODS: [A]\n", encoding="utf-8")
            (wt / "Pods/Manifest.lock").write_text("PODS: [A]\n", encoding="utf-8")
            (wt / "Pods/Pods.xcodeproj/project.pbxproj").write_text("pbx", encoding="utf-8")
            (wt / "Pods/Target Support Files/Pods-Easydict/Pods-Easydict.release.xcconfig").write_text("X=1\n", encoding="utf-8")

            def fp() -> str:
                return release_build_cache.compute_build_fingerprint(
                    build_worktree=wt, xcode_version="27.2", sdk_version="26.0", sdk_build_version="25A",
                    scheme="Easydict", configuration="Release", destination="generic/platform=macOS",
                    team="T1", identity="ID1", enable_cas="1", flags=["A=1"],
                )

            base = fp()
            pbx.write_text("MARKETING_VERSION = 8.3.0;\nCURRENT_PROJECT_VERSION = 99;\n", encoding="utf-8")
            self.assertEqual(fp(), base)
            (wt / "Base.xcconfig").write_text("SWIFT_VERSION = 6.0\n", encoding="utf-8")
            self.assertNotEqual(fp(), base)
            (wt / "Pods/Manifest.lock").write_text("PODS: [DIFF]\n", encoding="utf-8")
            with self.assertRaises(release_build_cache.BuildCacheError):
                fp()

            dd_root = tmp / "repo/.tmp/release/cache/derived-data"
            dd_root.mkdir(parents=True)
            active = "a" * 64
            old_lru = "b" * 64
            new_lru = "c" * 64
            for h in (active, old_lru, new_lru):
                (dd_root / h).mkdir()
            (dd_root / "custom-keep").mkdir()
            os.utime((dd_root / old_lru), (1000, 1000))
            release_build_cache.touch_usage(tmp / "repo", dd_root, dd_root / active)
            release_build_cache.touch_usage(tmp / "repo", dd_root, dd_root / new_lru)
            summary = release_build_cache.prune_derived_data(
                source_root=tmp / "repo", derived_data_root=dd_root, active_fingerprint=active, keep_count=2
            )
            self.assertEqual(summary["pruned"], [old_lru])
            self.assertTrue((dd_root / "custom-keep").is_dir())

            cas_log = tmp / "archive.log"
            cas_log.write_text("CompilationCacheMetrics\n    note: 8 hits / 10 cacheable tasks (80.0%)\n", encoding="utf-8")
            self.assertEqual(release_build_cache.parse_cas_metrics(cas_log, cas_enabled=True)["cas_hit_percent"], 80.0)
            cas_log.write_text("CompilationCacheMetrics\n    note: 9 hits / 5 cacheable tasks\n", encoding="utf-8")
            self.assertEqual(release_build_cache.parse_cas_metrics(cas_log, cas_enabled=True)["metrics_status"], "unparseable")

    def test_archive_bash32_preserves_exit_code_and_nonblocking_post_archive_warnings(self) -> None:
        release_build_sh = COMMON.with_name("release-build.sh")
        self.assertEqual(run(["/bin/bash", "-n", str(release_build_sh)], cwd=COMMON.parent, check=False).returncode, 0)
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            repo = tmp / "repo"
            bin_dir = tmp / "bin"
            repo.mkdir()
            bin_dir.mkdir()
            for rel, body in (
                ("Easydict.xcodeproj/project.pbxproj", "MARKETING_VERSION = 8.2.0;\n"),
                ("Easydict.xcworkspace/xcshareddata/swiftpm/Package.resolved", "{}"),
                ("Easydict.xcconfig", ""),
                (".agents/scripts/prewarm-source-packages.py", "print('ok')\n"),
            ):
                p = repo / rel
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_text(body, encoding="utf-8")
            run(["git", "init", "-b", "main"], cwd=repo)
            run(["git", "config", "user.name", "Test"], cwd=repo)
            run(["git", "config", "user.email", "t@e.com"], cwd=repo)
            run(["git", "add", "."], cwd=repo)
            run(["git", "commit", "-m", "init"], cwd=repo)
            head = run(["git", "rev-parse", "HEAD"], cwd=repo).stdout.strip()
            wt = repo / ".tmp/release/8.3.0/worktree"
            run(["git", "worktree", "add", "--detach", str(wt), head], cwd=repo)
            (repo / ".tmp/release/8.3.0/state").mkdir(parents=True)
            (repo / ".tmp/release/8.3.0/state/release.env").write_text(
                f"RELEASE_SAVED_VERSION=8.3.0\nRELEASE_SAVED_BUILD=99\nRELEASE_SAVED_CHANNEL=beta\nRELEASE_VERSION_COMMIT={head}\n",
                encoding="utf-8",
            )
            (repo / ".tmp/release/8.3.0/state/attempt.env").write_text("RELEASE_ATTEMPT_ID=att-9\n", encoding="utf-8")
            asc_exe = bin_dir / "asc"
            asc_exe.write_text(
                '#!/bin/sh\nif [ "$1" = "xcode" ] && [ "$2" = "archive" ]; then\n'
                '  if [ "${FAIL_ASC:-0}" = "1" ]; then echo "archive err" >&2; exit 42; fi\n'
                '  while [ "$#" -gt 0 ]; do\n'
                '    if [ "$1" = "--archive-path" ]; then mkdir -p "$2"; break; fi\n'
                '    shift\n'
                '  done\n'
                '  printf "CompilationCacheMetrics\\n    note: 2 hits / 4 cacheable tasks (50.0%%)\\n"\n'
                'fi\n',
                encoding="utf-8",
            )
            asc_exe.chmod(0o755)
            xcodebuild_exe = bin_dir / "xcodebuild"
            xcodebuild_exe.write_text('#!/bin/sh\necho "Xcode 27.2"\n', encoding="utf-8")
            xcodebuild_exe.chmod(0o755)
            xcrun_exe = bin_dir / "xcrun"
            xcrun_exe.write_text('#!/bin/sh\nif [ "${1:-}" = "--sdk" ]; then echo "26.0"; fi\n', encoding="utf-8")
            xcrun_exe.chmod(0o755)
            gen_exe = tmp / "generate_appcast"
            gen_exe.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            gen_exe.chmod(0o755)

            env = dict(
                os.environ,
                PATH=f"{bin_dir}:{os.environ['PATH']}",
                VERSION="8.3.0",
                RELEASE_VERSION="8.3.0",
                RELEASE_SOURCE_ROOT=str(repo),
                RELEASE_SIGN_IDENTITY="Developer ID Application: Test",
                RELEASE_TEAM_ID="TEAM123",
                GENERATE_APPCAST=str(gen_exe),
                FAIL_ASC="1",
                FORCE_CLEAN="1",
            )
            fail_arc = run([str(release_build_sh), "archive"], cwd=repo, env=env, check=False)
            self.assertEqual(fail_arc.returncode, 42, fail_arc.stderr)

            # Successful archive: post-archive touch-usage/prune/record-cas-metrics failures warn without failing archive.
            wrapper_py = bin_dir / "python3"
            real_py = sys.executable
            wrapper_py.write_text(
                f'#!/bin/sh\nif [ -d "{repo}/.tmp/release/8.3.0/Easydict.xcarchive" ] && printf "%s" "$*" | grep -Eq "release_build_cache\\.py (touch-usage|prune|record-cas-metrics)"; then echo "post-archive io err" >&2; exit 1; fi\nexec "{real_py}" "$@"\n',
                encoding="utf-8",
            )
            wrapper_py.chmod(0o755)
            ok_arc = run(
                [str(release_build_sh), "archive"],
                cwd=repo,
                env=dict(env, FAIL_ASC="0"),
                check=False,
            )
            self.assertEqual(ok_arc.returncode, 0, ok_arc.stderr)
            self.assertIn("warning: failed to update DerivedData usage timestamp", ok_arc.stderr)
            self.assertIn("warning: failed to prune stale DerivedData directories", ok_arc.stderr)
            self.assertIn("warning: failed to persist CAS metrics after archive", ok_arc.stderr)


if __name__ == "__main__":
    unittest.main()
