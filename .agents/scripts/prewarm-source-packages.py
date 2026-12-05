#!/usr/bin/env python3
"""Seed, lock, and prune Easydict Agent DerivedData directories."""

from __future__ import annotations

import contextlib
import ctypes
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time

LOCK_FILENAME = ".easydict-build.lock"
META_FILENAME = ".checkout-meta.json"
CHECKOUT_DIR_RE = re.compile(r"-[0-9a-f]{12}$")
PRUNE_STAGE_PREFIX = ".pruning-"
PRUNE_STAGE_RE = re.compile(r"^\.pruning-.+-[0-9a-f]{12}-\d+$")
DISALLOWED_SEED_PATH_CHARS = '"\\#;\n\r\t'


def checkout_dir_name(worktree: Path) -> str:
    """Return the checkout-specific DerivedData directory name for a worktree."""
    resolved = str(worktree.resolve())
    checkout_hash = hashlib.sha256(os.fsencode(resolved)).hexdigest()[:12]
    home = os.environ.get("HOME") or str(Path.home())
    home_prefix = home.rstrip("/") + "/"
    slug = resolved[len(home_prefix):] if resolved.startswith(home_prefix) else resolved.lstrip("/")
    if slug.startswith("."):
        slug = slug[1:]
    checkout_slug = re.sub(r"[^A-Za-z0-9._-]", "_", slug)[:64]
    return f"{checkout_slug}-{checkout_hash}"


@contextlib.contextmanager
def checkout_lock(directory: Path, *, seed: bool = False, create: bool = True, touch: bool = True):
    """Acquire an exclusive build lock or shared seed lock on a checkout directory."""
    path = directory / LOCK_FILENAME
    if seed:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
        mode = "rb"
    elif create:
        fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o644)
        mode = "r+b"
    else:
        fd = os.open(path, os.O_RDWR | os.O_NOFOLLOW)
        mode = "r+b"
    with os.fdopen(fd, mode) as handle:
        fcntl.flock(handle, (fcntl.LOCK_SH if seed else fcntl.LOCK_EX) | fcntl.LOCK_NB)
        if not seed and touch:
            os.utime(path, None)
        yield handle


def git_common_dir(repo_root: Path) -> str | None:
    """Return the resolved git common directory path for a repository checkout."""
    try:
        raw = subprocess.check_output(
            ["git", "--no-optional-locks", "-C", str(repo_root), "rev-parse", "--git-common-dir"],
            text=True,
            stderr=subprocess.DEVNULL,
        ).strip()
    except (OSError, subprocess.CalledProcessError):
        return None
    if not raw:
        return None
    common_path = Path(raw)
    if not common_path.is_absolute():
        common_path = repo_root / common_path
    return str(common_path.resolve())


def record_checkout_metadata(directory: Path, worktree: Path) -> None:
    """Atomically record worktree and git common directory metadata for orphan detection."""
    payload = {
        "worktree": str(worktree.resolve()),
        "git_common_dir": git_common_dir(worktree),
    }
    meta_path = directory / META_FILENAME
    with tempfile.NamedTemporaryFile(
        dir=directory, prefix=".meta-", suffix=".tmp", delete=False, mode="w", encoding="utf-8"
    ) as stream:
        json.dump(payload, stream)
        stream.write("\n")
        tmp_path = Path(stream.name)
    os.replace(tmp_path, meta_path)


def filesystem_call(operation, source, destination, flags):
    if operation(os.fsencode(source), os.fsencode(destination), flags):
        number = ctypes.get_errno()
        raise OSError(number, os.strerror(number), str(destination))


def _has_supported_path_chars(*paths: Path) -> bool:
    """Return whether all paths avoid characters that break unquoted SwiftPM/Git metadata."""
    joined = "".join(str(path) for path in paths)
    return not any(character in joined for character in DISALLOWED_SEED_PATH_CHARS)


def resolved_pins(lockfile: Path):
    pins = json.loads(lockfile.read_bytes())["pins"]
    return {pin["identity"]: (pin["location"], pin["state"]) for pin in pins}


