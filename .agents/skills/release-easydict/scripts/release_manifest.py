#!/usr/bin/env python3
"""Immutable launch manifest, tooling integrity, and resume verification for ASC runs."""

from __future__ import annotations

import argparse
from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path
import secrets
import sys
from typing import Any

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))
from release_common import (  # noqa: E402
    atomic_write_env,
    atomic_write_json,
    file_sha256,
    now_iso8601,
    read_env_file,
)

SCHEMA_VERSION = 1
IMMUTABLE_MANIFEST_FIELDS = (
    "run_id", "version", "workflow", "channel", "draft_mode", "build_number", "force_clean",
    "attempt_id", "workflow_file", "workflow_sha256", "tooling_sha256", "asc_version",
    "source_root", "repository", "remote", "dev_branch", "main_branch",
)


class ManifestError(RuntimeError):
    """Raised when workflow manifests or tooling integrity fail verification."""


def read_env(path: Path) -> dict[str, str]:
    return read_env_file(path, ignore_invalid_lines=False)


def _read_json_dict(path: Path, label: str) -> dict[str, Any]:
    try:
        payload = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        raise ManifestError(f"cannot read {label} {path}: {error}") from error
    if not isinstance(payload, dict):
        raise ManifestError(f"invalid {label}: {path}")
    return payload


def compute_tooling_digest(source_root: Path, script_dir: Path | None = None) -> str:
    """Hash raw executable/asset bytes used by release runs."""
    root = source_root.resolve()
    skill_dir = script_dir.resolve().parent if script_dir else (root / ".agents/skills/release-easydict")
    candidates: list[tuple[str, Path]] = []

    for subdir_name in ("scripts", "assets"):
        subdir = skill_dir / subdir_name
        if not subdir.is_dir():
            continue
        for entry in sorted(subdir.rglob("*")):
            if not entry.is_file() or "__pycache__" in entry.parts or entry.suffix == ".pyc":
                continue
            candidates.append((f"{subdir_name}/{entry.relative_to(subdir).as_posix()}", entry))

    for label, path in (
        ("git-commit/branch_name.py", skill_dir.parent / "git-commit/scripts/branch_name.py"),
        ("prewarm/prewarm-source-packages.py", root / ".agents/scripts/prewarm-source-packages.py"),
    ):
        if path.is_file():
            candidates.append((label, path))

    digest = hashlib.sha256()
    for label, path in sorted(candidates, key=lambda item: item[0]):
        digest.update(label.encode("utf-8") + b"\x00" + path.read_bytes() + b"\x00")
    return digest.hexdigest()


def resolve_attempt_file(version_dir: Path) -> Path:
    return version_dir / "attempt.env"


def read_attempt_id(release_root: Path, version: str) -> str:
    version_dir = release_root / version
    for candidate in (resolve_attempt_file(version_dir), version_dir / "state" / "attempt.env"):
        if candidate.is_file():
            return read_env(candidate).get("RELEASE_ATTEMPT_ID", "").strip()
    return ""


def ensure_attempt_id(version_dir: Path, *, mode: str) -> str:
    attempt_path = resolve_attempt_file(version_dir)
    existing = read_env(attempt_path).get("RELEASE_ATTEMPT_ID", "").strip()
    if not existing:
        existing = read_env(version_dir / "state" / "attempt.env").get("RELEASE_ATTEMPT_ID", "").strip()
    if mode == "reuse" and existing:
        if not attempt_path.is_file():
            atomic_write_env(attempt_path, {"RELEASE_ATTEMPT_ID": existing})
        return existing
    attempt_id = f"att-{datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%SZ')}-{secrets.token_hex(6)}"
    atomic_write_env(attempt_path, {"RELEASE_ATTEMPT_ID": attempt_id})
    return attempt_id


def manifest_path_for(asc_dir: Path, run_id: str) -> Path:
    return asc_dir / "manifests" / f"{run_id}.json"


