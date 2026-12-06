"""Recoverable Apple notarization state machine, codesign/CDHash verification, ZIP, and DMG."""

from __future__ import annotations

from datetime import datetime, timedelta, timezone
import hashlib
import json
import math
import os
from pathlib import Path
import re
import secrets
import shutil
import subprocess
import time
from typing import Any, Callable

from .core import ReleaseContext, ReleaseError, atomic_write_json, atomic_write_text, file_sha256, now_iso8601
from .manifest import read_attempt_id


SCHEMA_VERSION = 1
TERMINAL_ACCEPTED = "Accepted"
TERMINAL_FAILURE_STATUSES = {"Invalid", "Rejected"}
IN_PROGRESS_STATUS = "In Progress"
VALID_ASC_STATUSES = {TERMINAL_ACCEPTED, IN_PROGRESS_STATUS} | TERMINAL_FAILURE_STATUSES
DEFAULT_POLL_SCHEDULE = (15.0, 20.0, 30.0)
DEFAULT_TIMEOUT_SECONDS = 3600.0
DEFAULT_MAX_STATUS_ERRORS = 6
DEFAULT_REQUEST_TIMEOUT = 120.0
HTTP_PERM_STATUS_RE = re.compile(r"(?:\bhttp(?:/[0-9.]+)?(?:\s+status)?|\bstatus)(?:[:=\s]+)(?:401|403|404)\b")


class NotarizeError(ReleaseError):
    """Raised when notarization submission, polling, or state checks fail."""


def _parse_pos_int(raw: str | None, default: int, name: str) -> int:
    if raw is None or not raw.strip():
        return default
    t = raw.strip()
    if not re.fullmatch(r"[0-9]+", t) or int(t) < 1:
        raise NotarizeError(f"{name} must be an integer >= 1, got {raw!r}")
    return int(t)


def _parse_nonneg_float(raw: str | None, default: float, name: str, *, allow_zero: bool = True) -> float:
    if raw is None or not raw.strip():
        return default
    try:
        val = float(raw.strip())
    except ValueError as error:
        raise NotarizeError(f"{name} must be numeric, got {raw!r}") from error
    if not math.isfinite(val) or val < 0 or (not allow_zero and val == 0):
        raise NotarizeError(f"{name} out of range: {raw!r}")
    return val


def merge_no_proxy(existing: str, direct_hosts: str) -> str:
    return "*" if existing == "*" else (f"{existing},{direct_hosts}" if existing else direct_hosts)


def build_notary_env(direct_hosts: str, upload_timeout: str | None, base_env: dict[str, str] | None = None) -> dict[str, str]:
    env = dict(os.environ if base_env is None else base_env)
    env["ASC_UPLOAD_TIMEOUT"] = upload_timeout if upload_timeout else env.get("ASC_UPLOAD_TIMEOUT", "15m")
    stripped = direct_hosts.strip()
    if stripped:
        has_u, has_l = "NO_PROXY" in env, "no_proxy" in env
        if not has_u and not has_l:
            env["NO_PROXY"] = stripped
            env["no_proxy"] = stripped
        else:
            if has_u:
                env["NO_PROXY"] = merge_no_proxy(env["NO_PROXY"], stripped)
            if has_l:
                env["no_proxy"] = merge_no_proxy(env["no_proxy"], stripped)
    return env


def _parse_iso_utc(value: str | None) -> datetime | None:
    if not value or not isinstance(value, str):
        return None
    norm = value.strip()
    if norm.endswith("Z"):
        norm = norm[:-1] + "+00:00"
    try:
        parsed = datetime.fromisoformat(norm)
    except ValueError:
        return None
    return parsed.replace(tzinfo=timezone.utc) if parsed.tzinfo is None else parsed.astimezone(timezone.utc)


def _validate_notary_artifact_path(artifact_path: Path, notary_dir: Path | None) -> Path:
    if artifact_path.is_symlink():
        raise NotarizeError(f"refusing symlinked notarization artifact: {artifact_path}")
    resolved = artifact_path.resolve()
    if notary_dir is not None:
        if notary_dir.is_symlink():
            raise NotarizeError(f"refusing symlinked notary dir: {notary_dir}")
        expected_dir = notary_dir.resolve()
        if resolved.parent != expected_dir:
            raise NotarizeError(f"notarization artifact outside notary dir ({expected_dir}): {artifact_path}")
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
    state: dict[str, Any] | None, *, version: str, attempt_id: str, version_commit: str, kind: str, source_identity: str
) -> bool:
    return bool(
        state is not None
        and state.get("version") == version
        and state.get("attempt_id") == attempt_id
        and state.get("version_commit") == version_commit
        and state.get("kind") == kind
        and state.get("source_identity") == source_identity
    )


