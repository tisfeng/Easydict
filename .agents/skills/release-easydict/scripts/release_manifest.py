#!/usr/bin/env python3
"""Immutable launch manifest, tooling integrity, and resume verification for ASC runs."""

from __future__ import annotations

import argparse
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import secrets
import shlex
import sys
from typing import Any


SCHEMA_VERSION = 1
IMMUTABLE_MANIFEST_FIELDS = (
    "run_id",
    "version",
    "workflow",
    "channel",
    "draft_mode",
    "build_number",
    "force_clean",
    "attempt_id",
    "workflow_file",
    "workflow_sha256",
    "tooling_sha256",
    "asc_version",
    "source_root",
    "repository",
    "remote",
    "dev_branch",
    "main_branch",
)


class ManifestError(RuntimeError):
    """Raised when workflow manifests or tooling integrity fail verification."""


def now_iso8601() -> str:
    return datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")


def atomic_write_json(path: Path, payload: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    import tempfile

    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent, text=True)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(payload, handle, ensure_ascii=False, indent=2, sort_keys=True)
            handle.write("\n")
        os.replace(tmp_name, path)
    except Exception:
        try:
            os.unlink(tmp_name)
        except FileNotFoundError:
            pass
        raise


def atomic_write_env(path: Path, pairs: dict[str, str]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    import tempfile

    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent, text=True)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            for key, value in pairs.items():
                handle.write(f"{key}={shlex.quote(value)}\n")
        os.replace(tmp_name, path)
    except Exception:
        try:
            os.unlink(tmp_name)
        except FileNotFoundError:
            pass
        raise


def read_env(path: Path) -> dict[str, str]:
    values: dict[str, str] = {}
    if not path.is_file():
        return values
    for line in path.read_text(encoding="utf-8").splitlines():
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, raw = line.split("=", 1)
        parsed = shlex.split(raw)
        values[key] = parsed[0] if parsed else ""
    return values


def file_sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        while True:
            chunk = handle.read(65536)
            if not chunk:
                break
            digest.update(chunk)
    return digest.hexdigest()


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
            if not entry.is_file():
                continue
            if "__pycache__" in entry.parts or entry.suffix == ".pyc":
                continue
            rel = f"{subdir_name}/{entry.relative_to(subdir).as_posix()}"
            candidates.append((rel, entry))

    extra_files = [
        ("git-commit/branch_name.py", skill_dir.parent / "git-commit/scripts/branch_name.py"),
        ("prewarm/prewarm-source-packages.py", root / ".agents/scripts/prewarm-source-packages.py"),
    ]
    for label, path in extra_files:
        if path.is_file():
            candidates.append((label, path))

    digest = hashlib.sha256()
    for label, path in sorted(candidates, key=lambda item: item[0]):
        digest.update(label.encode("utf-8"))
        digest.update(b"\x00")
        digest.update(path.read_bytes())
        digest.update(b"\x00")
    return digest.hexdigest()


def resolve_attempt_file(version_dir: Path) -> Path:
    return version_dir / "attempt.env"


def read_attempt_id(release_root: Path, version: str) -> str:
    version_dir = release_root / version
    primary = resolve_attempt_file(version_dir)
    if primary.is_file():
        return read_env(primary).get("RELEASE_ATTEMPT_ID", "").strip()
    legacy = version_dir / "state" / "attempt.env"
    if legacy.is_file():
        return read_env(legacy).get("RELEASE_ATTEMPT_ID", "").strip()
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


