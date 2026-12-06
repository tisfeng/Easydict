#!/usr/bin/env python3
"""Kernel flock-based concurrency control for Easydict releases."""

from __future__ import annotations

import argparse
from contextlib import contextmanager
import errno
import fcntl
import json
import os
from pathlib import Path
import secrets
import signal
import subprocess
import sys
import time
from typing import Any, Iterator

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))
from release_common import atomic_write_json, now_iso8601  # noqa: E402

ENV_TOKEN = "EASYDICT_VERSION_LOCK_TOKEN"
ENV_VERSION = "EASYDICT_VERSION_LOCK_VERSION"
ENV_LOCK_ROOT = "EASYDICT_LOCK_ROOT"
ENV_STAGE_FD = "EASYDICT_STAGE_LOCK_FD"
ENV_STAGE_INODE = "EASYDICT_STAGE_LOCK_INODE"
ENV_GLOBAL_TOKEN = "EASYDICT_PUBLISH_LOCK_TOKEN"
ACTIVE_PUBLICATION_FILENAME = "active-publication.json"
_WOULDBLOCK_ERRNOS = (errno.EAGAIN, errno.EACCES, errno.EWOULDBLOCK)


class ReleaseLockError(RuntimeError):
    """Raised when a release lock cannot be safely acquired or verified."""


def reject_symlinks(paths: list[Path]) -> None:
    for path in paths:
        if path.is_symlink():
            raise ReleaseLockError(f"refusing symlink in release lock path: {path}")


def resolve_lock_root(source_root: Path | None = None) -> Path:
    env_root = os.environ.get(ENV_LOCK_ROOT, "").strip()
    if env_root:
        candidate = Path(env_root)
        if candidate.is_symlink():
            raise ReleaseLockError(f"refusing symlinked lock root: {candidate}")
        return candidate

    base = (source_root or Path.cwd()).resolve()
    probe = subprocess.run(
        ["git", "-C", str(base), "rev-parse", "--git-common-dir"],
        capture_output=True, text=True, check=False,
    )
    common_root = base
    if probe.returncode == 0 and probe.stdout.strip():
        common_path = Path(probe.stdout.strip())
        common_path = (base / common_path).resolve() if not common_path.is_absolute() else common_path.resolve()
        if common_path.name == ".git":
            common_root = common_path.parent
    tmp_dir = common_root / ".tmp"
    release_dir = tmp_dir / "release"
    locks_dir = release_dir / "locks"
    reject_symlinks([common_root, tmp_dir, release_dir, locks_dir])
    return locks_dir


def sanitize_lock_name(name: str) -> str:
    if not name or "/" in name or "\\" in name or ".." in name or any(
        not (ch.isalnum() or ch in "._-") for ch in name
    ):
        raise ReleaseLockError(f"invalid lock name: {name}")
    return name


def lock_files(lock_root: Path, name: str) -> tuple[Path, Path]:
    safe = sanitize_lock_name(name)
    lock_path = lock_root / f"{safe}.lock"
    owner_path = lock_root / f"{safe}.owner.json"
    reject_symlinks([lock_root, lock_path, owner_path])
    return lock_path, owner_path


def read_owner_json(owner_path: Path) -> dict[str, Any] | None:
    if owner_path.is_symlink():
        raise ReleaseLockError(f"refusing symlinked owner file: {owner_path}")
    try:
        payload = json.loads(owner_path.read_text(encoding="utf-8"))
    except (FileNotFoundError, OSError, json.JSONDecodeError):
        return None
    return payload if isinstance(payload, dict) else None


def format_owner_summary(owner: dict[str, Any] | None, fallback: str) -> str:
    if not owner:
        return fallback
    parts = [f"{k}={owner[k]}" for k in ("version", "action", "pid", "started_at") if owner.get(k) not in (None, "")]
    return ", ".join(parts) if parts else fallback


def open_lock_file(lock_path: Path) -> int:
    lock_path.parent.mkdir(parents=True, exist_ok=True)
    reject_symlinks([lock_path.parent, lock_path])
    return os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o644)


def try_flock_ex(fd: int) -> bool:
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return True
    except BlockingIOError:
        return False
    except OSError as error:
        if error.errno in _WOULDBLOCK_ERRNOS:
            return False
        raise