def _extract_asc_submission(payload: Any, *, expected_id: str | None = None) -> tuple[str, str]:
    if not isinstance(payload, dict) or not isinstance(payload.get("data"), dict):
        raise NotarizeError("asc notarization output is missing 'data' object")
    data = payload["data"]
    sid = data.get("id")
    if not isinstance(sid, str) or not sid.strip():
        raise NotarizeError("asc notarization output is missing valid 'data.id'")
    sid = sid.strip()
    if expected_id is not None and sid != expected_id:
        raise NotarizeError(f"asc notarization status returned id {sid!r}, expected {expected_id!r}")
    attrs = data.get("attributes")
    if not isinstance(attrs, dict):
        raise NotarizeError("asc notarization output is missing 'data.attributes'")
    status = attrs.get("status")
    if not isinstance(status, str) or status not in VALID_ASC_STATUSES:
        raise NotarizeError(f"unexpected asc notarization status: {status!r}")
    return sid, status


def _is_permanent_status_error(output: str) -> bool:
    low = output.lower()
    if HTTP_PERM_STATUS_RE.search(low) or re.search(r"\bnot_found\b", low):
        return True
    return any(m in low for m in ("submission not found", "unauthorized", "forbidden", "authentication", "invalid submission", "unknown flag", "usage:"))


def _run_asc(args: list[str], *, env: dict[str, str], timeout_seconds: float | None = None) -> subprocess.CompletedProcess[str]:
    try:
        return subprocess.run(args, env=env, capture_output=True, text=True, check=False, timeout=timeout_seconds)
    except subprocess.TimeoutExpired as error:
        out = error.stdout.decode("utf-8", errors="replace") if isinstance(error.stdout, bytes) else (error.stdout or "")
        err = error.stderr.decode("utf-8", errors="replace") if isinstance(error.stderr, bytes) else (error.stderr or "")
        return subprocess.CompletedProcess(args, 124, out, f"{err}\ncommand timed out after {timeout_seconds}s".strip())


def _output_detail(res: subprocess.CompletedProcess[str]) -> str:
    return res.stderr.strip() or res.stdout.strip() or f"exit {res.returncode}"


def _recover_from_list(
    *, artifact_name: str, started_at: str | None, env: dict[str, str], request_timeout: float
) -> tuple[str, str] | None:
    res = _run_asc(["asc", "notarization", "list", "--limit", "50", "--output", "json"], env=env, timeout_seconds=request_timeout)
    if res.returncode != 0:
        raise NotarizeError(f"cannot reconcile unknown notarization submission via asc list: {_output_detail(res)}")
    try:
        payload = json.loads(res.stdout)
    except ValueError as error:
        raise NotarizeError(f"asc notarization list returned invalid JSON: {error}") from error
    items = payload.get("data", payload.get("items")) if isinstance(payload, dict) else (payload if isinstance(payload, list) else None)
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
        eid, est = entry.get("id"), attrs.get("status")
        if isinstance(eid, str) and eid.strip() and isinstance(est, str) and est in VALID_ASC_STATUSES:
            matches.append((eid.strip(), est))
    if len(matches) == 1:
        return matches[0]
    if len(matches) > 1:
        raise NotarizeError(f"found {len(matches)} matching notarization submissions named {artifact_name!r}; refusing duplicate submit")
    return None


def _fetch_failure_log(
    *, submission_id: str, kind: str, log_dir: Path, env: dict[str, str], request_timeout: float
) -> tuple[str | None, str | None]:
    log_dir.mkdir(parents=True, exist_ok=True)
    log_path = log_dir / f"notarization-{kind}-{submission_id}.log.json"
    res = _run_asc(
        ["asc", "notarization", "log", "--id", submission_id, "--fetch", "--path", str(log_path), "--overwrite", "--output", "json"],
        env=env, timeout_seconds=request_timeout,
    )
    return (str(log_path), None) if res.returncode == 0 else (None, _output_detail(res))