def _build_base_launch_payload(
    *,
    source_root: Path,
    script_dir: Path,
    version: str,
    workflow: str,
    channel: str,
    draft_mode: str,
    build_number: str,
    force_clean: str,
    attempt_id: str,
    workflow_file: Path,
    asc_version: str,
    repository: str,
    remote: str,
    dev_branch: str,
    main_branch: str,
) -> dict[str, Any]:
    src = source_root.resolve()
    wf = workflow_file.resolve()
    asc_dir = (src / ".tmp/release/asc").resolve()
    try:
        wf.relative_to(asc_dir)
    except ValueError as error:
        raise ManifestError(f"workflow file must reside under {asc_dir}: {wf}") from error
    if not wf.is_file():
        raise ManifestError(f"workflow file does not exist: {wf}")
    if not attempt_id:
        raise ManifestError("attempt_id is required for Phase 2 release manifest")
    return {
        "schema_version": SCHEMA_VERSION,
        "version": version,
        "workflow": workflow,
        "channel": channel,
        "draft_mode": draft_mode,
        "build_number": build_number,
        "force_clean": force_clean,
        "attempt_id": attempt_id,
        "workflow_file": str(wf),
        "workflow_sha256": file_sha256(wf),
        "tooling_sha256": compute_tooling_digest(src, script_dir),
        "asc_version": asc_version,
        "source_root": str(src),
        "repository": repository,
        "remote": remote,
        "dev_branch": dev_branch,
        "main_branch": main_branch,
    }


def launch_record_path_for(asc_dir: Path, version: str, launch_key: str | Path) -> Path:
    key_str = launch_key.stem if isinstance(launch_key, Path) else str(launch_key)
    safe_key = "".join(ch if (ch.isalnum() or ch in "._-") else "-" for ch in key_str).strip("-") or "launch"
    return asc_dir / "launches" / f"{version}-{safe_key}.json"