def matches_lockfile(packages, pins, verify_checkout=False):
    packages_resolved = packages.resolve()
    state = json.loads((packages / "workspace-state.json").read_bytes())["object"]
    checkouts = {}
    checkout_entries = []
    for dependency in state["dependencies"]:
        ref = dependency["packageRef"]
        checkout_state = dependency["state"]["checkoutState"]
        checkouts[ref["identity"]] = (ref["location"], checkout_state)
        checkout = packages / "checkouts" / dependency["subpath"]
        if checkout.is_symlink() or not (checkout / ".git").is_dir():
            return False
        if packages_resolved not in checkout.resolve().parents:
            return False
        checkout_entries.append((checkout, checkout_state))
    if checkouts != pins:
        return False
    if verify_checkout:
        for checkout, checkout_state in checkout_entries:
            git = ["git", "--no-optional-locks", "-C", str(checkout)]
            revision = subprocess.check_output(
                [*git, "rev-parse", "HEAD"], text=True, stderr=subprocess.DEVNULL
            ).strip()
            if revision != checkout_state["revision"]:
                return False
            if subprocess.check_output(
                [*git, "status", "--porcelain", "--untracked-files=normal"], stderr=subprocess.DEVNULL
            ):
                return False
    return True


def _validate_seed_references(packages: Path, expected_roots: tuple[Path, ...]) -> None:
    """Ensure SwiftPM metadata, remote artifacts, and Git alternates stay within packages."""
    packages_resolved = packages.resolve()
    state = packages / "workspace-state.json"
    metadata = list(packages.glob("checkouts/*/.git/config"))
    metadata.extend(packages.glob("checkouts/*/.git/objects/info/alternates"))
    for path in [state, *metadata]:
        if packages_resolved not in path.resolve().parents:
            raise ValueError(f"Package metadata points outside the clone: {path}")

    referenced_paths = [
        Path(artifact["path"])
        for artifact in json.loads(state.read_bytes())["object"].get("artifacts", [])
        if artifact["source"]["type"] == "remote"
    ]
    for alternate in packages.glob("checkouts/*/.git/objects/info/alternates"):
        referenced_paths.extend(Path(line) for line in alternate.read_text().splitlines() if line)

    roots = list(dict.fromkeys(expected_roots))
    for path in referenced_paths:
        relative = None
        for root in roots:
            try:
                relative = path.relative_to(root)
                break
            except ValueError:
                continue
        if relative is None:
            raise ValueError(f"Package reference points outside {roots[0]}: {path}")
        target = packages / relative
        target_resolved = target.resolve()
        if not target.exists() or (
            target_resolved != packages_resolved and packages_resolved not in target_resolved.parents
        ):
            raise ValueError(f"Missing package data for {path}")


def relocate(packages, seed, destination):
    # SwiftPM stores absolute artifact paths; Git uses absolute local remotes and alternates.
    state = packages / "workspace-state.json"
    metadata = list(packages.glob("checkouts/*/.git/config"))
    metadata.extend(packages.glob("checkouts/*/.git/objects/info/alternates"))
    packages_resolved = packages.resolve()
    for path in [state, *metadata]:
        contents = path.read_text()
        updated = contents
        for old in sorted({str(seed), str(seed.resolve())}, key=len, reverse=True):
            new = str(destination)
            if path == state:
                old = json.dumps(old, ensure_ascii=False)[1:-1]
                new = json.dumps(new, ensure_ascii=False)[1:-1]
            updated = updated.replace(old + "/", new + "/")
        if updated != contents:
            if packages_resolved not in path.resolve().parents:
                raise ValueError(f"Package metadata points outside the clone: {path}")
            path.chmod(path.stat().st_mode | 0o200)
            path.write_text(updated)

    # Check the published paths against the staged tree before making it visible to Xcode.
    _validate_seed_references(packages, (destination, destination.resolve()))


