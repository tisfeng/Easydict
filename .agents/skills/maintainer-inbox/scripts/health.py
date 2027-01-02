"""Read-only local diagnostics. Run with Python 3.11+ from trusted dev."""
import argparse
from contextlib import closing
from datetime import datetime
import fcntl
import json
import os
import re
from pathlib import Path
import sqlite3
import subprocess
import time
import tomllib

import inbox
import workflow
from webhook_listener import LISTENER_FILES, authorized_event_thread, listener_version
from maintenance_time import mode


def deployment(repo=None):
    root = inbox.ROOT
    relay_path = root / "relay.json"
    launch = subprocess.run(["launchctl", "print", f"gui/{os.getuid()}/com.easydict.inbox.webhook"],
                            capture_output=True, text=True, timeout=5)
    directory = Path(__file__).resolve().parent
    drift = []
    checkout = []
    repository = repo or directory
    tree = subprocess.check_output(["git", "rev-parse", "refs/heads/dev:.agents/skills/maintainer-inbox"],
                                   cwd=repository, text=True).strip()
    tracked = subprocess.check_output(["git", "ls-tree", "--full-tree", "--name-only", tree + ":scripts"],
                                      cwd=repository, text=True).splitlines()
    extras = sorted(p.name for p in (root / "listener").glob("*.py") if p.name not in LISTENER_FILES)
    for name in LISTENER_FILES:
        if name not in tracked:
            checkout.append(name)
            drift.append(name)
            continue
        installed = root / "listener" / name
        expected = subprocess.check_output(["git", "show", f"{tree}:scripts/{name}"], cwd=repository)
        if not (directory / name).is_file() or (directory / name).read_bytes() != expected:
            checkout.append(name)
        if installed.is_symlink() or not installed.is_file() or installed.read_bytes() != expected:
            drift.append(name)
    match = re.search(r"^\s*pid = (\d+)$", launch.stdout, re.M)
    pid = int(match[1]) if match else None
    try:
        receipt = json.loads((root / "listener.lock").read_text())
    except (OSError, ValueError):
        receipt = None
    running = launch.returncode == 0 and "state = running" in launch.stdout
    loaded = bool(running and pid and not drift and isinstance(receipt, dict)
                  and receipt.get("pid") == pid and receipt.get("version") == listener_version(root / "listener"))
    listener = dict(devTree=tree, extraScripts=extras, checkoutDiffersFromDev=checkout, running=running,
                    pid=pid, loaded=loaded, confirmedAt=receipt.get("at") if loaded else None, drift=drift)
    if not relay_path.is_file():
        return dict(configured=False, enabled=False, eventBound=False, schedules={}, missing=[],
                    legacyScheduledActive=[], **listener)
    config = json.loads(relay_path.read_text())
    schedules = {}
    legacy_active = []
    daily_id = config.get("dailyAutomation")
    legacy_id = config.get("automation")
    automations_dir = Path.home() / ".codex/automations"
    if automations_dir.is_dir():
        for path in sorted(automations_dir.glob("*/automation.toml")):
            with path.open("rb") as handle:
                task = tomllib.load(handle)
            if daily_id and path.parent.name == daily_id:
                expected = config.get("dailyThread")
                schedules.setdefault("daily", []).append(dict(
                    active=task.get("status") == "ACTIVE",
                    bound=bool(expected) and task.get("target_thread_id") == expected,
                    rule=task.get("rrule"),
                    trees=[line.split(" = ", 1)[1] for line in task.get("prompt", "").splitlines()
                           if line.startswith("maintainer-inbox dev tree = ")],
                ))
            elif task.get("status") == "ACTIVE":
                rrule = task.get("rrule") or ""
                prompt = task.get("prompt") or ""
                cwds = " ".join(str(c) for c in (task.get("cwds") or []))
                is_easydict = ("maintainer-inbox" in prompt or "Easydict" in prompt
                               or "Easydict" in cwds)
                if (
                    (legacy_id and path.parent.name == legacy_id)
                    or (config.get("scheduledThread") and task.get("target_thread_id") == config.get("scheduledThread"))
                    or ("BYHOUR=3,15" in rrule and is_easydict)
                ):
                    legacy_active.append(dict(
                        id=path.parent.name,
                        rrule=task.get("rrule"),
                        thread=task.get("target_thread_id"),
                    ))
    event_bound = False
    try:
        event_bound = bool(authorized_event_thread(config))
    except (KeyError, ValueError, TypeError, AttributeError):
        pass
    expected_roles = {"daily"} if daily_id else set()
    return dict(configured=True, enabled=config.get("enabled", True), eventBound=event_bound, schedules=schedules,
                missing=sorted(expected_roles - schedules.keys()), legacyScheduledActive=legacy_active,
                **listener)


