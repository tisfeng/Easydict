"""Kernel flock-based concurrency control and isolated subprocess runner."""

from __future__ import annotations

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

from .core import ReleaseContext, ReleaseError, atomic_write_json, now_iso8601


ENV_TOKEN = "EASYDICT_VERSION_LOCK_TOKEN"
ENV_VERSION = "EASYDICT_VERSION_LOCK_VERSION"
ENV_LOCK_ROOT = "EASYDICT_LOCK_ROOT"
ENV_STAGE_FD = "EASYDICT_STAGE_LOCK_FD"
ENV_STAGE_INODE = "EASYDICT_STAGE_LOCK_INODE"
ENV_GLOBAL_TOKEN = "EASYDICT_PUBLISH_LOCK_TOKEN"
ACTIVE_PUBLICATION_FILENAME = "active-publication.json"
_WOULDBLOCK = (errno.EAGAIN, errno.EACCES, errno.EWOULDBLOCK)


class ReleaseLockError(ReleaseError):
    """Raised when a release lock cannot be safely acquired or verified."""


def reject_symlinks(paths: list[Path]) -> None:
    for path in paths:
        if path.is_symlink():
            raise ReleaseLockError(f"refusing symlink in release lock path: {path}")


def resolve_lock_root(source_root: Path | None = None, env_map: dict[str, str] | None = None) -> Path:
    src_env = os.environ if env_map is None else env_map
    env_root = src_env.get(ENV_LOCK_ROOT, "").strip()
    if env_root:
        candidate = Path(env_root)
        if candidate.is_symlink():
            raise ReleaseLockError(f"refusing symlinked lock root: {candidate}")
        return candidate
    base = (source_root or Path.cwd()).resolve()
    dirs = ReleaseContext._resolve_git_dirs(base)
    common_root = dirs[1].parent if (dirs is not None and dirs[1].name == ".git") else None
    if common_root is None:
        probe = subprocess.run(["git", "-C", str(base), "rev-parse", "--git-common-dir"], capture_output=True, text=True, check=False)
        common_root = base
        if probe.returncode == 0 and probe.stdout.strip():
            cp = Path(probe.stdout.strip())
            cp = (base / cp).resolve() if not cp.is_absolute() else cp.resolve()
            if cp.name == ".git":
                common_root = cp.parent
    tmp_dir, release_dir, locks_dir = common_root / ".tmp", common_root / ".tmp/release", common_root / ".tmp/release/locks"
    reject_symlinks([common_root, tmp_dir, release_dir, locks_dir])
    return locks_dir


def sanitize_lock_name(name: str) -> str:
    if not name or "/" in name or "\\" in name or ".." in name or any(not (c.isalnum() or c in "._-") for c in name):
        raise ReleaseLockError(f"invalid lock name: {name}")
    return name


def lock_files(lock_root: Path, name: str) -> tuple[Path, Path]:
    safe = sanitize_lock_name(name)
    lp, op = lock_root / f"{safe}.lock", lock_root / f"{safe}.owner.json"
    reject_symlinks([lock_root, lp, op])
    return lp, op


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
        if error.errno in _WOULDBLOCK:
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
            if error.errno in _WOULDBLOCK:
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


def _flock_ex_or_fail(fd: int, lock_path: Path, owner_path: Path, prefix: str) -> None:
    if not try_flock_ex(fd):
        raise ReleaseLockError(f"{prefix} ({format_owner_summary(read_owner_json(owner_path), str(lock_path))})")


def _write_owner(owner_path: Path, version: str, action: str, token: str, *, started_at: str | None = None) -> None:
    atomic_write_json(owner_path, {"version": version, "action": action, "pid": os.getpid(), "token": token, "started_at": started_at or now_iso8601()})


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