def bind_launch_run_id(launch_spec_path: Path, run_id: str) -> Path:
    if not run_id:
        raise ManifestError("cannot bind manifest without non-empty run_id")
    try:
        spec = json.loads(launch_spec_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        raise ManifestError(f"cannot read launch spec {launch_spec_path}: {error}") from error
    if not isinstance(spec, dict) or not spec.get("source_root"):
        raise ManifestError(f"invalid launch spec: {launch_spec_path}")
    asc_dir = (Path(spec["source_root"]).resolve() / ".tmp/release/asc").resolve()
    out_path = manifest_path_for(asc_dir, run_id)
    payload = dict(spec)
    payload["run_id"] = run_id
    payload.setdefault("recorded_at", now_iso8601())
    if out_path.is_file():
        try:
            existing = json.loads(out_path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError) as error:
            raise ManifestError(f"cannot read existing manifest {out_path}: {error}") from error
        if not isinstance(existing, dict):
            raise ManifestError(f"existing manifest {out_path} is not a JSON object")
        diffs = [
            f"{k}: existing={existing.get(k)!r} != spec={payload.get(k)!r}"
            for k in IMMUTABLE_MANIFEST_FIELDS
            if existing.get(k) != payload.get(k)
        ]
        if diffs:
            raise ManifestError(
                f"existing manifest {out_path} conflicts with immutable launch spec:\n- "
                + "\n- ".join(diffs)
            )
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
    try:
        manifest = json.loads(manifest_file.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        raise ManifestError(f"cannot read run manifest {manifest_file}: {error}") from error
    if not isinstance(manifest, dict):
        raise ManifestError(f"invalid run manifest object: {manifest_file}")

    mismatches: list[str] = []
    checks = [
        ("run_id", run_id),
        ("version", expected_version),
        ("source_root", str(src)),
        ("workflow", expected_workflow),
        ("channel", expected_channel),
        ("draft_mode", expected_draft_mode),
        ("build_number", expected_build_number),
        ("force_clean", expected_force_clean),
        ("repository", expected_repository),
        ("remote", expected_remote),
        ("dev_branch", expected_dev_branch),
        ("main_branch", expected_main_branch),
    ]
    for field, expected in checks:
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

    if script_dir is not None:
        current_tooling_sha = compute_tooling_digest(src, script_dir)
        if current_tooling_sha != manifest.get("tooling_sha256"):
            mismatches.append("release tooling scripts or assets changed since run started")

    if asc_version is not None:
        saved_asc = manifest.get("asc_version", "")
        if saved_asc and saved_asc != "unknown" and asc_version and asc_version != "unknown":
            if saved_asc != asc_version:
                mismatches.append(f"asc version drifted ({saved_asc} -> {asc_version})")

    attempt_id = str(manifest.get("attempt_id") or "").strip()
    effective_state_attempt = state_attempt or (str(fallback_attempt_id).strip() if fallback_attempt_id else "")
    if not attempt_id:
        mismatches.append("run manifest is missing attempt_id")
    elif not effective_state_attempt:
        mismatches.append(
            f"current release attempt identity is missing for manifest attempt {attempt_id}"
        )
    elif effective_state_attempt != attempt_id:
        mismatches.append(
            f"artifact attempt changed ({attempt_id} vs current {effective_state_attempt}); aborted to avoid mixing generations"
        )
    if mismatches:
        raise ManifestError(
            f"manifest verification failed for {run_id}:\n- " + "\n- ".join(mismatches)
        )
    return manifest


def cmd_ensure_attempt(args: argparse.Namespace) -> int:
    if getattr(args, "version_dir", None):
        vdir = Path(args.version_dir)
    else:
        sdir = Path(args.state_dir)
        vdir = sdir.parent if sdir.name == "state" else sdir
    attempt_id = ensure_attempt_id(vdir, mode=args.mode)
    print(attempt_id)
    return 0


def cmd_prepare_launch(args: argparse.Namespace) -> int:
    source_root = Path(args.source_root).resolve()
    asc_dir = (source_root / ".tmp/release/asc").resolve()
    payload = _build_base_launch_payload(
        source_root=source_root,
        script_dir=Path(args.script_dir),
        version=args.version,
        workflow=args.workflow,
        channel=args.channel,
        draft_mode=args.draft_mode,
        build_number=args.build_number,
        force_clean=args.force_clean,
        attempt_id=args.attempt_id,
        workflow_file=Path(args.workflow_file),
        asc_version=args.asc_version,
        repository=args.repository,
        remote=args.remote,
        dev_branch=args.dev_branch,
        main_branch=args.main_branch,
    )
    payload["prepared_at"] = now_iso8601()
    wf_path = Path(args.workflow_file)
    atomic_write_json(Path(args.output), payload)
    atomic_write_json(launch_record_path_for(asc_dir, args.version, wf_path), payload)
    return 0


def recover_launch_manifest(
    source_root: Path,
    run_id: str,
    run_record: dict[str, Any] | None = None,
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
        try:
            loaded = json.loads(run_file.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError) as error:
            raise ManifestError(f"cannot read ASC run record {run_file}: {error}") from error
        if not isinstance(loaded, dict):
            raise ManifestError(f"invalid ASC run record: {run_file}")
        run_record = loaded

    params = run_record.get("params") or {}
    version = str(params.get("VERSION") or "")
    wf_file = str(run_record.get("workflow_file") or "")
    workflow_name = str(run_record.get("workflow") or "")
    if not version or not wf_file:
        return None
    state_attempt = read_attempt_id(release_root, version)
    launches_dir = asc_dir / "launches"
    if not launches_dir.is_dir():
        return None

    candidates: list[Path] = []
    preferred = launch_record_path_for(asc_dir, version, Path(wf_file))
    if preferred.is_file():
        candidates.append(preferred)
    for extra in sorted(launches_dir.glob(f"{version}-*.json")):
        if extra not in candidates:
            candidates.append(extra)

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
        ):
            continue
        if state_attempt and spec.get("attempt_id") != state_attempt:
            continue
        return bind_launch_run_id(launch_file, run_id)
    return None


def cmd_recover_launch(args: argparse.Namespace) -> int:
    path = recover_launch_manifest(Path(args.source_root), args.run_id)
    if path is not None:
        print(str(path))
    return 0


def cmd_bind_launch(args: argparse.Namespace) -> int:
    bind_launch_run_id(Path(args.launch_spec), args.run_id)
    return 0


def cmd_save_manifest(args: argparse.Namespace) -> int:
    source_root = Path(args.source_root).resolve()
    asc_dir = (source_root / ".tmp/release/asc").resolve()
    payload = _build_base_launch_payload(
        source_root=source_root,
        script_dir=Path(args.script_dir),
        version=args.version,
        workflow=args.workflow,
        channel=args.channel,
        draft_mode=args.draft_mode,
        build_number=args.build_number,
        force_clean=args.force_clean,
        attempt_id=args.attempt_id,
        workflow_file=Path(args.workflow_file),
        asc_version=args.asc_version,
        repository=args.repository,
        remote=args.remote,
        dev_branch=args.dev_branch,
        main_branch=args.main_branch,
    )
    payload["run_id"] = args.run_id
    payload["recorded_at"] = now_iso8601()
    atomic_write_json(manifest_path_for(asc_dir, args.run_id), payload)
    return 0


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


def cmd_extract_run_id(args: argparse.Namespace) -> int:
    run_id = extract_run_id(
        Path(args.result) if args.result else None,
        Path(args.progress) if args.progress else None,
    )
    print(run_id)
    return 0


def cmd_verify_resume(args: argparse.Namespace) -> int:
    source_root = Path(args.source_root).resolve()
    asc_dir = (source_root / ".tmp/release/asc").resolve()
    run_file = asc_dir / "runs" / f"{args.run_id}.json"
    if not run_file.is_file():
        raise ManifestError(f"ASC run file not found: {run_file}")
    try:
        run_record = json.loads(run_file.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        raise ManifestError(f"cannot read ASC run record {run_file}: {error}") from error
    if not isinstance(run_record, dict):
        raise ManifestError(f"invalid ASC run record: {run_file}")

    params = run_record.get("params") or {}
    version = params.get("VERSION") or ""
    if not version:
        raise ManifestError(f"cannot determine version from run file: {args.run_id}")
    channel = params.get("CHANNEL") or "beta"
    draft_mode = params.get("DRAFT_MODE") or "normal"
    build_number = str(params.get("BUILD_NUMBER") or "")
    force_clean = str(params.get("FORCE_CLEAN") or "0")
    workflow_name = run_record.get("workflow") or ""
    expected_workflow = args.run_id.split("-", 1)[0]
    if workflow_name != expected_workflow or run_record.get("run_id") != args.run_id:
        raise ManifestError(f"ASC run record identity mismatch in {run_file}")

    state_attempt = read_attempt_id(source_root / ".tmp/release", version)
    manifest_file = manifest_path_for(asc_dir, args.run_id)
    if not manifest_file.is_file():
        recover_launch_manifest(source_root, args.run_id, run_record)

    if manifest_file.is_file():
        manifest = verify_manifest_identity(
            source_root,
            args.run_id,
            expected_version=version,
            expected_workflow=workflow_name,
            expected_channel=channel,
            expected_draft_mode=draft_mode,
            expected_build_number=build_number,
            expected_force_clean=force_clean,
            expected_repository=args.repository,
            expected_remote=args.remote,
            expected_dev_branch=args.dev_branch,
            expected_main_branch=args.main_branch,
            script_dir=Path(args.script_dir),
            asc_version=args.asc_version,
        )
        resolved_workflow_file = manifest["workflow_file"]
        attempt_id = str(manifest["attempt_id"])
    else:
        # Pre-Phase-2 legacy run support only: reject if a Phase 2 attempt exists
        # OR if the run recorded a Phase 2 per-launch workflow path without manifest.
        if state_attempt:
            raise ManifestError(
                f"legacy run {args.run_id} belongs to an older generation than active attempt {state_attempt}"
            )
        legacy_wf = run_record.get("workflow_file", "")
        if Path(legacy_wf).name.startswith(f"asc-workflow-{version}-"):
            raise ManifestError(
                f"Phase 2 run {args.run_id} is missing its launch manifest; resume aborted"
            )
        if not legacy_wf or not Path(legacy_wf).is_file():
            raise ManifestError(
                f"legacy run {args.run_id} has missing workflow_file: {legacy_wf!r}"
            )
        try:
            Path(legacy_wf).resolve().relative_to(asc_dir)
        except ValueError as error:
            raise ManifestError(
                f"legacy workflow_file is outside {asc_dir}: {legacy_wf}"
            ) from error
        resolved_workflow_file = legacy_wf
        attempt_id = ""

    steps = run_record.get("steps") or {}
    completed_ok = sum(
        1 for step in steps.values() if isinstance(step, dict) and step.get("status") == "ok"
    )
    status_val = run_record.get("status", "")
    # Place path last and use '|' delimiter so Bash IFS='|' read never shifts empty fields.
    print(f"{attempt_id}|{version}|{channel}|{draft_mode}|{completed_ok}|{status_val}|{resolved_workflow_file}")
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
    p_prep.add_argument("--output", required=True)
    p_prep.add_argument("--source-root", required=True)
    p_prep.add_argument("--script-dir", required=True)
    p_prep.add_argument("--version", required=True)
    p_prep.add_argument("--workflow", required=True)
    p_prep.add_argument("--channel", required=True)
    p_prep.add_argument("--draft-mode", required=True)
    p_prep.add_argument("--build-number", default="")
    p_prep.add_argument("--force-clean", default="0")
    p_prep.add_argument("--attempt-id", required=True)
    p_prep.add_argument("--workflow-file", required=True)
    p_prep.add_argument("--asc-version", required=True)
    p_prep.add_argument("--repository", required=True)
    p_prep.add_argument("--remote", required=True)
    p_prep.add_argument("--dev-branch", required=True)
    p_prep.add_argument("--main-branch", required=True)
    p_prep.set_defaults(handler=cmd_prepare_launch)

    p_bind = sub.add_parser("bind-launch")
    p_bind.add_argument("--launch-spec", required=True)
    p_bind.add_argument("--run-id", required=True)
    p_bind.set_defaults(handler=cmd_bind_launch)

    p_rec = sub.add_parser("recover-launch")
    p_rec.add_argument("--source-root", required=True)
    p_rec.add_argument("--run-id", required=True)
    p_rec.set_defaults(handler=cmd_recover_launch)

    p_save = sub.add_parser("save-manifest")
    p_save.add_argument("--source-root", required=True)
    p_save.add_argument("--script-dir", required=True)
    p_save.add_argument("--run-id", required=True)
    p_save.add_argument("--version", required=True)
    p_save.add_argument("--workflow", required=True)
    p_save.add_argument("--channel", required=True)
    p_save.add_argument("--draft-mode", required=True)
    p_save.add_argument("--build-number", default="")
    p_save.add_argument("--force-clean", default="0")
    p_save.add_argument("--attempt-id", required=True)
    p_save.add_argument("--workflow-file", required=True)
    p_save.add_argument("--asc-version", required=True)
    p_save.add_argument("--repository", required=True)
    p_save.add_argument("--remote", required=True)
    p_save.add_argument("--dev-branch", required=True)
    p_save.add_argument("--main-branch", required=True)
    p_save.set_defaults(handler=cmd_save_manifest)

    p_ext = sub.add_parser("extract-run-id")
    p_ext.add_argument("--result")
    p_ext.add_argument("--progress")
    p_ext.set_defaults(handler=cmd_extract_run_id)

    p_ver = sub.add_parser("verify-resume")
    p_ver.add_argument("--source-root", required=True)
    p_ver.add_argument("--script-dir", required=True)
    p_ver.add_argument("--run-id", required=True)
    p_ver.add_argument("--asc-version", default="unknown")
    p_ver.add_argument("--repository", required=True)
    p_ver.add_argument("--remote", required=True)
    p_ver.add_argument("--dev-branch", required=True)
    p_ver.add_argument("--main-branch", required=True)
    p_ver.set_defaults(handler=cmd_verify_resume)

    return parser


def main() -> int:
    parser = build_parser()
    args = parser.parse_args()
    try:
        return args.handler(args)
    except (ManifestError, OSError, ValueError) as error:
        print(f"error: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
