#!/usr/bin/env python3
"""Seed, lock, and prune Easydict Agent DerivedData directories."""

from __future__ import annotations

import contextlib, ctypes, fcntl, hashlib, json, os, re, shutil, subprocess, sys, tempfile, time
from pathlib import Path

LOCK_FILENAME = ".easydict-build.lock"
META_FILENAME = ".checkout-meta.json"
CHECKOUT_DIR_RE = re.compile(r"-[0-9a-f]{12}$")


def checkout_dir_name(worktree: Path) -> str:
    """Return the checkout-specific DerivedData directory name for a worktree."""
    resolved = str(worktree.resolve())
    home = (os.environ.get("HOME") or str(Path.home())).rstrip("/") + "/"
    slug = (resolved[len(home):] if resolved.startswith(home) else resolved.lstrip("/")).lstrip(".")
    return f"{re.sub(r'[^A-Za-z0-9._-]', '_', slug)[:64]}-{hashlib.sha256(os.fsencode(resolved)).hexdigest()[:12]}"


@contextlib.contextmanager
def checkout_lock(directory: Path, *, seed: bool = False, create: bool = True, touch: bool = True):
    """Acquire an exclusive build lock or shared seed lock on a checkout directory."""
    path = directory / LOCK_FILENAME
    fd = os.open(path, os.O_RDONLY if seed else (os.O_RDWR | (os.O_CREAT if create else 0)), 0o644)
    with os.fdopen(fd, "rb" if seed else "r+b") as handle:
        fcntl.flock(handle, (fcntl.LOCK_SH if seed else fcntl.LOCK_EX) | fcntl.LOCK_NB)
        if not seed and touch:
            os.utime(path, None)
        yield handle


def git_common_dir(repo_root: Path) -> str | None:
    """Return the resolved git common directory path without spawning git."""
    dot_git = repo_root / ".git"
    if dot_git.is_dir():
        return str(dot_git.resolve())
    if not dot_git.is_file() or not dot_git.stat().st_size:
        return None
    line = dot_git.read_text(encoding="utf-8", errors="replace").strip().splitlines()[0]
    if not line.startswith("gitdir:"):
        return None
    gd = Path(line[7:].strip())
    gd = (gd if gd.is_absolute() else repo_root / gd).resolve()
    cd = gd / "commondir"
    return str((gd / rel).resolve()) if cd.is_file() and (rel := cd.read_text(encoding="utf-8", errors="replace").strip()) else str(gd)


def record_checkout_metadata(directory: Path, worktree: Path) -> None:
    """Record worktree and git common directory metadata only when changed."""
    data = json.dumps({"worktree": str(worktree.resolve()), "git_common_dir": git_common_dir(worktree)}) + "\n"
    meta = directory / META_FILENAME
    if not (meta.is_file() and meta.read_text(encoding="utf-8", errors="replace") == data):
        meta.write_text(data, encoding="utf-8")


def resolved_pins(lockfile: Path) -> dict:
    return {p["identity"]: (p["location"], p["state"]) for p in json.loads(lockfile.read_bytes())["pins"]}


def _read_git_head(git_dir: Path) -> str | None:
    try:
        head = (git_dir / "HEAD").read_text(encoding="utf-8").strip()
    except OSError:
        return None
    if not head.startswith("ref: "):
        return head
    ref = head[5:].strip()
    if (rf := git_dir / ref).is_file():
        return rf.read_text(encoding="utf-8").strip()
    if (pf := git_dir / "packed-refs").is_file():
        return next((l.partition(" ")[0] for l in pf.read_text(encoding="utf-8", errors="replace").splitlines() if l and l[0] not in "#^" and l.partition(" ")[2] == ref), None)
    return None


def matches_lockfile(packages: Path, pins: dict, verify_checkout: bool = False) -> bool:
    state = json.loads((packages / "workspace-state.json").read_bytes())["object"]
    checkouts = {}
    for dep in state["dependencies"]:
        ref, cs = dep["packageRef"], dep["state"]["checkoutState"]
        checkouts[ref["identity"]] = (ref["location"], cs)
        git_dir = packages / "checkouts" / dep["subpath"] / ".git"
        if not git_dir.is_dir() or (verify_checkout and _read_git_head(git_dir) != cs["revision"]):
            return False
    return checkouts == pins


