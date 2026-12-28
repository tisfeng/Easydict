"""Shared config, atomic I/O, re-entrant flock, state store, credential checks, Git/GitHub helpers."""
from __future__ import annotations
from contextlib import contextmanager
from dataclasses import dataclass, field
from datetime import datetime, timezone
import errno
import fcntl
import hashlib
import io
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import threading
import time
from typing import Any, Callable, Iterator
from urllib.parse import urlsplit
import xml.etree.ElementTree as ET
SCRIPT_DIR = Path(__file__).resolve().parent.parent
SKILL_ROOT = SCRIPT_DIR.parent
DEFAULT_REPOSITORY = "tisfeng/Easydict"
DEFAULT_TEAM_ID = "45Z6V4YD5U"
DEFAULT_SIGN_IDENTITY = "Developer ID Application: Canglong Dai (45Z6V4YD5U)"
SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
CHANGELOG_DIR = "docs/changelog"
VERSION_RE = re.compile(r"^[0-9]+\.[0-9]+\.[0-9]+$")
HEX40_RE = re.compile(r"^[0-9a-f]{40}$")
POS_INT_RE = re.compile(r"^[1-9][0-9]*$")
NONNEG_INT_RE = re.compile(r"^[0-9]+$")
GIT_OP_MARKERS = ("MERGE_HEAD", "REBASE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "BISECT_LOG", "rebase-merge", "rebase-apply")
_OPENSSL_RAWIN_CACHE: dict[str, bool] = {}
_SHA256_CACHE: dict[tuple[str, int, int], str] = {}
_CACHE_LOCK = threading.Lock()
_HELD_LOCKS: dict[Path, int] = {}
_ACTIVE_PUB_FILE = "active-publication.json"

class ReleaseError(RuntimeError):
    """Fail-closed release workflow error."""
CommandRunner = Callable[..., subprocess.CompletedProcess[str]]

# MARK: - Atomic I/O, Hashing & Serialization
def now_iso8601() -> str:
    return datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")

def log_timestamp() -> str:
    return datetime.now().strftime("%Y-%m-%d %H:%M:%S")

def sha256_text(value: str) -> str:
    return hashlib.sha256(value.encode("utf-8")).hexdigest()

def file_sha256(path: Path, chunk_size: int = 1048576) -> str:
    st = path.stat()
    key = (str(path.resolve()), st.st_size, st.st_mtime_ns)
    with _CACHE_LOCK:
        cached = _SHA256_CACHE.get(key)
    if cached is not None:
        return cached
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        while chunk := handle.read(chunk_size):
            digest.update(chunk)
    res = digest.hexdigest()
    with _CACHE_LOCK:
        _SHA256_CACHE[key] = res
    return res

def atomic_write_bytes(path: Path, data: bytes) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent, text=False)
    try:
        with os.fdopen(fd, "wb") as handle:
            handle.write(data)
        os.replace(tmp_name, path)
    except Exception:
        Path(tmp_name).unlink(missing_ok=True)
        raise

def atomic_write_text(path: Path, contents: str) -> None:
    atomic_write_bytes(path, contents.encode("utf-8"))

def atomic_write_json(path: Path, payload: dict[str, Any], *, sort_keys: bool = True) -> None:
    atomic_write_text(path, json.dumps(payload, ensure_ascii=False, indent=2, sort_keys=sort_keys) + "\n")

def read_json_object(path: Path, *, error_type: type[Exception] = ReleaseError) -> dict[str, Any]:
    try:
        payload = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        raise error_type(f"cannot read JSON file: {path}: {error}") from error
    if not isinstance(payload, dict):
        raise error_type(f"expected a JSON object: {path}")
    return payload

def optional_json_object(path: Path) -> dict[str, Any] | None:
    if not path.is_file():
        return None
    try:
        return read_json_object(path, error_type=ValueError)
    except ValueError:
        return None

def serialize_appcast(tree: ET.ElementTree) -> bytes:
    ET.indent(tree, space="    ")
    buf = io.BytesIO()
    tree.write(buf, encoding="UTF-8", xml_declaration=True, short_empty_elements=True)
    contents = buf.getvalue().decode("UTF-8")
    _, sep, body = contents.partition("\n")
    return ('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n' + (body if sep else contents)).encode("UTF-8")

