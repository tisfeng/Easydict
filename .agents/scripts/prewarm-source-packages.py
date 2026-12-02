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
CHECKOUT_DIR_RE = re.compile(r"-[0-9a-f]{12}$")
PRUNE_STAGE_PREFIX = ".pruning-"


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
def checkout_lock(directory: Path, *, seed: bool = False):
    """Acquire an exclusive build lock or shared seed lock on a checkout directory."""
    path = directory / LOCK_FILENAME
    with path.open("rb" if seed else "a+b") as handle:
        fcntl.flock(handle, (fcntl.LOCK_SH if seed else fcntl.LOCK_EX) | fcntl.LOCK_NB)
        if not seed:
            os.utime(path, None)
        yield handle


def filesystem_call(operation, source, destination, flags):
    if operation(os.fsencode(source), os.fsencode(destination), flags):
        number = ctypes.get_errno()
        raise OSError(number, os.strerror(number), str(destination))


def matches_lockfile(packages, pins, verify_checkout=False):
    state = json.loads((packages / "workspace-state.json").read_bytes())["object"]
    checkouts = {}
    for dependency in state["dependencies"]:
        ref = dependency["packageRef"]
        checkouts[ref["identity"]] = (ref["location"], dependency["state"]["checkoutState"])
        checkout = packages / "checkouts" / dependency["subpath"]
        if not (checkout / ".git").is_dir():
            return False
        if verify_checkout:
            git = ["git", "--no-optional-locks", "-C", str(checkout)]
            revision = subprocess.check_output([*git, "rev-parse", "HEAD"], text=True).strip()
            if revision != dependency["state"]["checkoutState"]["revision"]:
                return False
            if subprocess.check_output([*git, "status", "--porcelain", "--untracked-files=normal"]):
                return False
    return checkouts == pins


def relocate(packages, seed, destination):
    # SwiftPM stores absolute artifact paths; Git uses absolute local remotes and alternates.
    state = packages / "workspace-state.json"
    metadata = list(packages.glob("checkouts/*/.git/config"))
    metadata.extend(packages.glob("checkouts/*/.git/objects/info/alternates"))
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
            if packages not in path.resolve().parents:
                raise ValueError(f"Package metadata points outside the clone: {path}")
            path.chmod(path.stat().st_mode | 0o200)
            path.write_text(updated)

    # Check the published paths against the staged tree before making it visible to Xcode.
    referenced_paths = [
        Path(artifact["path"])
        for artifact in json.loads(state.read_bytes())["object"].get("artifacts", [])
        if artifact["source"]["type"] == "remote"
    ]
    for alternate in packages.glob("checkouts/*/.git/objects/info/alternates"):
        referenced_paths.extend(Path(line) for line in alternate.read_text().splitlines())
    for path in referenced_paths:
        if not (packages / path.relative_to(destination)).exists():
            raise ValueError(f"Missing package data for {path}")


def _clone_and_publish(seed: Path, derived_data: Path, destination: Path, pins, libc) -> bool:
    # SwiftPM's Git config contains unquoted URLs; let Git create these if quoting is needed.
    paths = str(seed) + str(seed.resolve()) + str(destination)
    if any(character in paths for character in '"\\#;\n\r\t'):
        return False
    if not matches_lockfile(seed, pins):
        return False
    with tempfile.TemporaryDirectory(dir=derived_data, prefix=".prewarm-") as temp:
        clone = Path(temp) / "SourcePackages"
        # cp -c silently falls back to a full copy on incompatible volumes.
        filesystem_call(libc.clonefile, seed / "workspace-state.json", Path(temp) / "probe", 0)
        subprocess.run(["/bin/cp", "-cR", seed.resolve(), clone], check=True)
        if not matches_lockfile(clone, pins, verify_checkout=True):
            return False
        relocate(clone, seed, destination)
        # RENAME_EXCL also protects a newly-created, still-empty Xcode directory.
        rename_excl = 0x00000004
        filesystem_call(libc.renamex_np, clone, destination, rename_excl)
        print(f"Prewarmed SourcePackages from {seed}", flush=True)
        return True