def launch_record_path_for(asc_dir: Path, version: str, launch_key: str | Path) -> Path:
    key_str = launch_key.stem if isinstance(launch_key, Path) else str(launch_key)
    safe_key = "".join(ch if (ch.isalnum() or ch in "._-") else "-" for ch in key_str).strip("-") or "launch"
    return asc_dir / "launches" / f"{version}-{safe_key}.json"


def bind_launch_run_id(launch_spec_path: Path, run_id: str) -> Path:
    if not run_id:
        raise ManifestError("cannot bind manifest without non-empty run_id")
    spec = _read_json_dict(launch_spec_path, "launch spec")
    if not spec.get("source_root"):
        raise ManifestError(f"invalid launch spec: {launch_spec_path}")
    asc_dir = (Path(spec["source_root"]).resolve() / ".tmp/release/asc").resolve()
    out_path = manifest_path_for(asc_dir, run_id)
    payload = dict(spec)
    payload["run_id"] = run_id
    payload.setdefault("recorded_at", now_iso8601())
    if out_path.is_file():
        existing = _read_json_dict(out_path, "existing manifest")
        diffs = [
            f"{k}: existing={existing.get(k)!r} != spec={payload.get(k)!r}"
            for k in IMMUTABLE_MANIFEST_FIELDS
            if existing.get(k) != payload.get(k)
        ]
        if diffs:
            raise ManifestError(f"existing manifest {out_path} conflicts with immutable launch spec:\n- " + "\n- ".join(diffs))
        return out_path
    atomic_write_json(out_path, payload)
    return out_path


def verify_manifest_identity(
    source_root: Path,
    run_id: str,
    *,
    expected_version: str,
    expected_workflow: str | None = None,
    expected_channel: str | None = None,
    expected_draft_mode: str | None = None,
    expected_build_number: str | None = None,
    expected_force_clean: str | None = None,
    expected_repository: str | None = None,
    expected_remote: str | None = None,
    expected_dev_branch: str | None = None,
    expected_main_branch: str | None = None,
    script_dir: Path | None = None,
    asc_version: str | None = None,
    fallback_attempt_id: str | None = None,
) -> dict[str, Any]:
    """Validate immutable manifest identity consistently across resume, completion, and cleanup."""
    src = source_root.resolve()
    release_root = src / ".tmp/release"
    asc_dir = (release_root / "asc").resolve()
    manifest_file = manifest_path_for(asc_dir, run_id)
    state_attempt = read_attempt_id(release_root, expected_version)
    if not manifest_file.is_file():
        raise ManifestError(f"run manifest not found: {manifest_file}")
    manifest = _read_json_dict(manifest_file, "run manifest")

    mismatches: list[str] = []
    for field, expected in (
        ("run_id", run_id), ("version", expected_version), ("source_root", str(src)),
        ("workflow", expected_workflow), ("channel", expected_channel), ("draft_mode", expected_draft_mode),
        ("build_number", expected_build_number), ("force_clean", expected_force_clean),
        ("repository", expected_repository), ("remote", expected_remote),
        ("dev_branch", expected_dev_branch), ("main_branch", expected_main_branch),
    ):
        if expected is not None and manifest.get(field) != expected:
            mismatches.append(f"manifest {field} ({manifest.get(field)!r}) differs from expected ({expected!r})")

    workflow_file_raw = manifest.get("workflow_file", "")
    workflow_file = Path(workflow_file_raw) if workflow_file_raw else Path()
    if not workflow_file_raw or not workflow_file.is_file():
        mismatches.append(f"recorded workflow file missing: {workflow_file_raw!r}")
    else:
        try:
            workflow_file.resolve().relative_to(asc_dir)
        except ValueError:
            mismatches.append(f"workflow file outside asc runtime dir: {workflow_file_raw}")
        if file_sha256(workflow_file) != manifest.get("workflow_sha256"):
            mismatches.append(f"workflow digest drifted for {workflow_file}")

    if script_dir is not None and compute_tooling_digest(src, script_dir) != manifest.get("tooling_sha256"):
        mismatches.append("release tooling scripts or assets changed since run started")

    if asc_version is not None:
        saved_asc = manifest.get("asc_version", "")
        if saved_asc and saved_asc != "unknown" and asc_version and asc_version != "unknown" and saved_asc != asc_version:
            mismatches.append(f"asc version drifted ({saved_asc} -> {asc_version})")

    attempt_id = str(manifest.get("attempt_id") or "").strip()
    effective_state_attempt = state_attempt or (str(fallback_attempt_id).strip() if fallback_attempt_id else "")
    if not attempt_id:
        mismatches.append("run manifest is missing attempt_id")
    elif not effective_state_attempt:
        mismatches.append(f"current release attempt identity is missing for manifest attempt {attempt_id}")
    elif effective_state_attempt != attempt_id:
        mismatches.append(f"artifact attempt changed ({attempt_id} vs current {effective_state_attempt}); aborted to avoid mixing generations")

    if mismatches:
        raise ManifestError(f"manifest verification failed for {run_id}:\n- " + "\n- ".join(mismatches))
    return manifest