# MARK: - Re-entrant Flock & Active Publication Guard
def resolve_lock_root(source_root: Path | None = None, env_map: dict[str, str] | None = None) -> Path:
    src_env = os.environ if env_map is None else env_map
    env_root = src_env.get("EASYDICT_LOCK_ROOT", "").strip()
    if env_root:
        cand = Path(env_root)
        if cand.is_symlink():
            raise ReleaseError(f"refusing symlinked lock root: {cand}")
        return cand
    base = (source_root or Path.cwd()).resolve()
    res = subprocess.run(["git", "-C", str(base), "rev-parse", "--git-common-dir"], capture_output=True, text=True, check=False)
    common_root = base
    if res.returncode == 0 and res.stdout.strip():
        cp = Path(res.stdout.strip())
        cp = (base / cp).resolve() if not cp.is_absolute() else cp.resolve()
        if cp.name == ".git":
            common_root = cp.parent
    locks_dir = common_root / ".tmp/release/locks"
    for p in (common_root, common_root / ".tmp", common_root / ".tmp/release", locks_dir):
        if p.is_symlink():
            raise ReleaseError(f"refusing symlink in release lock path: {p}")
    return locks_dir

@contextmanager

def file_lock(lock_root: Path, name: str, metadata: dict[str, Any] | None = None) -> Iterator[Path]:
    if not name or "/" in name or ".." in name or any(not (c.isalnum() or c in "._-") for c in name):
        raise ReleaseError(f"invalid lock name: {name}")
    lock_root.mkdir(parents=True, exist_ok=True)
    raw_lp = lock_root / f"{name}.lock"
    raw_owner = lock_root / f"{name}.owner.json"
    if raw_lp.is_symlink() or raw_owner.is_symlink():
        raise ReleaseError(f"refusing symlinked lock file: {raw_lp}")
    lp = raw_lp.resolve()
    if lp in _HELD_LOCKS:
        yield lp
        return
    fd = os.open(lp, os.O_CREAT | os.O_RDWR, 0o644)
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError as exc:
            if exc.errno in (errno.EAGAIN, errno.EACCES, errno.EWOULDBLOCK):
                owner = optional_json_object(raw_owner) or {}
                detail = ", ".join(f"{k}={owner[k]}" for k in ("version", "action", "pid", "started_at") if owner.get(k))
                raise ReleaseError(f"release lock '{name}' is busy" + (f" ({detail})" if detail else "")) from exc
            raise
        if metadata:
            atomic_write_json(raw_owner, {**metadata, "pid": os.getpid(), "started_at": now_iso8601()})
        _HELD_LOCKS[lp] = fd
        yield lp
    finally:
        if _HELD_LOCKS.get(lp) == fd:
            _HELD_LOCKS.pop(lp, None)
            os.close(fd)
        elif lp not in _HELD_LOCKS:
            try:
                os.close(fd)
            except OSError:
                pass

def is_lock_busy(lock_root: Path, name: str) -> bool:
    lp = lock_root / f"{name}.lock"
    if lp.is_symlink():
        raise ReleaseError(f"refusing symlinked lock file: {lp}")
    if not lp.exists():
        return False
    if lp.resolve() in _HELD_LOCKS:
        return True
    fd = os.open(lp, os.O_RDONLY)
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
            fcntl.flock(fd, fcntl.LOCK_UN)
            return False
        except OSError:
            return True
    finally:
        os.close(fd)

def require_idle_publication(lock_root: Path) -> None:
    if (lock_root / _ACTIVE_PUB_FILE).exists():
        raise ReleaseError("an unfinished publication must be resumed first")

def check_active_publication(source_root: Path, version: str, *, release_id: int | None = None, env_map: dict[str, str] | None = None) -> None:
    path = resolve_lock_root(source_root, env_map) / _ACTIVE_PUB_FILE
    if not path.exists():
        return
    rec = read_json_object(path)
    if rec.get("version") != version:
        raise ReleaseError(f"another release publication is unresolved: version={rec.get('version')}, status={rec.get('status')}")
    if release_id is not None and isinstance(rec.get("release_id"), int) and rec["release_id"] > 0 and rec["release_id"] != release_id:
        raise ReleaseError(f"active publication for {version} is bound to Release ID {rec['release_id']} (observed {release_id})")