def ensure_failure_log(
    *, state_path: Path, log_dir: Path, version: str, attempt_id: str, version_commit: str, kind: str, source_identity: str, direct_hosts: str
) -> dict[str, Any]:
    state = _read_existing_state(state_path)
    if not _state_matches(state, version=version, attempt_id=attempt_id, version_commit=version_commit, kind=kind, source_identity=source_identity):
        raise NotarizeError(f"missing matching failure state in {state_path}")
    assert state is not None
    status, sid = state.get("status"), state.get("submission_id")
    if status not in TERMINAL_FAILURE_STATUSES or not isinstance(sid, str) or not sid:
        return state
    existing_log = state.get("log_path")
    if isinstance(existing_log, str) and existing_log and Path(existing_log).is_file():
        return state
    req_timeout = _parse_nonneg_float(os.environ.get("EASYDICT_NOTARY_REQUEST_TIMEOUT_SECONDS"), DEFAULT_REQUEST_TIMEOUT, "EASYDICT_NOTARY_REQUEST_TIMEOUT_SECONDS", allow_zero=False)
    env = build_notary_env(direct_hosts, os.environ.get("ASC_UPLOAD_TIMEOUT"))
    fetched, log_err = _fetch_failure_log(submission_id=sid, kind=kind, log_dir=log_dir, env=env, request_timeout=req_timeout)
    if fetched is not None:
        state["log_path"], state["log_fetch_error"] = fetched, None
    elif log_err is not None:
        state["log_fetch_error"] = log_err
    state["updated_at"] = now_iso8601()
    atomic_write_json(state_path, state)
    return state


