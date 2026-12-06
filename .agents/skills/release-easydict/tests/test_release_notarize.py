#!/usr/bin/env python3
"""In-process tests for recoverable notarization state machine and package stapling invariants."""

from __future__ import annotations

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

TESTS_DIR = Path(__file__).resolve().parent
SCRIPTS_DIR = TESTS_DIR.parent / "scripts"
for p in (str(TESTS_DIR), str(SCRIPTS_DIR)):
    if p not in sys.path:
        sys.path.insert(0, p)

from release_pkg import package_notary as notary  # noqa: E402
from release_pkg.core import ReleaseContext, ReleaseError, atomic_write_json, file_sha256, now_iso8601  # noqa: E402


def _make_stub_exe(path: Path, body: str) -> None:
    path.write_text("#!/bin/sh\nset -eu\n" + body.lstrip(), encoding="utf-8")
    path.chmod(0o755)


class NotarizeUnitAndIntegrationTests(unittest.TestCase):
    def test_env_classification_and_parameter_bounds(self) -> None:
        env = notary.build_notary_env("notary.s3.amazonaws.com", None, {"NO_PROXY": "localhost", "no_proxy": "*"})
        self.assertEqual((env["NO_PROXY"], env["no_proxy"], env["ASC_UPLOAD_TIMEOUT"]), ("localhost,notary.s3.amazonaws.com", "*", "15m"))
        self.assertTrue(notary._is_permanent_status_error("HTTP/2 404"))
        self.assertTrue(notary._is_permanent_status_error('{"code": "NOT_FOUND"}'))
        with self.assertRaises(notary.NotarizeError):
            notary._parse_nonneg_float("nan", 1.0, "T", allow_zero=False)
        with self.assertRaises(notary.NotarizeError):
            notary._parse_nonneg_float("0", 1.0, "T", allow_zero=False)

    def test_unknown_submit_outcome_does_not_retry_and_preserves_submitting(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            bin_dir = tmp / "bin"
            bin_dir.mkdir()
            calls = tmp / "submit.calls"
            _make_stub_exe(bin_dir / "asc", f'case "${{2:-}}" in\n  submit) echo 1 >> "{calls}"; echo "status 401 unauthorized" >&2; exit 1 ;;\n  list) echo \'{{"data": []}}\' ;;\nesac\n')
            notary_dir = tmp / "notary"
            notary_dir.mkdir()
            artifact = notary_dir / "Easydict-app.zip"
            artifact.write_bytes(b"zip")
            state_path = tmp / "notarization-app.json"
            old_path, old_poll = os.environ["PATH"], os.environ.get("EASYDICT_NOTARY_POLL_INTERVAL")
            try:
                os.environ["PATH"] = f"{bin_dir}:{old_path}"
                os.environ["EASYDICT_NOTARY_POLL_INTERVAL"] = "0"
                for expect_resume in (False, False, True):
                    with self.assertRaises(notary.NotarizeError):
                        notary.run_submit_and_poll(
                            state_path=state_path, log_dir=tmp / "logs", version="8.3.0", attempt_id="a1",
                            version_commit="deadbeef", kind="app", source_identity="src1", artifact_path=artifact,
                            direct_hosts="s3.example.com", notary_dir=notary_dir, expect_resume=expect_resume,
                        )
            finally:
                os.environ["PATH"] = old_path
                if old_poll is None:
                    os.environ.pop("EASYDICT_NOTARY_POLL_INTERVAL", None)
                else:
                    os.environ["EASYDICT_NOTARY_POLL_INTERVAL"] = old_poll

            self.assertEqual(len(calls.read_text(encoding="utf-8").splitlines()), 1)
            state = json.loads(state_path.read_text(encoding="utf-8"))
            self.assertEqual(state["status"], "submitting")
            self.assertEqual(notary.inspect_state(state_path=state_path, version="8.3.0", attempt_id="a1", version_commit="deadbeef", kind="app", source_identity="src1", notary_dir=notary_dir)["action"], "recover-submitting")
            legacy_failed = tmp / "legacy-failed.json"
            atomic_write_json(legacy_failed, {**state, "status": "failed"})
            with self.assertRaises(notary.NotarizeError):
                notary.inspect_state(state_path=legacy_failed, version="8.3.0", attempt_id="a1", version_commit="deadbeef", kind="app", source_identity="src1", notary_dir=notary_dir)

    def test_ambiguous_list_refuses_submit_and_invalid_fetches_failure_log(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            bin_dir = tmp / "bin"
            bin_dir.mkdir()
            now_iso = now_iso8601()
            _make_stub_exe(bin_dir / "asc", f'case "${{2:-}}" in\n  list) printf \'{{"data":[{{"id":"s1","attributes":{{"name":"Easydict-app.zip","status":"In Progress","createdDate":"{now_iso}"}}}},{{"id":"s2","attributes":{{"name":"Easydict-app.zip","status":"In Progress","createdDate":"{now_iso}"}}}}]}}\' ;;\nesac\n')
            notary_dir = tmp / "notary"
            notary_dir.mkdir()
            artifact = notary_dir / "Easydict-app.zip"
            artifact.write_bytes(b"zip")
            state_path = tmp / "state.json"
            atomic_write_json(state_path, {
                "version": "8.3.0", "attempt_id": "a1", "version_commit": "deadbeef", "kind": "app",
                "source_identity": "src1", "upload_artifact_path": str(artifact), "upload_artifact_name": artifact.name,
                "upload_artifact_sha256": file_sha256(artifact), "status": "submitting", "started_at": now_iso,
            })
            old_path, old_poll = os.environ["PATH"], os.environ.get("EASYDICT_NOTARY_POLL_INTERVAL")
            try:
                os.environ["PATH"] = f"{bin_dir}:{old_path}"
                os.environ["EASYDICT_NOTARY_POLL_INTERVAL"] = "0"
                with self.assertRaisesRegex(notary.NotarizeError, "refusing duplicate submit"):
                    notary.run_submit_and_poll(
                        state_path=state_path, log_dir=tmp / "logs", version="8.3.0", attempt_id="a1",
                        version_commit="deadbeef", kind="app", source_identity="src1", artifact_path=artifact,
                        direct_hosts="", notary_dir=notary_dir, expect_resume=True,
                    )
                _make_stub_exe(bin_dir / "asc", 'case "${2:-}" in\n  submit) printf \'{"data":{"id":"sub-bad","attributes":{"status":"In Progress"}}}\' ;;\n  status) printf \'{"data":{"id":"sub-bad","attributes":{"status":"Invalid"}}}\' ;;\n  log) printf \'{"statusSummary":"Invalid"}\' > "$7" ;;\nesac\n')
                bad_state = tmp / "bad.json"
                with self.assertRaisesRegex(notary.NotarizeError, "status Invalid"):
                    notary.run_submit_and_poll(
                        state_path=bad_state, log_dir=tmp / "logs", version="8.3.0", attempt_id="a2",
                        version_commit="deadbeef", kind="app", source_identity="src1", artifact_path=artifact,
                        direct_hosts="", notary_dir=notary_dir,
                    )
                inspected = notary.inspect_state(state_path=bad_state, version="8.3.0", attempt_id="a2", version_commit="deadbeef", kind="app", source_identity="src1", notary_dir=notary_dir)
                self.assertEqual(inspected["action"], "fail-rejected")
                self.assertTrue(Path(inspected["log_path"]).is_file())
            finally:
                os.environ["PATH"] = old_path
                if old_poll is None:
                    os.environ.pop("EASYDICT_NOTARY_POLL_INTERVAL", None)
                else:
                    os.environ["EASYDICT_NOTARY_POLL_INTERVAL"] = old_poll

    def test_dmg_keeps_unstaped_copy_verifies_sha_and_blocks_codesign_failure(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            repo = tmp / "repo"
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
            (rel_dir / "attempt.env").write_text("RELEASE_ATTEMPT_ID=att-1\n", encoding="utf-8")
            bin_dir = tmp / "bin"
            bin_dir.mkdir()
            submits = tmp / "dmg.submits"
            _make_stub_exe(bin_dir / "asc", f'case "${{2:-}}" in\n  submit) echo 1 >> "{submits}"; printf \'{{"data":{{"id":"sub-dmg","attributes":{{"status":"Accepted"}}}}}}\' ;;\nesac\n')

            def runner(cmd: list[str], **_kw) -> subprocess.CompletedProcess[str]:
                if cmd[0] == "codesign":
                    if "-dv" in cmd:
                        return subprocess.CompletedProcess(cmd, 0, "Authority=Developer ID Application: Test\nTeamIdentifier=TEAM123\nCDHash=cd123\nTimestamp=now\n", "")
                    return subprocess.CompletedProcess(cmd, 0, "", "")
                if cmd[0] == "create-dmg":
                    (Path(cmd[-1]) / "Easydict.dmg").write_bytes(b"dmg-payload")
                    return subprocess.CompletedProcess(cmd, 0, "", "")
                if cmd[:2] == ["xcrun", "stapler"]:
                    if cmd[2] == "staple":
                        with open(cmd[3], "ab") as fh:
                            fh.write(b"::stapled")
                    return subprocess.CompletedProcess(cmd, 0, "", "")
                return subprocess.CompletedProcess(cmd, 0, "", "")

            old_path = os.environ["PATH"]
            try:
                os.environ["PATH"] = f"{bin_dir}:{old_path}"
                env = {
                    **os.environ, "RELEASE_SOURCE_ROOT": str(repo), "VERSION": "8.3.0", "CHANNEL": "beta",
                    "RELEASE_SIGN_IDENTITY": "Developer ID Application: Test", "RELEASE_TEAM_ID": "TEAM123",
                    "EASYDICT_NOTARY_POLL_INTERVAL": "0",
                }
                ctx = ReleaseContext.from_env(env, runner=runner)
                notary.step_create_notarized_dmg(ctx)
                state = json.loads((rel_dir / "state/notarization-dmg.json").read_text(encoding="utf-8"))
                unstaped, final_dmg = Path(state["upload_artifact_path"]), rel_dir / "artifacts/Easydict.dmg"
                self.assertEqual(file_sha256(unstaped), state["upload_artifact_sha256"])
                self.assertEqual(file_sha256(final_dmg), state["final_artifact_sha256"])
                self.assertNotEqual(state["upload_artifact_sha256"], state["final_artifact_sha256"])
                self.assertIn("Easydict.dmg", (rel_dir / "artifacts/SHA256SUMS.txt").read_text(encoding="utf-8"))

                final_dmg.write_bytes(b"corrupted-dmg")
                notary.step_create_notarized_dmg(ctx)
                self.assertEqual(len(submits.read_text(encoding="utf-8").splitlines()), 1)
                self.assertEqual(file_sha256(final_dmg), state["final_artifact_sha256"])

                bad_ctx = ReleaseContext.from_env(env, runner=lambda cmd, **kw: subprocess.CompletedProcess(cmd, 1, "", "bad sig") if cmd[0] == "codesign" else runner(cmd, **kw))
                with self.assertRaisesRegex(ReleaseError, "failed"):
                    notary.step_notarize_application(bad_ctx)
            finally:
                os.environ["PATH"] = old_path


if __name__ == "__main__":
    unittest.main()
