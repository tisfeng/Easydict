"""Read-only local diagnostics. Run with Python 3.11+ from trusted dev."""
from contextlib import closing
from datetime import datetime
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import time
import tomllib

import inbox
from maintenance_time import mode


def deployment():
    root = inbox.ROOT
    config = json.loads((root / "relay.json").read_text())
    schedules = {}
    for path in (Path.home() / ".codex/automations").glob("*/automation.toml"):
        with path.open("rb") as handle:
            task = tomllib.load(handle)
        if path.parent.name == config["automation"]:
            role = "main"
        elif task.get("name") == "Easydict · 维护收件箱晚报":
            role = "daily"
        else:
            continue
        schedules.setdefault(role, []).append(dict(active=task.get("status") == "ACTIVE",
                                                   bound=task.get("target_thread_id") == config["thread"],
                                                   rule=task.get("rrule")))
    launch = subprocess.run(["launchctl", "print", f"gui/{os.getuid()}/com.easydict.inbox.webhook"],
                            capture_output=True, text=True, timeout=5)
    scripts = ("branch_update check_bot comment_bot conflict coordination inbox maintenance_time "
               "reviewer_invites webhook_listener webhook_relay workflow").split()
    drift = []
    for name in scripts:
        installed = root / "listener" / (name + ".py")
        if not installed.is_file() or installed.read_bytes() != Path(__file__).with_name(installed.name).read_bytes():
            drift.append(installed.name)
    return dict(enabled=config["enabled"], schedules=schedules, missing=sorted({"main", "daily"} - schedules.keys()),
                running=launch.returncode == 0 and "state = running" in launch.stdout, drift=drift)


def ledger(db):
    now = time.time()
    patrol = inbox.kv_get(db, "patrol")
    pending = inbox.kv_get(db, "webhook") or {}
    verified = inbox.kv_get(db, "webhookVerified") or {}
    tasks = {}
    for n in inbox.active_tasks(db):
        task = inbox.kv_get(db, f"task:{n}", {})
        age = int(now - datetime.fromisoformat(task["at"]).timestamp()) if task.get("at") else None
        tasks[n] = dict(step=task.get("step"), seconds=age)
    missing, conflicts, intro, review = [], [], [], []
    for n, raw in db.execute("SELECT number,item_json FROM items WHERE state='OPEN' ORDER BY number"):
        item = json.loads(raw)
        if inbox.protected(db, item):
            continue
        states = inbox.ISSUE if item["kind"] == "issue" else inbox.PR
        labels = states.intersection(label["name"] for label in item["labels"])
        if not labels:
            missing.append(n)
        elif len(labels) > 1:
            conflicts.append(n)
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
                missingStatus=missing, conflictingStatus=conflicts, missingIntro=intro, needsAssessment=len(review))


if __name__ == "__main__":
    path = (inbox.ROOT / "inbox.sqlite3").as_uri()
    with closing(sqlite3.connect(path + "?mode=ro", uri=True)) as db:
        db.execute("BEGIN")
        print(json.dumps(dict(mode=mode(), deployment=deployment(), ledger=ledger(db)), indent=2))