def inspect_state(
    *, state_path: Path, version: str, attempt_id: str, version_commit: str, kind: str, source_identity: str, notary_dir: Path | None = None
) -> dict[str, Any]:
    existing = _read_existing_state(state_path)
    if not _state_matches(existing, version=version, attempt_id=attempt_id, version_commit=version_commit, kind=kind, source_identity=source_identity):
        return {"action": "fresh", "reason": "no_matching_state"}
    assert existing is not None
    status, sid = existing.get("status"), existing.get("submission_id")
    upload_raw = existing.get("upload_artifact_path") or ""

    def _validated_saved_upload() -> str:
        if not isinstance(upload_raw, str) or not upload_raw:
            raise NotarizeError(f"missing upload_artifact_path in {state_path}")
        validated = _validate_notary_artifact_path(Path(upload_raw), notary_dir)
        exp_name = existing.get("upload_artifact_name")
        if exp_name and validated.name != exp_name:
            raise NotarizeError(f"upload artifact filename {validated.name!r} does not match recorded {exp_name!r}")
        return str(validated)

    if status == TERMINAL_ACCEPTED and isinstance(sid, str) and sid:
        safe_upload = str(upload_raw)
        if kind == "dmg" and (not bool(existing.get("stapled", False)) or not existing.get("final_artifact_sha256")):
            safe_upload = _validated_saved_upload()
        elif upload_raw and notary_dir is not None:
            cand = Path(upload_raw)
            if cand.is_symlink() or (not notary_dir.is_symlink() and cand.exists() and cand.resolve().parent != notary_dir.resolve()):
                raise NotarizeError(f"recorded upload_artifact_path outside notary dir: {upload_raw}")
        return {
            "action": "already-accepted", "submission_id": sid, "stapled": bool(existing.get("stapled", False)),
            "upload_artifact_path": safe_upload, "upload_artifact_sha256": existing.get("upload_artifact_sha256", ""),
            "final_artifact_sha256": existing.get("final_artifact_sha256", ""), "terminal_status": status,
        }
    if status in TERMINAL_FAILURE_STATUSES:
        return {"action": "fail-rejected", "terminal_status": status, "submission_id": sid or "", "log_path": existing.get("log_path") or ""}
    if status in {IN_PROGRESS_STATUS, "timed_out"} and isinstance(sid, str) and sid:
        return {"action": "resume-poll", "submission_id": sid, "upload_artifact_path": _validated_saved_upload(), "upload_artifact_sha256": existing.get("upload_artifact_sha256", "")}
    if status == "submitting":
        return {
            "action": "recover-submitting", "upload_artifact_name": existing.get("upload_artifact_name", ""),
            "upload_artifact_path": _validated_saved_upload(), "upload_artifact_sha256": existing.get("upload_artifact_sha256", ""),
            "started_at": existing.get("started_at", ""),
        }
    if status == "failed":
        raise NotarizeError(f"prior notarization state in {state_path} failed without a confirmed submission ID; inspect it and remove manually before rebuilding")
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
    validated_artifact = _validate_notary_artifact_path(artifact_path, notary_dir)
    artifact_sha256 = file_sha256(validated_artifact)
    poll_raw = os.environ.get("EASYDICT_NOTARY_POLL_INTERVAL")
    poll_override = _parse_nonneg_float(poll_raw, DEFAULT_POLL_SCHEDULE[0], "EASYDICT_NOTARY_POLL_INTERVAL") if poll_raw is not None and poll_raw.strip() else None
    timeout_s = _parse_nonneg_float(os.environ.get("EASYDICT_NOTARY_TIMEOUT_SECONDS"), DEFAULT_TIMEOUT_SECONDS, "EASYDICT_NOTARY_TIMEOUT_SECONDS", allow_zero=False)
    max_errs = _parse_pos_int(os.environ.get("EASYDICT_NOTARY_STATUS_MAX_CONSECUTIVE_ERRORS"), DEFAULT_MAX_STATUS_ERRORS, "EASYDICT_NOTARY_STATUS_MAX_CONSECUTIVE_ERRORS")
    req_timeout = _parse_nonneg_float(os.environ.get("EASYDICT_NOTARY_REQUEST_TIMEOUT_SECONDS"), DEFAULT_REQUEST_TIMEOUT, "EASYDICT_NOTARY_REQUEST_TIMEOUT_SECONDS", allow_zero=False)
    env = build_notary_env(direct_hosts, os.environ.get("ASC_UPLOAD_TIMEOUT"))

    existing = _read_existing_state(state_path)
    state: dict[str, Any] | None = dict(existing) if _state_matches(
        existing, version=version, attempt_id=attempt_id, version_commit=version_commit, kind=kind, source_identity=source_identity
    ) else None
    if state is None and expect_resume:
        raise NotarizeError(f"cannot resume notarization for {kind}: matching state missing in {state_path}")

    sid: str | None = None
    status = ""
    if state is not None:
        rec_status, rec_sha = state.get("status"), state.get("upload_artifact_sha256")
        if rec_status in TERMINAL_FAILURE_STATUSES:
            raise NotarizeError(f"notarization {state.get('submission_id') or kind} previously failed with status {rec_status}")
        if rec_status == TERMINAL_ACCEPTED and isinstance(state.get("submission_id"), str) and state["submission_id"]:
            return state
        if rec_sha and rec_sha != artifact_sha256:
            raise NotarizeError(f"upload artifact SHA-256 changed since submission {state.get('submission_id') or kind}")
        if rec_status in {IN_PROGRESS_STATUS, "timed_out"} and isinstance(state.get("submission_id"), str) and state["submission_id"]:
            sid, status = state["submission_id"], IN_PROGRESS_STATUS
        elif rec_status == "submitting":
            rec = _recover_from_list(
                artifact_name=str(state.get("upload_artifact_name") or validated_artifact.name),
                started_at=state.get("started_at"), env=env, request_timeout=req_timeout,
            )
            if rec is not None:
                sid, status = rec
                _save_state(state_path, state, submission_id=sid, status=status, recovered_via_list=True, last_error=None)
            else:
                raise NotarizeError(
                    f"prior submitting state for {validated_artifact.name!r} has no confirmed entry in asc notarization list yet; keeping state for manual check or later resume without creating duplicate upload"
                )
        else:
            raise NotarizeError(f"prior notarization state in {state_path} has status {rec_status!r} without confirmed submission ID; inspect and clear manually before resubmitting")

    if state is None or not sid:
        started_at = now_iso8601()
        state = {
            "schema_version": SCHEMA_VERSION, "version": version, "attempt_id": attempt_id, "version_commit": version_commit,
            "kind": kind, "source_identity": source_identity, "upload_artifact_path": str(validated_artifact),
            "upload_artifact_name": validated_artifact.name, "upload_artifact_sha256": artifact_sha256,
            "submission_id": None, "status": "submitting", "stapled": False, "final_artifact_sha256": None,
            "started_at": started_at, "updated_at": started_at, "poll_attempts": 0,
            "log_path": None, "log_fetch_error": None, "last_error": None, "recovered_via_list": False,
        }
        atomic_write_json(state_path, state)
        res = _run_asc(["asc", "notarization", "submit", "--file", str(validated_artifact), "--output", "json"], env=env)
        if res.returncode == 0:
            try:
                sid, status = _extract_asc_submission(json.loads(res.stdout))
            except (ValueError, NotarizeError) as error:
                _save_state(state_path, state, last_error=str(error))
                raise NotarizeError(f"notarization submit returned invalid JSON contract: {error}") from error
            _save_state(state_path, state, submission_id=sid, status=status, last_error=None)
        else:
            detail = _output_detail(res)
            rec = _recover_from_list(artifact_name=validated_artifact.name, started_at=started_at, env=env, request_timeout=req_timeout)
            if rec is None:
                _save_state(state_path, state, last_error=detail)
                raise NotarizeError(f"notarization submit ended with outcome {detail!r}; preserving submitting state without duplicate retry")
            sid, status = rec
            _save_state(state_path, state, submission_id=sid, status=status, recovered_via_list=True, last_error=None)

    assert sid is not None
    deadline = time.monotonic() + timeout_s
    consecutive_errors = 0

    def _timeout_fail() -> None:
        _save_state(state_path, state, submission_id=sid, status="timed_out", last_error=f"notarization polling timed out after {timeout_s}s")
        raise NotarizeError(f"notarization {sid} timed out after {timeout_s}s")

    while True:
        if status == TERMINAL_ACCEPTED:
            return _save_state(state_path, state, submission_id=sid, status=TERMINAL_ACCEPTED, last_error=None)
        if status in TERMINAL_FAILURE_STATUSES:
            _save_state(state_path, state, submission_id=sid, status=status)
            fetched_log, log_err = _fetch_failure_log(submission_id=sid, kind=kind, log_dir=log_dir, env=env, request_timeout=req_timeout)
            _save_state(state_path, state, log_path=fetched_log, log_fetch_error=log_err, last_error=f"Apple notarization ended with status {status}")
            note = f" (log: {fetched_log})" if fetched_log else (f" (log fetch failed: {log_err})" if log_err else "")
            raise NotarizeError(f"notarization {sid} finished with status {status}{note}")
        if status != IN_PROGRESS_STATUS:
            raise NotarizeError(f"unexpected notarization status {status!r}")

        remaining = deadline - time.monotonic()
        if remaining <= 0:
            _timeout_fail()
        attempt_idx = int(state.get("poll_attempts", 0))
        delay = poll_override if poll_override is not None else DEFAULT_POLL_SCHEDULE[min(attempt_idx, len(DEFAULT_POLL_SCHEDULE) - 1)]
        if delay > 0:
            time.sleep(min(delay, remaining))
        remaining_after = deadline - time.monotonic()
        if remaining_after <= 0:
            _timeout_fail()

        res = _run_asc(["asc", "notarization", "status", "--id", sid, "--output", "json"], env=env, timeout_seconds=min(req_timeout, remaining_after))
        if res.returncode == 0:
            consecutive_errors = 0
            try:
                _, status = _extract_asc_submission(json.loads(res.stdout), expected_id=sid)
            except (ValueError, NotarizeError) as error:
                _save_state(state_path, state, last_error=str(error))
                raise NotarizeError(f"invalid asc notarization status JSON response: {error}") from error
            _save_state(state_path, state, poll_attempts=attempt_idx + 1, status=status, last_error=None)
            continue

        detail = _output_detail(res)
        _save_state(state_path, state, last_error=detail)
        if _is_permanent_status_error(detail):
            raise NotarizeError(f"notarization status failed permanently for {sid}: {detail}")
        consecutive_errors += 1
        if consecutive_errors >= max_errs:
            raise NotarizeError(f"notarization status polling failed {consecutive_errors} times in a row for {sid}: {detail}")


