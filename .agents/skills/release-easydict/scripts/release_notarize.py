#!/usr/bin/env python3
"""Recoverable Apple notarization submit, status polling, and diagnostic log helper."""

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
DEFAULT_SUBMIT_RETRIES = 3
DEFAULT_RETRY_DELAY = 15.0
DEFAULT_POLL_SCHEDULE = (15.0, 20.0, 30.0)
DEFAULT_TIMEOUT_SECONDS = 3600.0
DEFAULT_MAX_STATUS_ERRORS = 6
DEFAULT_REQUEST_TIMEOUT = 120.0

HTTP_PERM_SUBMIT_RE = re.compile(
    r"(?:\bhttp(?:/[0-9.]+)?(?:\s+status)?|\bstatus)(?:[:=\s]+)(?:401|403)\b"
)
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
    if existing:
        return f"{existing},{direct_hosts}"
    return direct_hosts


def build_notary_env(direct_hosts: str, upload_timeout: str | None) -> dict[str, str]:
    """Return child env preserving case-distinct NO_PROXY/no_proxy and timeout."""
    env = os.environ.copy()
    if upload_timeout:
        env["ASC_UPLOAD_TIMEOUT"] = upload_timeout
    else:
        env.setdefault("ASC_UPLOAD_TIMEOUT", "15m")

    stripped_hosts = direct_hosts.strip()
    if stripped_hosts:
        has_upper = "NO_PROXY" in env
        has_lower = "no_proxy" in env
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


def _validate_notary_artifact_path(
    artifact_path: Path, notary_dir: Path | None
) -> Path:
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
        raise NotarizeError(
            f"corrupt notarization state file {state_path}: {error}"
        ) from error
    if not isinstance(payload, dict):
        raise NotarizeError(
            f"notarization state is not a JSON object: {state_path}"
        )
    return payload


def _state_matches(
    state: dict[str, Any],
    *,
    version: str,
    attempt_id: str,
    version_commit: str,
    kind: str,
    source_identity: str,
) -> bool:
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


S3_OR_OUTER_UPLOAD_RE = re.compile(
    r"(?:\bs3 upload\b|\bupload failed\b|\b(?:http(?:/[0-9.]+)?|with)?\s*status(?:[:=\s]+)5[0-9]{2}\b|\bhttp(?:/[0-9.]+)?\s+5[0-9]{2}\b)"
)


def _is_permanent_submit_error(output: str) -> bool:
    lowered = output.lower()
    if S3_OR_OUTER_UPLOAD_RE.search(lowered):
        return False
    if HTTP_PERM_SUBMIT_RE.search(lowered):
        return True
    markers = (
        "unauthorized",
        "forbidden",
        "authentication",
        "no such file",
        "does not exist",
        "invalid file",
        "unknown flag",
        "usage:",
    )
    return any(marker in lowered for marker in markers)


def _is_provably_preupload_transient_error(output: str) -> bool:
    """Return True only when connection failure occurred before S3 upload started."""
    lowered = output.lower()
    if re.search(
        r"(?:\b(?:http(?:/[0-9.]+)?|with)?\s*status(?:[:=\s]+)[0-9]{3}\b|\bhttp(?:/[0-9.]+)?\s+[0-9]{3}\b|\bs3 upload\b|\bupload failed\b)",
        lowered,
    ):
        return False
    markers = (
        "could not resolve host",
        "no such host",
        "connection refused",
        "dial tcp",
        "tls handshake timeout",
    )
    return any(marker in lowered for marker in markers)


def _is_permanent_status_error(output: str) -> bool:
    lowered = output.lower()
    if HTTP_PERM_STATUS_RE.search(lowered):
        return True
    if re.search(r"\bnot_found\b", lowered):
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
            args,
            env=env,
            capture_output=True,
            text=True,
            check=False,
            timeout=timeout_seconds,
        )
    except subprocess.TimeoutExpired as error:
        stdout = error.stdout or ""
        stderr = error.stderr or ""
        if isinstance(stdout, bytes):
            stdout = stdout.decode("utf-8", errors="replace")
        if isinstance(stderr, bytes):
            stderr = stderr.decode("utf-8", errors="replace")
        return subprocess.CompletedProcess(
            args=args,
            returncode=124,
            stdout=stdout,
            stderr=f"{stderr}\ncommand timed out after {timeout_seconds}s".strip(),
        )