def verify_generation_ownership(
    release_root: Path,
    version: str,
    run_id: str,
    *,
    expected_workflow: str | None = None,
    expected_channel: str | None = None,
    expected_draft_mode: str | None = None,
    expected_build_number: str | None = None,
    expected_force_clean: str | None = None,
    expected_repository: str | None = None,
    fallback_attempt_id: str | None = None,
) -> None:
    """Verify run manifest (recovering from launches/ if needed) or reject unmanifested Phase 2 attempts."""
    root = release_root.parents[1]
    asc_dir = (release_root / "asc").resolve()
    state_attempt = read_attempt_id(release_root, version) or (fallback_attempt_id or "")
    manifest_file = manifest_path_for(asc_dir, run_id)
    if not manifest_file.is_file():
        recover_launch_manifest(root, run_id)
    if manifest_file.is_file():
        verify_manifest_identity(
            root,
            run_id,
            expected_version=version,
            expected_workflow=expected_workflow,
            expected_channel=expected_channel,
            expected_draft_mode=expected_draft_mode,
            expected_build_number=expected_build_number,
            expected_force_clean=expected_force_clean,
            expected_repository=expected_repository,
            fallback_attempt_id=fallback_attempt_id,
        )
    elif state_attempt:
        raise ManifestError(
            f"ASC run {run_id} lacks manifest for active artifact attempt {state_attempt}"
        )