def set_active_publication(source_root: Path, version: str, status: str, *, release_id: int | None = None, env_map: dict[str, str] | None = None) -> None:
    check_active_publication(source_root, version, release_id=release_id, env_map=env_map)
    path = resolve_lock_root(source_root, env_map) / _ACTIVE_PUB_FILE
    existing = optional_json_object(path) or {}
    payload: dict[str, Any] = {"version": version, "status": status, "updated_at": now_iso8601()}
    rid = release_id or existing.get("release_id")
    if isinstance(rid, int) and not isinstance(rid, bool) and rid > 0:
        payload["release_id"] = rid
    atomic_write_json(path, payload)

def clear_active_publication(source_root: Path, version: str, *, env_map: dict[str, str] | None = None) -> None:
    path = resolve_lock_root(source_root, env_map) / _ACTIVE_PUB_FILE
    existing = optional_json_object(path)
    if existing and existing.get("version") != version:
        raise ReleaseError(f"cannot clear active publication owned by {existing.get('version')}")
    path.unlink(missing_ok=True)

# MARK: - Credential Validation & OpenSSL
def _ensure_no_extended_acl(path: Path) -> None:
    if sys.platform != "darwin":
        return
    import ctypes
    libc = ctypes.CDLL("libc.dylib")
    libc.acl_get_file.argtypes = [ctypes.c_char_p, ctypes.c_int]
    libc.acl_get_file.restype = ctypes.c_void_p
    libc.acl_free.argtypes = [ctypes.c_void_p]
    libc.acl_free.restype = ctypes.c_int
    acl = libc.acl_get_file(os.fsencode(path), 0x00000100)
    if acl:
        libc.acl_free(acl)
        raise ReleaseError(f"credential path must not carry macOS ACL entries: {path}")

def validate_private_file(path: Path) -> None:
    if not path.is_absolute():
        raise ReleaseError("credential paths must be absolute regular files, not symlinks")
    try:
        info = os.lstat(path)
    except OSError as error:
        raise ReleaseError(f"cannot stat credential file {path}: {error}") from error
    if stat.S_ISLNK(info.st_mode) or not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
        raise ReleaseError("credential files must be regular files owned by the current user")
    if stat.S_IMODE(info.st_mode) != 0o600:
        raise ReleaseError("credential files must have mode 600")
    resolved = path.resolve()
    parent_dir = resolved.parent
    pinfo = os.stat(parent_dir)
    if not stat.S_ISDIR(pinfo.st_mode) or pinfo.st_uid != os.getuid() or stat.S_IMODE(pinfo.st_mode) != 0o700:
        raise ReleaseError("credential directories must be owned by the current user with mode 700")
    _ensure_no_extended_acl(resolved)
    _ensure_no_extended_acl(parent_dir)
    for anc in (parent_dir, *parent_dir.parents):
        if (anc / ".git").exists():
            raise ReleaseError("credentials must be stored outside Git worktrees")

def validate_release_credential(path: Path, profile_name: str | None = None) -> None:
    validate_private_file(path)
    if profile_name is not None:
        data = read_json_object(path)
        profiles = [k for k in data.get("keys", []) if isinstance(k, dict) and k.get("name") == profile_name]
        if len(profiles) != 1:
            raise ReleaseError("release config must contain exactly one matching profile")
        prof = profiles[0]
        if not prof.get("key_id") or not prof.get("issuer_id") or not prof.get("private_key_path"):
            raise ReleaseError("release profile requires key_id, issuer_id, and private_key_path")
        validate_private_file(Path(str(prof["private_key_path"])))

def configure_release_auth_env(env: dict[str, str] | None = None) -> dict[str, str]:
    target = env if env is not None else os.environ
    cfg = Path(target.get("EASYDICT_RELEASE_ASC_CONFIG") or (Path.home() / ".config/easydict/release/asc-config.json"))
    profile = "Easydict Release"
    validate_release_credential(cfg, profile)
    for k in ("ASC_KEY_ID", "ASC_ISSUER_ID", "ASC_PRIVATE_KEY_PATH", "ASC_PRIVATE_KEY", "ASC_PRIVATE_KEY_B64", "ASC_KEY_TYPE"):
        target.pop(k, None)
    target.update({"ASC_CONFIG_PATH": str(cfg), "ASC_PROFILE": profile, "ASC_BYPASS_KEYCHAIN": "1", "ASC_STRICT_AUTH": "1"})
    return target