def is_exclusively_locked(lock_path: Path) -> bool:
    if not lock_path.exists():
        return False
    reject_symlinks([lock_path])
    probe = os.open(lock_path, os.O_RDONLY)
    try:
        try:
            fcntl.flock(probe, fcntl.LOCK_SH | fcntl.LOCK_NB)
        except BlockingIOError:
            return True
        except OSError as error:
            if error.errno in _WOULDBLOCK_ERRNOS:
                return True
            raise
        fcntl.flock(probe, fcntl.LOCK_UN)
        return False
    finally:
        os.close(probe)


def inode_tag_for_fd(fd: int) -> str:
    st = os.fstat(fd)
    return f"{st.st_dev}:{st.st_ino}"


def fd_matches_path(fd: int, path: Path) -> bool:
    if not path.exists() or path.is_symlink():
        return False
    try:
        fd_st, path_st = os.fstat(fd), os.stat(path)
    except OSError:
        return False
    return fd_st.st_dev == path_st.st_dev and fd_st.st_ino == path_st.st_ino


def _ensure_not_locked_nonmutating(lock_path: Path, owner_path: Path, label: str) -> None:
    if is_exclusively_locked(lock_path):
        raise ReleaseLockError(f"{label} is already locked ({format_owner_summary(read_owner_json(owner_path), str(lock_path))})")


def _flock_ex_or_fail(fd: int, lock_path: Path, owner_path: Path, message_prefix: str) -> None:
    if not try_flock_ex(fd):
        summary = format_owner_summary(read_owner_json(owner_path), str(lock_path))
        raise ReleaseLockError(f"{message_prefix} ({summary})")


def _write_owner(owner_path: Path, version: str, action: str, token: str, *, started_at: str | None = None) -> None:
    atomic_write_json(
        owner_path,
        {
            "version": version,
            "action": action,
            "pid": os.getpid(),
            "token": token,
            "started_at": started_at or now_iso8601(),
        },
    )


def _acquire_global_on_fd(lock_root: Path, version: str, action: str, global_fd: int | None) -> str:
    if global_fd is None:
        raise ReleaseLockError("--global-fd is required with --global-publish")
    global_lock, global_owner = lock_files(lock_root, "publish-global")
    if not fd_matches_path(global_fd, global_lock):
        raise ReleaseLockError(f"global publish FD does not match {global_lock}")
    _flock_ex_or_fail(global_fd, global_lock, global_owner, "global publication lock is held by another release")
    global_token = secrets.token_hex(16)
    _write_owner(global_owner, version, action, global_token)
    return global_token


def acquire_global_publish_lock(lock_root: Path, version: str, action: str) -> tuple[int, Path, Path, str]:
    lock_path, owner_path = lock_files(lock_root, "publish-global")
    fd = open_lock_file(lock_path)
    try:
        _flock_ex_or_fail(fd, lock_path, owner_path, "global publication lock is held by another release")
        token = secrets.token_hex(16)
        _write_owner(owner_path, version, action, token)
        return fd, lock_path, owner_path, token
    except Exception:
        os.close(fd)
        raise


def verify_global_publish_held(lock_root: Path, version: str, expected_token: str | None = None) -> None:
    token = expected_token if expected_token is not None else os.environ.get(ENV_GLOBAL_TOKEN, "")
    if not token:
        raise ReleaseLockError("missing global publication lock token")
    lock_path, owner_path = lock_files(lock_root, "publish-global")
    if not is_exclusively_locked(lock_path):
        raise ReleaseLockError("global publication lock is no longer held")
    owner = read_owner_json(owner_path)
    if not owner or owner.get("token") != token or owner.get("version") != version:
        raise ReleaseLockError("global publication lock ownership changed or is invalid")


def verify_coordinator_token(lock_root: Path, version: str, token: str) -> None:
    if not token:
        raise ReleaseLockError(f"missing coordinator lock token for {version}")
    version_lock, version_owner = lock_files(lock_root, version)
    if not is_exclusively_locked(version_lock):
        raise ReleaseLockError(f"release {version} coordinator lock is no longer held")
    owner = read_owner_json(version_owner)
    if not owner or owner.get("token") != token or owner.get("version") != version:
        raise ReleaseLockError(f"release {version} lock token is stale or owned by another run")