def _clone_and_publish(seed: Path, derived_data: Path, destination: Path, pins, libc) -> bool:
    # SwiftPM's Git config contains unquoted URLs; let Git create these if quoting is needed.
    if not _has_supported_path_chars(seed, seed.resolve(), destination):
        return False
    if not matches_lockfile(seed, pins):
        return False
    with tempfile.TemporaryDirectory(dir=derived_data, prefix=".prewarm-") as temp:
        clone = Path(temp) / "SourcePackages"
        # cp -c silently falls back to a full copy on incompatible volumes.
        filesystem_call(libc.clonefile, seed / "workspace-state.json", Path(temp) / "probe", 0)
        subprocess.run(["/bin/cp", "-cR", seed.resolve(), clone], check=True)
        relocate(clone, seed, clone)
        if not matches_lockfile(clone, pins, verify_checkout=True):
            return False
        relocate(clone, clone, destination)
        # RENAME_EXCL also protects a newly-created, still-empty Xcode directory.
        rename_excl = 0x00000004
        filesystem_call(libc.renamex_np, clone, destination, rename_excl)
        print(f"Prewarmed SourcePackages from {seed}", flush=True)
        return True


def prewarm(derived_data, agent_root, lockfile, locked_peer_root=None):
    derived_resolved = derived_data.resolve()
    destination = derived_resolved / "SourcePackages"
    if os.path.lexists(destination):
        return
    try:
        pins = resolved_pins(lockfile)
    except (OSError, ValueError, KeyError, TypeError) as error:
        print(f"Cannot match package revisions: {error}. Xcode will resolve dependencies.", file=sys.stderr)
        return

    libc = ctypes.CDLL(None, use_errno=True)
    agent_resolved = agent_root.resolve() if agent_root.exists() else agent_root
    if agent_root.is_dir():
        for peer in sorted(agent_root.iterdir()):
            if peer == derived_data or peer.is_symlink() or not peer.is_dir():
                continue
            if peer.name.startswith(".") or peer.name == "CompilationCache.noindex":
                continue
            if peer.resolve().parent != agent_resolved:
                continue
            seed = peer / "SourcePackages"
            if seed.is_symlink() or not seed.is_dir():
                continue
            try:
                with checkout_lock(peer, seed=True):
                    if _clone_and_publish(seed, derived_data, destination, pins, libc):
                        return
            except (FileNotFoundError, BlockingIOError, OSError):
                continue
            except (ValueError, KeyError, TypeError, subprocess.CalledProcessError) as error:
                if os.path.lexists(destination):
                    return
                print(f"Skipping package seed {seed}: {error}", file=sys.stderr)

    # The release caller holds its build lock across all peer fingerprints.
    release_seeds = []
    if (
        locked_peer_root is not None
        and not locked_peer_root.is_symlink()
        and locked_peer_root.is_dir()
    ):
        locked_resolved = locked_peer_root.resolve()
        release_seeds = sorted(
            peer / "SourcePackages"
            for peer in locked_peer_root.iterdir()
            if peer.is_dir()
            and not peer.is_symlink()
            and not peer.name.startswith(".")
            and peer.resolve().parent == locked_resolved
        )
    for seed in release_seeds + sorted(agent_root.parent.glob("Easydict-*/SourcePackages")):
        if seed.parent == agent_root or seed.is_symlink() or not seed.is_dir():
            continue
        try:
            if seed.resolve() == destination:
                continue
            if _clone_and_publish(seed, derived_resolved, destination, pins, libc):
                return
        except (OSError, ValueError, KeyError, TypeError, subprocess.CalledProcessError) as error:
            if os.path.lexists(destination):
                return
            print(f"Skipping package seed {seed}: {error}", file=sys.stderr)
    print("No matching package seed. Xcode will resolve dependencies.", flush=True)


def _active_worktree_names(repo_root: Path) -> set[str] | None:
    try:
        output = subprocess.check_output(
            ["git", "--no-optional-locks", "-C", str(repo_root), "worktree", "list", "--porcelain"],
            text=True,
            stderr=subprocess.DEVNULL,
        )
    except (OSError, subprocess.CalledProcessError):
        return None
    names = set()
    for line in output.splitlines():
        if line.startswith("worktree "):
            worktree_path = Path(line.split(" ", 1)[1])
            if worktree_path.exists():
                names.add(checkout_dir_name(worktree_path))
    return names or None


