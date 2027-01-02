"""Install reviewed dev listener files and verify both desktop schedule receipts."""
import argparse
from contextlib import closing
import fcntl
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import tempfile
import time

import health
import inbox
from webhook_listener import HANDOFF_TIMEOUT, request
from webhook_relay import VERSION

SKILL = Path(__file__).resolve().parents[1]
PREFIX = "maintainer-inbox dev tree = "


def git(*args):
    return subprocess.check_output(["git", *args], cwd=SKILL).decode().strip()


def trusted_tree(commit):
    if (git("rev-parse", "--verify", "refs/heads/dev") != commit or git("rev-parse", "HEAD") != commit
            or git("status", "--porcelain", "--", ".")):
        raise SystemExit("Use a clean maintainer-inbox on the reviewed local dev commit")
    return git("rev-parse", "HEAD:./")


def check_tasks(state, tree):
    if state.get("enabled") is not True or not state.get("eventBound") or state.get("missing"):
        raise SystemExit("Check listener authorization and thread bindings in relay.json")
    for role, tasks in state.get("schedules", {}).items():
        if role != "daily":
            continue
        if len(tasks) != 1 or not tasks[0]["active"] or not tasks[0]["bound"] or not tasks[0]["rule"]:
            raise SystemExit(f"Check {role} schedule without changing its authorization")
        if tasks[0]["trees"] != [tree]:
            raise SystemExit(f"Sync {role} via automation_update with one line: {PREFIX}{tree}")


def replace(path, data):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as tmp:
        tmp.write(data)
    try:
        os.replace(tmp.name, path)
    finally:
        Path(tmp.name).unlink(missing_ok=True)


def busy(db, now):
    # The listener releases the DB lock before waiting for the queue subprocess.
    status = inbox.kv_get(db, "dispatchStatus") or {}
    return bool(inbox.kv_get(db, "patrol") or (inbox.kv_get(db, "webhook") or {}).get("completed")
                or (status.get("state") == "sending" and now - status["at"] <= HANDOFF_TIMEOUT))


def install(commit):
    root = inbox.ROOT
    target = root / "listener"
    if target.is_symlink() or not target.is_dir():
        raise SystemExit("Invalid listener directory")
    with (root / "lock").open("rb") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        with closing(sqlite3.connect((root / "inbox.sqlite3").as_uri() + "?mode=ro", uri=True)) as db:
            if busy(db, time.time()):
                raise SystemExit("Busy: wait for patrol and acknowledgement before retrying")
        tree = trusted_tree(commit)
        state = health.deployment()
        check_tasks(state, tree)
        if state["loaded"]:
            return
        files = state["drift"]
        backup = Path(tempfile.mkdtemp(prefix="listener.before-", dir=root))
        for name in files:
            path = target / name
            if name in ("branch_sync.py", "nightly.py") and not path.is_symlink() and not path.exists():
                continue  # First installation of the reviewed listener dependency.
            if path.is_symlink() or not path.is_file():
                raise SystemExit("Only update an existing regular listener file: " + name)
            (backup / name).write_bytes(path.read_bytes())
        print(json.dumps(dict(backup=str(backup), files=files, oldPid=state["pid"])), flush=True)
        try:
            for name in files:
                data = subprocess.check_output(["git", "show", f"{commit}:./scripts/{name}"], cwd=SKILL)
                replace(target / name, data)
            trusted_tree(commit)
            subprocess.run(["launchctl", "kickstart", "-k", f"gui/{os.getuid()}/com.easydict.inbox.webhook"],
                           check=True, timeout=15)
        except BaseException:
            for name in files:
                if (backup / name).exists():
                    replace(target / name, (backup / name).read_bytes())
                else:
                    (target / name).unlink(missing_ok=True)
            raise


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("commit", help="full reviewed local dev SHA")
    parser.add_argument("--apply", action="store_true")
    args = parser.parse_args()
    os.umask(0o077)
    tree = trusted_tree(args.commit)
    current = health.deployment()
    check_tasks(current, tree)
    if args.apply:
        config = json.loads((inbox.ROOT / "relay.json").read_text())
        receipt = request(config, "pull", {"lookup": []})
        if not isinstance(receipt, dict) or receipt.get("version") != VERSION:
            raise SystemExit("Check the deployed relay version before installing the listener")
    if args.apply and not current["loaded"]:
        install(args.commit)
    deadline = time.monotonic() + (90 if args.apply else 0)
    while True:
        state = health.deployment()
        check_tasks(state, tree)
        if state["loaded"]:
            trusted_tree(args.commit)
            print(json.dumps(dict(commit=args.commit, tree=tree, deployment=state)))
            return
        if time.monotonic() >= deadline:
            raise SystemExit("Listener not confirmed: inspect health and listener logs before retrying")
        time.sleep(2)


if __name__ == "__main__":
    main()