def mark_stapled(
    *, state_path: Path, version: str, attempt_id: str, version_commit: str, kind: str, source_identity: str, final_artifact_path: Path | None = None
) -> dict[str, Any]:
    state = _read_existing_state(state_path)
    if not _state_matches(state, version=version, attempt_id=attempt_id, version_commit=version_commit, kind=kind, source_identity=source_identity):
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
    digest = hashlib.sha256()
    for part in parts:
        if part.startswith("file:"):
            path = Path(part[5:])
            if path.is_symlink() or not path.is_file():
                raise NotarizeError(f"identity input file invalid or missing: {path}")
            value = file_sha256(path)
        else:
            value = part
        digest.update(part.encode("utf-8") + b"=" + value.encode("utf-8") + b"\x00")
    return digest.hexdigest()


# MARK: - Package & Staple Orchestration


def reject_package_symlinks(ctx: ReleaseContext) -> None:
    for check_path in (
        ctx.source_root / ".tmp", ctx.release_root, ctx.release_dir, ctx.state_dir,
        ctx.notary_dir, ctx.export_dir, ctx.app_path, ctx.artifact_dir, ctx.zip_path, ctx.dmg_path, ctx.log_dir,
    ):
        if check_path.is_symlink():
            raise ReleaseError(f"refusing symlinked release directory or artifact path: {check_path}")