def prewarm(derived_data, agent_root, lockfile):
    destination = derived_data / "SourcePackages"
    if os.path.lexists(destination):
        return
    try:
        pins = {
            pin["identity"]: (pin["location"], pin["state"])
            for pin in json.loads(lockfile.read_bytes())["pins"]
        }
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
            except (FileNotFoundError, BlockingIOError):
                continue
            except (OSError, ValueError, KeyError, TypeError, subprocess.CalledProcessError) as error:
                if os.path.lexists(destination):
                    return
                print(f"Skipping package seed {seed}: {error}", file=sys.stderr)

    for seed in sorted(agent_root.parent.glob("Easydict-*/SourcePackages")):
        if seed.parent == agent_root or seed.is_symlink() or not seed.is_dir():
            continue
        try:
            if _clone_and_publish(seed, derived_data, destination, pins, libc):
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


def _has_valid_seed(directory: Path) -> bool:
    sp = directory / "SourcePackages"
    state = sp / "workspace-state.json"
    return not directory.is_symlink() and not sp.is_symlink() and state.is_file()


def _cleanup_leftover_staging(agent_root: Path, agent_resolved: Path) -> None:
    for entry in sorted(agent_root.iterdir()):
        if not entry.name.startswith(PRUNE_STAGE_PREFIX) or entry.is_symlink() or not entry.is_dir():
            continue
        if entry.resolve().parent != agent_resolved:
            continue
        try:
            with checkout_lock(entry, seed=False):
                shutil.rmtree(entry)
        except (OSError, BlockingIOError):
            continue


def prune_derived_data(
    agent_root: Path,
    repo_root: Path,
    *,
    current_directory: Path | None = None,
    max_age_days: float = 3.0,
    now: float | None = None,
) -> list[str]:
    """Prune orphaned or idle agent DerivedData directories safely."""
    if max_age_days <= 0 or not agent_root.is_dir() or agent_root.is_symlink():
        return []

    agent_resolved = agent_root.resolve()
    _cleanup_leftover_staging(agent_root, agent_resolved)

    current_resolved = current_directory.resolve() if current_directory is not None else None
    active_names = _active_worktree_names(repo_root)
    now_ts = time.time() if now is None else now
    cutoff = now_ts - max_age_days * 86400.0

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

        last_used = _last_used_timestamp(entry)
        reason = None
        if active_names is not None and entry.name not in active_names:
            reason = "orphaned worktree"
        elif last_used < cutoff:
            age_label = int(max_age_days) if float(max_age_days).is_integer() else max_age_days
            reason = f"idle > {age_label}d"

        if reason is not None:
            candidates.append((entry, reason, last_used))
        else:
            kept_peers.append(entry)

    if not candidates:
        return []

    has_kept_seed = current_directory is not None and _has_valid_seed(current_directory)
    if not has_kept_seed:
        has_kept_seed = any(_has_valid_seed(peer) for peer in kept_peers)
    if not has_kept_seed and agent_root.parent.is_dir():
        for ide_dir in sorted(agent_root.parent.glob("Easydict-*")):
            if ide_dir != agent_root and _has_valid_seed(ide_dir):
                has_kept_seed = True
                break

    spared: Path | None = None
    if not has_kept_seed:
        seed_candidates = [(entry, last_used) for entry, _, last_used in candidates if _has_valid_seed(entry)]
        if seed_candidates:
            spared = max(seed_candidates, key=lambda item: item[1])[0]

    pruned: list[str] = []
    for entry, reason, _ in candidates:
        if entry == spared:
            continue
        try:
            with checkout_lock(entry, seed=False):
                staged = agent_root / f"{PRUNE_STAGE_PREFIX}{entry.name}-{os.getpid()}"
                os.rename(entry, staged)
                shutil.rmtree(staged)
            print(f"Pruned agent DerivedData ({reason}): {entry.name}", flush=True)
            pruned.append(entry.name)
        except BlockingIOError:
            continue
        except OSError as error:
            print(f"Warning: failed to prune {entry.name}: {error}", file=sys.stderr)
    return pruned


if __name__ == "__main__":
    derived_data, agent_root, lockfile = map(Path, sys.argv[1:])
    derived_data.mkdir(parents=True, exist_ok=True)
    with checkout_lock(derived_data):
        prewarm(derived_data.resolve(), agent_root, lockfile)