def _last_used_timestamp(entry: Path) -> float:
    candidates = [
        entry / LOCK_FILENAME,
        entry / META_FILENAME,
        entry / "Build",
        entry / "Logs",
        entry / "SourcePackages" / "workspace-state.json",
        entry,
    ]
    mtimes = []
    for path in candidates:
        try:
            if not path.is_symlink():
                mtimes.append(path.lstat().st_mtime)
        except OSError:
            continue
    return max(mtimes) if mtimes else 0.0


def _read_checkout_metadata(entry: Path) -> dict | None:
    meta_path = entry / META_FILENAME
    if meta_path.is_symlink() or not meta_path.is_file():
        return None
    try:
        data = json.loads(meta_path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    return data if isinstance(data, dict) else None


def _classify_prune_reason(
    entry: Path,
    *,
    current_common_dir: str | None,
    active_names: set[str] | None,
    now_ts: float,
    max_age_days: float,
) -> tuple[str | None, float]:
    last_used = _last_used_timestamp(entry)
    meta = _read_checkout_metadata(entry)
    if meta is not None:
        entry_common = meta.get("git_common_dir")
        entry_worktree = meta.get("worktree")
        if current_common_dir is not None and entry_common == current_common_dir:
            if active_names is not None and entry.name not in active_names:
                return ("orphaned worktree", last_used)
        elif isinstance(entry_common, str) and entry_common and isinstance(entry_worktree, str) and entry_worktree:
            if not Path(entry_worktree).exists():
                return ("orphaned worktree", last_used)

    cutoff = now_ts - max_age_days * 86400.0
    if last_used < cutoff:
        age_label = int(max_age_days) if float(max_age_days).is_integer() else max_age_days
        return (f"idle > {age_label}d", last_used)
    return (None, last_used)


def _load_wanted_pins(lockfile: Path | None):
    if lockfile is None:
        return None
    try:
        return resolved_pins(lockfile)
    except (OSError, ValueError, KeyError, TypeError):
        return None


def _has_valid_seed(
    directory: Path,
    *,
    is_agent_peer: bool,
    wanted,
    acquire_lock: bool = False,
) -> bool:
    if directory.is_symlink() or not directory.is_dir():
        return False
    sp = directory / "SourcePackages"
    state = sp / "workspace-state.json"
    if sp.is_symlink() or not sp.is_dir() or state.is_symlink() or not state.is_file():
        return False
    if not _has_supported_path_chars(sp, sp.resolve()):
        return False
    if is_agent_peer:
        lock_path = directory / LOCK_FILENAME
        if lock_path.is_symlink() or not lock_path.is_file():
            return False

    def _check_contents() -> bool:
        _validate_seed_references(sp, (sp, sp.resolve()))
        if wanted is not None and not matches_lockfile(sp, wanted, verify_checkout=True):
            return False
        return True

    try:
        if acquire_lock:
            with checkout_lock(directory, seed=True):
                return _check_contents()
        return _check_contents()
    except (
        FileNotFoundError,
        BlockingIOError,
        OSError,
        ValueError,
        KeyError,
        TypeError,
        subprocess.SubprocessError,
    ):
        return False


def _cleanup_leftover_staging(agent_root: Path, agent_resolved: Path) -> None:
    for entry in sorted(agent_root.iterdir()):
        if not PRUNE_STAGE_RE.fullmatch(entry.name) or entry.is_symlink() or not entry.is_dir():
            continue
        if entry.resolve().parent != agent_resolved:
            continue
        try:
            with checkout_lock(entry, seed=False, create=False, touch=False):
                shutil.rmtree(entry)
        except (FileNotFoundError, OSError, BlockingIOError):
            continue


def prune_derived_data(
    agent_root: Path,
    repo_root: Path,
    *,
    current_directory: Path | None = None,
    max_age_days: float = 3.0,
    now: float | None = None,
    lockfile: Path | None = None,
) -> list[str]:
    """Prune orphaned or idle agent DerivedData directories safely."""
    if max_age_days <= 0 or not agent_root.is_dir() or agent_root.is_symlink():
        return []

    agent_resolved = agent_root.resolve()
    _cleanup_leftover_staging(agent_root, agent_resolved)

    current_resolved = current_directory.resolve() if current_directory is not None else None
    current_common_dir = git_common_dir(repo_root)
    active_names = _active_worktree_names(repo_root)
    now_ts = time.time() if now is None else now
    wanted = _load_wanted_pins(lockfile)

    candidates: list[tuple[Path, str, float]] = []
    kept_peers: list[Path] = []
    for entry in sorted(agent_root.iterdir()):
        if entry.is_symlink() or not entry.is_dir():
            continue
        if entry.name.startswith(".") or entry.name == "CompilationCache.noindex":
            continue
        if entry.resolve().parent != agent_resolved:
            continue
        if current_resolved is not None and entry.resolve() == current_resolved:
            kept_peers.append(entry)
            continue
        if not CHECKOUT_DIR_RE.search(entry.name):
            kept_peers.append(entry)
            continue
        lock_path = entry / LOCK_FILENAME
        if lock_path.is_symlink() or not lock_path.is_file():
            continue

        reason, last_used = _classify_prune_reason(
            entry,
            current_common_dir=current_common_dir,
            active_names=active_names,
            now_ts=now_ts,
            max_age_days=max_age_days,
        )
        if reason is not None:
            candidates.append((entry, reason, last_used))
        else:
            kept_peers.append(entry)

    if not candidates:
        return []

    has_kept_seed = current_directory is not None and _has_valid_seed(
        current_directory, is_agent_peer=True, wanted=wanted, acquire_lock=False
    )
    if not has_kept_seed:
        has_kept_seed = any(
            _has_valid_seed(peer, is_agent_peer=True, wanted=wanted, acquire_lock=True)
            for peer in kept_peers
        )
    if not has_kept_seed and agent_root.parent.is_dir():
        for ide_dir in sorted(agent_root.parent.glob("Easydict-*")):
            if ide_dir != agent_root and _has_valid_seed(
                ide_dir, is_agent_peer=False, wanted=wanted, acquire_lock=False
            ):
                has_kept_seed = True
                break

    spared: Path | None = None
    if not has_kept_seed:
        for entry, _, _ in sorted(candidates, key=lambda item: item[2], reverse=True):
            if _has_valid_seed(entry, is_agent_peer=True, wanted=wanted, acquire_lock=True):
                spared = entry
                break

    pruned: list[str] = []
    for entry, _, _ in candidates:
        if entry == spared:
            continue
        try:
            with checkout_lock(entry, seed=False, create=False, touch=False):
                if not entry.exists() or entry.is_symlink() or not entry.is_dir():
                    continue
                if entry.resolve().parent != agent_resolved:
                    continue
                recheck_now = time.time() if now is None else now
                reason, _ = _classify_prune_reason(
                    entry,
                    current_common_dir=current_common_dir,
                    active_names=active_names,
                    now_ts=recheck_now,
                    max_age_days=max_age_days,
                )
                if reason is None:
                    continue
                staged = agent_root / f"{PRUNE_STAGE_PREFIX}{entry.name}-{os.getpid()}"
                os.rename(entry, staged)
                shutil.rmtree(staged)
            print(f"Pruned agent DerivedData ({reason}): {entry.name}", flush=True)
            pruned.append(entry.name)
        except (FileNotFoundError, BlockingIOError):
            continue
        except OSError as error:
            print(f"Warning: failed to prune {entry.name}: {error}", file=sys.stderr)
    return pruned


if __name__ == "__main__":
    if not (3 <= len(sys.argv[1:]) <= 4):
        print(
            "Usage: prewarm-source-packages.py <derived_data> <agent_root> <lockfile> [locked_peer_root]",
            file=sys.stderr,
        )
        sys.exit(2)
    derived_data, agent_root, lockfile, *locked_peer_roots = map(Path, sys.argv[1:])
    derived_data.mkdir(parents=True, exist_ok=True)
    with checkout_lock(derived_data):
        prewarm(derived_data.resolve(), agent_root, lockfile, *locked_peer_roots)
