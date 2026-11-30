#!/usr/bin/env python3
"""Seed a new Xcode SourcePackages directory from matching local SwiftPM revisions."""

import ctypes
import fcntl
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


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


def prewarm(derived_data, agent_root, lockfile):
    destination = derived_data / "SourcePackages"
    if destination.exists():
        return
    try:
        pins = {
            pin["identity"]: (pin["location"], pin["state"])
            for pin in json.loads(lockfile.read_bytes())["pins"]
        }
    except (OSError, ValueError, KeyError, TypeError) as error:
        print(f"Cannot match package revisions: {error}. Xcode will resolve dependencies.", file=sys.stderr)
        return
    candidates = sorted(agent_root.glob("*/SourcePackages"))
    candidates.extend(sorted(agent_root.parent.glob("Easydict-*/SourcePackages")))
    libc = ctypes.CDLL(None, use_errno=True)
    for seed in candidates:
        try:
            # SwiftPM's Git config contains unquoted URLs; let Git create these if quoting is needed.
            paths = str(seed) + str(seed.resolve()) + str(destination)
            if any(character in paths for character in '"\\#;\n\r\t'):
                continue
            if not matches_lockfile(seed, pins):
                continue
            with tempfile.TemporaryDirectory(dir=derived_data, prefix=".prewarm-") as temp:
                clone = Path(temp) / "SourcePackages"
                # cp -c silently falls back to a full copy on incompatible volumes.
                filesystem_call(libc.clonefile, seed / "workspace-state.json", Path(temp) / "probe", 0)
                subprocess.run(["/bin/cp", "-cR", seed.resolve(), clone], check=True)
                if not matches_lockfile(clone, pins, verify_checkout=True):
                    continue
                relocate(clone, seed, destination)
                # RENAME_EXCL also protects a newly-created, still-empty Xcode directory.
                rename_excl = 0x00000004
                filesystem_call(libc.renamex_np, clone, destination, rename_excl)
                print(f"Prewarmed SourcePackages from {seed}", flush=True)
                return
        except (OSError, ValueError, KeyError, TypeError, subprocess.CalledProcessError) as error:
            if destination.exists():
                return
            print(f"Skipping package seed {seed}: {error}", file=sys.stderr)
    print("No matching package seed. Xcode will resolve dependencies.", flush=True)


if __name__ == "__main__":
    derived_data, agent_root, lockfile = map(Path, sys.argv[1:])
    # Serialize publication for this destination. A directory lock disappears on process exit.
    descriptor = os.open(derived_data, os.O_RDONLY)
    try:
        fcntl.flock(descriptor, fcntl.LOCK_EX)
        prewarm(derived_data.resolve(), agent_root, lockfile)
    finally:
        os.close(descriptor)
