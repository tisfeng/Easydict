#!/usr/bin/env python3
"""Recoverable Apple notarization submit, status polling, and failure-log helper."""

from __future__ import annotations

import argparse
from datetime import datetime, timedelta, timezone
import hashlib
import json
import math
import os
from pathlib import Path
import re
import subprocess
import sys
import time
from typing import Any

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))
from release_common import atomic_write_json, file_sha256, now_iso8601  # noqa: E402

SCHEMA_VERSION = 1
TERMINAL_ACCEPTED = "Accepted"
TERMINAL_FAILURE_STATUSES = {"Invalid", "Rejected"}
IN_PROGRESS_STATUS = "In Progress"
VALID_ASC_STATUSES = {TERMINAL_ACCEPTED, IN_PROGRESS_STATUS} | TERMINAL_FAILURE_STATUSES
DEFAULT_POLL_SCHEDULE = (15.0, 20.0, 30.0)
DEFAULT_TIMEOUT_SECONDS = 3600.0
DEFAULT_MAX_STATUS_ERRORS = 6
DEFAULT_REQUEST_TIMEOUT = 120.0

HTTP_PERM_STATUS_RE = re.compile(
    r"(?:\bhttp(?:/[0-9.]+)?(?:\s+status)?|\bstatus)(?:[:=\s]+)(?:401|403|404)\b"
)


class NotarizeError(RuntimeError):
    """Raised when notarization submission, polling, or state checks fail."""


def _parse_pos_int(raw: str | None, default: int, name: str) -> int:
    if raw is None or not raw.strip():
        return default
    text = raw.strip()
    if not re.fullmatch(r"[0-9]+", text) or int(text) < 1:
        raise NotarizeError(f"{name} must be an integer >= 1, got {raw!r}")
    return int(text)


def _parse_nonneg_float(
    raw: str | None, default: float, name: str, *, allow_zero: bool = True
) -> float:
    if raw is None or not raw.strip():
        return default
    try:
        value = float(raw.strip())
    except ValueError as error:
        raise NotarizeError(f"{name} must be numeric, got {raw!r}") from error
    if not math.isfinite(value) or value < 0 or (not allow_zero and value == 0):
        raise NotarizeError(f"{name} out of range: {raw!r}")
    return value


def merge_no_proxy(existing: str, direct_hosts: str) -> str:
    if existing == "*":
        return "*"
    return f"{existing},{direct_hosts}" if existing else direct_hosts


def build_notary_env(direct_hosts: str, upload_timeout: str | None) -> dict[str, str]:
    """Return child env preserving case-distinct NO_PROXY/no_proxy and timeout."""
    env = os.environ.copy()
    if upload_timeout:
        env["ASC_UPLOAD_TIMEOUT"] = upload_timeout
    else:
        env.setdefault("ASC_UPLOAD_TIMEOUT", "15m")

    stripped_hosts = direct_hosts.strip()
    if stripped_hosts:
        has_upper, has_lower = "NO_PROXY" in env, "no_proxy" in env
        if not has_upper and not has_lower:
            env["NO_PROXY"] = stripped_hosts
            env["no_proxy"] = stripped_hosts
        else:
            if has_upper:
                env["NO_PROXY"] = merge_no_proxy(env["NO_PROXY"], stripped_hosts)
            if has_lower:
                env["no_proxy"] = merge_no_proxy(env["no_proxy"], stripped_hosts)
    return env


def _parse_iso_utc(value: str | None) -> datetime | None:
    if not value or not isinstance(value, str):
        return None
    normalized = value.strip()
    if normalized.endswith("Z"):
        normalized = normalized[:-1] + "+00:00"
    try:
        parsed = datetime.fromisoformat(normalized)
    except ValueError:
        return None
    if parsed.tzinfo is None:
        return parsed.replace(tzinfo=timezone.utc)
    return parsed.astimezone(timezone.utc)


def _validate_notary_artifact_path(artifact_path: Path, notary_dir: Path | None) -> Path:
    if artifact_path.is_symlink():
        raise NotarizeError(f"refusing symlinked notarization artifact: {artifact_path}")
    resolved = artifact_path.resolve()
    if notary_dir is not None:
        if notary_dir.is_symlink():
            raise NotarizeError(f"refusing symlinked notary dir: {notary_dir}")
        expected_dir = notary_dir.resolve()
        if resolved.parent != expected_dir:
            raise NotarizeError(
                f"notarization artifact outside notary dir ({expected_dir}): {artifact_path}"
            )
    if not resolved.is_file():
        raise NotarizeError(f"notarization artifact missing: {artifact_path}")
    return resolved