def verify_global_publish_held(
    lock_root: Path, version: str, expected_token: str | None = None, *, env_map: dict[str, str] | None = None
) -> None:
    src_env = os.environ if env_map is None else env_map
    token = expected_token if expected_token is not None else src_env.get(ENV_GLOBAL_TOKEN, "")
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
    lock_root: Path,
    version: str,
    action: str,
    stage_fd: int,
    version_fd: int | None,
    *,
    env_map: dict[str, str] | None = None,
) -> tuple[bool, str, str]:
    src_env = os.environ if env_map is None else env_map
    version_lock, version_owner = lock_files(lock_root, version)
    stage_lock, stage_owner = lock_files(lock_root, f"{version}.stage")
    if not fd_matches_path(stage_fd, stage_lock):
        raise ReleaseLockError(f"stage lock FD does not match {stage_lock}")
    env_token, env_version = src_env.get(ENV_TOKEN, ""), src_env.get(ENV_VERSION, "")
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
            raise ReleaseLockError(
                f"release {version} stage writer lock is busy ({format_owner_summary(read_owner_json(stage_owner), str(stage_lock))})"
            )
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


def verify_inherited_stage(
    lock_root: Path, version: str, stage_fd: int, expected_inode: str, *, env_map: dict[str, str] | None = None
) -> None:
    src_env = os.environ if env_map is None else env_map
    env_token, env_version = src_env.get(ENV_TOKEN, ""), src_env.get(ENV_VERSION, "")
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
def acquire_coordinator_locks(
    source_root: Path, version: str, action: str, *, global_publish: bool = False
) -> Iterator[dict[str, Any]]:
    lock_root = resolve_lock_root(source_root)
    version_lock, version_owner = lock_files(lock_root, version)
    stage_lock, stage_owner = lock_files(lock_root, f"{version}.stage")
    _ensure_not_locked_nonmutating(version_lock, version_owner, f"release {version}")
    version_fd = open_lock_file(version_lock)
    stage_fd = open_lock_file(stage_lock)
    global_fd = -1
    global_token = ""
    prev_env = {k: os.environ.get(k) for k in (ENV_TOKEN, ENV_VERSION, ENV_LOCK_ROOT, ENV_GLOBAL_TOKEN)}
    try:
        try:
            _flock_ex_or_fail(stage_fd, stage_lock, stage_owner, f"release {version} has an active or orphaned writer still running")
            _flock_ex_or_fail(version_fd, version_lock, version_owner, f"release {version} is already locked")
            if global_publish:
                global_fd, _, _, global_token = acquire_global_publish_lock(lock_root, version, action)
            token = secrets.token_hex(16)
            _write_owner(version_owner, version, action, token)
        finally:
            os.close(stage_fd)
        os.environ[ENV_TOKEN] = token
        os.environ[ENV_VERSION] = version
        os.environ[ENV_LOCK_ROOT] = str(lock_root)
        if global_token:
            os.environ[ENV_GLOBAL_TOKEN] = global_token
        yield {"lock_root": lock_root, "token": token, "global_token": global_token}
    finally:
        for k, old in prev_env.items():
            if old is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = old
        if global_fd >= 0:
            os.close(global_fd)
        os.close(version_fd)


