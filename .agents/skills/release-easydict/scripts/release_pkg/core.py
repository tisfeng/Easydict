"""Shared paths, config, atomic I/O, hashing, auth, git helpers, and timings."""

from __future__ import annotations

from contextlib import contextmanager
import ctypes
from dataclasses import dataclass, field
from datetime import datetime, timezone
import errno
import hashlib
import io
import json
import os
from pathlib import Path
import plistlib
import re
import shlex
import shutil
import stat
import subprocess
import sys
import tempfile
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
VERSION_RE = re.compile(r"^[0-9]+\.[0-9]+\.[0-9]+$")
HEX40_RE = re.compile(r"^[0-9a-f]{40}$")
HEX64_RE = re.compile(r"^[0-9a-f]{64}$")
POS_INT_RE = re.compile(r"^[1-9][0-9]*$")
NONNEG_INT_RE = re.compile(r"^[0-9]+$")
GIT_OP_MARKERS = ("MERGE_HEAD", "REBASE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "BISECT_LOG", "rebase-merge", "rebase-apply")


class ReleaseError(RuntimeError):
    """Fail-closed release workflow error."""


CommandRunner = Callable[..., subprocess.CompletedProcess[str]]


# MARK: - Atomic I/O, Hashing, and Formatting


def now_iso8601(*, drop_microseconds: bool = False, z_suffix: bool = True) -> str:
    current = datetime.now(timezone.utc)
    if drop_microseconds:
        current = current.replace(microsecond=0)
    rendered = current.isoformat()
    return rendered.replace("+00:00", "Z") if z_suffix else rendered


def log_timestamp() -> str:
    return datetime.now().strftime("%Y-%m-%d %H:%M:%S")


def sha256_text(value: str) -> str:
    return hashlib.sha256(value.encode("utf-8")).hexdigest()


def file_sha256(path: Path, chunk_size: int = 65536) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        while chunk := handle.read(chunk_size):
            digest.update(chunk)
    return digest.hexdigest()


def atomic_write_bytes(path: Path, data: bytes, *, fsync: bool = False) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent, text=False)
    try:
        with os.fdopen(fd, "wb") as handle:
            handle.write(data)
            if fsync:
                handle.flush()
                os.fsync(handle.fileno())
        os.replace(tmp_name, path)
    except Exception:
        try:
            os.unlink(tmp_name)
        except FileNotFoundError:
            pass
        raise


def atomic_write_text(
    path: Path, contents: str, *, encoding: str = "utf-8", fsync: bool = False
) -> None:
    atomic_write_bytes(path, contents.encode(encoding), fsync=fsync)


def atomic_write_json(
    path: Path, payload: dict[str, Any], *, sort_keys: bool = True, fsync: bool = False
) -> None:
    rendered = json.dumps(payload, ensure_ascii=False, indent=2, sort_keys=sort_keys) + "\n"
    atomic_write_text(path, rendered, fsync=fsync)


def atomic_write_env(path: Path, pairs: dict[str, str]) -> None:
    atomic_write_text(path, "".join(f"{k}={shlex.quote(v)}\n" for k, v in pairs.items()))


def read_json_object(
    path: Path,
    *,
    error_type: type[Exception] = ReleaseError,
    catch_value_error: bool = False,
) -> dict[str, Any]:
    caught: tuple[type[BaseException], ...] = (
        (OSError, ValueError) if catch_value_error else (OSError, json.JSONDecodeError)
    )
    try:
        payload = json.loads(path.read_text(encoding="utf-8"))
    except caught as error:
        raise error_type(f"cannot read JSON file: {path}: {error}") from error
    if not isinstance(payload, dict):
        raise error_type(f"expected a JSON object: {path}")
    return payload


def optional_json_object(path: Path) -> dict[str, Any] | None:
    if not path.is_file():
        return None
    try:
        return read_json_object(path, error_type=ValueError, catch_value_error=True)
    except ValueError:
        return None


def read_env_file(
    path: Path,
    *,
    ignore_invalid_lines: bool = False,
    error_type: type[Exception] | None = None,
) -> dict[str, str]:
    values: dict[str, str] = {}
    if not path.is_file():
        return values
    try:
        lines = path.read_text(encoding="utf-8").splitlines()
    except OSError as error:
        if error_type is not None:
            raise error_type(f"cannot read {path}: {error}") from error
        raise
    for line in lines:
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, raw = line.split("=", 1)
        try:
            parsed = shlex.split(raw)
        except ValueError as error:
            if ignore_invalid_lines:
                continue
            if error_type is not None:
                raise error_type(f"invalid env entry in {path}: {error}") from error
            raise
        values[key] = parsed[0] if parsed else ""
    return values


def serialize_appcast(tree: ET.ElementTree) -> bytes:
    ET.indent(tree, space="    ")
    buf = io.BytesIO()
    tree.write(buf, encoding="UTF-8", xml_declaration=True, short_empty_elements=True)
    contents = buf.getvalue().decode("UTF-8")
    _, sep, body = contents.partition("\n")
    return ('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n' + (body if sep else contents)).encode("UTF-8")


# MARK: - Branch Naming Integration


_BRANCH_VER_RE = re.compile(r"^v?[0-9]+(?:\.[0-9]+)+(?:-[a-z0-9]+(?:[.-][a-z0-9]+)*)?$")
_OPENSSL_RAWIN_CACHE: dict[str, bool] = {}