def relocate(packages: Path, seed: Path, destination: Path) -> None:
    """Rewrite SwiftPM and Git absolute paths inside a cloned SourcePackages tree."""
    old_paths = sorted({str(seed), str(seed.resolve())}, key=len, reverse=True)
    state_file = packages / "workspace-state.json"
    for path in [state_file, *packages.glob("checkouts/*/.git/config"), *packages.glob("checkouts/*/.git/objects/info/alternates")]:
        if not path.is_file():
            continue
        contents = updated = path.read_text(encoding="utf-8", errors="replace")
        for old in old_paths:
            new = str(destination)
            if path == state_file:
                old, new = json.dumps(old, ensure_ascii=False)[1:-1], json.dumps(new, ensure_ascii=False)[1:-1]
            updated = updated.replace(old + "/", new + "/")
        if updated != contents:
            path.chmod(path.stat().st_mode | 0o200)
            path.write_text(updated, encoding="utf-8")


def _clone_and_publish(seed: Path, derived_data: Path, destination: Path, pins: dict, libc) -> bool:
    if seed.stat().st_dev != derived_data.stat().st_dev or not matches_lockfile(seed, pins, verify_checkout=True):
        return False
    with tempfile.TemporaryDirectory(dir=derived_data, prefix=".prewarm-") as temp:
        if libc.clonefile(os.fsencode(seed / "workspace-state.json"), os.fsencode(Path(temp) / "probe"), 0):
            return False
        clone = Path(temp) / "SourcePackages"
        subprocess.run(["/bin/cp", "-cR", str(seed.resolve()), str(clone)], check=True)
        relocate(clone, seed, destination)
        if os.path.lexists(destination):
            return True
        if libc.renamex_np(os.fsencode(clone), os.fsencode(destination), 0x00000004):
            err = ctypes.get_errno()
            raise OSError(err, os.strerror(err), str(destination))
        print(f"Prewarmed SourcePackages from {seed}", flush=True)
        return True


def prewarm(derived_data: Path, agent_root: Path, lockfile: Path, locked_peer_root: Path | None = None) -> None:
    destination = derived_data.resolve() / "SourcePackages"
    if os.path.lexists(destination):
        print("Reusing existing SourcePackages", flush=True)
        return
    try:
        pins = resolved_pins(lockfile)
    except (OSError, ValueError, KeyError, TypeError) as error:
        print(f"Cannot match package revisions: {error}. Xcode will resolve dependencies.", file=sys.stderr)
        return
    libc = ctypes.CDLL(None, use_errno=True)
    peers = [p / "SourcePackages" for p in sorted(agent_root.iterdir()) if p != derived_data and not p.name.startswith(".") and p.name != "CompilationCache.noindex"] if agent_root.is_dir() else []
    release = sorted(p / "SourcePackages" for p in locked_peer_root.iterdir() if p.is_dir() and not p.name.startswith(".")) if locked_peer_root and locked_peer_root.is_dir() else []
    fallbacks = [s for s in release + sorted(agent_root.parent.glob("Easydict-*/SourcePackages")) if s.parent != agent_root]
    partial = []
    for seed, lock_peer in [*((s, True) for s in peers), *((s, False) for s in fallbacks)]:
        if not seed.is_dir():
            continue
        try:
            with (checkout_lock(seed.parent, seed=True) if lock_peer else contextlib.nullcontext()):
                if seed.resolve() == destination:
                    continue
                if _clone_and_publish(seed, derived_data.resolve(), destination, pins, libc):
                    return
                # Only the release caller holds the shared build-cache lock. Preserve
                # SwiftPM's actual checkout state; Xcode enforces the new lockfile.
                if seed in release:
                    deps = json.loads((seed / "workspace-state.json").read_bytes())["object"]["dependencies"]
                    subset = {d["packageRef"]["identity"]: (d["packageRef"]["location"], d["state"]["checkoutState"]) for d in deps}
                    if subset != pins and all(k in pins and pins[k][0] == item[0] for k, item in subset.items()):
                        count = sum(pins[k] == item for k, item in subset.items())
                        if count:
                            partial.append((count, seed, subset))
        except (FileNotFoundError, BlockingIOError, OSError):
            continue
        except (ValueError, KeyError, TypeError, subprocess.CalledProcessError) as error:
            if os.path.lexists(destination):
                return
            print(f"Skipping package seed {seed}: {error}", file=sys.stderr)
    for count, seed, subset in sorted(partial, reverse=True):
        try:
            if _clone_and_publish(seed, derived_data.resolve(), destination, subset, libc):
                print(f"Partial release cache: {count}/{len(pins)} locked packages; SwiftPM will resolve remaining pins.", flush=True)
                return
        except (OSError, ValueError, KeyError, TypeError, subprocess.CalledProcessError) as error:
            print(f"Skipping partial release seed {seed}: {error}", file=sys.stderr)
    print("No matching package seed. Xcode will resolve dependencies.", flush=True)