@contextmanager
def acquire_python_version_writer(
    source_root: Path,
    version: str,
    action: str,
    *,
    global_publish: bool = False,
    env_map: dict[str, str] | None = None,
) -> Iterator[dict[str, Any]]:
    src_env = os.environ if env_map is None else env_map
    lock_root = resolve_lock_root(source_root, src_env)
    env_stage_fd = src_env.get(ENV_STAGE_FD, "").strip()
    env_stage_inode = src_env.get(ENV_STAGE_INODE, "").strip()
    global_fd = version_fd = stage_fd = -1
    global_token = src_env.get(ENV_GLOBAL_TOKEN, "").strip()
    owns_global_fd = owns_stage_fd = owns_version_fd = False
    try:
        if env_stage_fd:
            try:
                stage_fd = int(env_stage_fd)
            except ValueError as error:
                raise ReleaseLockError(f"invalid {ENV_STAGE_FD}: {env_stage_fd}") from error
            verify_inherited_stage(lock_root, version, stage_fd, env_stage_inode, env_map=src_env)
            token = src_env[ENV_TOKEN]
        else:
            stage_lock, _ = lock_files(lock_root, f"{version}.stage")
            stage_fd = open_lock_file(stage_lock)
            owns_stage_fd = True
            if not (src_env.get(ENV_TOKEN) or src_env.get(ENV_VERSION)):
                version_lock, _ = lock_files(lock_root, version)
                version_fd = open_lock_file(version_lock)
                owns_version_fd = True
            hold_ver, token, _ = acquire_stage_on_open_fds(
                lock_root, version, action, stage_fd, version_fd if owns_version_fd else None, env_map=src_env
            )
            if owns_version_fd and not hold_ver:
                os.close(version_fd)
                version_fd = -1
                owns_version_fd = False
        if global_publish:
            if global_token:
                verify_global_publish_held(lock_root, version, global_token, env_map=src_env)
            else:
                global_fd, _, _, global_token = acquire_global_publish_lock(lock_root, version, action)
                owns_global_fd = True
        stage_inode = env_stage_inode or inode_tag_for_fd(stage_fd)
        child_env = {
            ENV_TOKEN: token, ENV_VERSION: version, ENV_LOCK_ROOT: str(lock_root),
            ENV_STAGE_FD: str(stage_fd), ENV_STAGE_INODE: stage_inode,
        }
        if global_token:
            child_env[ENV_GLOBAL_TOKEN] = global_token
        pass_fds = (stage_fd, global_fd) if owns_global_fd and global_fd >= 0 else (stage_fd,)
        yield {
            "lock_root": lock_root, "stage_fd": stage_fd, "token": token,
            "global_token": global_token, "child_env": child_env, "pass_fds": pass_fds,
        }
    finally:
        for owns, fd in ((owns_global_fd, global_fd), (owns_stage_fd, stage_fd), (owns_version_fd, version_fd)):
            if owns and fd >= 0:
                os.close(fd)


@contextmanager
def acquire_build_cache_lock(
    source_root: Path, version: str, env_map: dict[str, str] | None = None, *, yield_fd: bool = False
) -> Iterator[Any]:
    lock_root = resolve_lock_root(source_root, env_map)
    legacy = source_root / ".tmp/release/cache/build.lock"
    if legacy.exists() or legacy.is_symlink():
        raise ReleaseLockError(f"legacy release build lock exists; inspect or remove {legacy}")
    lock_path, owner_path = lock_files(lock_root, "build-cache")
    fd = open_lock_file(lock_path)
    try:
        _flock_ex_or_fail(fd, lock_path, owner_path, "release build cache is locked")
        atomic_write_json(owner_path, {"version": version, "pid": os.getpid(), "started_at": now_iso8601()})
        yield (lock_path, fd) if yield_fd else lock_path
    finally:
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


def check_active_publication(
    source_root: Path, version: str, *, release_id: int | None = None, env_map: dict[str, str] | None = None
) -> None:
    lock_root = resolve_lock_root(source_root, env_map)
    record = read_active_publication(lock_root)
    if record and record.get("version") != version:
        raise ReleaseLockError(
            f"another release publication is unresolved: version={record.get('version')}, "
            f"status={record.get('status')}, release_id={record.get('release_id')}"
        )
    if record and record.get("version") == version and release_id is not None:
        prev_rid = record.get("release_id")
        if isinstance(prev_rid, int) and prev_rid > 0 and prev_rid != release_id:
            raise ReleaseLockError(
                f"active publication for {version} is already bound to Release ID {prev_rid} (observed {release_id})"
            )