def _is_valid_git_branch_name(name: str) -> bool:
    if not name or name in ("@", "HEAD") or name.startswith(("-", "/")) or name.endswith(("/", ".")):
        return False
    if "//" in name or ".." in name or "@{" in name or "\\" in name:
        return False
    if any(ord(ch) < 0x20 or ord(ch) == 0x7F or ch in " ~^:?*[" for ch in name):
        return False
    return all(
        seg and not seg.startswith(".") and not seg.endswith((".", ".lock"))
        for seg in name.split("/")
    )


def release_branch_name(version: str, skill_root: Path = SKILL_ROOT) -> str:
    del skill_root
    if not _BRANCH_VER_RE.fullmatch(version):
        raise ReleaseError(
            "Branch naming failed: Release naming requires a numeric dotted version with an optional lowercase prerelease"
        )
    branch = f"release/sync-{version}"
    if not _is_valid_git_branch_name(branch):
        raise ReleaseError(f"Branch naming failed: Invalid literal branch name: {branch!r}")
    return branch


# MARK: - Version & Remote URL Helpers


def version_is_greater(candidate: str, current: str) -> bool:
    return tuple(int(p) for p in candidate.split(".")) > tuple(int(p) for p in current.split("."))


def integer_is_greater(candidate: str, current: str) -> bool:
    if not NONNEG_INT_RE.fullmatch(candidate) or not NONNEG_INT_RE.fullmatch(current):
        return False
    return int(candidate) > int(current)


def validate_remote_url_matches_repository(remote_url: str, repo: str, label: str) -> None:
    if "://" not in remote_url and remote_url.startswith("git@"):
        authority, sep, remote_path = remote_url.partition(":")
        remote_host = authority.rsplit("@", 1)[-1]
        if not sep:
            remote_path = ""
    else:
        parsed = urlsplit(remote_url)
        scheme = parsed.scheme.lower()
        if scheme not in ("https", "ssh"):
            raise ReleaseError(f"{label} ({remote_url}) must use GitHub HTTPS or SSH transport")
        if scheme == "ssh" and parsed.username and parsed.username != "git":
            raise ReleaseError(f"{label} ({remote_url}) uses unsupported SSH user")
        remote_host = parsed.hostname or ""
        remote_path = parsed.path
    if remote_host.lower() != "github.com":
        raise ReleaseError(f"{label} ({remote_url}) is not a GitHub repository")
    remote_repo = remote_path.strip("/").removesuffix(".git")
    if remote_repo.lower() != repo.lower():
        raise ReleaseError(f"{label} {remote_repo} does not match RELEASE_REPOSITORY {repo}")


# MARK: - macOS Credential & ACL Validation


_LIBC: Any = None


def _ensure_no_extended_acl(target: Path) -> None:
    global _LIBC
    if _LIBC is None:
        libc = ctypes.CDLL(None, use_errno=True)
        libc.acl_get_file.argtypes = [ctypes.c_char_p, ctypes.c_int]
        libc.acl_get_file.restype = ctypes.c_void_p
        libc.acl_get_entry.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.POINTER(ctypes.c_void_p)]
        libc.acl_get_entry.restype = ctypes.c_int
        libc.acl_free.argtypes = [ctypes.c_void_p]
        libc.acl_free.restype = ctypes.c_int
        _LIBC = libc
    ctypes.set_errno(0)
    acl = _LIBC.acl_get_file(os.fsencode(target), 0x00000100)
    if not acl:
        err = ctypes.get_errno()
        if err in (0, errno.ENOENT):
            return
        raise ReleaseError(f"cannot inspect ACL for {target}: errno {err}")
    try:
        entry = ctypes.c_void_p()
        if _LIBC.acl_get_entry(acl, 0, ctypes.byref(entry)) == 0:
            raise ReleaseError("credential files and directories must not have ACL entries")
    finally:
        _LIBC.acl_free(acl)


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
    resolved_file = path.resolve()
    resolved_parent = resolved_file.parent
    parent = os.stat(resolved_parent)
    if not stat.S_ISDIR(parent.st_mode) or parent.st_uid != os.getuid() or stat.S_IMODE(parent.st_mode) != 0o700:
        raise ReleaseError("credential directories must be owned by the current user with mode 700")
    _ensure_no_extended_acl(resolved_file)
    _ensure_no_extended_acl(resolved_parent)
    probe = subprocess.run(
        ["git", "-C", str(resolved_parent), "rev-parse", "--is-inside-work-tree"],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False,
    )
    if probe.returncode == 0:
        raise ReleaseError("credentials must be stored outside Git worktrees")


def validate_release_credential(path: Path, profile_name: str | None = None) -> None:
    validate_private_file(path)
    if profile_name is not None:
        data = read_json_object(path, error_type=ReleaseError)
        profiles = [k for k in data.get("keys", []) if isinstance(k, dict) and k.get("name") == profile_name]
        if len(profiles) != 1:
            raise ReleaseError("release config must contain exactly one matching profile")
        profile = profiles[0]
        if not profile.get("key_id") or not profile.get("issuer_id") or not profile.get("private_key_path"):
            raise ReleaseError("release profile requires key_id, issuer_id, and private_key_path")
        validate_private_file(Path(str(profile["private_key_path"])))