def _recover_from_list(
    *,
    artifact_name: str,
    started_at: str | None,
    env: dict[str, str],
    request_timeout: float,
) -> tuple[str, str] | None:
    """Query `asc notarization list` for an exact single timestamped matching submission."""
    result = _run_asc(
        ["asc", "notarization", "list", "--limit", "50", "--output", "json"],
        env=env,
        timeout_seconds=request_timeout,
    )
    if result.returncode != 0:
        detail = result.stderr.strip() or result.stdout.strip()
        raise NotarizeError(
            f"cannot reconcile unknown notarization submission via asc list: {detail}"
        )
    try:
        payload = json.loads(result.stdout)
    except ValueError as error:
        raise NotarizeError(
            f"asc notarization list returned invalid JSON: {error}"
        ) from error

    items: Any
    if isinstance(payload, dict):
        items = payload.get("data", payload.get("items"))
    elif isinstance(payload, list):
        items = payload
    else:
        items = None
    if not isinstance(items, list):
        raise NotarizeError("asc notarization list returned unexpected JSON shape")

    started_dt = _parse_iso_utc(started_at)
    cutoff_dt = (started_dt - timedelta(seconds=120)) if started_dt else None
    matches: list[tuple[str, str]] = []
    for entry in items:
        if not isinstance(entry, dict):
            continue
        attrs = entry.get("attributes") if isinstance(entry.get("attributes"), dict) else entry
        name = attrs.get("name")
        if name != artifact_name:
            continue
        created_dt = _parse_iso_utc(attrs.get("createdDate"))
        if cutoff_dt is not None:
            if created_dt is None or created_dt < cutoff_dt:
                continue
        entry_id = entry.get("id")
        entry_status = attrs.get("status")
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
    *,
    submission_id: str,
    kind: str,
    log_dir: Path,
    env: dict[str, str],
    request_timeout: float,
) -> tuple[str | None, str | None]:
    log_dir.mkdir(parents=True, exist_ok=True)
    log_path = log_dir / f"notarization-{kind}-{submission_id}.log.json"
    result = _run_asc(
        [
            "asc",
            "notarization",
            "log",
            "--id",
            submission_id,
            "--fetch",
            "--path",
            str(log_path),
            "--overwrite",
            "--output",
            "json",
        ],
        env=env,
        timeout_seconds=request_timeout,
    )
    if result.returncode == 0:
        return str(log_path), None
    detail = result.stderr.strip() or result.stdout.strip() or f"exit {result.returncode}"
    return None, detail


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
    if state is None or not _state_matches(
        state,
        version=version,
        attempt_id=attempt_id,
        version_commit=version_commit,
        kind=kind,
        source_identity=source_identity,
    ):
        raise NotarizeError(f"missing matching failure state in {state_path}")
    status = state.get("status")
    submission_id = state.get("submission_id")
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
        submission_id=submission_id,
        kind=kind,
        log_dir=log_dir,
        env=env,
        request_timeout=request_timeout,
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
    """Inspect persisted notarization state before creating/deleting any upload files."""
    existing = _read_existing_state(state_path)
    if existing is None or not _state_matches(
        existing,
        version=version,
        attempt_id=attempt_id,
        version_commit=version_commit,
        kind=kind,
        source_identity=source_identity,
    ):
        return {"action": "fresh", "reason": "no_matching_state"}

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
        if kind == "dmg" and (
            not bool(existing.get("stapled", False))
            or not existing.get("final_artifact_sha256")
        ):
            safe_upload_path = _validated_saved_upload()
        elif upload_path_raw and notary_dir is not None:
            candidate_upload = Path(upload_path_raw)
            if candidate_upload.is_symlink() or (
                not notary_dir.is_symlink()
                and candidate_upload.exists()
                and candidate_upload.resolve().parent != notary_dir.resolve()
            ):
                raise NotarizeError(
                    f"recorded upload_artifact_path outside notary dir: {upload_path_raw}"
                )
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
        return {"action": "fresh", "reason": "prior_preupload_failed"}
    raise NotarizeError(f"unsupported persisted notarization status: {status!r}")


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
    """Submit (when needed) and poll Apple notarization until Accepted or terminal error."""
    validated_artifact = _validate_notary_artifact_path(artifact_path, notary_dir)
    artifact_sha256 = file_sha256(validated_artifact)

    submit_retries = _parse_pos_int(
        os.environ.get("EASYDICT_NOTARY_SUBMIT_RETRIES"),
        DEFAULT_SUBMIT_RETRIES,
        "EASYDICT_NOTARY_SUBMIT_RETRIES",
    )
    retry_delay = _parse_nonneg_float(
        os.environ.get("EASYDICT_NOTARY_RETRY_DELAY"),
        DEFAULT_RETRY_DELAY,
        "EASYDICT_NOTARY_RETRY_DELAY",
    )
    poll_override_raw = os.environ.get("EASYDICT_NOTARY_POLL_INTERVAL")
    poll_override = (
        _parse_nonneg_float(
            poll_override_raw, DEFAULT_POLL_SCHEDULE[0], "EASYDICT_NOTARY_POLL_INTERVAL"
        )
        if poll_override_raw is not None and poll_override_raw.strip()
        else None
    )
    timeout_seconds = _parse_nonneg_float(
        os.environ.get("EASYDICT_NOTARY_TIMEOUT_SECONDS"),
        DEFAULT_TIMEOUT_SECONDS,
        "EASYDICT_NOTARY_TIMEOUT_SECONDS",
        allow_zero=False,
    )
    max_status_errors = _parse_pos_int(
        os.environ.get("EASYDICT_NOTARY_STATUS_MAX_CONSECUTIVE_ERRORS"),
        DEFAULT_MAX_STATUS_ERRORS,
        "EASYDICT_NOTARY_STATUS_MAX_CONSECUTIVE_ERRORS",
    )
    request_timeout = _parse_nonneg_float(
        os.environ.get("EASYDICT_NOTARY_REQUEST_TIMEOUT_SECONDS"),
        DEFAULT_REQUEST_TIMEOUT,
        "EASYDICT_NOTARY_REQUEST_TIMEOUT_SECONDS",
        allow_zero=False,
    )
    env = build_notary_env(direct_hosts, os.environ.get("ASC_UPLOAD_TIMEOUT"))

    existing = _read_existing_state(state_path)
    state: dict[str, Any] | None = None
    if existing is not None and _state_matches(
        existing,
        version=version,
        attempt_id=attempt_id,
        version_commit=version_commit,
        kind=kind,
        source_identity=source_identity,
    ):
        state = dict(existing)
    elif expect_resume:
        raise NotarizeError(
            f"cannot resume notarization for {kind}: matching state missing in {state_path}"
        )

    submission_id: str | None = None
    status: str = ""

    if state is not None:
        recorded_status = state.get("status")
        recorded_sha = state.get("upload_artifact_sha256")
        if recorded_status in TERMINAL_FAILURE_STATUSES:
            raise NotarizeError(
                f"notarization {state.get('submission_id') or kind} previously failed with status {recorded_status}"
            )
        if (
            recorded_status == TERMINAL_ACCEPTED
            and isinstance(state.get("submission_id"), str)
            and state["submission_id"]
        ):
            return state
        if (
            recorded_status in {IN_PROGRESS_STATUS, "timed_out"}
            and isinstance(state.get("submission_id"), str)
            and state["submission_id"]
        ):
            if recorded_sha and recorded_sha != artifact_sha256:
                raise NotarizeError(
                    f"upload artifact SHA-256 changed since submission {state['submission_id']}"
                )
            submission_id = state["submission_id"]
            status = IN_PROGRESS_STATUS
        elif recorded_status == "submitting":
            if recorded_sha and recorded_sha != artifact_sha256:
                raise NotarizeError(
                    f"upload artifact SHA-256 changed while prior submission for {kind} was unconfirmed"
                )
            recovered = _recover_from_list(
                artifact_name=str(state.get("upload_artifact_name") or validated_artifact.name),
                started_at=state.get("started_at"),
                env=env,
                request_timeout=request_timeout,
            )
            if recovered is not None:
                submission_id, status = recovered
                state.update(
                    {
                        "submission_id": submission_id,
                        "status": status,
                        "recovered_via_list": True,
                        "updated_at": now_iso8601(),
                        "last_error": None,
                    }
                )
                atomic_write_json(state_path, state)
            elif expect_resume:
                raise NotarizeError(
                    f"prior submitting state for {validated_artifact.name!r} has no confirmed entry in asc notarization list yet; keeping state for manual check or later resume without creating duplicate upload"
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

        for attempt in range(1, submit_retries + 1):
            result = _run_asc(
                [
                    "asc",
                    "notarization",
                    "submit",
                    "--file",
                    str(validated_artifact),
                    "--output",
                    "json",
                ],
                env=env,
            )
            if result.returncode == 0:
                try:
                    payload = json.loads(result.stdout)
                    submission_id, status = _extract_asc_submission(payload)
                except (ValueError, NotarizeError) as error:
                    state["last_error"] = str(error)
                    state["updated_at"] = now_iso8601()
                    atomic_write_json(state_path, state)
                    raise NotarizeError(
                        f"notarization submit returned invalid JSON contract: {error}"
                    ) from error
                state.update(
                    {
                        "submission_id": submission_id,
                        "status": status,
                        "updated_at": now_iso8601(),
                        "last_error": None,
                    }
                )
                atomic_write_json(state_path, state)
                break

            detail = result.stderr.strip() or result.stdout.strip() or f"exit {result.returncode}"
            if _is_permanent_submit_error(detail):
                state.update(
                    {
                        "status": "failed",
                        "updated_at": now_iso8601(),
                        "last_error": detail,
                    }
                )
                atomic_write_json(state_path, state)
                raise NotarizeError(f"notarization submit failed permanently: {detail}")

            recovered = _recover_from_list(
                artifact_name=validated_artifact.name,
                started_at=state["started_at"],
                env=env,
                request_timeout=request_timeout,
            )
            if recovered is not None:
                submission_id, status = recovered
                state.update(
                    {
                        "submission_id": submission_id,
                        "status": status,
                        "recovered_via_list": True,
                        "updated_at": now_iso8601(),
                        "last_error": None,
                    }
                )
                atomic_write_json(state_path, state)
                break

            state["last_error"] = detail
            state["updated_at"] = now_iso8601()
            if not _is_provably_preupload_transient_error(detail):
                # Outcome is uncertain (e.g. post-upload TLS EOF or delayed list visibility).
                # Keep `status="submitting"` intact rather than risking a duplicate upload.
                atomic_write_json(state_path, state)
                raise NotarizeError(
                    f"notarization submit ended with unknown outcome ({detail}); preserving submitting state without duplicate retry"
                )

            atomic_write_json(state_path, state)
            if attempt < submit_retries:
                if retry_delay > 0:
                    time.sleep(retry_delay)
            else:
                state["status"] = "failed"
                state["updated_at"] = now_iso8601()
                atomic_write_json(state_path, state)
                raise NotarizeError(
                    f"notarization submit failed after {submit_retries} attempts: {detail}"
                )

    assert submission_id is not None
    deadline = time.monotonic() + timeout_seconds
    consecutive_errors = 0

    while True:
        if status == TERMINAL_ACCEPTED:
            state.update(
                {
                    "submission_id": submission_id,
                    "status": TERMINAL_ACCEPTED,
                    "updated_at": now_iso8601(),
                    "last_error": None,
                }
            )
            atomic_write_json(state_path, state)
            return state

        if status in TERMINAL_FAILURE_STATUSES:
            state.update(
                {
                    "submission_id": submission_id,
                    "status": status,
                    "updated_at": now_iso8601(),
                }
            )
            atomic_write_json(state_path, state)
            fetched_log, log_err = _fetch_failure_log(
                submission_id=submission_id,
                kind=kind,
                log_dir=log_dir,
                env=env,
                request_timeout=request_timeout,
            )
            state["log_path"] = fetched_log
            state["log_fetch_error"] = log_err
            state["updated_at"] = now_iso8601()
            state["last_error"] = f"Apple notarization ended with status {status}"
            atomic_write_json(state_path, state)
            log_note = f" (log: {fetched_log})" if fetched_log else (
                f" (log fetch failed: {log_err})" if log_err else ""
            )
            raise NotarizeError(
                f"notarization {submission_id} finished with status {status}{log_note}"
            )

        if status != IN_PROGRESS_STATUS:
            raise NotarizeError(f"unexpected notarization status {status!r}")

        remaining = deadline - time.monotonic()
        if remaining <= 0:
            state.update(
                {
                    "submission_id": submission_id,
                    "status": "timed_out",
                    "updated_at": now_iso8601(),
                    "last_error": f"notarization polling timed out after {timeout_seconds}s",
                }
            )
            atomic_write_json(state_path, state)
            raise NotarizeError(
                f"notarization {submission_id} timed out after {timeout_seconds}s"
            )

        attempt_idx = int(state.get("poll_attempts", 0))
        if poll_override is not None:
            delay = poll_override
        else:
            delay = DEFAULT_POLL_SCHEDULE[min(attempt_idx, len(DEFAULT_POLL_SCHEDULE) - 1)]
        if delay > 0:
            time.sleep(min(delay, remaining))

        remaining_after = deadline - time.monotonic()
        if remaining_after <= 0:
            state.update(
                {
                    "submission_id": submission_id,
                    "status": "timed_out",
                    "updated_at": now_iso8601(),
                    "last_error": f"notarization polling timed out after {timeout_seconds}s",
                }
            )
            atomic_write_json(state_path, state)
            raise NotarizeError(
                f"notarization {submission_id} timed out after {timeout_seconds}s"
            )

        result = _run_asc(
            ["asc", "notarization", "status", "--id", submission_id, "--output", "json"],
            env=env,
            timeout_seconds=min(request_timeout, remaining_after),
        )
        if result.returncode == 0:
            consecutive_errors = 0
            try:
                payload = json.loads(result.stdout)
                _, status = _extract_asc_submission(payload, expected_id=submission_id)
            except (ValueError, NotarizeError) as error:
                state["last_error"] = str(error)
                state["updated_at"] = now_iso8601()
                atomic_write_json(state_path, state)
                raise NotarizeError(
                    f"invalid asc notarization status JSON response: {error}"
                ) from error
            state["poll_attempts"] = attempt_idx + 1
            state["status"] = status
            state["updated_at"] = now_iso8601()
            state["last_error"] = None
            atomic_write_json(state_path, state)
            continue

        detail = result.stderr.strip() or result.stdout.strip() or f"exit {result.returncode}"
        state["last_error"] = detail
        state["updated_at"] = now_iso8601()
        atomic_write_json(state_path, state)
        if _is_permanent_status_error(detail):
            raise NotarizeError(
                f"notarization status failed permanently for {submission_id}: {detail}"
            )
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
    if state is None or not _state_matches(
        state,
        version=version,
        attempt_id=attempt_id,
        version_commit=version_commit,
        kind=kind,
        source_identity=source_identity,
    ):
        raise NotarizeError(f"cannot mark stapled: missing matching state in {state_path}")
    if state.get("status") != TERMINAL_ACCEPTED:
        raise NotarizeError(
            f"cannot mark stapled when notarization status is {state.get('status')!r}"
        )
    if final_artifact_path is not None:
        if final_artifact_path.is_symlink() or not final_artifact_path.is_file():
            raise NotarizeError(
                f"final stapled artifact invalid: {final_artifact_path}"
            )
        state["final_artifact_sha256"] = file_sha256(final_artifact_path)
    state["stapled"] = True
    state["updated_at"] = now_iso8601()
    atomic_write_json(state_path, state)
    return state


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


def _cmd_source_identity(args: argparse.Namespace) -> int:
    print(compute_source_identity(args.part))
    return 0


def _cmd_inspect(args: argparse.Namespace) -> int:
    summary = inspect_state(
        state_path=Path(args.state_path),
        version=args.version,
        attempt_id=args.attempt_id,
        version_commit=args.version_commit,
        kind=args.kind,
        source_identity=args.source_identity,
        notary_dir=Path(args.notary_dir) if args.notary_dir else None,
    )
    print(json.dumps(summary, ensure_ascii=False))
    return 0


def _cmd_run(args: argparse.Namespace) -> int:
    result = run_submit_and_poll(
        state_path=Path(args.state_path),
        log_dir=Path(args.log_dir),
        version=args.version,
        attempt_id=args.attempt_id,
        version_commit=args.version_commit,
        kind=args.kind,
        source_identity=args.source_identity,
        artifact_path=Path(args.artifact_path),
        direct_hosts=args.direct_hosts,
        notary_dir=Path(args.notary_dir) if args.notary_dir else None,
        expect_resume=args.expect_resume,
    )
    print(json.dumps(result, ensure_ascii=False))
    return 0


def _cmd_ensure_failure_log(args: argparse.Namespace) -> int:
    result = ensure_failure_log(
        state_path=Path(args.state_path),
        log_dir=Path(args.log_dir),
        version=args.version,
        attempt_id=args.attempt_id,
        version_commit=args.version_commit,
        kind=args.kind,
        source_identity=args.source_identity,
        direct_hosts=args.direct_hosts,
    )
    print(json.dumps(result, ensure_ascii=False))
    return 0


def _cmd_mark_stapled(args: argparse.Namespace) -> int:
    result = mark_stapled(
        state_path=Path(args.state_path),
        version=args.version,
        attempt_id=args.attempt_id,
        version_commit=args.version_commit,
        kind=args.kind,
        source_identity=args.source_identity,
        final_artifact_path=(
            Path(args.final_artifact_path) if args.final_artifact_path else None
        ),
    )
    print(json.dumps(result, ensure_ascii=False))
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)

    sid = sub.add_parser("source-identity")
    sid.add_argument("--part", action="append", required=True)
    sid.set_defaults(func=_cmd_source_identity)

    ins = sub.add_parser("inspect")
    ins.add_argument("--state-path", required=True)
    ins.add_argument("--version", required=True)
    ins.add_argument("--attempt-id", required=True)
    ins.add_argument("--version-commit", required=True)
    ins.add_argument("--kind", required=True, choices=["app", "dmg"])
    ins.add_argument("--source-identity", required=True)
    ins.add_argument("--notary-dir", default="")
    ins.set_defaults(func=_cmd_inspect)

    run_p = sub.add_parser("run")
    run_p.add_argument("--state-path", required=True)
    run_p.add_argument("--log-dir", required=True)
    run_p.add_argument("--version", required=True)
    run_p.add_argument("--attempt-id", required=True)
    run_p.add_argument("--version-commit", required=True)
    run_p.add_argument("--kind", required=True, choices=["app", "dmg"])
    run_p.add_argument("--source-identity", required=True)
    run_p.add_argument("--artifact-path", required=True)
    run_p.add_argument("--direct-hosts", default="")
    run_p.add_argument("--notary-dir", default="")
    run_p.add_argument("--expect-resume", action="store_true")
    run_p.set_defaults(func=_cmd_run)

    efl = sub.add_parser("ensure-failure-log")
    efl.add_argument("--state-path", required=True)
    efl.add_argument("--log-dir", required=True)
    efl.add_argument("--version", required=True)
    efl.add_argument("--attempt-id", required=True)
    efl.add_argument("--version-commit", required=True)
    efl.add_argument("--kind", required=True, choices=["app", "dmg"])
    efl.add_argument("--source-identity", required=True)
    efl.add_argument("--direct-hosts", default="")
    efl.set_defaults(func=_cmd_ensure_failure_log)

    ms = sub.add_parser("mark-stapled")
    ms.add_argument("--state-path", required=True)
    ms.add_argument("--version", required=True)
    ms.add_argument("--attempt-id", required=True)
    ms.add_argument("--version-commit", required=True)
    ms.add_argument("--kind", required=True, choices=["app", "dmg"])
    ms.add_argument("--source-identity", required=True)
    ms.add_argument("--final-artifact-path", default="")
    ms.set_defaults(func=_cmd_mark_stapled)
    return parser


def main() -> int:
    parser = build_parser()
    args = parser.parse_args()
    try:
        return args.func(args)
    except NotarizeError as error:
        print(f"notarization error: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