def set_active_publication(
    source_root: Path,
    version: str,
    status: str,
    *,
    release_id: int | None = None,
    tag_name: str | None = None,
    env_map: dict[str, str] | None = None,
) -> None:
    lock_root = resolve_lock_root(source_root, env_map)
    verify_global_publish_held(lock_root, version, env_map=env_map)
    path = active_publication_path(lock_root)
    existing = read_active_publication(lock_root)
    if existing and existing.get("version") != version:
        raise ReleaseLockError(f"another release publication is unresolved: version={existing.get('version')}")
    payload: dict[str, Any] = {"version": version, "status": status, "tag_name": tag_name or version}
    if release_id is not None:
        if not isinstance(release_id, int) or isinstance(release_id, bool) or release_id <= 0:
            raise ReleaseLockError(f"active publication payload release_id must be a positive integer (got {release_id!r})")
        payload["release_id"] = release_id
    if existing and existing.get("version") == version:
        prev_rid = existing.get("release_id")
        if isinstance(prev_rid, int) and not isinstance(prev_rid, bool) and prev_rid > 0:
            if "release_id" not in payload:
                payload["release_id"] = prev_rid
            elif prev_rid != release_id:
                raise ReleaseLockError(
                    f"active publication for {version} is already bound to Release ID {prev_rid} (refusing {release_id})"
                )
    payload["updated_at"] = now_iso8601()
    atomic_write_json(path, payload)


def clear_active_publication(
    source_root: Path, version: str, *, env_map: dict[str, str] | None = None
) -> None:
    lock_root = resolve_lock_root(source_root, env_map)
    verify_global_publish_held(lock_root, version, env_map=env_map)
    path = active_publication_path(lock_root)
    existing = read_active_publication(lock_root)
    if existing and existing.get("version") != version:
        raise ReleaseLockError(f"cannot clear active publication owned by {existing.get('version')}")
    path.unlink(missing_ok=True)


def run_isolated(
    command: list[str],
    *,
    cwd: Path | None = None,
    launch_spec: Path | None = None,
    progress_file: Path | None = None,
    result_file: Path | None = None,
    stdout_handle: Any = None,
    stderr_handle: Any = None,
    live_log_path: Path | None = None,
    env: dict[str, str] | None = None,
) -> int:
    import threading
    from . import manifest as manifest_mod

    manifest_bound = False

    def try_bind() -> None:
        nonlocal manifest_bound
        if manifest_bound or launch_spec is None:
            return
        rid = manifest_mod.extract_run_id(result_file, progress_file)
        if rid:
            manifest_mod.bind_launch_run_id(launch_spec, rid)
            manifest_bound = True

    proc = subprocess.Popen(
        command,
        cwd=cwd,
        stdout=stdout_handle,
        stderr=(subprocess.PIPE if live_log_path is not None else stderr_handle),
        env=env,
        close_fds=True,
        start_new_session=True,
    )
    tee_thread: threading.Thread | None = None
    if live_log_path is not None and proc.stderr is not None:
        live_log_path.parent.mkdir(parents=True, exist_ok=True)
        err_stream = proc.stderr

        def _pump_stderr() -> None:
            try:
                with live_log_path.open("wb") as log_out:
                    while True:
                        chunk = err_stream.read(4096)
                        if not chunk:
                            break
                        log_out.write(chunk)
                        log_out.flush()
                        dest = stderr_handle if stderr_handle is not None else sys.stderr.buffer
                        dest.write(chunk)
                        dest.flush()
            finally:
                try:
                    err_stream.close()
                except OSError:
                    pass

        tee_thread = threading.Thread(target=_pump_stderr, daemon=True)
        tee_thread.start()

    def forward(signum: int, _frame: Any) -> None:
        try:
            os.killpg(proc.pid, signum)
        except ProcessLookupError:
            pass
        raise SystemExit(128 + signum)

    prev_term, prev_int = signal.signal(signal.SIGTERM, forward), signal.signal(signal.SIGINT, forward)
    try:
        while proc.poll() is None:
            try_bind()
            time.sleep(0.05)
        try_bind()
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
        if tee_thread is not None:
            tee_thread.join(timeout=5)
        try_bind()