def configure_release_auth_env(env: dict[str, str] | None = None) -> dict[str, str]:
    target = env if env is not None else os.environ
    config_path = Path(target.get("EASYDICT_RELEASE_ASC_CONFIG") or (Path.home() / ".config/easydict/release/asc-config.json"))
    profile = "Easydict Release"
    try:
        validate_release_credential(config_path, profile)
    except ReleaseError as error:
        raise ReleaseError(
            "release ASC file authentication is missing or invalid; use an external config and key with file mode 600 and directory mode 700"
        ) from error
    for key in ("ASC_KEY_ID", "ASC_ISSUER_ID", "ASC_PRIVATE_KEY_PATH", "ASC_PRIVATE_KEY", "ASC_PRIVATE_KEY_B64", "ASC_KEY_TYPE"):
        target.pop(key, None)
    target["ASC_CONFIG_PATH"] = str(config_path)
    target["ASC_PROFILE"] = profile
    target["ASC_BYPASS_KEYCHAIN"] = "1"
    target["ASC_STRICT_AUTH"] = "1"
    return target


def configure_sparkle_signing_env(env: dict[str, str] | None = None) -> Path:
    target = env if env is not None else os.environ
    key_path = Path(target.get("SPARKLE_PRIVATE_KEY_FILE") or (Path.home() / ".config/easydict/release/sparkle-ed25519.key"))
    try:
        validate_release_credential(key_path)
    except ReleaseError as error:
        raise ReleaseError(
            "Sparkle Ed25519 private key file is missing or invalid; use an external file with mode 600 in a mode 700 directory"
        ) from error
    if not key_path.is_file() or key_path.stat().st_size <= 0:
        raise ReleaseError(
            "Sparkle Ed25519 private key file is missing or invalid; use an external file with mode 600 in a mode 700 directory"
        )
    target["SPARKLE_PRIVATE_KEY_FILE"] = str(key_path.resolve())
    return key_path.resolve()


def resolve_openssl_bin(env: dict[str, str] | None = None) -> str:
    env_map = env if env is not None else os.environ
    override = env_map.get("OPENSSL_BIN", "").strip()
    candidates = [override] if override else ["/opt/homebrew/bin/openssl", "/opt/homebrew/opt/openssl@3/bin/openssl", "openssl"]
    for candidate in candidates:
        resolved = candidate if Path(candidate).is_file() else (shutil.which(candidate) or "")
        if not resolved:
            continue
        supported = _OPENSSL_RAWIN_CACHE.get(resolved)
        if supported is None:
            probe = subprocess.run([resolved, "pkeyutl", "-help"], capture_output=True, text=True, check=False)
            supported = "-rawin" in (probe.stdout + probe.stderr)
            _OPENSSL_RAWIN_CACHE[resolved] = supported
        if supported:
            return resolved
        if override:
            raise ReleaseError(f"OPENSSL_BIN does not support Ed25519 pkeyutl -rawin: {override}")
    raise ReleaseError(
        "OpenSSL with Ed25519 pkeyutl -rawin support is required (install Homebrew openssl@3 or set OPENSSL_BIN)"
    )


