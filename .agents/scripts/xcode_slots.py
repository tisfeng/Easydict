"""Per-macOS-user admission for Easydict builds across checkouts and task sources."""

from __future__ import annotations

import fcntl
import os
import pwd
import sys
import time
from pathlib import Path

BUILD_LIMIT = 4

# Use the account directory even for tests that substitute HOME or TMPDIR.
ROOT = Path(pwd.getpwuid(os.getuid()).pw_dir) / "Library/Application Support/Easydict-Maintainer/builds"


def acquire(directory: Path = ROOT):
    """Return a locked file. Close it only after the build (including inherited copies) exits."""
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    # Only the next waiter polls. Other processes sleep in the kernel, without PID files or leases.
    with (directory / "admission").open("a+b") as gate:
        try:
            fcntl.flock(gate, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            print("Waiting for the Easydict build queue…", file=sys.stderr, flush=True)
            fcntl.flock(gate, fcntl.LOCK_EX)
        waiting = False
        while True:
            for number in range(1, BUILD_LIMIT + 1):
                slot = (directory / f"slot-{number}").open("a+b")
                try:
                    fcntl.flock(slot, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    slot.close()
                    continue
                print(f"Easydict build slot {number}/{BUILD_LIMIT} acquired.", file=sys.stderr, flush=True)
                return slot
            if not waiting:
                print(f"All {BUILD_LIMIT} Easydict build slots are busy. Waiting…", file=sys.stderr, flush=True)
                waiting = True
            time.sleep(0.5)


def job_options(args: list[str]) -> list[str]:
    jobs = [i for i, arg in enumerate(args) if arg.startswith("-jobs")]
    if not jobs:
        return ["-jobs", "2"]
    i = jobs[0]
    if len(jobs) != 1 or args[i] != "-jobs" or args[i + 1:i + 2] not in (["1"], ["2"]):
        raise ValueError("Use a single -jobs 1 or -jobs 2, or omit it for the default of 2.")
    return []