def _read_existing_state(state_path: Path) -> dict[str, Any] | None:
    if not state_path.exists() and not state_path.is_symlink():
        return None
    if state_path.is_symlink():
        raise NotarizeError(f"refusing symlinked notarization state: {state_path}")
    try:
        payload = json.loads(state_path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        raise NotarizeError(f"corrupt notarization state file {state_path}: {error}") from error
    if not isinstance(payload, dict):
        raise NotarizeError(f"notarization state is not a JSON object: {state_path}")
    return payload


def _state_matches(
    state: dict[str, Any] | None,
    *,
    version: str,
    attempt_id: str,
    version_commit: str,
    kind: str,
    source_identity: str,
) -> bool:
    if state is None:
        return False
    return (
        state.get("version") == version
        and state.get("attempt_id") == attempt_id
        and state.get("version_commit") == version_commit
        and state.get("kind") == kind
        and state.get("source_identity") == source_identity
    )


def _extract_asc_submission(payload: Any, *, expected_id: str | None = None) -> tuple[str, str]:
    if not isinstance(payload, dict):
        raise NotarizeError("asc notarization output is not a JSON object")
    data = payload.get("data")
    if not isinstance(data, dict):
        raise NotarizeError("asc notarization output is missing 'data' object")
    submission_id = data.get("id")
    if not isinstance(submission_id, str) or not submission_id.strip():
        raise NotarizeError("asc notarization output is missing valid 'data.id'")
    submission_id = submission_id.strip()
    if expected_id is not None and submission_id != expected_id:
        raise NotarizeError(
            f"asc notarization status returned id {submission_id!r}, expected {expected_id!r}"
        )
    attributes = data.get("attributes")
    if not isinstance(attributes, dict):
        raise NotarizeError("asc notarization output is missing 'data.attributes'")
    status = attributes.get("status")
    if not isinstance(status, str) or status not in VALID_ASC_STATUSES:
        raise NotarizeError(f"unexpected asc notarization status: {status!r}")
    return submission_id, status


def _is_permanent_status_error(output: str) -> bool:
    lowered = output.lower()
    if HTTP_PERM_STATUS_RE.search(lowered) or re.search(r"\bnot_found\b", lowered):
        return True
    markers = (
        "submission not found",
        "unauthorized",
        "forbidden",
        "authentication",
        "invalid submission",
        "unknown flag",
        "usage:",
    )
    return any(marker in lowered for marker in markers)


def _run_asc(
    args: list[str], *, env: dict[str, str], timeout_seconds: float | None = None
) -> subprocess.CompletedProcess[str]:
    try:
        return subprocess.run(
            args, env=env, capture_output=True, text=True, check=False, timeout=timeout_seconds
        )
    except subprocess.TimeoutExpired as error:
        stdout = error.stdout.decode("utf-8", errors="replace") if isinstance(error.stdout, bytes) else (error.stdout or "")
        stderr = error.stderr.decode("utf-8", errors="replace") if isinstance(error.stderr, bytes) else (error.stderr or "")
        return subprocess.CompletedProcess(
            args=args,
            returncode=124,
            stdout=stdout,
            stderr=f"{stderr}\ncommand timed out after {timeout_seconds}s".strip(),
        )


def _output_detail(result: subprocess.CompletedProcess[str]) -> str:
    return result.stderr.strip() or result.stdout.strip() or f"exit {result.returncode}"


def _recover_from_list(
    *, artifact_name: str, started_at: str | None, env: dict[str, str], request_timeout: float
) -> tuple[str, str] | None:
    """Query `asc notarization list` for an exact single timestamped matching submission."""
    result = _run_asc(
        ["asc", "notarization", "list", "--limit", "50", "--output", "json"],
        env=env,
        timeout_seconds=request_timeout,
    )
    if result.returncode != 0:
        raise NotarizeError(
            f"cannot reconcile unknown notarization submission via asc list: {_output_detail(result)}"
        )
    try:
        payload = json.loads(result.stdout)
    except ValueError as error:
        raise NotarizeError(f"asc notarization list returned invalid JSON: {error}") from error

    items = payload.get("data", payload.get("items")) if isinstance(payload, dict) else (
        payload if isinstance(payload, list) else None
    )
    if not isinstance(items, list):
        raise NotarizeError("asc notarization list returned unexpected JSON shape")

    started_dt = _parse_iso_utc(started_at)
    cutoff_dt = (started_dt - timedelta(seconds=120)) if started_dt else None
    matches: list[tuple[str, str]] = []
    for entry in items:
        if not isinstance(entry, dict):
            continue
        attrs = entry.get("attributes") if isinstance(entry.get("attributes"), dict) else entry
        if attrs.get("name") != artifact_name:
            continue
        created_dt = _parse_iso_utc(attrs.get("createdDate"))
        if cutoff_dt is not None and (created_dt is None or created_dt < cutoff_dt):
            continue
        entry_id, entry_status = entry.get("id"), attrs.get("status")
        if (
            isinstance(entry_id, str)
            and entry_id.strip()
            and isinstance(entry_status, str)
            and entry_status in VALID_ASC_STATUSES
        ):
            matches.append((entry_id.strip(), entry_status))

    if len(matches) == 1:
        return matches[0]
    if len(matches) > 1:
        raise NotarizeError(
            f"found {len(matches)} matching notarization submissions named {artifact_name!r}; refusing duplicate submit"
        )
    return None


def _fetch_failure_log(
    *, submission_id: str, kind: str, log_dir: Path, env: dict[str, str], request_timeout: float
) -> tuple[str | None, str | None]:
    log_dir.mkdir(parents=True, exist_ok=True)
    log_path = log_dir / f"notarization-{kind}-{submission_id}.log.json"
    result = _run_asc(
        [
            "asc", "notarization", "log", "--id", submission_id,
            "--fetch", "--path", str(log_path), "--overwrite", "--output", "json",
        ],
        env=env,
        timeout_seconds=request_timeout,
    )
    if result.returncode == 0:
        return str(log_path), None
    return None, _output_detail(result)


def ensure_failure_log(
    *,
    state_path: Path,
    log_dir: Path,
    version: str,
    attempt_id: str,
    version_commit: str,
    kind: str,
    source_identity: str,
    direct_hosts: str,
) -> dict[str, Any]:
    """Fetch missing diagnostic log for a persisted Invalid/Rejected submission."""
    state = _read_existing_state(state_path)
    if not _state_matches(
        state, version=version, attempt_id=attempt_id, version_commit=version_commit, kind=kind, source_identity=source_identity
    ):
        raise NotarizeError(f"missing matching failure state in {state_path}")
    assert state is not None
    status, submission_id = state.get("status"), state.get("submission_id")
    if status not in TERMINAL_FAILURE_STATUSES or not isinstance(submission_id, str) or not submission_id:
        return state
    existing_log = state.get("log_path")
    if isinstance(existing_log, str) and existing_log and Path(existing_log).is_file():
        return state

    request_timeout = _parse_nonneg_float(
        os.environ.get("EASYDICT_NOTARY_REQUEST_TIMEOUT_SECONDS"),
        DEFAULT_REQUEST_TIMEOUT,
        "EASYDICT_NOTARY_REQUEST_TIMEOUT_SECONDS",
        allow_zero=False,
    )
    env = build_notary_env(direct_hosts, os.environ.get("ASC_UPLOAD_TIMEOUT"))
    fetched_log, log_err = _fetch_failure_log(
        submission_id=submission_id, kind=kind, log_dir=log_dir, env=env, request_timeout=request_timeout
    )
    if fetched_log is not None:
        state["log_path"] = fetched_log
        state["log_fetch_error"] = None
    elif log_err is not None:
        state["log_fetch_error"] = log_err
    state["updated_at"] = now_iso8601()
    atomic_write_json(state_path, state)
    return state


def inspect_state(
    *,
    state_path: Path,
    version: str,
    attempt_id: str,
    version_commit: str,
    kind: str,
    source_identity: str,
    notary_dir: Path | None = None,
) -> dict[str, Any]:
    """Inspect persisted notarization state before creating or deleting upload files."""
    existing = _read_existing_state(state_path)
    if not _state_matches(
        existing, version=version, attempt_id=attempt_id, version_commit=version_commit, kind=kind, source_identity=source_identity
    ):
        return {"action": "fresh", "reason": "no_matching_state"}
    assert existing is not None

    status = existing.get("status")
    submission_id = existing.get("submission_id")
    upload_path_raw = existing.get("upload_artifact_path") or ""

    def _validated_saved_upload() -> str:
        if not isinstance(upload_path_raw, str) or not upload_path_raw:
            raise NotarizeError(f"missing upload_artifact_path in {state_path}")
        validated = _validate_notary_artifact_path(Path(upload_path_raw), notary_dir)
        expected_name = existing.get("upload_artifact_name")
        if expected_name and validated.name != expected_name:
            raise NotarizeError(
                f"upload artifact filename {validated.name!r} does not match recorded {expected_name!r}"
            )
        return str(validated)

    if status == TERMINAL_ACCEPTED and isinstance(submission_id, str) and submission_id:
        safe_upload_path = str(upload_path_raw)
        if kind == "dmg" and (not bool(existing.get("stapled", False)) or not existing.get("final_artifact_sha256")):
            safe_upload_path = _validated_saved_upload()
        elif upload_path_raw and notary_dir is not None:
            candidate_upload = Path(upload_path_raw)
            if candidate_upload.is_symlink() or (
                not notary_dir.is_symlink()
                and candidate_upload.exists()
                and candidate_upload.resolve().parent != notary_dir.resolve()
            ):
                raise NotarizeError(f"recorded upload_artifact_path outside notary dir: {upload_path_raw}")
        return {
            "action": "already-accepted",
            "submission_id": submission_id,
            "stapled": bool(existing.get("stapled", False)),
            "upload_artifact_path": safe_upload_path,
            "upload_artifact_sha256": existing.get("upload_artifact_sha256", ""),
            "final_artifact_sha256": existing.get("final_artifact_sha256", ""),
            "terminal_status": status,
        }
    if status in TERMINAL_FAILURE_STATUSES:
        return {
            "action": "fail-rejected",
            "terminal_status": status,
            "submission_id": submission_id or "",
            "log_path": existing.get("log_path") or "",
        }
    if status in {IN_PROGRESS_STATUS, "timed_out"} and isinstance(submission_id, str) and submission_id:
        return {
            "action": "resume-poll",
            "submission_id": submission_id,
            "upload_artifact_path": _validated_saved_upload(),
            "upload_artifact_sha256": existing.get("upload_artifact_sha256", ""),
        }
    if status == "submitting":
        return {
            "action": "recover-submitting",
            "upload_artifact_name": existing.get("upload_artifact_name", ""),
            "upload_artifact_path": _validated_saved_upload(),
            "upload_artifact_sha256": existing.get("upload_artifact_sha256", ""),
            "started_at": existing.get("started_at", ""),
        }
    if status == "failed":
        raise NotarizeError(
            f"prior notarization state in {state_path} failed without a confirmed submission ID; inspect it and remove manually before rebuilding"
        )
    raise NotarizeError(f"unsupported persisted notarization status: {status!r}")


def _save_state(state_path: Path, state: dict[str, Any], **updates: Any) -> dict[str, Any]:
    state.update(updates)
    state["updated_at"] = now_iso8601()
    atomic_write_json(state_path, state)
    return state


def run_submit_and_poll(
    *,
    state_path: Path,
    log_dir: Path,
    version: str,
    attempt_id: str,
    version_commit: str,
    kind: str,
    source_identity: str,
    artifact_path: Path,
    direct_hosts: str,
    notary_dir: Path | None = None,
    expect_resume: bool = False,
) -> dict[str, Any]:
    """Submit once (when needed) and poll Apple notarization until Accepted or terminal error."""
    validated_artifact = _validate_notary_artifact_path(artifact_path, notary_dir)
    artifact_sha256 = file_sha256(validated_artifact)

    poll_override_raw = os.environ.get("EASYDICT_NOTARY_POLL_INTERVAL")
    poll_override = (
        _parse_nonneg_float(poll_override_raw, DEFAULT_POLL_SCHEDULE[0], "EASYDICT_NOTARY_POLL_INTERVAL")
        if poll_override_raw is not None and poll_override_raw.strip()
        else None
    )
    timeout_seconds = _parse_nonneg_float(
        os.environ.get("EASYDICT_NOTARY_TIMEOUT_SECONDS"), DEFAULT_TIMEOUT_SECONDS, "EASYDICT_NOTARY_TIMEOUT_SECONDS", allow_zero=False
    )
    max_status_errors = _parse_pos_int(
        os.environ.get("EASYDICT_NOTARY_STATUS_MAX_CONSECUTIVE_ERRORS"), DEFAULT_MAX_STATUS_ERRORS, "EASYDICT_NOTARY_STATUS_MAX_CONSECUTIVE_ERRORS"
    )
    request_timeout = _parse_nonneg_float(
        os.environ.get("EASYDICT_NOTARY_REQUEST_TIMEOUT_SECONDS"), DEFAULT_REQUEST_TIMEOUT, "EASYDICT_NOTARY_REQUEST_TIMEOUT_SECONDS", allow_zero=False
    )
    env = build_notary_env(direct_hosts, os.environ.get("ASC_UPLOAD_TIMEOUT"))

    existing = _read_existing_state(state_path)
    state: dict[str, Any] | None = (
        dict(existing)
        if _state_matches(
            existing, version=version, attempt_id=attempt_id, version_commit=version_commit, kind=kind, source_identity=source_identity
        )
        else None
    )
    if state is None and expect_resume:
        raise NotarizeError(f"cannot resume notarization for {kind}: matching state missing in {state_path}")

    submission_id: str | None = None
    status = ""
    if state is not None:
        recorded_status = state.get("status")
        recorded_sha = state.get("upload_artifact_sha256")
        if recorded_status in TERMINAL_FAILURE_STATUSES:
            raise NotarizeError(
                f"notarization {state.get('submission_id') or kind} previously failed with status {recorded_status}"
            )
        if recorded_status == TERMINAL_ACCEPTED and isinstance(state.get("submission_id"), str) and state["submission_id"]:
            return state
        if recorded_sha and recorded_sha != artifact_sha256:
            raise NotarizeError(
                f"upload artifact SHA-256 changed since submission {state.get('submission_id') or kind}"
            )
        if recorded_status in {IN_PROGRESS_STATUS, "timed_out"} and isinstance(state.get("submission_id"), str) and state["submission_id"]:
            submission_id, status = state["submission_id"], IN_PROGRESS_STATUS
        elif recorded_status == "submitting":
            recovered = _recover_from_list(
                artifact_name=str(state.get("upload_artifact_name") or validated_artifact.name),
                started_at=state.get("started_at"),
                env=env,
                request_timeout=request_timeout,
            )
            if recovered is not None:
                submission_id, status = recovered
                _save_state(
                    state_path, state, submission_id=submission_id, status=status, recovered_via_list=True, last_error=None
                )
            else:
                raise NotarizeError(
                    f"prior submitting state for {validated_artifact.name!r} has no confirmed entry in asc notarization list yet; keeping state for manual check or later resume without creating duplicate upload"
                )
        else:
            raise NotarizeError(
                f"prior notarization state in {state_path} has status {recorded_status!r} without confirmed submission ID; inspect and clear manually before resubmitting"
            )

    if state is None or not submission_id:
        started_at = now_iso8601()
        state = {
            "schema_version": SCHEMA_VERSION,
            "version": version,
            "attempt_id": attempt_id,
            "version_commit": version_commit,
            "kind": kind,
            "source_identity": source_identity,
            "upload_artifact_path": str(validated_artifact),
            "upload_artifact_name": validated_artifact.name,
            "upload_artifact_sha256": artifact_sha256,
            "submission_id": None,
            "status": "submitting",
            "stapled": False,
            "final_artifact_sha256": None,
            "started_at": started_at,
            "updated_at": started_at,
            "poll_attempts": 0,
            "log_path": None,
            "log_fetch_error": None,
            "last_error": None,
            "recovered_via_list": False,
        }
        atomic_write_json(state_path, state)

        # asc creates the Apple submission before S3 upload, so submit at most once
        # and fail closed as "submitting" when list reconciliation stays unconfirmed.
        result = _run_asc(
            ["asc", "notarization", "submit", "--file", str(validated_artifact), "--output", "json"],
            env=env,
        )
        if result.returncode == 0:
            try:
                submission_id, status = _extract_asc_submission(json.loads(result.stdout))
            except (ValueError, NotarizeError) as error:
                _save_state(state_path, state, last_error=str(error))
                raise NotarizeError(f"notarization submit returned invalid JSON contract: {error}") from error
            _save_state(state_path, state, submission_id=submission_id, status=status, last_error=None)
        else:
            detail = _output_detail(result)
            recovered = _recover_from_list(
                artifact_name=validated_artifact.name,
                started_at=started_at,
                env=env,
                request_timeout=request_timeout,
            )
            if recovered is None:
                _save_state(state_path, state, last_error=detail)
                raise NotarizeError(
                    f"notarization submit ended with outcome {detail!r}; preserving submitting state without duplicate retry"
                )
            submission_id, status = recovered
            _save_state(
                state_path, state, submission_id=submission_id, status=status, recovered_via_list=True, last_error=None
            )

    assert submission_id is not None
    deadline = time.monotonic() + timeout_seconds
    consecutive_errors = 0

    def _timeout_fail() -> None:
        _save_state(
            state_path, state, submission_id=submission_id, status="timed_out",
            last_error=f"notarization polling timed out after {timeout_seconds}s",
        )
        raise NotarizeError(f"notarization {submission_id} timed out after {timeout_seconds}s")

    while True:
        if status == TERMINAL_ACCEPTED:
            return _save_state(
                state_path, state, submission_id=submission_id, status=TERMINAL_ACCEPTED, last_error=None
            )
        if status in TERMINAL_FAILURE_STATUSES:
            _save_state(state_path, state, submission_id=submission_id, status=status)
            fetched_log, log_err = _fetch_failure_log(
                submission_id=submission_id, kind=kind, log_dir=log_dir, env=env, request_timeout=request_timeout
            )
            _save_state(
                state_path, state, log_path=fetched_log, log_fetch_error=log_err,
                last_error=f"Apple notarization ended with status {status}",
            )
            log_note = f" (log: {fetched_log})" if fetched_log else (
                f" (log fetch failed: {log_err})" if log_err else ""
            )
            raise NotarizeError(f"notarization {submission_id} finished with status {status}{log_note}")
        if status != IN_PROGRESS_STATUS:
            raise NotarizeError(f"unexpected notarization status {status!r}")

        remaining = deadline - time.monotonic()
        if remaining <= 0:
            _timeout_fail()
        attempt_idx = int(state.get("poll_attempts", 0))
        delay = poll_override if poll_override is not None else DEFAULT_POLL_SCHEDULE[
            min(attempt_idx, len(DEFAULT_POLL_SCHEDULE) - 1)
        ]
        if delay > 0:
            time.sleep(min(delay, remaining))

        remaining_after = deadline - time.monotonic()
        if remaining_after <= 0:
            _timeout_fail()

        result = _run_asc(
            ["asc", "notarization", "status", "--id", submission_id, "--output", "json"],
            env=env,
            timeout_seconds=min(request_timeout, remaining_after),
        )
        if result.returncode == 0:
            consecutive_errors = 0
            try:
                _, status = _extract_asc_submission(json.loads(result.stdout), expected_id=submission_id)
            except (ValueError, NotarizeError) as error:
                _save_state(state_path, state, last_error=str(error))
                raise NotarizeError(f"invalid asc notarization status JSON response: {error}") from error
            _save_state(state_path, state, poll_attempts=attempt_idx + 1, status=status, last_error=None)
            continue

        detail = _output_detail(result)
        _save_state(state_path, state, last_error=detail)
        if _is_permanent_status_error(detail):
            raise NotarizeError(f"notarization status failed permanently for {submission_id}: {detail}")
        consecutive_errors += 1
        if consecutive_errors >= max_status_errors:
            raise NotarizeError(
                f"notarization status polling failed {consecutive_errors} times in a row for {submission_id}: {detail}"
            )


def mark_stapled(
    *,
    state_path: Path,
    version: str,
    attempt_id: str,
    version_commit: str,
    kind: str,
    source_identity: str,
    final_artifact_path: Path | None = None,
) -> dict[str, Any]:
    state = _read_existing_state(state_path)
    if not _state_matches(
        state, version=version, attempt_id=attempt_id, version_commit=version_commit, kind=kind, source_identity=source_identity
    ):
        raise NotarizeError(f"cannot mark stapled: missing matching state in {state_path}")
    assert state is not None
    if state.get("status") != TERMINAL_ACCEPTED:
        raise NotarizeError(f"cannot mark stapled when notarization status is {state.get('status')!r}")
    updates: dict[str, Any] = {"stapled": True}
    if final_artifact_path is not None:
        if final_artifact_path.is_symlink() or not final_artifact_path.is_file():
            raise NotarizeError(f"final stapled artifact invalid: {final_artifact_path}")
        updates["final_artifact_sha256"] = file_sha256(final_artifact_path)
    return _save_state(state_path, state, **updates)


def compute_source_identity(parts: list[str]) -> str:
    """Compute a deterministic SHA-256 identity from ordered string/file inputs."""
    digest = hashlib.sha256()
    for part in parts:
        if part.startswith("file:"):
            path = Path(part[5:])
            if path.is_symlink() or not path.is_file():
                raise NotarizeError(f"identity input file invalid or missing: {path}")
            value = file_sha256(path)
        else:
            value = part
        digest.update(part.encode("utf-8"))
        digest.update(b"=")
        digest.update(value.encode("utf-8"))
        digest.update(b"\x00")
    return digest.hexdigest()


def _common_identity_kwargs(args: argparse.Namespace) -> dict[str, Any]:
    return {
        "state_path": Path(args.state_path),
        "version": args.version,
        "attempt_id": args.attempt_id,
        "version_commit": args.version_commit,
        "kind": args.kind,
        "source_identity": args.source_identity,
    }


def _cmd_source_identity(args: argparse.Namespace) -> int:
    print(compute_source_identity(args.part))
    return 0


def _cmd_inspect(args: argparse.Namespace) -> int:
    res = inspect_state(
        **_common_identity_kwargs(args),
        notary_dir=Path(args.notary_dir) if args.notary_dir else None,
    )
    print(json.dumps(res, ensure_ascii=False))
    return 0


def _cmd_run(args: argparse.Namespace) -> int:
    res = run_submit_and_poll(
        **_common_identity_kwargs(args),
        log_dir=Path(args.log_dir),
        artifact_path=Path(args.artifact_path),
        direct_hosts=args.direct_hosts,
        notary_dir=Path(args.notary_dir) if args.notary_dir else None,
        expect_resume=args.expect_resume,
    )
    print(json.dumps(res, ensure_ascii=False))
    return 0


def _cmd_ensure_failure_log(args: argparse.Namespace) -> int:
    res = ensure_failure_log(
        **_common_identity_kwargs(args),
        log_dir=Path(args.log_dir),
        direct_hosts=args.direct_hosts,
    )
    print(json.dumps(res, ensure_ascii=False))
    return 0


def _cmd_mark_stapled(args: argparse.Namespace) -> int:
    res = mark_stapled(
        **_common_identity_kwargs(args),
        final_artifact_path=Path(args.final_artifact_path) if args.final_artifact_path else None,
    )
    print(json.dumps(res, ensure_ascii=False))
    return 0


def _add_identity_args(parser: argparse.ArgumentParser) -> None:
    parser.add_argument("--state-path", required=True)
    parser.add_argument("--version", required=True)
    parser.add_argument("--attempt-id", required=True)
    parser.add_argument("--version-commit", required=True)
    parser.add_argument("--kind", required=True, choices=["app", "dmg"])
    parser.add_argument("--source-identity", required=True)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)

    sid = sub.add_parser("source-identity")
    sid.add_argument("--part", action="append", required=True)
    sid.set_defaults(func=_cmd_source_identity)

    ins = sub.add_parser("inspect")
    _add_identity_args(ins)
    ins.add_argument("--notary-dir", default="")
    ins.set_defaults(func=_cmd_inspect)

    run_p = sub.add_parser("run")
    _add_identity_args(run_p)
    run_p.add_argument("--log-dir", required=True)
    run_p.add_argument("--artifact-path", required=True)
    run_p.add_argument("--direct-hosts", default="")
    run_p.add_argument("--notary-dir", default="")
    run_p.add_argument("--expect-resume", action="store_true")
    run_p.set_defaults(func=_cmd_run)

    efl = sub.add_parser("ensure-failure-log")
    _add_identity_args(efl)
    efl.add_argument("--log-dir", required=True)
    efl.add_argument("--direct-hosts", default="")
    efl.set_defaults(func=_cmd_ensure_failure_log)

    ms = sub.add_parser("mark-stapled")
    _add_identity_args(ms)
    ms.add_argument("--final-artifact-path", default="")
    ms.set_defaults(func=_cmd_mark_stapled)
    return parser


def main() -> int:
    args = build_parser().parse_args()
    try:
        return args.func(args)
    except NotarizeError as error:
        print(f"notarization error: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