def configure_sparkle_signing_env(env: dict[str, str] | None = None) -> Path:
    target = env if env is not None else os.environ
    key_path = Path(target.get("SPARKLE_PRIVATE_KEY_FILE") or (Path.home() / ".config/easydict/release/sparkle-ed25519.key"))
    validate_release_credential(key_path)
    if key_path.stat().st_size <= 0:
        raise ReleaseError("Sparkle Ed25519 private key file is empty")
    resolved = key_path.resolve()
    target["SPARKLE_PRIVATE_KEY_FILE"] = str(resolved)
    return resolved

def resolve_openssl_bin(env: dict[str, str] | None = None) -> str:
    env_map = env if env is not None else os.environ
    override = env_map.get("OPENSSL_BIN", "").strip()
    candidates = [override] if override else ["/opt/homebrew/bin/openssl", "/opt/homebrew/opt/openssl@3/bin/openssl", "openssl"]
    for cand in candidates:
        resolved = cand if Path(cand).is_file() else (shutil.which(cand) or "")
        if not resolved:
            continue
        with _CACHE_LOCK:
            supported = _OPENSSL_RAWIN_CACHE.get(resolved)
        if supported is None:
            probe = subprocess.run([resolved, "pkeyutl", "-help"], capture_output=True, text=True, check=False)
            supported = "-rawin" in (probe.stdout + probe.stderr)
            with _CACHE_LOCK:
                _OPENSSL_RAWIN_CACHE[resolved] = supported
        if supported:
            return resolved
        if override:
            raise ReleaseError(f"OPENSSL_BIN does not support Ed25519 pkeyutl -rawin: {override}")
    raise ReleaseError("OpenSSL with Ed25519 pkeyutl -rawin support is required (install Homebrew openssl@3 or set OPENSSL_BIN)")

def validate_remote_url_matches_repository(remote_url: str, repo: str, label: str) -> None:
    if "://" not in remote_url and remote_url.startswith("git@"):
        authority, sep, remote_path = remote_url.partition(":")
        remote_host = authority.rsplit("@", 1)[-1]
        remote_path = remote_path if sep else ""
    else:
        parsed = urlsplit(remote_url)
        scheme = parsed.scheme.lower()
        if scheme not in ("https", "ssh") or (scheme == "ssh" and parsed.username and parsed.username != "git"):
            raise ReleaseError(f"{label} ({remote_url}) must use GitHub HTTPS or git@ SSH transport")
        remote_host, remote_path = parsed.hostname or "", parsed.path
    if remote_host.lower() != "github.com":
        raise ReleaseError(f"{label} ({remote_url}) is not a GitHub repository")
    remote_repo = remote_path.strip("/").removesuffix(".git")
    if remote_repo.lower() != repo.lower():
        raise ReleaseError(f"{label} {remote_repo} does not match RELEASE_REPOSITORY {repo}")

def version_is_greater(candidate: str, current: str) -> bool:
    return tuple(int(p) for p in candidate.split(".")) > tuple(int(p) for p in current.split("."))

# MARK: - Unified Release State & Context
class StateStore:
    """Single-file atomic JSON state at .tmp/release/<version>/state.json."""
    def __init__(self, path: Path) -> None:
        self.path = path
        self._lock = threading.Lock()
        self.data: dict[str, Any] = optional_json_object(path) or {"schema_version": 2, "completed_steps": []}
    def save(self) -> None:
        with self._lock:
            self.data["updated_at"] = now_iso8601()
            atomic_write_json(self.path, self.data)
    def section(self, name: str) -> dict[str, Any]:
        with self._lock:
            val = self.data.get(name)
            if not isinstance(val, dict):
                val = {}
                self.data[name] = val
            return val

@dataclass