def _active_worktree_names(repo_root: Path) -> set[str] | None:
    if not (common_str := git_common_dir(repo_root)):
        return None
    common = Path(common_str)
    names = {checkout_dir_name(common.parent)} if common.name == ".git" and (common.parent / ".git").exists() else set()
    for gd in (common / "worktrees").glob("*/gitdir"):
        with contextlib.suppress(OSError):
            raw = gd.read_text(encoding="utf-8", errors="replace").strip()
            wt = (Path(raw) if Path(raw).is_absolute() else gd.parent / raw).parent
            if wt.exists():
                names.add(checkout_dir_name(wt))
    return names | {"release-" + name for name in names} or None


def prune_derived_data(
    agent_root: Path, repo_root: Path, *, current_directory: Path | None = None,
    max_age_days: float = 3.0, now: float | None = None, lockfile: Path | None = None, throttle_seconds: float = 0.0,
) -> list[str]:
    """Prune orphaned or idle agent DerivedData directories."""
    if max_age_days <= 0 or not agent_root.is_dir():
        return []
    now_ts = time.time() if now is None else now
    stamp = agent_root / ".last-prune"
    if throttle_seconds > 0 and stamp.exists() and now_ts - stamp.stat().st_mtime < throttle_seconds:
        return []
    cur_res = current_directory.resolve() if current_directory else None
    common_dir, active_names = git_common_dir(repo_root), _active_worktree_names(repo_root)
    try:
        wanted = resolved_pins(lockfile) if lockfile else None
    except (OSError, ValueError, KeyError, TypeError):
        wanted = None

    def valid_seed(d: Path) -> bool:
        sp = d / "SourcePackages"
        if not (sp / "workspace-state.json").is_file():
            return False
        try:
            return wanted is None or matches_lockfile(sp, wanted, verify_checkout=False)
        except (OSError, ValueError, KeyError, TypeError):
            return False

    candidates, kept_peers = [], []
    cutoff, age_label = now_ts - max_age_days * 86400.0, (int(max_age_days) if float(max_age_days).is_integer() else max_age_days)
    for entry in sorted(agent_root.iterdir()):
        if not entry.is_dir() or entry.name.startswith(".") or entry.name == "CompilationCache.noindex":
            continue
        if not (entry / LOCK_FILENAME).is_file():
            continue
        if (cur_res and entry.resolve() == cur_res) or not CHECKOUT_DIR_RE.search(entry.name):
            kept_peers.append(entry)
            continue
        last_used = (entry / LOCK_FILENAME).lstat().st_mtime
        try:
            meta = json.loads((entry / META_FILENAME).read_text(encoding="utf-8"))
        except (OSError, ValueError):
            meta = None
        ec, ew = (meta.get("git_common_dir"), meta.get("worktree")) if isinstance(meta, dict) else (None, None)
        if (common_dir and ec == common_dir and active_names and entry.name not in active_names) or (isinstance(ew, str) and ew and ec != common_dir and not Path(ew).exists()):
            reason = "orphaned worktree"
        else:
            reason = f"idle > {age_label}d" if last_used < cutoff else None
        (candidates.append((entry, reason, last_used)) if reason else kept_peers.append(entry))

    pruned: list[str] = []
    if candidates:
        has_seed = any(valid_seed(p) for p in kept_peers) or (agent_root.parent.is_dir() and any(valid_seed(d) for d in sorted(agent_root.parent.glob("Easydict-*")) if d != agent_root))
        spared = None if has_seed else next((e for e, _, _ in sorted(candidates, key=lambda x: x[2], reverse=True) if valid_seed(e)), None)
        for entry, reason, _ in candidates:
            if entry == spared:
                continue
            try:
                with checkout_lock(entry, create=False, touch=False):
                    shutil.rmtree(entry)
                print(f"Pruned agent DerivedData ({reason}): {entry.name}", flush=True)
                pruned.append(entry.name)
            except (FileNotFoundError, BlockingIOError):
                continue
            except OSError as error:
                print(f"Warning: failed to prune {entry.name}: {error}", file=sys.stderr)
    with contextlib.suppress(OSError):
        stamp.touch()
        if now is not None:
            os.utime(stamp, (now_ts, now_ts))
    return pruned


if __name__ == "__main__":
    if not (3 <= len(sys.argv[1:]) <= 4):
        print("Usage: xcode_packages.py <derived_data> <agent_root> <lockfile> [locked_peer_root]", file=sys.stderr)
        sys.exit(2)
    dd, ar, lf, *lpr = map(Path, sys.argv[1:])
    dd.mkdir(parents=True, exist_ok=True)
    with checkout_lock(dd):
        prewarm(dd.resolve(), ar, lf, *lpr)