def verify_bundle_signature_with_cdhash(ctx: ReleaseContext, label: str, target_path: Path, *, deep: bool) -> str:
    args = ["codesign", "--verify", *(["--deep"] if deep else []), "--strict", "--verbose=2", str(target_path)]
    ctx.capture(label, args)
    res = ctx.run(["codesign", "-dv", "--verbose=4", str(target_path)], check=False)
    output = (res.stdout or "") + (res.stderr or "")
    if res.returncode != 0:
        raise ReleaseError(f"codesign -dv failed for {target_path}")
    authority = next((line[10:] for line in output.splitlines() if line.startswith("Authority=")), "")
    team_id = next((line[15:] for line in output.splitlines() if line.startswith("TeamIdentifier=")), "")
    cdhash = next((line[7:] for line in output.splitlines() if line.startswith("CDHash=")), "")
    if authority != ctx.sign_identity:
        raise ReleaseError(f"unexpected {target_path} signing authority: {authority}")
    if team_id != ctx.team_id:
        raise ReleaseError(f"unexpected {target_path} team identifier: {team_id}")
    if not cdhash:
        raise ReleaseError(f"{target_path} signature metadata missing CDHash")
    if "Timestamp=" not in output:
        raise ReleaseError(f"{target_path} signature has no secure timestamp")
    return cdhash


def _read_notary_attempt_id(ctx: ReleaseContext) -> str:
    att = read_attempt_id(ctx.release_root, ctx.version)
    cleaned = re.sub(r"[^A-Za-z0-9_-]", "", att)
    return cleaned or "noattempt"


