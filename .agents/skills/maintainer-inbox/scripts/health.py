"""Read-only local diagnostics. Run with Python 3.11+ from trusted dev."""
from contextlib import closing
from datetime import datetime
import fcntl
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import time
import tomllib

import inbox
import workflow
from webhook_listener import authorized_event_thread
from maintenance_time import mode


def deployment():
    root = inbox.ROOT
    config = json.loads((root / "relay.json").read_text())
    schedules = {}
    rules = {}
    for path in (Path.home() / ".codex/automations").glob("*/automation.toml"):
        with path.open("rb") as handle:
            task = tomllib.load(handle)
        if path.parent.name == config["automation"]:
            role = "main"
        elif path.parent.name == config.get("dailyAutomation"):
            role = "daily"
        else:
            continue
        rules[role] = task
        expected = config.get("scheduledThread" if role == "main" else "dailyThread")
        schedules.setdefault(role, []).append(dict(active=task.get("status") == "ACTIVE",
                                                   bound=bool(expected) and task.get("target_thread_id") == expected,
                                                   rule=task.get("rrule")))
    event_bound = False
    if "main" in rules and "daily" in rules:
        try:
            event_bound = bool(authorized_event_thread(config, rules["main"], rules["daily"]))
        except (KeyError, ValueError, TypeError, AttributeError):
            pass
    launch = subprocess.run(["launchctl", "print", f"gui/{os.getuid()}/com.easydict.inbox.webhook"],
                            capture_output=True, text=True, timeout=5)
    scripts = ("branch_update check_bot comment_bot conflict coordination inbox issue_quality maintenance_time "
               "repair reviewer_invites webhook_listener webhook_relay workflow").split()
    drift = []
    for name in scripts:
        installed = root / "listener" / (name + ".py")
        if not installed.is_file() or installed.read_bytes() != Path(__file__).with_name(installed.name).read_bytes():
            drift.append(installed.name)
    return dict(enabled=config["enabled"], eventBound=event_bound, schedules=schedules, missing=sorted({"main", "daily"} - schedules.keys()),
                running=launch.returncode == 0 and "state = running" in launch.stdout, drift=drift)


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
    intro, review = [], []
    for n, raw in db.execute("SELECT number,item_json FROM items WHERE state='OPEN' ORDER BY number"):
        item = json.loads(raw)
        if inbox.protected(db, item):
            continue
        if inbox.missing_intro(item):
            intro.append(n)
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
    return dict(patrolSeconds=int(now - patrol["started"]) if patrol else None, activeTasks=tasks,
                webhookCount=len(pending.get("ids", [])), retryDue=pending.get("after", now+1) <= now,
                lastAck=verified.get("at"), uncertain=sorted(set(uncertain)), lastBotReceipt=max(replies, default=None),
                **workflow.audit(db)["classification"], missingIntro=intro, needsAssessment=len(review))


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
    result = dict(mode=mode(), deployment=deployment())
    try:
        result["ledger"] = read_ledger(inbox.ROOT)
    except (OSError, sqlite3.Error) as exc:
        result.update(ledger=None, error=getattr(exc, "sqlite_errorname", type(exc).__name__), detail=str(exc))
    print(json.dumps(result, indent=2))
    raise SystemExit(int(result["ledger"] is None))