class ReleaseContext:
    source_root: Path
    version: str = ""
    channel: str = "beta"
    build_override: str = ""
    draft_mode: str = "normal"
    force_clean: str = "0"
    enable_cas: str = "1"
    derived_data_keep_count: str = "3"
    remote: str = "origin"
    repository: str = DEFAULT_REPOSITORY
    dev_branch: str = "dev"
    main_branch: str = "main"
    team_id: str = DEFAULT_TEAM_ID
    sign_identity: str = DEFAULT_SIGN_IDENTITY
    run_mode: str = "new"
    step: str = "release"
    public_verify_attempts: int = 6
    public_verify_interval: int = 5
    public_verify_timeout: int = 30
    sparkle_public_key_override: str = ""
    skill_root: Path = SKILL_ROOT
    script_dir: Path = SCRIPT_DIR
    runner: CommandRunner = field(default=subprocess.run, repr=False)
    env: dict[str, str] = field(default_factory=lambda: dict(os.environ), repr=False)
    _state: StateStore | None = field(default=None, init=False, repr=False)
    _cached_pub_key: str = field(default="", init=False, repr=False)
    @classmethod
    def from_env(cls, env: dict[str, str] | None = None, runner: CommandRunner = subprocess.run) -> "ReleaseContext":
        e = dict(os.environ if env is None else env)
        src = Path(e.get("RELEASE_SOURCE_ROOT") or SKILL_ROOT.parents[2]).resolve()
        attempts, interval, timeout = e.get("PUBLIC_VERIFY_ATTEMPTS", "6"), e.get("PUBLIC_VERIFY_INTERVAL", "5"), e.get("PUBLIC_VERIFY_TIMEOUT", "30")
        if not POS_INT_RE.fullmatch(attempts) or not NONNEG_INT_RE.fullmatch(interval) or not POS_INT_RE.fullmatch(timeout):
            raise ReleaseError("invalid PUBLIC_VERIFY_{ATTEMPTS,INTERVAL,TIMEOUT}")
        return cls(
            source_root=src, version=e.get("VERSION") or e.get("RELEASE_VERSION") or "", channel=e.get("CHANNEL", "beta"),
            build_override=e.get("BUILD_NUMBER", ""), draft_mode=e.get("DRAFT_MODE", "normal"), force_clean=e.get("FORCE_CLEAN", "0"),
            enable_cas=e.get("EASYDICT_RELEASE_ENABLE_CAS", "1"), derived_data_keep_count=e.get("EASYDICT_RELEASE_DERIVED_DATA_KEEP_COUNT", "3"),
            remote=e.get("RELEASE_REMOTE", "origin"), repository=e.get("RELEASE_REPOSITORY", DEFAULT_REPOSITORY),
            dev_branch=e.get("RELEASE_DEV_BRANCH", "dev"), main_branch=e.get("RELEASE_MAIN_BRANCH", "main"),
            team_id=e.get("RELEASE_TEAM_ID", DEFAULT_TEAM_ID), sign_identity=e.get("RELEASE_SIGN_IDENTITY", DEFAULT_SIGN_IDENTITY),
            run_mode=e.get("RELEASE_RUN_MODE", "new"), step=e.get("RELEASE_STEP", "release"),
            public_verify_attempts=int(attempts), public_verify_interval=int(interval), public_verify_timeout=int(timeout),
            sparkle_public_key_override=e.get("RELEASE_SPARKLE_PUBLIC_KEY", ""), runner=runner, env=e,
        )
    @contextmanager
    def timed(self, phase: str) -> Iterator[None]:
        """Keep elapsed times outside the disposable version directory, including retries."""
        run_id = self.state.data.get("run", {}).get("run_id")
        if not run_id:
            yield
            return
        if not re.fullmatch(r"[A-Za-z0-9_.-]+", run_id):
            raise ReleaseError("invalid timing run ID")
        folder = self.release_root / "completion" / "timings"
        start, stamp, ok = time.monotonic(), now_iso8601(), False
        try:
            yield
            ok = True
        finally:
            seconds = round(time.monotonic() - start, 3)
            row = {"version": self.version, "phase": phase, "started_at": stamp, "seconds": seconds, "ok": ok}
            try:
                folder.mkdir(parents=True, exist_ok=True)
                with (folder / f"{run_id}.jsonl").open("a", encoding="utf-8") as out:
                    out.write(json.dumps(row) + "\n")
            except OSError as exc:
                self.log(f"warning: unable to record {phase} duration: {exc}")
            self.log(f"{phase}: {seconds:.2f}s ({'ok' if ok else 'failed'})")

    def require_version(self) -> None:
        if not VERSION_RE.fullmatch(self.version):
            raise ReleaseError("VERSION must use x.y.z format")
        if self.channel not in ("beta", "stable"):
            raise ReleaseError("CHANNEL must be beta or stable")
        if self.draft_mode not in ("normal", "replace"):
            raise ReleaseError("DRAFT_MODE must be normal or replace")
        if self.force_clean not in ("0", "1"):
            raise ReleaseError("FORCE_CLEAN must be 0 or 1")
        if self.build_override and (not POS_INT_RE.fullmatch(self.build_override)):
            raise ReleaseError("BUILD_NUMBER must be a positive integer")
    @property
    def is_replacement(self) -> bool: return self.draft_mode == "replace"
    @property
    def release_branch(self) -> str: return f"release/sync-{self.version}"
    @property
    def release_root(self) -> Path: return self.source_root / ".tmp/release"
    @property
    def release_dir(self) -> Path: return self.release_root / self.version
    @property
    def worktree(self) -> Path: return self.release_dir / "worktree"
    @property
    def dev_sync_worktree(self) -> Path: return self.release_dir / "dev-sync"
    @property
    def build_cache_dir(self) -> Path: return self.release_root / "cache"
    @property
    def build_worktree(self) -> Path: return self.build_cache_dir / "worktree"
    @property
    def state_dir(self) -> Path: return self.release_dir / "state"
    @property
    def state_path(self) -> Path: return self.release_dir / "state.json"
    @property
    def log_dir(self) -> Path: return (self.release_dir / "logs") if self.version else (self.release_root / "logs")
    @property
    def notes_file(self) -> Path: return self.worktree / f"{CHANGELOG_DIR}/{self.version}.md"
    @property
    def publish_integration_worktree(self) -> Path: return self.release_dir / "publish-integration"
    @property
    def publish_main_integration_worktree(self) -> Path: return self.release_dir / "publish-main-integration"
    @property
    def archive_path(self) -> Path: return self.release_dir / "Easydict.xcarchive"
    @property
    def export_dir(self) -> Path: return self.release_dir / "export"
    @property
    def app_path(self) -> Path: return self.export_dir / "Easydict.app"
    @property
    def artifact_dir(self) -> Path: return self.release_dir / "artifacts"
    @property
    def zip_path(self) -> Path: return self.artifact_dir / "Easydict.zip"
    @property
    def dmg_path(self) -> Path: return self.artifact_dir / "Easydict.dmg"
    @property
    def checksum_path(self) -> Path: return self.artifact_dir / "SHA256SUMS.txt"
    @property
    def notary_dir(self) -> Path: return self.release_dir / "notary"
    @property
    def appcast_dir(self) -> Path: return self.release_dir / "appcast"
    @property
    def appcast_path(self) -> Path: return self.appcast_dir / "appcast.xml"
    @property
    def verify_dir(self) -> Path: return self.release_dir / "verify"
    @property
    def published_appcast_path(self) -> Path: return self.state_dir / "published-appcast.xml"
    @property
    def export_options_path(self) -> Path: return self.skill_root / "assets/export-options.plist"
    @property
    def download_prefix(self) -> str: return f"https://github.com/{self.repository}/releases/download/{self.version}/"
    @property
    def notes_url(self) -> str: return f"https://github.com/{self.repository}/releases/tag/{self.version}"
    @property
    def appcast_url(self) -> str: return f"https://raw.githubusercontent.com/{self.repository}/{self.main_branch}/appcast.xml"
    @property
    def state(self) -> StateStore:
        if self._state is None:
            self._state = StateStore(self.state_path)
        return self._state
    def log(self, message: str) -> None:
        print(f"[{log_timestamp()}] [INFO] [{self.step}] {message}", file=sys.stderr)
    def error(self, message: str) -> None:
        print(f"[{log_timestamp()}] [ERROR] [{self.step}] {message}", file=sys.stderr)
    def ensure_layout(self) -> None:
        self.require_version()
        for d in (self.release_dir, self.state_dir, self.artifact_dir, self.log_dir):
            d.mkdir(parents=True, exist_ok=True)
    def safe_reset_dir(self, path: Path) -> None:
        try:
            path.resolve().relative_to(self.release_dir.resolve())
        except ValueError as error:
            raise ReleaseError(f"refusing to reset path outside release directory: {path}") from error
        if path.exists():
            shutil.rmtree(path)
        path.mkdir(parents=True, exist_ok=True)
    def run(
        self, command: list[str], *, cwd: Path | None = None, env: dict[str, str] | None = None,
        check: bool = True, input_text: str | None = None, timeout: float | None = None,
    ) -> subprocess.CompletedProcess[str]:
        kwargs: dict[str, Any] = {"cwd": cwd, "env": self.env if env is None else env, "input": input_text, "capture_output": True, "text": True, "check": False}
        if timeout is None and command[0] in ("git", "gh", "curl"):
            timeout = 600 if "upload" in command or "download" in command else 180
        if timeout is not None:
            kwargs["timeout"] = timeout
        try:
            res = self.runner(command, **kwargs)
        except subprocess.TimeoutExpired as exc:
            out = exc.stdout.decode("utf-8", errors="replace") if isinstance(exc.stdout, bytes) else (exc.stdout or "")
            err = exc.stderr.decode("utf-8", errors="replace") if isinstance(exc.stderr, bytes) else (exc.stderr or "")
            res = subprocess.CompletedProcess(command, 124, out, f"{err}\ncommand timed out after {timeout}s".strip())
        if check and res.returncode != 0:
            detail = (res.stderr or "").strip() or (res.stdout or "").strip()
            raise ReleaseError(f"command failed ({res.returncode}): {' '.join(command)}\n{detail}")
        return res
    def capture(self, label: str, command: list[str], *, cwd: Path | None = None, env: dict[str, str] | None = None) -> Path:
        self.log_dir.mkdir(parents=True, exist_ok=True)
        log_path = self.log_dir / f"{self.step}.{re.sub(r'[^A-Za-z0-9_.-]', '-', label)}.log"
        res = self.runner(command, cwd=cwd, env=self.env if env is None else env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, check=False)
        log_path.write_text(res.stdout or "", encoding="utf-8")
        if res.returncode == 0:
            self.log(f"{label} completed (details: {log_path})")
            return log_path
        self.error(f"{label} failed with exit status {res.returncode} (details: {log_path})")
        tail = (res.stdout or "").splitlines()[-40:]
        if tail:
            print("\n".join(tail), file=sys.stderr)
        raise ReleaseError(f"{label} failed with exit status {res.returncode} (details: {log_path})")
    def git(self, *args: str, repo: Path | None = None, check: bool = True) -> subprocess.CompletedProcess[str]:
        return self.run(["git", "-C", str(repo or self.source_root), *args], check=check)
    def git_clean(self, repo: Path) -> bool:
        res = self.git("status", "--porcelain", "--untracked-files=all", repo=repo, check=False)
        return res.returncode == 0 and res.stdout == ""
    def git_no_in_progress_ops(self, repo: Path) -> bool:
        res = self.git("rev-parse", "--git-dir", repo=repo, check=False)
        if res.returncode != 0:
            return False
        gd = Path(res.stdout.strip())
        if not gd.is_absolute():
            gd = repo / gd
        return not any((gd / m).exists() for m in GIT_OP_MARKERS)
    def resolve_local_ref(self, ref: str, repo: Path | None = None) -> str | None:
        res = self.git("rev-parse", "--verify", "--quiet", ref, repo=repo, check=False)
        oid = res.stdout.strip()
        return oid if res.returncode == 0 and HEX40_RE.fullmatch(oid) else None
    def resolve_local_ref_or_raise(self, ref: str, repo: Path | None = None) -> str:
        oid = self.resolve_local_ref(ref, repo=repo)
        if oid is None:
            raise ReleaseError(f"git reference not found: {ref}")
        return oid
    def worktree_is_registered(self, worktree_path: Path) -> bool:
        expected = str(worktree_path.resolve() if worktree_path.exists() else worktree_path)
        res = self.git("worktree", "list", "--porcelain", check=False)
        return res.returncode == 0 and any(ln.startswith("worktree ") and ln[9:] == expected for ln in res.stdout.splitlines())
    def remote_refs(self, *patterns: str) -> dict[str, str]:
        res = self.git("ls-remote", self.remote, *patterns)
        refs: dict[str, str] = {}
        for line in res.stdout.splitlines():
            parts = line.split()
            if len(parts) >= 2:
                refs.setdefault(parts[1], parts[0])
        return refs
    def is_ancestor(self, ancestor: str, descendant: str, *, repo: Path | None = None) -> bool:
        return ancestor == descendant or self.git("merge-base", "--is-ancestor", ancestor, descendant, repo=repo, check=False).returncode == 0
    def remote_tag_oids(self, tag_name: str | None = None) -> tuple[str, str]:
        tag = tag_name or self.version
        refs = self.remote_refs(f"refs/tags/{tag}", f"refs/tags/{tag}^{{}}")
        return refs.get(f"refs/tags/{tag}", ""), refs.get(f"refs/tags/{tag}^{{}}", "")
    def validate_remote_urls(self, repo: Path | None = None) -> None:
        target = repo or self.source_root
        for label, extra in ((f"{self.remote} fetch URL", []), (f"{self.remote} push URL", ["--push"])):
            urls = [u for u in self.git("remote", "get-url", "--all", *extra, self.remote, repo=target).stdout.splitlines() if u.strip()]
            if not urls:
                raise ReleaseError(f"{self.remote} has no {label}s configured")
            for url in urls:
                validate_remote_url_matches_repository(url, self.repository, label)
    def expected_sparkle_public_key(self) -> str:
        if self.sparkle_public_key_override:
            return self.sparkle_public_key_override
        if self._cached_pub_key:
            return self._cached_pub_key
        spec = f"refs/remotes/{self.remote}/{self.main_branch}:Easydict/App/Info.plist"
        raw = self.run(["git", "-C", str(self.source_root), "cat-file", "-p", spec], check=False)
        if raw.returncode != 0:
            raise ReleaseError(f"trusted remote main Info.plist is unavailable ({spec})")
        val = plistlib.loads(raw.stdout.encode("utf-8")).get("SUPublicEDKey", "")
        if not isinstance(val, str) or not val.strip():
            raise ReleaseError(f"failed to read SUPublicEDKey from {spec}")
        self._cached_pub_key = val.strip()
        return self._cached_pub_key
    def verify_appcast_file_mode(self, commit: str, label: str = "target") -> None:
        res = self.run(["git", "-C", str(self.source_root), "ls-tree", "-z", commit, "--", "appcast.xml"], check=False)
        rec = res.stdout.split("\x00")[0] if res.returncode == 0 and res.stdout else ""
        if "\t" not in rec or rec.split("\t", 1)[1] != "appcast.xml" or rec.split("\t", 1)[0].split()[0] != "100644":
            raise ReleaseError(f"{label} has invalid file mode for appcast.xml")
    def require_file(self, path: Path) -> Path:
        if not path.is_file():
            raise ReleaseError(f"required file not found: {path}")
        return path
    def require_dir(self, path: Path) -> Path:
        if not path.is_dir():
            raise ReleaseError(f"required directory not found: {path}")
        return path
    def require_worktree(self) -> Path:
        self.require_dir(self.worktree)
        if self.git("rev-parse", "--is-inside-work-tree", repo=self.worktree, check=False).returncode != 0:
            raise ReleaseError(f"invalid release worktree: {self.worktree}")
        return self.worktree
    def verify_notes_snapshot(self) -> dict[str, Any]:
        from . import notes
        rel = f"{CHANGELOG_DIR}/{self.version}.md"
        self.require_worktree()
        if not self.notes_file.is_file():
            raise ReleaseError(f"release notes are not tracked: {rel}")
        st = self.git("status", "--porcelain", "-z", "--ignored", "--untracked-files=all", "--", rel, repo=self.worktree, check=False)
        if st.returncode != 0 or st.stdout:
            raise ReleaseError(f"release notes are untracked or modified in release worktree: {rel}")
        saved = self.state.data.get("notes")
        current = notes.notes_metadata(self.notes_file, self.version, repo=self.repository, require_bilingual=True)
        if isinstance(saved, dict) and saved:
            for k, v in current.items():
                if saved.get(k) != v:
                    raise ReleaseError(f"release notes changed after snapshot: {k} differs")
        return current