def _notarize_artifact_flow(
    ctx: ReleaseContext, kind: str, ext: str, source_identity: str, version_commit: str, builder_fn: Callable[[Path], None]
) -> tuple[str, dict[str, Any]]:
    attempt_id = _read_notary_attempt_id(ctx)
    state_path = ctx.state_dir / f"notarization-{kind}.json"
    direct_hosts = ctx.env.get("EASYDICT_NOTARY_DIRECT_HOST", "notary-submissions-prod.s3.us-west-2.amazonaws.com")
    ctx.state_dir.mkdir(parents=True, exist_ok=True)
    ctx.notary_dir.mkdir(parents=True, exist_ok=True)
    ctx.log_dir.mkdir(parents=True, exist_ok=True)

    info = inspect_state(
        state_path=state_path, version=ctx.version, attempt_id=attempt_id,
        version_commit=version_commit, kind=kind, source_identity=source_identity, notary_dir=ctx.notary_dir,
    )
    action = info["action"]
    if action == "fail-rejected":
        try:
            updated = ensure_failure_log(
                state_path=state_path, log_dir=ctx.log_dir, version=ctx.version, attempt_id=attempt_id,
                version_commit=version_commit, kind=kind, source_identity=source_identity, direct_hosts=direct_hosts,
            )
            log_path = updated.get("log_path") or info.get("log_path") or str(state_path)
        except NotarizeError:
            log_path = info.get("log_path") or str(state_path)
        raise ReleaseError(
            f"{kind} notarization submission {info.get('submission_id', '')} previously failed with status "
            f"{info.get('terminal_status', 'Invalid/Rejected')}; inspect {log_path}"
        )
    if action == "already-accepted":
        ctx.log(f"reusing accepted {kind} notarization {info['submission_id']}")
        return attempt_id, info

    if action in ("resume-poll", "recover-submitting"):
        upload_path = Path(info["upload_artifact_path"])
        ctx.require_file(upload_path)
        ctx.log(f"resuming {kind} notarization check ({action}) for {upload_path}")
        run_submit_and_poll(
            state_path=state_path, log_dir=ctx.log_dir, version=ctx.version, attempt_id=attempt_id,
            version_commit=version_commit, kind=kind, source_identity=source_identity, artifact_path=upload_path,
            direct_hosts=direct_hosts, notary_dir=ctx.notary_dir, expect_resume=True,
        )
        return attempt_id, inspect_state(
            state_path=state_path, version=ctx.version, attempt_id=attempt_id,
            version_commit=version_commit, kind=kind, source_identity=source_identity, notary_dir=ctx.notary_dir,
        )

    if action == "fresh":
        nonce = secrets.token_hex(4)
        upload_path = ctx.notary_dir / f"Easydict-{ctx.version}-{attempt_id}-{source_identity[:8]}-{nonce}-{kind}.{ext}"
        builder_fn(upload_path)
        ctx.log(f"submitting {kind} for notarization: {upload_path.name}")
        run_submit_and_poll(
            state_path=state_path, log_dir=ctx.log_dir, version=ctx.version, attempt_id=attempt_id,
            version_commit=version_commit, kind=kind, source_identity=source_identity, artifact_path=upload_path,
            direct_hosts=direct_hosts, notary_dir=ctx.notary_dir, expect_resume=False,
        )
        return attempt_id, inspect_state(
            state_path=state_path, version=ctx.version, attempt_id=attempt_id,
            version_commit=version_commit, kind=kind, source_identity=source_identity, notary_dir=ctx.notary_dir,
        )

    raise ReleaseError(f"unsupported {kind} notarization inspect action: {action}")


def step_notarize_application(ctx: ReleaseContext) -> None:
    ctx.require_version()
    reject_package_symlinks(ctx)
    with ctx.timed_step("notarize_application"):
        meta = ctx.load_release_metadata()
        vc = meta["RELEASE_VERSION_COMMIT"]
        ctx.require_dir(ctx.app_path)
        cdhash = verify_bundle_signature_with_cdhash(ctx, "verify-app-signature", ctx.app_path, deep=True)
        src_id = compute_source_identity([
            "kind=app", f"cdhash={cdhash}",
            f"file:{ctx.app_path / 'Contents/Info.plist'}",
            f"file:{ctx.app_path / 'Contents/MacOS/Easydict'}",
        ])

        def build_app_zip(upload_path: Path) -> None:
            fd, tmp_name = tempfile.mkstemp(prefix="Easydict-app.", dir=ctx.notary_dir)
            os.close(fd)
            Path(tmp_name).unlink(missing_ok=True)
            ctx.run(["ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", str(ctx.app_path), tmp_name])
            Path(tmp_name).rename(upload_path)

        attempt_id, info = _notarize_artifact_flow(ctx, "app", "zip", src_id, vc, build_app_zip)
        if info["action"] != "already-accepted" or not info.get("stapled"):
            ctx.capture("staple-app", ["xcrun", "stapler", "staple", str(ctx.app_path)])
            mark_stapled(
                state_path=ctx.state_dir / "notarization-app.json", version=ctx.version,
                attempt_id=attempt_id, version_commit=vc, kind="app", source_identity=src_id,
            )
        ctx.capture("validate-app-staple", ["xcrun", "stapler", "validate", str(ctx.app_path)])
        ctx.capture("assess-app", ["spctl", "--assess", "--type", "execute", "--verbose=4", str(ctx.app_path)])
        ctx.log("application notarization and Gatekeeper validation passed")


def step_create_sparkle_zip(ctx: ReleaseContext) -> None:
    ctx.require_version()
    reject_package_symlinks(ctx)
    with ctx.timed_step("create_sparkle_zip"):
        ctx.load_release_metadata()
        ctx.require_dir(ctx.app_path)
        ctx.capture("validate-app-staple", ["xcrun", "stapler", "validate", str(ctx.app_path)])
        ctx.safe_reset_dir(ctx.artifact_dir)
        ctx.log("creating final Sparkle archive")
        ctx.run(["ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", str(ctx.app_path), str(ctx.zip_path)])
        ctx.require_file(ctx.zip_path)


