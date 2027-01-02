"""Durable local routing. Only the listener writes incoming deliveries."""
import re
import sqlite3
from contextlib import closing
from pathlib import Path
from datetime import datetime
import time

import inbox as core
from inbox import kv_get, kv_put
from maintenance_time import shanghai_day
from webhook_relay import SECURITY


def comments(item):
    yield from item.get("comments", [])
    yield from item.get("reviews", [])
    for thread in item.get("reviewThreads", []):
        yield from thread["comments"]


def goal(db, n):
    value = kv_get(db, f"ownerGoal:{n}")
    return bool(value and not value.get("outcome"))


def personal(db, item, now):
    n = item["number"]
    if core.hard_hold(db, item) or core.direct_task_busy(db, item):
        return False

    def owner(user):
        return (user or {}).get("login", "").lower() == "tisfeng"

    if (owner(item.get("author")) or goal(db, n)
            or any(map(owner, item.get("assignees", {}).get("nodes", [])))
            or any(owner(r.get("requestedReviewer")) for r in item.get("reviewRequests", {}).get("nodes", []))):
        return True
    old = core.get_item(db, n) or {}
    previous = {c["id"]: c["body"] for c in comments(old)}
    mention = re.compile(r"(?<![\w-])@tisfeng(?![\w-])", re.I)
    if item.get("body") != old.get("body") and mention.search(item.get("body") or ""):
        return True
    for c in comments(item):
        author = c.get("author") or {}
        if author.get("__typename") == "Bot":
            continue
        if owner(author) and datetime.fromisoformat(c["updatedAt"].replace("Z", "+00:00")).timestamp() >= now - 30 * 86400:
            return True
        if previous.get(c["id"]) != c["body"] and mention.search(c["body"] or ""):
            return True
    return False


def urgent(events):
    for event in events & SECURITY:
        path = "dependabot" if event == "dependabot_alert" else "code-scanning"
        page = 1
        while True:
            alerts = core.api(f"repos/{core.REPO}/{path}/alerts?state=open&per_page=100&page={page}")
            if any((a.get("security_advisory") or {}).get("severity") in ("critical", "high")
                   or (a.get("rule") or {}).get("security_severity_level") in ("critical", "high") for a in alerts):
                return True
            if len(alerts) < 100:
                break
            page += 1
    return False


def count(db, key, amount=1):
    name = "activity:" + shanghai_day()
    stats = kv_get(db, name, {})
    stats[key] = stats.get(key, 0) + amount
    kv_put(db, name, stats)


def enqueue(db, rows, items, security, now):
    queue = kv_get(db, "nightQueue", {})
    fast = {n for n, item in items.items() if personal(db, item, now)}
    for row in rows:
        if row["id"] in queue or row["event"] == "ping":
            continue
        numbers = row["numbers"]
        if row["event"] == "check_suite":
            numbers = [n for n in numbers if n in items and items[n]["kind"] == "pullRequest"
                       and (goal(db, n) or not (old := core.get_item(db, n))
                            or old["kind"] != "pullRequest" or core.pr_signal(old) != core.pr_signal(items[n]))]
            if not numbers:
                count(db, "unchangedCI")
                continue
            row = dict(row, numbers=numbers)
        targets = [0] if row["event"] in SECURITY and security else sorted(fast.intersection(numbers))
        queue[row["id"]] = dict(row, fast=targets, at=now)
        count(db, "priority" if targets else "deferred")
    kv_put(db, "nightQueue", queue)
    kv_put(db, "relayAck", [r["id"] for r in rows])
    return fast


def priority_rows(db):
    queue = kv_get(db, "nightQueue", {})
    priority = {n for row in queue.values() for n in row["fast"] if n}
    result = []
    for row in queue.values():
        if row.get("retry", 0) > time.time():
            continue
        targets = sorted(priority.intersection(row["numbers"])) or row["fast"]
        if targets:
            result.append(dict(row, numbers=targets))
            if len(result) == 500:
                break
    return result


def finish(db, ids, numbers=None, errors=None):
    queue = kv_get(db, "nightQueue", {})
    for key in ids:
        row = queue.get(key)
        if row and row["event"] in SECURITY and errors:
            source = "dependabot" if row["event"] == "dependabot_alert" else "code-scanning"
            if any(k.split(":")[0] == source for k in errors):
                row.update(fast=[0], retry=time.time() + 3600)
                continue
        if row and numbers is not None:
            row["numbers"] = sorted(set(row["numbers"]).difference(numbers))
            row["fast"] = sorted(set(row["fast"]).difference(numbers))
            if row["numbers"]:
                continue
        queue.pop(key, None)
    kv_put(db, "nightQueue", queue)


def covered(db, now):
    return kv_get(db, "lastNightDay", kv_get(db, "lastFullDay")) == shanghai_day(now)


def budget(db):
    return kv_get(db, "ordinary:" + shanghai_day(), [])


def thread_tokens(thread):
    path = Path.home() / ".codex/state_5.sqlite"
    try:
        with closing(sqlite3.connect(path.as_uri() + "?mode=ro", uri=True, timeout=0.1)) as state:
            row = state.execute("SELECT tokens_used FROM threads WHERE id=?", (thread,)).fetchone()
            return row[0] if row and type(row[0]) is int else None
    except sqlite3.Error:
        return None


def baseline(db, thread):
    key = "wakeTokens:" + shanghai_day()
    if kv_get(db, key) is None and (value := thread_tokens(thread)) is not None:
        kv_put(db, key, dict(thread=thread, start=value))


def activity(db, *, tokens=False):
    rows = kv_get(db, "nightQueue", {}).values()
    stats = kv_get(db, "activity:" + shanghai_day(), {})
    if tokens and (base := kv_get(db, "wakeTokens:" + shanghai_day())):
        value = thread_tokens(base["thread"])
        if value is not None and value >= base["start"]:
            stats["eventThreadTokenDelta"] = value - base["start"]
    return dict(stats, queued=len(rows),
                oldestHours=max((int((time.time() - r["at"]) / 3600) for r in rows), default=0),
                ordinary=budget(db))