def acquire_stage_on_open_fds(
    lock_root: Path, version: str, action: str, stage_fd: int, version_fd: int | None
) -> tuple[bool, str, str]:
    """Acquire stage lock (or coordinator+stage when standalone) on existing open FDs."""
    version_lock, version_owner = lock_files(lock_root, version)
    stage_lock, stage_owner = lock_files(lock_root, f"{version}.stage")
    if not fd_matches_path(stage_fd, stage_lock):
        raise ReleaseLockError(f"stage lock FD does not match {stage_lock}")

    env_token = os.environ.get(ENV_TOKEN, "")
    env_version = os.environ.get(ENV_VERSION, "")
    if env_token or env_version:
        if env_version != version:
            raise ReleaseLockError(f"inherited lock version ({env_version}) does not match {version}")
        verify_coordinator_token(lock_root, version, env_token)
        deadline = time.monotonic() + 0.5
        acquired = False
        while True:
            verify_coordinator_token(lock_root, version, env_token)
            if try_flock_ex(stage_fd):
                acquired = True
                break
            if time.monotonic() >= deadline:
                break
            time.sleep(0.025)
        if not acquired:
            summary = format_owner_summary(read_owner_json(stage_owner), str(stage_lock))
            raise ReleaseLockError(f"release {version} stage writer lock is busy ({summary})")
        verify_coordinator_token(lock_root, version, env_token)
        _write_owner(stage_owner, version, action, env_token)
        return False, env_token, inode_tag_for_fd(stage_fd)

    if version_fd is None or not fd_matches_path(version_fd, version_lock):
        raise ReleaseLockError(f"version lock FD does not match {version_lock}")
    _ensure_not_locked_nonmutating(version_lock, version_owner, f"release {version}")
    _flock_ex_or_fail(stage_fd, stage_lock, stage_owner, f"release {version} has an active or orphaned writer still running")
    _flock_ex_or_fail(version_fd, version_lock, version_owner, f"release {version} is already locked")

    token = secrets.token_hex(16)
    now = now_iso8601()
    _write_owner(version_owner, version, action, token, started_at=now)
    _write_owner(stage_owner, version, action, token, started_at=now)
    return True, token, inode_tag_for_fd(stage_fd)


def verify_inherited_stage(lock_root: Path, version: str, stage_fd: int, expected_inode: str) -> None:
    env_token = os.environ.get(ENV_TOKEN, "")
    env_version = os.environ.get(ENV_VERSION, "")
    if env_version != version or not env_token:
        raise ReleaseLockError("inherited stage lock lacks valid version/token")
    stage_lock, stage_owner = lock_files(lock_root, f"{version}.stage")
    if not fd_matches_path(stage_fd, stage_lock):
        raise ReleaseLockError("inherited stage FD does not match stage lock file")
    if expected_inode and inode_tag_for_fd(stage_fd) != expected_inode:
        raise ReleaseLockError("inherited stage FD inode mismatch")
    if not is_exclusively_locked(stage_lock):
        raise ReleaseLockError("inherited stage lock is not held")
    stage_meta = read_owner_json(stage_owner)
    if not stage_meta or stage_meta.get("token") != env_token:
        raise ReleaseLockError("inherited stage owner token mismatch")
    verify_coordinator_token(lock_root, version, env_token)