def step_create_notarized_dmg(ctx: ReleaseContext) -> None:
    ctx.require_version()
    reject_package_symlinks(ctx)
    with ctx.timed_step("create_notarized_dmg"):
        meta = ctx.load_release_metadata()
        vc = meta["RELEASE_VERSION_COMMIT"]
        ctx.require_dir(ctx.app_path)
        ctx.require_file(ctx.zip_path)
        cdhash = verify_bundle_signature_with_cdhash(ctx, "verify-app-signature", ctx.app_path, deep=True)
        src_id = compute_source_identity([
            "kind=dmg", f"app_cdhash={cdhash}",
            f"file:{ctx.zip_path}", f"file:{ctx.app_path / 'Contents/Info.plist'}",
        ])
        ctx.artifact_dir.mkdir(parents=True, exist_ok=True)

        def build_raw_dmg(upload_path: Path) -> None:
            raw_dmg = ctx.notary_dir / "Easydict.dmg"
            raw_dmg.unlink(missing_ok=True)
            ctx.dmg_path.unlink(missing_ok=True)
            ctx.log("creating signed disk image")
            ctx.run([
                "create-dmg", "--overwrite", "--no-version-in-filename",
                f"--identity={ctx.sign_identity}", str(ctx.app_path), str(ctx.notary_dir),
            ])
            ctx.require_file(raw_dmg)
            verify_bundle_signature_with_cdhash(ctx, "verify-dmg-signature", raw_dmg, deep=False)
            raw_dmg.rename(upload_path)

        attempt_id, info = _notarize_artifact_flow(ctx, "dmg", "dmg", src_id, vc, build_raw_dmg)
        need_staple = True
        if info["action"] == "already-accepted" and info.get("stapled") and info.get("final_artifact_sha256") and ctx.dmg_path.is_file() and not ctx.dmg_path.is_symlink():
            try:
                if file_sha256(ctx.dmg_path) == info["final_artifact_sha256"]:
                    verify_bundle_signature_with_cdhash(ctx, "verify-dmg-signature", ctx.dmg_path, deep=False)
                    ctx.capture("validate-dmg-staple", ["xcrun", "stapler", "validate", str(ctx.dmg_path)])
                    need_staple = False
            except ReleaseError:
                need_staple = True

        if need_staple:
            up_raw = info.get("upload_artifact_path", "")
            up_path = Path(up_raw) if up_raw else Path()
            if not up_raw or up_path.is_symlink():
                raise ReleaseError(f"invalid unstaped DMG path for stapling: {up_raw}")
            ctx.require_file(up_path)
            saved_sha = (_read_existing_state(ctx.state_dir / "notarization-dmg.json") or {}).get("upload_artifact_sha256") or ""
            if not saved_sha:
                raise ReleaseError(f"missing persisted upload_artifact_sha256 in {ctx.state_dir / 'notarization-dmg.json'}")
            if file_sha256(up_path) != saved_sha:
                raise ReleaseError("unstaped DMG SHA-256 changed before stapling")
            staging = ctx.artifact_dir / f".Easydict.staging.{os.getpid()}.dmg"
            staging.unlink(missing_ok=True)
            shutil.copy2(up_path, staging)
            try:
                ctx.capture("staple-dmg", ["xcrun", "stapler", "staple", str(staging)])
                ctx.capture("validate-dmg-staple", ["xcrun", "stapler", "validate", str(staging)])
                verify_bundle_signature_with_cdhash(ctx, "verify-dmg-signature", staging, deep=False)
                staging.replace(ctx.dmg_path)
            except Exception:
                staging.unlink(missing_ok=True)
                raise
            mark_stapled(
                state_path=ctx.state_dir / "notarization-dmg.json", version=ctx.version,
                attempt_id=attempt_id, version_commit=vc, kind="dmg", source_identity=src_id,
                final_artifact_path=ctx.dmg_path,
            )

        checksum_text = f"{file_sha256(ctx.zip_path)}  {ctx.zip_path.name}\n{file_sha256(ctx.dmg_path)}  {ctx.dmg_path.name}\n"
        atomic_write_text(ctx.checksum_path, checksum_text)
        ctx.log("packaged Sparkle ZIP and notarized DMG cleanly")