def recover_launch_manifest(
    source_root: Path, run_id: str, run_record: dict[str, Any] | None = None
) -> Path | None:
    """Bind missing manifest/<run_id>.json from persisted launches/ if identity matches run_record."""
    src = source_root.resolve()
    release_root = src / ".tmp/release"
    asc_dir = (release_root / "asc").resolve()
    manifest_file = manifest_path_for(asc_dir, run_id)
    if manifest_file.is_file():
        return manifest_file
    if run_record is None:
        run_file = asc_dir / "runs" / f"{run_id}.json"
        if not run_file.is_file():
            return None
        run_record = _read_json_dict(run_file, "ASC run record")

    params = run_record.get("params") or {}
    version = str(params.get("VERSION") or "")
    wf_file = str(run_record.get("workflow_file") or "")
    workflow_name = str(run_record.get("workflow") or "")
    launches_dir = asc_dir / "launches"
    if not version or not wf_file or not launches_dir.is_dir():
        return None
    state_attempt = read_attempt_id(release_root, version)

    preferred = launch_record_path_for(asc_dir, version, Path(wf_file))
    candidates = ([preferred] if preferred.is_file() else []) + [
        p for p in sorted(launches_dir.glob(f"{version}-*.json")) if p != preferred
    ]
    for launch_file in candidates:
        try:
            spec = json.loads(launch_file.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            continue
        if not isinstance(spec, dict):
            continue
        if (
            spec.get("workflow_file") != wf_file
            or spec.get("version") != version
            or (workflow_name and spec.get("workflow") != workflow_name)
            or (state_attempt and spec.get("attempt_id") != state_attempt)
        ):
            continue
        return bind_launch_run_id(launch_file, run_id)
    return None


def extract_run_id(result_path: Path | None, progress_path: Path | None) -> str:
    if result_path and result_path.is_file() and result_path.stat().st_size > 0:
        try:
            payload = json.loads(result_path.read_text(encoding="utf-8"))
            if isinstance(payload, dict) and isinstance(payload.get("run_id"), str) and payload["run_id"]:
                return payload["run_id"]
        except (OSError, json.JSONDecodeError):
            pass
    if progress_path and progress_path.is_file():
        try:
            for line in progress_path.read_text(encoding="utf-8").splitlines():
                line = line.strip()
                if not line:
                    continue
                event = json.loads(line)
                if isinstance(event, dict):
                    rid = event.get("runId") or event.get("run_id")
                    if isinstance(rid, str) and rid:
                        return rid
        except (OSError, json.JSONDecodeError):
            pass
    return ""


def cmd_ensure_attempt(args: argparse.Namespace) -> int:
    vdir = Path(args.version_dir) if getattr(args, "version_dir", None) else (
        Path(args.state_dir).parent if Path(args.state_dir).name == "state" else Path(args.state_dir)
    )
    print(ensure_attempt_id(vdir, mode=args.mode))
    return 0


def cmd_prepare_launch(args: argparse.Namespace) -> int:
    src = Path(args.source_root).resolve()
    wf = Path(args.workflow_file).resolve()
    asc_dir = (src / ".tmp/release/asc").resolve()
    try:
        wf.relative_to(asc_dir)
    except ValueError as error:
        raise ManifestError(f"workflow file must reside under {asc_dir}: {wf}") from error
    if not wf.is_file():
        raise ManifestError(f"workflow file does not exist: {wf}")
    if not args.attempt_id:
        raise ManifestError("attempt_id is required for Phase 2 release manifest")

    payload: dict[str, Any] = {
        "schema_version": SCHEMA_VERSION,
        "version": args.version,
        "workflow": args.workflow,
        "channel": args.channel,
        "draft_mode": args.draft_mode,
        "build_number": args.build_number,
        "force_clean": args.force_clean,
        "attempt_id": args.attempt_id,
        "workflow_file": str(wf),
        "workflow_sha256": file_sha256(wf),
        "tooling_sha256": compute_tooling_digest(src, Path(args.script_dir)),
        "asc_version": args.asc_version,
        "source_root": str(src),
        "repository": args.repository,
        "remote": args.remote,
        "dev_branch": args.dev_branch,
        "main_branch": args.main_branch,
        "prepared_at": now_iso8601(),
    }
    atomic_write_json(Path(args.output), payload)
    atomic_write_json(launch_record_path_for(asc_dir, args.version, wf), payload)
    return 0


def cmd_recover_launch(args: argparse.Namespace) -> int:
    path = recover_launch_manifest(Path(args.source_root), args.run_id)
    if path is not None:
        print(str(path))
    return 0


def cmd_bind_launch(args: argparse.Namespace) -> int:
    bind_launch_run_id(Path(args.launch_spec), args.run_id)
    return 0


def cmd_extract_run_id(args: argparse.Namespace) -> int:
    print(extract_run_id(Path(args.result) if args.result else None, Path(args.progress) if args.progress else None))
    return 0


def cmd_verify_resume(args: argparse.Namespace) -> int:
    source_root = Path(args.source_root).resolve()
    asc_dir = (source_root / ".tmp/release/asc").resolve()
    run_file = asc_dir / "runs" / f"{args.run_id}.json"
    if not run_file.is_file():
        raise ManifestError(f"ASC run file not found: {run_file}")
    run_record = _read_json_dict(run_file, "ASC run record")

    params = run_record.get("params") or {}
    version = params.get("VERSION") or ""
    if not version:
        raise ManifestError(f"cannot determine version from run file: {args.run_id}")
    channel = params.get("CHANNEL") or "beta"
    draft_mode = params.get("DRAFT_MODE") or "normal"
    build_number = str(params.get("BUILD_NUMBER") or "")
    force_clean = str(params.get("FORCE_CLEAN") or "0")
    workflow_name = run_record.get("workflow") or ""
    if workflow_name != args.run_id.split("-", 1)[0] or run_record.get("run_id") != args.run_id:
        raise ManifestError(f"ASC run record identity mismatch in {run_file}")

    state_attempt = read_attempt_id(source_root / ".tmp/release", version)
    manifest_file = manifest_path_for(asc_dir, args.run_id)
    if not manifest_file.is_file():
        recover_launch_manifest(source_root, args.run_id, run_record)

    if manifest_file.is_file():
        manifest = verify_manifest_identity(
            source_root, args.run_id,
            expected_version=version, expected_workflow=workflow_name, expected_channel=channel,
            expected_draft_mode=draft_mode, expected_build_number=build_number, expected_force_clean=force_clean,
            expected_repository=args.repository, expected_remote=args.remote,
            expected_dev_branch=args.dev_branch, expected_main_branch=args.main_branch,
            script_dir=Path(args.script_dir), asc_version=args.asc_version,
        )
        resolved_workflow_file, attempt_id = manifest["workflow_file"], str(manifest["attempt_id"])
    else:
        if state_attempt:
            raise ManifestError(f"legacy run {args.run_id} belongs to an older generation than active attempt {state_attempt}")
        legacy_wf = run_record.get("workflow_file", "")
        if Path(legacy_wf).name.startswith(f"asc-workflow-{version}-"):
            raise ManifestError(f"Phase 2 run {args.run_id} is missing its launch manifest; resume aborted")
        if not legacy_wf or not Path(legacy_wf).is_file():
            raise ManifestError(f"legacy run {args.run_id} has missing workflow_file: {legacy_wf!r}")
        try:
            Path(legacy_wf).resolve().relative_to(asc_dir)
        except ValueError as error:
            raise ManifestError(f"legacy workflow_file is outside {asc_dir}: {legacy_wf}") from error
        resolved_workflow_file, attempt_id = legacy_wf, ""

    steps = run_record.get("steps") or {}
    completed_ok = sum(1 for step in steps.values() if isinstance(step, dict) and step.get("status") == "ok")
    print(f"{attempt_id}|{version}|{channel}|{draft_mode}|{completed_ok}|{run_record.get('status', '')}|{resolved_workflow_file}")
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_att = sub.add_parser("ensure-attempt")
    p_att.add_argument("--version-dir")
    p_att.add_argument("--state-dir")
    p_att.add_argument("--mode", choices=("fresh", "reuse"), required=True)
    p_att.set_defaults(handler=cmd_ensure_attempt)

    p_prep = sub.add_parser("prepare-launch")
    for flag in (
        "--output", "--source-root", "--script-dir", "--version", "--workflow", "--channel",
        "--draft-mode", "--attempt-id", "--workflow-file", "--asc-version", "--repository",
        "--remote", "--dev-branch", "--main-branch",
    ):
        p_prep.add_argument(flag, required=True)
    p_prep.add_argument("--build-number", default="")
    p_prep.add_argument("--force-clean", default="0")
    p_prep.set_defaults(handler=cmd_prepare_launch)

    p_bind = sub.add_parser("bind-launch")
    p_bind.add_argument("--launch-spec", required=True)
    p_bind.add_argument("--run-id", required=True)
    p_bind.set_defaults(handler=cmd_bind_launch)

    p_rec = sub.add_parser("recover-launch")
    p_rec.add_argument("--source-root", required=True)
    p_rec.add_argument("--run-id", required=True)
    p_rec.set_defaults(handler=cmd_recover_launch)

    p_ext = sub.add_parser("extract-run-id")
    p_ext.add_argument("--result")
    p_ext.add_argument("--progress")
    p_ext.set_defaults(handler=cmd_extract_run_id)

    p_ver = sub.add_parser("verify-resume")
    for flag in ("--source-root", "--script-dir", "--run-id", "--repository", "--remote", "--dev-branch", "--main-branch"):
        p_ver.add_argument(flag, required=True)
    p_ver.add_argument("--asc-version", default="unknown")
    p_ver.set_defaults(handler=cmd_verify_resume)
    return parser


def main() -> int:
    args = build_parser().parse_args()
    try:
        return args.handler(args)
    except (ManifestError, OSError, ValueError) as error:
        print(f"error: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