@contextmanager
def acquire_python_version_writer(
    source_root: Path, version: str, action: str, *, global_publish: bool = False
) -> Iterator[dict[str, Any]]:
    """Context manager for Python scripts acquiring version + stage writer locks."""
    lock_root = resolve_lock_root(source_root)
    env_stage_fd = os.environ.get(ENV_STAGE_FD, "").strip()
    env_stage_inode = os.environ.get(ENV_STAGE_INODE, "").strip()
    global_fd = version_fd = stage_fd = -1
    global_token = os.environ.get(ENV_GLOBAL_TOKEN, "").strip()
    owns_global_fd = owns_stage_fd = owns_version_fd = False

    try:
        if env_stage_fd:
            try:
                stage_fd = int(env_stage_fd)
            except ValueError as error:
                raise ReleaseLockError(f"invalid {ENV_STAGE_FD}: {env_stage_fd}") from error
            verify_inherited_stage(lock_root, version, stage_fd, env_stage_inode)
            token = os.environ[ENV_TOKEN]
        else:
            stage_lock, _ = lock_files(lock_root, f"{version}.stage")
            stage_fd = open_lock_file(stage_lock)
            owns_stage_fd = True
            if not (os.environ.get(ENV_TOKEN) or os.environ.get(ENV_VERSION)):
                version_lock, _ = lock_files(lock_root, version)
                version_fd = open_lock_file(version_lock)
                owns_version_fd = True
            hold_ver, token, _ = acquire_stage_on_open_fds(
                lock_root, version, action, stage_fd, version_fd if owns_version_fd else None
            )
            if owns_version_fd and not hold_ver:
                os.close(version_fd)
                version_fd = -1
                owns_version_fd = False

        if global_publish:
            if global_token:
                verify_global_publish_held(lock_root, version, global_token)
            else:
                global_fd, _, _, global_token = acquire_global_publish_lock(lock_root, version, action)
                owns_global_fd = True

        stage_inode = env_stage_inode or inode_tag_for_fd(stage_fd)
        child_env = {
            ENV_TOKEN: token,
            ENV_VERSION: version,
            ENV_LOCK_ROOT: str(lock_root),
            ENV_STAGE_FD: str(stage_fd),
            ENV_STAGE_INODE: stage_inode,
        }
        if global_token:
            child_env[ENV_GLOBAL_TOKEN] = global_token
        yield {
            "lock_root": lock_root,
            "stage_fd": stage_fd,
            "token": token,
            "global_token": global_token,
            "child_env": child_env,
            "pass_fds": (stage_fd,),
        }
    finally:
        for owns, fd in ((owns_global_fd, global_fd), (owns_stage_fd, stage_fd), (owns_version_fd, version_fd)):
            if owns and fd >= 0:
                os.close(fd)


def active_publication_path(lock_root: Path) -> Path:
    path = lock_root / ACTIVE_PUBLICATION_FILENAME
    reject_symlinks([lock_root, path])
    return path


def read_active_publication(lock_root: Path) -> dict[str, Any] | None:
    path = active_publication_path(lock_root)
    if not path.exists():
        return None
    try:
        payload = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        raise ReleaseLockError(f"corrupted active publication record: {path}") from error
    if not isinstance(payload, dict):
        raise ReleaseLockError(f"invalid active publication record: {path}")
    return payload


def cmd_lock_fd(args: argparse.Namespace) -> int:
    lock_path, owner_path = Path(args.lock_file), Path(args.owner_file)
    reject_symlinks([lock_path.parent, lock_path, owner_path])
    if not fd_matches_path(args.fd, lock_path):
        raise ReleaseLockError(f"FD {args.fd} does not match lock file {lock_path}")
    _flock_ex_or_fail(args.fd, lock_path, owner_path, f"{args.label} is locked")
    metadata = json.loads(args.meta_json)
    if not isinstance(metadata, dict):
        raise ReleaseLockError("lock metadata must be a JSON object")
    metadata.setdefault("started_at", now_iso8601())
    atomic_write_json(owner_path, metadata)
    return 0


def cmd_stage_acquire(args: argparse.Namespace) -> int:
    lock_root = resolve_lock_root(Path(args.source_root))
    hold_ver, token, inode = acquire_stage_on_open_fds(lock_root, args.version, args.action, args.stage_fd, args.version_fd)
    global_token = os.environ.get(ENV_GLOBAL_TOKEN, "").strip()
    global_fd = -1
    if args.global_publish:
        if global_token:
            verify_global_publish_held(lock_root, args.version, global_token)
        else:
            global_token = _acquire_global_on_fd(lock_root, args.version, args.action, args.global_fd)
            global_fd = args.global_fd
    print(f"{1 if hold_ver else 0}|{token}|{inode}|{1 if global_fd >= 0 else 0}|{global_token}|{lock_root}")
    return 0


def cmd_verify_inherited(args: argparse.Namespace) -> int:
    lock_root = resolve_lock_root(Path(args.source_root))
    verify_inherited_stage(lock_root, args.version, args.stage_fd, os.environ.get(ENV_STAGE_INODE, ""))
    if args.global_publish:
        verify_global_publish_held(lock_root, args.version)
    print(str(lock_root))
    return 0


