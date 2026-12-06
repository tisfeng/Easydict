#!/usr/bin/env python3
"""Tests for recoverable notarization state machine and package stapling invariants."""

from __future__ import annotations

import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import unittest

TESTS_DIR = Path(__file__).resolve().parent
SCRIPTS_DIR = TESTS_DIR.parent / "scripts"
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

import release_common  # noqa: E402
import release_notarize  # noqa: E402


def _make_stub_exe(path: Path, body: str) -> None:
    path.write_text("#!/bin/sh\nset -eu\n" + body.lstrip(), encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


def _setup_package_sandbox(root: Path, *, asc_body: str, codesign_body: str = "", stapler_body: str = "") -> tuple[Path, Path, dict[str, str]]:
    repo = root / "repo"
    bin_dir = root / "bin"
    repo.mkdir(parents=True)
    bin_dir.mkdir(parents=True)

    rel_dir = repo / ".tmp/release/8.3.0"
    (rel_dir / "state").mkdir(parents=True)
    (rel_dir / "notary").mkdir(parents=True)
    (rel_dir / "artifacts").mkdir(parents=True)
    (rel_dir / "export/Easydict.app/Contents/MacOS").mkdir(parents=True)
    (rel_dir / "export/Easydict.app/Contents/Info.plist").write_text("<plist/>", encoding="utf-8")
    (rel_dir / "export/Easydict.app/Contents/MacOS/Easydict").write_bytes(b"mach-o")
    (rel_dir / "artifacts/Easydict.zip").write_bytes(b"zip-bytes")
    (rel_dir / "state/release.env").write_text(
        "RELEASE_SAVED_VERSION=8.3.0\nRELEASE_SAVED_BUILD=99\nRELEASE_SAVED_CHANNEL=beta\nRELEASE_VERSION_COMMIT=deadbeef\n",
        encoding="utf-8",
    )
    (rel_dir / "state/attempt.env").write_text("RELEASE_ATTEMPT_ID=att-1\n", encoding="utf-8")

    _make_stub_exe(bin_dir / "asc", asc_body)
    _make_stub_exe(bin_dir / "xcrun", stapler_body or 'case "${2:-}" in\n  staple) : > "$3.stapled" ;;\n  validate) : ;;\nesac\n')
    _make_stub_exe(bin_dir / "spctl", "exit 0\n")
    _make_stub_exe(
        bin_dir / "codesign",
        codesign_body
        or 'if [ "${1:-}" = "-dv" ]; then printf "Authority=Developer ID Application: Test\\nTeamIdentifier=TEAM123\\nCDHash=cd123\\nTimestamp=now\\n" >&2; fi\n',
    )
    _make_stub_exe(bin_dir / "create-dmg", 'printf "dmg-payload" > "$5/Easydict.dmg"\n')
    _make_stub_exe(bin_dir / "ditto", 'printf "zip" > "${@: -1}"\n')

    env = dict(
        os.environ,
        PATH=f"{bin_dir}:{os.environ['PATH']}",
        VERSION="8.3.0",
        RELEASE_VERSION="8.3.0",
        RELEASE_SOURCE_ROOT=str(repo),
        RELEASE_SIGN_IDENTITY="Developer ID Application: Test",
        RELEASE_TEAM_ID="TEAM123",
        EASYDICT_NOTARY_POLL_INTERVAL="0",
        EASYDICT_NOTARY_TIMEOUT_SECONDS="10",
    )
    return SCRIPTS_DIR, rel_dir, env


class NotarizeUnitTests(unittest.TestCase):
    def test_env_classification_and_parameter_bounds(self) -> None:
        old_u, old_l = os.environ.get("NO_PROXY"), os.environ.get("no_proxy")
        try:
            os.environ["NO_PROXY"] = "localhost"
            os.environ["no_proxy"] = "*"
            env = release_notarize.build_notary_env("notary.s3.amazonaws.com", None)
            self.assertEqual(env["NO_PROXY"], "localhost,notary.s3.amazonaws.com")
            self.assertEqual(env["no_proxy"], "*")
            self.assertEqual(env["ASC_UPLOAD_TIMEOUT"], "15m")
        finally:
            if old_u is None:
                os.environ.pop("NO_PROXY", None)
            else:
                os.environ["NO_PROXY"] = old_u
            if old_l is None:
                os.environ.pop("no_proxy", None)
            else:
                os.environ["no_proxy"] = old_l

        self.assertTrue(release_notarize._is_permanent_status_error("HTTP/2 404"))
        self.assertTrue(release_notarize._is_permanent_status_error('{"code": "NOT_FOUND"}'))
        with self.assertRaises(release_notarize.NotarizeError):
            release_notarize._parse_nonneg_float("nan", 1.0, "T", allow_zero=False)
        with self.assertRaises(release_notarize.NotarizeError):
            release_notarize._parse_nonneg_float("0", 1.0, "T", allow_zero=False)

    def test_unknown_submit_outcome_does_not_retry_and_preserves_submitting(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            bin_dir = tmp / "bin"
            bin_dir.mkdir()
            calls = tmp / "submit.calls"
            _make_stub_exe(
                bin_dir / "asc",
                f"""
case "${{2:-}}" in
  submit)
    echo "1" >> "{calls}"
    echo "status 401 unauthorized" >&2
    exit 1
    ;;
  list)
    echo '{{"data": []}}'
    ;;
esac
""",
            )
            notary_dir = tmp / "notary"
            notary_dir.mkdir()
            artifact = notary_dir / "Easydict-app.zip"
            artifact.write_bytes(b"zip")
            state_path = tmp / "notarization-app.json"
            old_path = os.environ["PATH"]
            try:
                os.environ["PATH"] = f"{bin_dir}:{old_path}"
                # Both initial submit failure (even with HTTP 401 text) and direct re-call without
                # expect_resume must preserve submitting and NEVER invoke a second submit.
                for expect_resume in (False, False, True):
                    with self.assertRaises(release_notarize.NotarizeError):
                        release_notarize.run_submit_and_poll(
                            state_path=state_path,
                            log_dir=tmp / "logs",
                            version="8.3.0",
                            attempt_id="a1",
                            version_commit="deadbeef",
                            kind="app",
                            source_identity="src1",
                            artifact_path=artifact,
                            direct_hosts="s3.example.com",
                            notary_dir=notary_dir,
                            expect_resume=expect_resume,
                        )
            finally:
                os.environ["PATH"] = old_path

            self.assertEqual(len(calls.read_text(encoding="utf-8").splitlines()), 1)
            state = json.loads(state_path.read_text(encoding="utf-8"))
            self.assertEqual(state["status"], "submitting")
            inspected = release_notarize.inspect_state(
                state_path=state_path,
                version="8.3.0",
                attempt_id="a1",
                version_commit="deadbeef",
                kind="app",
                source_identity="src1",
                notary_dir=notary_dir,
            )
            self.assertEqual(inspected["action"], "recover-submitting")

            # Legacy persisted "failed" status without confirmed submission ID also fails closed before rebuild.
            legacy_failed = tmp / "legacy-failed.json"
            release_common.atomic_write_json(legacy_failed, {**state, "status": "failed"})
            with self.assertRaises(release_notarize.NotarizeError):
                release_notarize.inspect_state(
                    state_path=legacy_failed,
                    version="8.3.0",
                    attempt_id="a1",
                    version_commit="deadbeef",
                    kind="app",
                    source_identity="src1",
                    notary_dir=notary_dir,
                )

    def test_ambiguous_list_refuses_submit_and_invalid_fetches_failure_log(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            bin_dir = tmp / "bin"
            bin_dir.mkdir()
            now_iso = release_common.now_iso8601()
            _make_stub_exe(
                bin_dir / "asc",
                f"""
case "${{2:-}}" in
  list)
    printf '{{"data":[{{"id":"s1","attributes":{{"name":"Easydict-app.zip","status":"In Progress","createdDate":"{now_iso}"}}}},{{"id":"s2","attributes":{{"name":"Easydict-app.zip","status":"In Progress","createdDate":"{now_iso}"}}}}]}}'
    ;;
esac
""",
            )
            notary_dir = tmp / "notary"
            notary_dir.mkdir()
            artifact = notary_dir / "Easydict-app.zip"
            artifact.write_bytes(b"zip")
            state_path = tmp / "state.json"
            release_common.atomic_write_json(
                state_path,
                {
                    "version": "8.3.0",
                    "attempt_id": "a1",
                    "version_commit": "deadbeef",
                    "kind": "app",
                    "source_identity": "src1",
                    "upload_artifact_path": str(artifact),
                    "upload_artifact_name": artifact.name,
                    "upload_artifact_sha256": release_common.file_sha256(artifact),
                    "status": "submitting",
                    "started_at": now_iso,
                },
            )
            old_path = os.environ["PATH"]
            try:
                os.environ["PATH"] = f"{bin_dir}:{old_path}"
                with self.assertRaisesRegex(release_notarize.NotarizeError, "refusing duplicate submit"):
                    release_notarize.run_submit_and_poll(
                        state_path=state_path,
                        log_dir=tmp / "logs",
                        version="8.3.0",
                        attempt_id="a1",
                        version_commit="deadbeef",
                        kind="app",
                        source_identity="src1",
                        artifact_path=artifact,
                        direct_hosts="",
                        notary_dir=notary_dir,
                        expect_resume=True,
                    )

                # Rejected submission fetches failure log & inspect reports fail-rejected.
                _make_stub_exe(
                    bin_dir / "asc",
                    """
case "${2:-}" in
  submit) printf '{"data":{"id":"sub-bad","attributes":{"status":"In Progress"}}}' ;;
  status) printf '{"data":{"id":"sub-bad","attributes":{"status":"Invalid"}}}' ;;
  log) printf '{"statusSummary":"Invalid"}' > "$7" ;;
esac
""",
                )
                bad_state = tmp / "bad.json"
                with self.assertRaisesRegex(release_notarize.NotarizeError, "status Invalid"):
                    release_notarize.run_submit_and_poll(
                        state_path=bad_state,
                        log_dir=tmp / "logs",
                        version="8.3.0",
                        attempt_id="a2",
                        version_commit="deadbeef",
                        kind="app",
                        source_identity="src1",
                        artifact_path=artifact,
                        direct_hosts="",
                        notary_dir=notary_dir,
                    )
                inspected = release_notarize.inspect_state(
                    state_path=bad_state,
                    version="8.3.0",
                    attempt_id="a2",
                    version_commit="deadbeef",
                    kind="app",
                    source_identity="src1",
                    notary_dir=notary_dir,
                )
                self.assertEqual(inspected["action"], "fail-rejected")
                self.assertTrue(Path(inspected["log_path"]).is_file())
            finally:
                os.environ["PATH"] = old_path


class PackageNotarizeIntegrationTests(unittest.TestCase):
    def test_dmg_keeps_unstaped_copy_verifies_sha_and_blocks_codesign_failure(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            dmg_calls = tmp / "dmg.submits"
            asc_stub = f"""
case "${{2:-}}" in
  submit) echo 1 >> "{dmg_calls}"; printf '{{"data":{{"id":"sub-dmg","attributes":{{"status":"Accepted"}}}}}}' ;;
esac
"""
            scripts_dir, rel_dir, env = _setup_package_sandbox(
                tmp,
                asc_body=asc_stub,
                stapler_body='case "${2:-}" in\n  staple) printf "::stapled" >> "$3" ;;\n  validate) : ;;\nesac\n',
            )
            res = subprocess.run(
                [str(scripts_dir / "release-package.sh"), "dmg"], env=env, capture_output=True, text=True, check=False
            )
            self.assertEqual(res.returncode, 0, res.stderr)
            state = json.loads((rel_dir / "state/notarization-dmg.json").read_text(encoding="utf-8"))
            unstaped = Path(state["upload_artifact_path"])
            final_dmg = rel_dir / "artifacts/Easydict.dmg"
            self.assertTrue(unstaped.is_file() and final_dmg.is_file())
            self.assertEqual(release_common.file_sha256(unstaped), state["upload_artifact_sha256"])
            self.assertEqual(release_common.file_sha256(final_dmg), state["final_artifact_sha256"])
            self.assertNotEqual(state["upload_artifact_sha256"], state["final_artifact_sha256"])
            self.assertIn("Easydict.dmg", (rel_dir / "artifacts/SHA256SUMS.txt").read_text(encoding="utf-8"))

            # If final DMG drifts, re-running dmg recovers from preserved unstaped copy without resubmitting.
            final_dmg.write_bytes(b"corrupted-dmg")
            res2 = subprocess.run(
                [str(scripts_dir / "release-package.sh"), "dmg"], env=env, capture_output=True, text=True, check=False
            )
            self.assertEqual(res2.returncode, 0, res2.stderr)
            self.assertEqual(len(dmg_calls.read_text(encoding="utf-8").splitlines()), 1)
            self.assertEqual(release_common.file_sha256(final_dmg), state["final_artifact_sha256"])

            # Fail closed if codesign fails during app verification.
            scripts_fail, _, env_fail = _setup_package_sandbox(
                tmp / "fail",
                asc_body=asc_stub,
                codesign_body="exit 1\n",
            )
            fail_res = subprocess.run(
                [str(scripts_fail / "release-package.sh"), "notarize-app"],
                env=env_fail,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertNotEqual(fail_res.returncode, 0)
            self.assertIn("signature verification failed", fail_res.stderr)


if __name__ == "__main__":
    unittest.main()