def ledger(db):
    now = time.time()
    patrol = inbox.kv_get(db, "patrol")
    pending = inbox.kv_get(db, "webhook") or {}
    verified = inbox.kv_get(db, "webhookVerified") or {}
    tasks = {}
    for n in inbox.active_tasks(db):
        task = inbox.current_task(db, n)
        age = int(now - datetime.fromisoformat(task["at"]).timestamp()) if task.get("at") else None
        tasks[n] = dict(step=task.get("step"), seconds=age)
    db = inbox.Report(db)
    review = []
    for n, item in workflow.open_items(db):
        if inbox.attention(db, item) in ("human-review", "owner-review"):
            review.append(n)
    uncertain = [n for n, in db.execute("SELECT number FROM items WHERE inflight_token IS NOT NULL "
                                       "UNION SELECT number FROM actions WHERE status='uncertain'")]
    replies = []
    for raw, in db.execute("SELECT record_json FROM actions WHERE status='done'"):
        record = json.loads(raw)
        if record.get("verifiedAt") and record.get("receipt") and record["action"].get("sender") == inbox.comment_bot.SLUG:
            replies.append((record["verifiedAt"], record["receipt"]))
    for raw, in db.execute("SELECT value FROM kv WHERE key GLOB 'outreach:*'"):
        record = json.loads(raw)
        if record["status"] == "pending":
            uncertain.append(record["number"])
        elif record["status"] == "verified" and record.get("url"):
            replies.append((record["at"], record["url"]))
    audit = workflow.audit(db)
    security = workflow.security_alerts.status(db)
    return dict(activity=workflow.nightly.activity(db), recovery=workflow.recovery.status(db, now),
                security=dict(checked=security.get("checked"), errors=security.get("errors"),
                              analysis=security.get("analysis"), open=len(security["alerts"]),
                              tasks=len(security["tasks"])),
                conflictReady=[v["number"] for v in audit["conflictReady"]],
                conflictAlerts=[v["number"] for v in audit["conflictAlerts"]],
                schedule=workflow.patrol_status(db), patrolSeconds=int(now - patrol["started"]) if patrol else None, activeTasks=tasks,
                webhookCount=len(pending.get("ids", [])), retryDue=pending.get("after", now+1) <= now,
                lastAck=verified.get("at"), uncertain=sorted(set(uncertain)), lastBotReceipt=max(replies, default=None),
                **audit["classification"], needsAssessment=len(review))


def read_ledger(root):
    path = (root / "inbox.sqlite3").as_uri() + "?mode=ro"
    for delay in (0, 0.15, 0.45):
        time.sleep(delay)
        try:
            # Observe contention without keeping a shared application lock during diagnostics.
            with (root / "lock").open("rb") as lock:
                try:
                    fcntl.flock(lock, fcntl.LOCK_SH | fcntl.LOCK_NB)
                    busy = False
                except BlockingIOError:
                    busy = True
            with closing(sqlite3.connect(path, uri=True, timeout=1)) as db:
                db.execute("BEGIN")
                return dict(ledger(db), lockBusy=busy)
        except sqlite3.OperationalError as exc:
            if getattr(exc, "sqlite_errorcode", 0) & 255 not in (
                    sqlite3.SQLITE_BUSY, sqlite3.SQLITE_LOCKED, sqlite3.SQLITE_CANTOPEN):
                raise
            error = exc
    raise error


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--deployment", type=Path, metavar="REPO", help="Check deployment only from a dev export")
    args = parser.parse_args()
    if args.deployment:
        print(json.dumps(deployment(args.deployment), indent=2))
        raise SystemExit
    result = dict(mode=mode(), deployment=deployment())
    try:
        result["ledger"] = read_ledger(inbox.ROOT)
    except (OSError, sqlite3.Error) as exc:
        result.update(ledger=None, error=getattr(exc, "sqlite_errorname", type(exc).__name__), detail=str(exc))
    print(json.dumps(result, indent=2))
    raise SystemExit(int(result["ledger"] is None))