def cmd_verify_global_publish(args: argparse.Namespace) -> int:
    verify_global_publish_held(resolve_lock_root(Path(args.source_root)), args.version)
    return 0


def cmd_coordinator_acquire(args: argparse.Namespace) -> int:
    lock_root = resolve_lock_root(Path(args.source_root))
    version_lock, version_owner = lock_files(lock_root, args.version)
    stage_lock, stage_owner = lock_files(lock_root, f"{args.version}.stage")
    if not fd_matches_path(args.version_fd, version_lock):
        raise ReleaseLockError(f"version lock FD does not match {version_lock}")
    _ensure_not_locked_nonmutating(version_lock, version_owner, f"release {args.version}")

    stage_fd = open_lock_file(stage_lock)
    global_token = ""
    try:
        _flock_ex_or_fail(stage_fd, stage_lock, stage_owner, f"release {args.version} has an active or orphaned writer still running")
        _flock_ex_or_fail(args.version_fd, version_lock, version_owner, f"release {args.version} is already locked")
        if args.global_publish:
            global_token = _acquire_global_on_fd(lock_root, args.version, args.action, args.global_fd)
        token = secrets.token_hex(16)
        _write_owner(version_owner, args.version, args.action, token)
    finally:
        os.close(stage_fd)
    print(f"{token}|{global_token}|{lock_root}")
    return 0


def cmd_run_isolated(args: argparse.Namespace) -> int:
    command = args.command[1:] if args.command and args.command[0] == "--" else args.command
    if not command:
        raise ReleaseLockError("run-isolated requires a command")

    launch_spec = Path(args.launch_spec) if getattr(args, "launch_spec", None) else None
    progress_file = Path(args.progress_file) if getattr(args, "progress_file", None) else None
    result_file = Path(args.result_file) if getattr(args, "result_file", None) else None
    manifest_bound = False

    def try_bind_manifest() -> None:
        nonlocal manifest_bound
        if manifest_bound or launch_spec is None:
            return
        import release_manifest
        rid = release_manifest.extract_run_id(result_file, progress_file)
        if rid:
            release_manifest.bind_launch_run_id(launch_spec, rid)
            manifest_bound = True

    proc = subprocess.Popen(command, close_fds=True, start_new_session=True)

    def forward(signum: int, _frame: Any) -> None:
        try:
            os.killpg(proc.pid, signum)
        except ProcessLookupError:
            pass
        raise SystemExit(128 + signum)

    prev_term, prev_int = signal.signal(signal.SIGTERM, forward), signal.signal(signal.SIGINT, forward)
    try:
        while proc.poll() is None:
            try_bind_manifest()
            time.sleep(0.05)
        try_bind_manifest()
        return proc.returncode or 0
    finally:
        signal.signal(signal.SIGTERM, prev_term)
        signal.signal(signal.SIGINT, prev_int)
        if proc.poll() is None:
            try:
                os.killpg(proc.pid, signal.SIGTERM)
                proc.wait(timeout=5)
            except (ProcessLookupError, subprocess.TimeoutExpired):
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                proc.wait()
        try_bind_manifest()