# MARK: - Release Context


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
    _active_pass_fds: tuple[int, ...] = field(default=(), init=False, repr=False)

    @classmethod
    def from_env(cls, env: dict[str, str] | None = None, runner: CommandRunner = subprocess.run) -> "ReleaseContext":
        e = dict(os.environ if env is None else env)
        src = Path(e.get("RELEASE_SOURCE_ROOT") or SKILL_ROOT.parents[2]).resolve()
        attempts_raw = e.get("PUBLIC_VERIFY_ATTEMPTS", "6")
        interval_raw = e.get("PUBLIC_VERIFY_INTERVAL", "5")
        timeout_raw = e.get("PUBLIC_VERIFY_TIMEOUT", "30")
        if not POS_INT_RE.fullmatch(attempts_raw):
            raise ReleaseError("PUBLIC_VERIFY_ATTEMPTS must be a positive integer")
        if not NONNEG_INT_RE.fullmatch(interval_raw):
            raise ReleaseError("PUBLIC_VERIFY_INTERVAL must be a non-negative integer")
        if not POS_INT_RE.fullmatch(timeout_raw):
            raise ReleaseError("PUBLIC_VERIFY_TIMEOUT must be a positive integer")
        return cls(
            source_root=src, version=e.get("VERSION") or e.get("RELEASE_VERSION") or "", channel=e.get("CHANNEL", "beta"),
            build_override=e.get("BUILD_NUMBER", ""), draft_mode=e.get("DRAFT_MODE", "normal"), force_clean=e.get("FORCE_CLEAN", "0"),
            enable_cas=e.get("EASYDICT_RELEASE_ENABLE_CAS", "1"), derived_data_keep_count=e.get("EASYDICT_RELEASE_DERIVED_DATA_KEEP_COUNT", "3"),
            remote=e.get("RELEASE_REMOTE", "origin"), repository=e.get("RELEASE_REPOSITORY", DEFAULT_REPOSITORY),
            dev_branch=e.get("RELEASE_DEV_BRANCH", "dev"), main_branch=e.get("RELEASE_MAIN_BRANCH", "main"),
            team_id=e.get("RELEASE_TEAM_ID", DEFAULT_TEAM_ID), sign_identity=e.get("RELEASE_SIGN_IDENTITY", DEFAULT_SIGN_IDENTITY),
            run_mode=e.get("RELEASE_RUN_MODE", "new"), step=e.get("RELEASE_STEP", "release"),
            public_verify_attempts=int(attempts_raw), public_verify_interval=int(interval_raw), public_verify_timeout=int(timeout_raw),
            sparkle_public_key_override=e.get("RELEASE_SPARKLE_PUBLIC_KEY", ""), runner=runner, env=e,
        )

    def require_version(self) -> None:
        if not VERSION_RE.fullmatch(self.version):
            raise ReleaseError("VERSION must use x.y.z format")
        if self.channel not in ("beta", "stable"):
            raise ReleaseError("CHANNEL must be beta or stable")
        if self.draft_mode not in ("normal", "replace"):
            raise ReleaseError("DRAFT_MODE must be normal or replace")
        if self.force_clean not in ("0", "1"):
            raise ReleaseError("FORCE_CLEAN must be 0 or 1")
        if self.build_override and (not NONNEG_INT_RE.fullmatch(self.build_override) or int(self.build_override) <= 0):
            raise ReleaseError("BUILD_NUMBER must be a positive integer")

    @property
    def is_replacement(self) -> bool: return self.draft_mode == "replace"
    @property
    def release_branch(self) -> str: return release_branch_name(self.version, self.skill_root)
    @property
    def release_root(self) -> Path: return self.source_root / ".tmp/release"
    @property
    def release_dir(self) -> Path: return self.release_root / self.version
    @property
    def worktree(self) -> Path: return self.release_dir / "worktree"
    @property
    def dev_sync_worktree(self) -> Path: return self.release_dir / "dev-sync"
    @property
    def tools_sparkle_dir(self) -> Path: return self.release_dir / "tools/sparkle"
    @property
    def build_cache_dir(self) -> Path: return self.release_root / "cache"
    @property
    def build_worktree(self) -> Path: return self.build_cache_dir / "worktree"
    @property
    def state_dir(self) -> Path: return self.release_dir / "state"
    @property
    def log_dir(self) -> Path: return (self.release_dir / "logs") if self.version else (self.release_root / "logs")
    @property
    def notes_file(self) -> Path: return self.worktree / f"changelog/{self.version}.md"
    @property
    def notes_metadata_path(self) -> Path: return self.state_dir / "release-notes.json"
    @property
    def source_metadata_path(self) -> Path: return self.state_dir / "source.env"
    @property
    def dev_sync_metadata_path(self) -> Path: return self.state_dir / "dev-sync.env"
    @property
    def attempt_metadata_path(self) -> Path: return self.release_dir / "attempt.env"
    @property
    def release_metadata_path(self) -> Path: return self.state_dir / "release.env"
    @property
    def build_metadata_path(self) -> Path: return self.state_dir / "build.env"
    @property
    def cas_metrics_path(self) -> Path: return self.state_dir / "cas-metrics.json"
    @property
    def timings_path(self) -> Path: return self.state_dir / "timings.json"
    @property
    def channel_transition_path(self) -> Path: return self.state_dir / "channel-transition.env"
    @property
    def draft_refs_path(self) -> Path: return self.state_dir / "draft-refs.env"
    @property
    def publish_git_path(self) -> Path: return self.state_dir / "publish-git.env"
    @property
    def published_release_path(self) -> Path: return self.state_dir / "published-release.json"
    @property
    def published_appcast_path(self) -> Path: return self.state_dir / "published-appcast.xml"
    @property
    def publish_integration_worktree(self) -> Path: return self.release_dir / "publish-integration"
    @property
    def publish_main_integration_worktree(self) -> Path: return self.release_dir / "publish-main-integration"
    @property
    def remote_branch_cleanup_marker(self) -> Path: return self.state_dir / "remote-release-branch-cleaned.complete"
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
    def replacement_dir(self) -> Path: return self.release_dir / "replacement"
    @property
    def replacement_metadata_path(self) -> Path: return self.replacement_dir / "metadata.env"
    @property
    def replacement_build_path(self) -> Path: return self.replacement_dir / "build.env"
    @property
    def replacement_archive_path(self) -> Path: return self.replacement_dir / "archive.env"
    @property
    def replacement_new_draft_path(self) -> Path: return self.replacement_dir / "new-draft.env"
    @property
    def replacement_draft_snapshot_path(self) -> Path: return self.replacement_dir / "github-draft.json"
    @property
    def replacement_backup_dir(self) -> Path: return self.replacement_dir / "backup"
    @property
    def workflow_path(self) -> Path: return self.source_root / ".agents/skills/release-easydict/scripts/asc-workflow.json"
    @property
    def export_options_path(self) -> Path: return self.skill_root / "assets/export-options.plist"
    @property
    def download_prefix(self) -> str: return f"https://github.com/{self.repository}/releases/download/{self.version}/"
    @property
    def notes_url(self) -> str: return f"https://github.com/{self.repository}/releases/tag/{self.version}"
    @property
    def appcast_url(self) -> str: return f"https://raw.githubusercontent.com/{self.repository}/{self.main_branch}/appcast.xml"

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

    def _pass_fds_for(self, target_env: dict[str, str]) -> tuple[int, ...]:
        fds: list[int] = []
        raw_stage_fd = target_env.get("EASYDICT_STAGE_LOCK_FD", "").strip()
        candidates = list(self._active_pass_fds)
        if raw_stage_fd.isdigit():
            candidates.append(int(raw_stage_fd))
        for fd_num in candidates:
            if fd_num > 2 and fd_num not in fds:
                try:
                    os.fstat(fd_num)
                except OSError:
                    continue
                fds.append(fd_num)
        return tuple(fds)

    @contextmanager
    def hold_pass_fd(self, fd: int) -> Iterator[None]:
        prev = self._active_pass_fds
        if fd > 2 and fd not in prev:
            self._active_pass_fds = (*prev, fd)
        try:
            yield
        finally:
            self._active_pass_fds = prev

    def _subprocess_extra(self, target_env: dict[str, str]) -> dict[str, Any]:
        pass_fds = self._pass_fds_for(target_env) if self.runner is subprocess.run else ()
        return {"pass_fds": pass_fds} if pass_fds else {}

    def run(
        self, command: list[str], *, cwd: Path | None = None, env: dict[str, str] | None = None,
        check: bool = True, input_text: str | None = None,
    ) -> subprocess.CompletedProcess[str]:
        target_env = self.env if env is None else env
        res = self.runner(
            command, cwd=cwd, env=target_env, input=input_text, capture_output=True, text=True, check=False,
            **self._subprocess_extra(target_env),
        )
        if check and res.returncode != 0:
            detail = (res.stderr or "").strip() or (res.stdout or "").strip()
            raise ReleaseError(f"command failed ({res.returncode}): {' '.join(command)}\n{detail}")
        return res

    def capture(self, label: str, command: list[str], *, cwd: Path | None = None, env: dict[str, str] | None = None) -> Path:
        self.log_dir.mkdir(parents=True, exist_ok=True)
        log_path = self.log_dir / f"{self.step}.{re.sub(r'[^A-Za-z0-9_.-]', '-', label)}.log"
        target_env = self.env if env is None else env
        res = self.runner(
            command, cwd=cwd, env=target_env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, check=False,
            **self._subprocess_extra(target_env),
        )
        log_path.write_text(res.stdout or "", encoding="utf-8")
        if res.returncode == 0:
            self.log(f"{label} completed (details: {log_path})")
            return log_path
        self.error(f"{label} failed with exit status {res.returncode} (details: {log_path})")
        tail_lines = (res.stdout or "").splitlines()[-40:]
        if tail_lines:
            print(f"[{log_timestamp()}] [ERROR] [{self.step}] last 40 lines from {log_path}:", file=sys.stderr)
            print("\n".join(tail_lines), file=sys.stderr)
        raise ReleaseError(f"{label} failed with exit status {res.returncode} (details: {log_path})")

    def git(self, *args: str, repo: Path | None = None, check: bool = True) -> subprocess.CompletedProcess[str]:
        return self.run(["git", "-C", str(repo or self.source_root), *args], check=check)

    def git_clean(self, repo: Path) -> bool:
        res = self.git("status", "--porcelain", "--untracked-files=all", repo=repo, check=False)
        return res.returncode == 0 and res.stdout == ""

    @staticmethod
    def _resolve_git_dirs(repo: Path) -> tuple[Path, Path] | None:
        dot = repo / ".git"
        git_dir: Path | None = None
        if dot.is_dir():
            git_dir = dot
        elif dot.is_file():
            try:
                line = dot.read_text(encoding="utf-8").splitlines()[0].strip()
            except (OSError, IndexError):
                line = ""
            if line.startswith("gitdir:"):
                raw = Path(line[7:].strip())
                git_dir = raw if raw.is_absolute() else (repo / raw).resolve()
        if git_dir is None or not (git_dir / "HEAD").is_file():
            return None
        common = git_dir
        cm_file = git_dir / "commondir"
        if cm_file.is_file():
            try:
                rel = cm_file.read_text(encoding="utf-8").strip()
                if rel:
                    common = (git_dir / rel).resolve()
            except OSError:
                return None
        return git_dir, common

    def git_no_in_progress_ops(self, repo: Path) -> bool:
        dirs = self._resolve_git_dirs(repo)
        if dirs is not None:
            git_dir, _ = dirs
            return not any((git_dir / marker).exists() for marker in GIT_OP_MARKERS)
        for marker in GIT_OP_MARKERS:
            res = self.git("rev-parse", "--git-path", marker, repo=repo, check=False)
            if res.returncode != 0:
                return False
            gp = Path(res.stdout.strip())
            if not gp.is_absolute():
                gp = repo / gp
            if gp.exists():
                return False
        return True

    def resolve_local_ref(self, ref: str, repo: Path | None = None) -> str | None:
        target = repo or self.source_root
        if not any(ch in ref for ch in "^~:") and (ref == "HEAD" or ref.startswith("refs/")):
            dirs = self._resolve_git_dirs(target)
            if dirs is not None:
                git_dir, common = dirs
                cur_ref = ref
                for _ in range(8):
                    base_dir = git_dir if cur_ref == "HEAD" else common
                    loose = base_dir / cur_ref
                    if loose.is_file():
                        try:
                            val = loose.read_text(encoding="utf-8").strip()
                        except OSError:
                            break
                        if val.startswith("ref: "):
                            cur_ref = val[5:].strip()
                            continue
                        if HEX40_RE.fullmatch(val):
                            return val
                        break
                    packed = common / "packed-refs"
                    if cur_ref.startswith("refs/") and packed.is_file():
                        try:
                            for line in packed.read_text(encoding="utf-8").splitlines():
                                if not line or line[0] in "#^":
                                    continue
                                oid, _, name = line.partition(" ")
                                if name == cur_ref and HEX40_RE.fullmatch(oid):
                                    return oid
                        except OSError:
                            pass
                    break
        res = self.git("rev-parse", "--verify", "--quiet", ref, repo=target, check=False)
        oid = res.stdout.strip()
        return oid if res.returncode == 0 and HEX40_RE.fullmatch(oid) else None

    def resolve_local_ref_or_raise(self, ref: str, repo: Path | None = None) -> str:
        oid = self.resolve_local_ref(ref, repo=repo)
        if oid is None:
            raise ReleaseError(f"git reference not found: {ref}")
        return oid

    def worktree_is_registered(self, worktree_path: Path) -> bool:
        expected = worktree_path.resolve() if worktree_path.is_dir() else worktree_path
        dirs = self._resolve_git_dirs(self.source_root)
        if dirs is not None and (expected / ".git").exists():
            _, common = dirs
            if expected == common.parent.resolve():
                return True
            wt_meta = common / "worktrees"
            if wt_meta.is_dir():
                for gd in wt_meta.glob("*/gitdir"):
                    try:
                        p = Path(gd.read_text(encoding="utf-8").strip())
                        resolved_wt = (p.parent.resolve() if p.name == ".git" else p.resolve())
                        if resolved_wt == expected:
                            return True
                    except OSError:
                        continue
            return False
        res = self.git("worktree", "list", "--porcelain", check=False)
        if res.returncode != 0:
            return False
        return any(line.startswith("worktree ") and line[9:] == str(expected) for line in res.stdout.splitlines())

    def remote_refs(self, *patterns: str) -> dict[str, str]:
        res = self.git("ls-remote", self.remote, *patterns)
        refs: dict[str, str] = {}
        for line in res.stdout.splitlines():
            parts = line.split()
            if len(parts) >= 2:
                refs.setdefault(parts[1], parts[0])
        return refs

    def is_ancestor(self, ancestor: str, descendant: str, *, repo: Path | None = None) -> bool:
        if ancestor == descendant:
            return True
        return self.git("merge-base", "--is-ancestor", ancestor, descendant, repo=repo, check=False).returncode == 0

    def remote_ref_oid(self, ref_name: str) -> str:
        return self.remote_refs(ref_name).get(ref_name, "")

    def remote_tag_oids(self, tag_name: str | None = None) -> tuple[str, str]:
        tag = tag_name or self.version
        refs = self.remote_refs(f"refs/tags/{tag}", f"refs/tags/{tag}^{{}}")
        return refs.get(f"refs/tags/{tag}", ""), refs.get(f"refs/tags/{tag}^{{}}", "")

    def validate_remote_urls(self, repo: Path | None = None) -> None:
        target = repo or self.source_root
        for label, extra in ((f"{self.remote} fetch URL", []), (f"{self.remote} push URL", ["--push"])):
            res = self.git("remote", "get-url", "--all", *extra, self.remote, repo=target)
            urls = [u for u in res.stdout.splitlines() if u.strip()]
            if not urls:
                raise ReleaseError(f"{self.remote} has no {label}s configured")
            for url in urls:
                validate_remote_url_matches_repository(url, self.repository, label)

    def expected_sparkle_public_key(self) -> str:
        if self.sparkle_public_key_override:
            return self.sparkle_public_key_override
        spec = f"refs/remotes/{self.remote}/{self.main_branch}:Easydict/App/Info.plist"
        if self.git("cat-file", "-e", spec, check=False).returncode != 0:
            raise ReleaseError(f"trusted remote main Info.plist is unavailable ({spec}); cannot resolve SUPublicEDKey")
        raw = self.runner(["git", "-C", str(self.source_root), "cat-file", "-p", spec], capture_output=True, check=False)
        if raw.returncode != 0:
            raise ReleaseError(f"failed to read SUPublicEDKey from {spec}")
        stdout_bytes = raw.stdout.encode("utf-8") if isinstance(raw.stdout, str) else raw.stdout
        val = plistlib.loads(stdout_bytes).get("SUPublicEDKey", "")
        if not isinstance(val, str) or not val.strip():
            raise ReleaseError(f"failed to read SUPublicEDKey from {spec}")
        return val.strip()

    def verify_appcast_file_mode(self, commit: str, label: str = "target") -> None:
        res = subprocess.run(
            ["git", "-C", str(self.source_root), "ls-tree", "-z", commit, "--", "appcast.xml"],
            capture_output=True, check=False,
        )
        rec = res.stdout.split(b"\x00")[0].decode("utf-8", errors="surrogateescape") if res.returncode == 0 and res.stdout else ""
        if "\t" not in rec:
            raise ReleaseError(f"{label} has invalid file mode for appcast.xml")
        header, path = rec.split("\t", 1)
        if path != "appcast.xml" or header.split()[0] != "100644":
            raise ReleaseError(f"{label} has invalid file mode for appcast.xml")

    def record_timing(self, step: str, started_ms: int, exit_status: int) -> None:
        if not self.version:
            return
        tpath = self.timings_path
        if tpath.is_symlink() or tpath.parent.is_symlink():
            return
        finished_ms = time.time_ns() // 1_000_000
        payload = optional_json_object(tpath) or {"schema_version": 1, "events": []}
        payload.setdefault("schema_version", 1)
        payload.setdefault("events", []).append({
            "step": step,
            "started_at": datetime.fromtimestamp(started_ms / 1000, tz=timezone.utc).isoformat(),
            "finished_at": datetime.fromtimestamp(finished_ms / 1000, tz=timezone.utc).isoformat(),
            "duration_ms": max(0, finished_ms - started_ms),
            "status": "ok" if exit_status == 0 else "failed",
            "exit_status": exit_status,
        })
        atomic_write_json(tpath, payload, sort_keys=False)

    @contextmanager
    def timed_step(self, step_name: str, *, global_publish: bool = False) -> Iterator[None]:
        from .locks import acquire_python_version_writer
        self.step = step_name
        started_ms = time.time_ns() // 1_000_000
        exit_status = 0
        try:
            if self.version:
                with acquire_python_version_writer(
                    self.source_root, self.version, step_name, global_publish=global_publish, env_map=self.env
                ) as lock_info:
                    child_env = lock_info.get("child_env") or {}
                    prev_env = {k: self.env.get(k) for k in child_env}
                    prev_fds = self._active_pass_fds
                    self.env.update(child_env)
                    for fd_num in lock_info.get("pass_fds") or ():
                        if isinstance(fd_num, int) and fd_num > 2 and fd_num not in self._active_pass_fds:
                            self._active_pass_fds = (*self._active_pass_fds, fd_num)
                    try:
                        yield
                    finally:
                        self._active_pass_fds = prev_fds
                        for k, old in prev_env.items():
                            if old is None:
                                self.env.pop(k, None)
                            else:
                                self.env[k] = old
            else:
                yield
        except BaseException:
            exit_status = 1
            raise
        finally:
            try:
                self.record_timing(step_name, started_ms, exit_status)
            except OSError:
                pass

    # MARK: - Metadata Loaders & Writers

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

    def load_release_metadata(self) -> dict[str, str]:
        self.require_file(self.release_metadata_path)
        meta = read_env_file(self.release_metadata_path, error_type=ReleaseError)
        if meta.get("RELEASE_SAVED_VERSION") != self.version:
            raise ReleaseError("release metadata belongs to another version")
        if meta.get("RELEASE_SAVED_CHANNEL") != self.channel:
            raise ReleaseError("release channel differs from saved metadata")
        return meta

    def write_release_metadata(self, build_number: str, version_commit: str) -> None:
        atomic_write_env(self.release_metadata_path, {
            "RELEASE_SAVED_VERSION": self.version,
            "RELEASE_SAVED_BUILD": build_number,
            "RELEASE_SAVED_CHANNEL": self.channel,
            "RELEASE_VERSION_COMMIT": version_commit,
        })
        self.channel_transition_path.unlink(missing_ok=True)

    def load_source_metadata(self) -> dict[str, str]:
        self.require_file(self.source_metadata_path)
        meta = read_env_file(self.source_metadata_path, error_type=ReleaseError)
        if meta.get("RELEASE_SOURCE_BRANCH") != self.dev_branch:
            raise ReleaseError("release source branch differs from configured dev branch")
        for key, label in (
            ("RELEASE_SOURCE_COMMIT", "release source commit"),
            ("RELEASE_SYNCED_REMOTE_DEV_COMMIT", "synced remote dev commit"),
            ("RELEASE_SYNCED_REMOTE_MAIN_COMMIT", "synced remote main commit"),
        ):
            if not HEX40_RE.fullmatch(meta.get(key, "")):
                raise ReleaseError(f"{label} is invalid")
        return meta

    def write_source_metadata(self, source_commit: str, remote_dev: str, remote_main: str, attempt_id: str = "", local_base: str = "") -> None:
        atomic_write_env(self.source_metadata_path, {
            "RELEASE_SOURCE_BRANCH": self.dev_branch, "RELEASE_SOURCE_COMMIT": source_commit,
            "RELEASE_SYNCED_REMOTE_DEV_COMMIT": remote_dev, "RELEASE_SYNCED_REMOTE_MAIN_COMMIT": remote_main,
            "RELEASE_SOURCE_ATTEMPT_ID": attempt_id or self.env.get("RELEASE_ATTEMPT_ID") or "manual", "RELEASE_SOURCE_LOCAL_BASE": local_base,
        })

    def load_draft_refs_metadata(self) -> dict[str, str]:
        self.require_file(self.draft_refs_path)
        meta = read_env_file(self.draft_refs_path, error_type=ReleaseError)
        if meta.get("DRAFT_REFS_VERSION") != self.version:
            raise ReleaseError("Draft Git refs belong to another version")
        if meta.get("DRAFT_RELEASE_BRANCH") != self.release_branch:
            raise ReleaseError("Draft release branch differs from configured branch")
        for k in ("DRAFT_VERSION_COMMIT", "DRAFT_APPCAST_COMMIT", "DRAFT_TAG_OID"):
            if not HEX40_RE.fullmatch(meta.get(k, "")):
                raise ReleaseError(f"Draft Git refs have invalid {k}")
        if not self.is_ancestor(meta["DRAFT_VERSION_COMMIT"], meta["DRAFT_APPCAST_COMMIT"]):
            raise ReleaseError("Draft appcast commit is not based on the version commit")
        return meta

    def write_draft_refs_metadata(self, version_commit: str, appcast_commit: str, tag_oid: str) -> None:
        atomic_write_env(self.draft_refs_path, {
            "DRAFT_REFS_VERSION": self.version, "DRAFT_RELEASE_BRANCH": self.release_branch,
            "DRAFT_VERSION_COMMIT": version_commit, "DRAFT_APPCAST_COMMIT": appcast_commit, "DRAFT_TAG_OID": tag_oid,
        })

    def load_channel_transition(self) -> dict[str, str]:
        self.require_file(self.channel_transition_path)
        meta = read_env_file(self.channel_transition_path, error_type=ReleaseError)
        if meta.get("RELEASE_TRANSITION_VERSION") != self.version:
            raise ReleaseError("channel transition belongs to another version")
        if meta.get("RELEASE_TRANSITION_CHANNEL") != self.channel:
            raise ReleaseError("channel transition belongs to another channel")
        prev = meta.get("RELEASE_PREVIOUS_BETA_VERSION", "")
        if prev:
            if not VERSION_RE.fullmatch(prev):
                raise ReleaseError("previous beta version is invalid")
            if not version_is_greater(self.version, prev):
                raise ReleaseError("previous beta is not older than the release")
        return meta

    def write_channel_transition(self, previous_beta_version: str) -> None:
        atomic_write_env(self.channel_transition_path, {
            "RELEASE_TRANSITION_VERSION": self.version,
            "RELEASE_TRANSITION_CHANNEL": self.channel,
            "RELEASE_PREVIOUS_BETA_VERSION": previous_beta_version,
        })

    def load_publish_git_metadata(self) -> dict[str, str]:
        self.require_file(self.publish_git_path)
        meta = read_env_file(self.publish_git_path, error_type=ReleaseError)
        if meta.get("PUBLISH_GIT_VERSION") != self.version:
            raise ReleaseError("publish Git metadata belongs to another version")
        for k in (
            "PUBLISH_VERSION_COMMIT", "PUBLISH_PREPARED_HEAD", "PUBLISH_LOCAL_DEV_BASE",
            "PUBLISH_REMOTE_DEV_BASE", "PUBLISH_REMOTE_MAIN_BASE", "PUBLISH_REMOTE_RELEASE_BASE",
        ):
            if not HEX40_RE.fullmatch(meta.get(k, "")):
                raise ReleaseError(f"publish Git metadata has invalid {k}")
        for k in ("PUBLISH_APPCAST_COMMIT", "PUBLISH_MAIN_HEAD", "PUBLISH_INTEGRATION_HEAD"):
            if meta.get(k) and not HEX40_RE.fullmatch(meta[k]):
                raise ReleaseError(f"publish Git metadata has invalid {k}")
        if meta.get("PUBLISH_MAIN_APPCAST_SHA256") and not HEX64_RE.fullmatch(meta["PUBLISH_MAIN_APPCAST_SHA256"]):
            raise ReleaseError("publish main appcast digest is invalid")
        return meta

    def load_replacement_metadata(self) -> dict[str, str]:
        self.require_file(self.replacement_metadata_path)
        meta = read_env_file(self.replacement_metadata_path, error_type=ReleaseError)
        if meta.get("REPLACEMENT_VERSION") != self.version:
            raise ReleaseError("replacement metadata belongs to another version")
        if meta.get("REPLACEMENT_CHANNEL") != self.channel:
            raise ReleaseError("replacement metadata belongs to another channel")
        for k in ("REPLACEMENT_DRAFT_ID", "REPLACEMENT_OLD_BUILD"):
            if not NONNEG_INT_RE.fullmatch(meta.get(k, "")):
                raise ReleaseError(f"replacement metadata has invalid {k}")
        for k in ("REPLACEMENT_OLD_VERSION_COMMIT", "REPLACEMENT_OLD_TAG_OID", "REPLACEMENT_OLD_TAG_COMMIT"):
            if not HEX40_RE.fullmatch(meta.get(k, "")):
                raise ReleaseError(f"replacement metadata has invalid {k}")
        br = meta.get("REPLACEMENT_OLD_RELEASE_BRANCH_OID") or "missing"
        if br != "missing" and not HEX40_RE.fullmatch(br):
            raise ReleaseError("replacement release branch object ID is invalid")
        meta["REPLACEMENT_OLD_RELEASE_BRANCH_OID"] = br
        return meta

    def replacement_is_complete(self, marker: str) -> bool:
        return (self.replacement_dir / f"{marker}.complete").is_file()

    def mark_replacement_complete(self, marker: str) -> None:
        self.replacement_dir.mkdir(parents=True, exist_ok=True)
        (self.replacement_dir / f"{marker}.complete").touch()

    def verify_notes_worktree(self) -> None:
        from . import notes_sync
        rel = f"changelog/{self.version}.md"
        self.require_worktree()
        if not self.notes_file.is_file():
            raise ReleaseError(f"release notes are not tracked: {rel}")
        st = self.git("status", "--porcelain", "-z", "--ignored", "--untracked-files=all", "--", rel, repo=self.worktree, check=False)
        if st.returncode != 0:
            raise ReleaseError(f"release notes are not tracked: {rel}")
        if st.stdout:
            code = st.stdout.split("\x00", 1)[0][:2]
            if code in ("??", "!!"):
                raise ReleaseError(f"release notes are not tracked: {rel}")
            if code[0] != " ":
                raise ReleaseError("staged release notes differ from the frozen release commit")
            if code[1] != " ":
                raise ReleaseError("unstaged release notes differ from the frozen release commit")
        try:
            notes_sync.notes_metadata(self.notes_file, self.version)
        except notes_sync.ReleaseNotesError as error:
            raise ReleaseError(str(error)) from error

    def verify_notes_snapshot(self) -> dict[str, Any]:
        from . import notes_sync
        self.verify_notes_worktree()
        try:
            return notes_sync.validate_state(self.notes_file, self.version, self.notes_metadata_path)
        except notes_sync.ReleaseNotesError as error:
            raise ReleaseError(str(error)) from error
