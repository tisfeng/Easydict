"""Focused tests for release timing and build-cache safety helpers."""

from __future__ import annotations

import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[4]
COMMON = ROOT / ".agents/skills/release-easydict/scripts/release-common.sh"
AUTH = ROOT / ".agents/skills/release-easydict/scripts/release-auth.sh"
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
        with tempfile.TemporaryDirectory() as directory:
            env, repository = self.make_environment(Path(directory))
            lock_dir = repository / ".tmp/release/cache/build.lock"
            lock_dir.mkdir(parents=True)
            (lock_dir / "owner").write_text("pid=123\nversion=other\n", encoding="utf-8")
            result = self.invoke(
                "ensure_release_layout; acquire_release_build_lock",
                cwd=repository,
                env=env,
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("release build cache is locked", result.stderr)

    def test_read_project_value_passes_json_flag_to_asc(self) -> None:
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
                    'printf "%s %s\\n" "$(read_project_value version)" '
                    '"$(read_project_value buildNumber)"',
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
            self.assertEqual(result.stdout, "1.2.3 42\n")

            calls = [
                line
                for line in args_log.read_text(encoding="utf-8").splitlines()
                if line
            ]
            self.assertEqual(len(calls), 22)
            for offset in (0, 11):
                self.assertEqual(
                    calls[offset : offset + 11],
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


if __name__ == "__main__":
    unittest.main()