def cmd_active_publication(args: argparse.Namespace) -> int:
    lock_root = resolve_lock_root(Path(args.source_root))
    path = active_publication_path(lock_root)
    if args.subcommand == "check":
        record = read_active_publication(lock_root)
        if record and record.get("version") != args.version:
            raise ReleaseLockError(
                f"another release publication is unresolved: version={record.get('version')}, "
                f"status={record.get('status')}, release_id={record.get('release_id')}"
            )
        expected_rid = getattr(args, "release_id", None)
        if record and record.get("version") == args.version and expected_rid is not None:
            prev_rid = record.get("release_id")
            if isinstance(prev_rid, int) and prev_rid > 0 and prev_rid != expected_rid:
                raise ReleaseLockError(
                    f"active publication for {args.version} is already bound to Release ID {prev_rid} (observed {expected_rid})"
                )
        return 0
    if args.subcommand == "set":
        verify_global_publish_held(lock_root, args.version)
        existing = read_active_publication(lock_root)
        if existing and existing.get("version") != args.version:
            raise ReleaseLockError(f"another release publication is unresolved: version={existing.get('version')}")
        payload = json.loads(args.payload_json)
        if not isinstance(payload, dict) or payload.get("version") != args.version:
            raise ReleaseLockError("active publication payload version mismatch")
        new_rid = payload.get("release_id")
        if "release_id" in payload:
            if not isinstance(new_rid, int) or isinstance(new_rid, bool) or new_rid <= 0:
                raise ReleaseLockError(
                    f"active publication payload release_id must be a positive integer (got {new_rid!r})"
                )
        if existing and existing.get("version") == args.version:
            prev_rid = existing.get("release_id")
            if isinstance(prev_rid, int) and not isinstance(prev_rid, bool) and prev_rid > 0:
                if "release_id" not in payload:
                    payload["release_id"] = prev_rid
                elif prev_rid != new_rid:
                    raise ReleaseLockError(
                        f"active publication for {args.version} is already bound to Release ID {prev_rid} (refusing {new_rid})"
                    )
        payload.setdefault("updated_at", now_iso8601())
        atomic_write_json(path, payload)
        return 0
    if args.subcommand == "clear":
        verify_global_publish_held(lock_root, args.version)
        existing = read_active_publication(lock_root)
        if existing and existing.get("version") != args.version:
            raise ReleaseLockError(f"cannot clear active publication owned by {existing.get('version')}")
        path.unlink(missing_ok=True)
        return 0
    raise ReleaseLockError(f"unknown active-publication action: {args.subcommand}")


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_lock_fd = sub.add_parser("lock-fd")
    p_lock_fd.add_argument("--fd", type=int, required=True)
    for flag in ("--lock-file", "--owner-file", "--label", "--meta-json"):
        p_lock_fd.add_argument(flag, required=True)
    p_lock_fd.set_defaults(handler=cmd_lock_fd)

    p_stage = sub.add_parser("stage-acquire")
    for flag in ("--source-root", "--version", "--action"):
        p_stage.add_argument(flag, required=True)
    p_stage.add_argument("--stage-fd", type=int, required=True)
    p_stage.add_argument("--version-fd", type=int)
    p_stage.add_argument("--global-publish", action="store_true")
    p_stage.add_argument("--global-fd", type=int)
    p_stage.set_defaults(handler=cmd_stage_acquire)

    p_inh = sub.add_parser("verify-inherited-stage")
    p_inh.add_argument("--source-root", required=True)
    p_inh.add_argument("--version", required=True)
    p_inh.add_argument("--stage-fd", type=int, required=True)
    p_inh.add_argument("--global-publish", action="store_true")
    p_inh.set_defaults(handler=cmd_verify_inherited)

    p_vg = sub.add_parser("verify-global-publish")
    p_vg.add_argument("--source-root", required=True)
    p_vg.add_argument("--version", required=True)
    p_vg.set_defaults(handler=cmd_verify_global_publish)

    p_ca = sub.add_parser("coordinator-acquire")
    for flag in ("--source-root", "--version", "--action"):
        p_ca.add_argument(flag, required=True)
    p_ca.add_argument("--version-fd", type=int, required=True)
    p_ca.add_argument("--global-publish", action="store_true")
    p_ca.add_argument("--global-fd", type=int)
    p_ca.set_defaults(handler=cmd_coordinator_acquire)

    p_iso = sub.add_parser("run-isolated")
    for flag in ("--launch-spec", "--progress-file", "--result-file"):
        p_iso.add_argument(flag)
    p_iso.add_argument("command", nargs=argparse.REMAINDER)
    p_iso.set_defaults(handler=cmd_run_isolated)

    p_pub = sub.add_parser("active-publication")
    p_pub.add_argument("subcommand", choices=("check", "set", "clear"))
    p_pub.add_argument("--source-root", required=True)
    p_pub.add_argument("--version", required=True)
    p_pub.add_argument("--payload-json")
    p_pub.add_argument("--release-id", type=int)
    p_pub.set_defaults(handler=cmd_active_publication)

    p_root = sub.add_parser("lock-root")
    p_root.add_argument("--source-root", required=True)
    p_root.set_defaults(handler=lambda a: (print(resolve_lock_root(Path(a.source_root))), 0)[1])
    return parser


def main() -> int:
    args = build_parser().parse_args()
    try:
        return args.handler(args)
    except (ReleaseLockError, OSError, json.JSONDecodeError, ValueError, RuntimeError) as error:
        print(f"error: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
