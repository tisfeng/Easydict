"""Durable local routing. Only the listener writes incoming deliveries."""
import json
import re
import subprocess
from uuid import UUID, uuid5
import sqlite3
from contextlib import closing
from pathlib import Path
from datetime import date, datetime, timedelta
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


def mentions(text):
    text = re.sub(r"(?ms)^[ \t]*(?:\x60{3}|~{3}).*?(?:^[ \t]*(?:\x60{3}|~{3})[^\n]*|\Z)", "", text or "")
    text = re.sub(r"(?m)^\s*>.*$|\x60[^\x60]*\x60|<!--[\s\S]*?-->", "", text)
    return bool(re.search(r"(?<![\w\\-])@tisfeng(?![\w-])", text, re.I))


def personal(db, item, now, *, new_mentions=True):
    n = item["number"]
    if core.hard_hold(db, item) or core.direct_task_busy(db, item):
        return False

    def owner(user):
        return (user or {}).get("login", "").lower() == "tisfeng"

    if (owner(item.get("author")) or goal(db, n)
            or any(map(owner, item.get("assignees", {}).get("nodes", [])))
            or any(owner(r.get("requestedReviewer")) for r in item.get("reviewRequests", {}).get("nodes", []))):
        return True
    if new_mentions:
        old = core.get_item(db, n) or {}
        previous = {c["id"]: c["body"] for c in comments(old)}
        if mentions(item.get("body")) and not mentions(old.get("body")):
            return True
    for c in comments(item):
        author = c.get("author") or {}
        if author.get("__typename") == "Bot":
            continue
        if owner(author) and datetime.fromisoformat(c["updatedAt"].replace("Z", "+00:00")).timestamp() >= now - 30 * 86400:
            return True
        if new_mentions and mentions(c.get("body")) and not mentions(previous.get(c["id"])):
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


def receive(db, rows, now):
    # Stage before any API call. A repeated relay acknowledgement is harmless.
    pending = kv_get(db, "routePending", {})
    seen = kv_get(db, "recentDeliveries", {})
    for row in rows:
        if row["id"] in seen:
            count(db, "replayed")
            continue
        seen[row["id"]] = now
        if row["event"] == "ping":
            continue
        count(db, "received", max(1, len(row["numbers"])))
        if len(row["numbers"]) > 1:
            for number in row["numbers"]:
                key = str(uuid5(UUID(row["id"]), str(number)))
                pending.setdefault(key, dict(row, id=key, delivery=row["id"], numbers=[number], at=now))
        else:
            pending.setdefault(row["id"], dict(row, at=now))
    kv_put(db, "routePending", pending)
    # Same transaction as routePending. An interrupted fetch still owns its retries.
    kv_put(db, "recentDeliveries", dict(sorted(seen.items(), key=lambda pair: pair[1])[-2048:]))
    kv_put(db, "relayAck", [r["id"] for r in rows])


def route_items(numbers):
    found, failed = {}, set()
    for start in range(0, len(numbers), 4):
        group = numbers[start:start + 4]
        try:
            found.update(core.fetch_many(group, routing=True)[0])
        except (core.ApiError, OSError, subprocess.TimeoutExpired) as exc:
            if not isinstance(exc, core.ApiError) or exc.status in (None, 401, 403, 429) or exc.status >= 500:
                failed.update(numbers[start:])
                break
            if len(group) == 1:
                failed.update(group)
                continue
            for n in group:
                try:
                    found.update(core.fetch_many([n], routing=True)[0])
                except (core.ApiError, OSError, subprocess.TimeoutExpired):
                    failed.add(n)
    return found, failed


def actionable_ci(db, item):
    if not item or item["kind"] != "pullRequest":
        return False
    n = item["number"]
    old = core.get_item(db, n)
    if not old or old["kind"] != "pullRequest" or goal(db, n):
        return True
    # Route a real review change or a waiting task through normal synchronization.
    if (item["state"] != old["state"]
            or core.pr_signal(dict(item, commits=old.get("commits"))) != core.pr_signal(old)):
        return True
    if item.get("commits") == old.get("commits"):
        return False
    if kv_get(db, f"follow:{n}") or core.ci_state(item) not in ("SUCCESS", "PENDING", "EXPECTED"):
        return True
    # Routing omits files and linked issues. Preserve the full snapshot and sync cursor.
    core.store_item(db, dict(old, commits=item["commits"]), None)
    return False


def delta(previous, item):
    """Compare only complete routing fields. Never use this as approval evidence."""
    if not previous or not item:
        return ["new" if item else "missing"]
    return [key for key in ("state", "title", "body", "labels", "headRefOid", "baseRefOid", "baseRefName",
                            "isDraft", "comments", "reviews", "reviewThreads", "reviewDecision", "commits")
            if previous.get(key) != item.get(key)]


DEDUP_TTL = 600


def event_fingerprint(row, items):
    """Return (kind, hash) for repeatable event types, or (None, None)."""
    sync = row["event"] == "pull_request" and row.get("action") == "synchronize"
    discussion = row["event"] in ("issue_comment", "pull_request_review", "pull_request_review_comment",
                                   "pull_request_review_thread") and row.get("action") in (
                                       "created", "edited", "submitted", "resolved", "unresolved")
    if not (sync or discussion) or len(row["numbers"]) != 1:
        return None, None
    item = items.get(row["numbers"][0])
    if not item or item["state"] != "OPEN" or (sync and item["kind"] != "pullRequest"):
        return None, None
    if discussion:
        return "discussion", core.digest([row["event"], row["action"], item])
    return "sync", core.digest(item)


def repeated_event(db, row, items, now):
    """Only suppress a routed snapshot already confirmed for this exact event type."""
    kind, digest = event_fingerprint(row, items)
    if not kind:
        return False
    n = row["numbers"][0]
    prefix = "handledDiscussion" if kind == "discussion" else "handledSync"
    receipt = kv_get(db, f"{prefix}:{n}", {})
    return (receipt.get("hash") == digest and 0 <= now - receipt["at"] < DEDUP_TTL
            and not goal(db, n) and not kv_get(db, f"follow:{n}") and not delta(core.get_item(db, n), items[n]))


def prune_receipts(db, now):
    stale = [key for key, raw in db.execute(
        "SELECT key,value FROM kv WHERE key GLOB 'handledSync:*' OR key GLOB 'handledDiscussion:*'")
        if now - json.loads(raw).get("at", 0) >= DEDUP_TTL]
    if stale:
        db.executemany("DELETE FROM kv WHERE key=?", [(key,) for key in stale])


def enqueue(db, rows, items, security, now, failed=()):
    pending = kv_get(db, "routePending", {})
    ready = []
    for row in rows:
        if set(row["numbers"]).intersection(failed):
            attempts = row.get("attempts", 0) + 1
            pending[row["id"]] = dict(row, attempts=attempts, retry=now + min(3600, 60 * 2**min(6, attempts - 1)))
            continue
        pending.pop(row["id"], None)
        ready.append(row)
    kv_put(db, "routePending", pending)
    rows = ready
    queue = kv_get(db, "nightQueue", {})
    fast = {n for n, item in items.items() if personal(db, item, now)}
    for row in queue.values():
        row["fast"] = [n for n in row["fast"] if n not in items or n in fast]
    reserved = kv_get(db, "webhook") or {}
    if (reserved.get("local") and not reserved.get("completed") and not kv_get(db, "patrol")
            and set(reserved["numbers"]).intersection(items).difference(fast) and not reserved.get("uiOnly")):
        kv_put(db, "webhook", None)
    prune_receipts(db, now)
    accepted = set()
    for row in rows:
        if row["id"] in queue or row["event"] == "ping":
            continue
        row = dict(row)
        kind, digest = event_fingerprint(row, items)
        if kind == "discussion":
            row["discussionHash"] = digest
        elif kind == "sync":
            row["syncHash"] = digest
        if kind and repeated_event(db, row, items, now):
            count(db, "repeatDiscussion" if kind == "discussion" else "repeatSync")
            continue
        numbers = row["numbers"]
        if row["event"] == "check_suite":
            numbers = [n for n in numbers if actionable_ci(db, items.get(n))]
            if not numbers:
                count(db, "unchangedCI")
                continue
            row = dict(row, numbers=numbers)
        targets = [0] if row["event"] in SECURITY and security else sorted(fast.intersection(numbers))
        if targets:
            accepted.add(row["id"])
        queue[row["id"]] = dict(row, fast=targets, at=row.get("at", now), retry=0)
        count(db, "priority" if targets else "deferred")
    kv_put(db, "nightQueue", queue)
    return accepted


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
        if row and row.get("syncHash") and (numbers is None or row["numbers"][0] in numbers):
            kv_put(db, f"handledSync:{row['numbers'][0]}", dict(hash=row["syncHash"], at=time.time()))
        if row and row.get("discussionHash") and (numbers is None or row["numbers"][0] in numbers):
            kv_put(db, f"handledDiscussion:{row['numbers'][0]}", dict(hash=row["discussionHash"], at=time.time()))
        if row and numbers is not None:
            row["numbers"] = sorted(set(row["numbers"]).difference(numbers))
            row["fast"] = sorted(set(row["fast"]).difference(numbers))
            if row["numbers"]:
                continue
        queue.pop(key, None)
    kv_put(db, "nightQueue", queue)


def covered(db, now):
    return kv_get(db, "lastNightDay", kv_get(db, "lastFullDay")) == shanghai_day(now)


def thread_tokens(threads):
    if not threads:
        return {}
    path = Path.home() / ".codex/state_5.sqlite"
    try:
        with closing(sqlite3.connect(path.as_uri() + "?mode=ro", uri=True, timeout=0.1)) as state:
            return {thread: total for thread, total in state.execute(
                "SELECT id,tokens_used FROM threads WHERE id IN (" + ",".join("?" for _ in threads) + ")",
                list(threads)) if type(total) is int}
    except sqlite3.Error:
        return {}


def baseline(db, thread, role="event"):
    key = "threadUsage:" + shanghai_day()
    records = kv_get(db, key, {})
    if not thread or (role == "event" and thread in records):
        return None
    total = thread_tokens([thread]).get(thread)
    if thread not in records:
        records[thread] = dict(start=total, role=role)
        kv_put(db, key, records)
    return total


def usage(db, day):
    records = kv_get(db, "threadUsage:" + day, {})
    values = thread_tokens(records)
    totals = {}
    missing = 0
    for thread, row in records.items():
        start = row["start"]
        if start is None or values.get(thread, -1) < start:
            missing += 1
            continue
        role = row["role"]
        totals[role] = totals.get(role, 0) + values[thread] - start
    return dict(byRole=totals, measured=len(records) - missing, missing=missing, total=sum(totals.values()))


def snapshot_usage(db, now):
    if now < kv_get(db, "usageAfter", 0):
        return
    day = shanghai_day(now)
    if kv_get(db, "threadUsage:" + day):
        kv_put(db, "usage:" + day, usage(db, day))
    kv_put(db, "usageAfter", now + 900)


def activity(db, *, tokens=False):
    waiting = kv_get(db, "routePending", {})
    rows = [*kv_get(db, "nightQueue", {}).values(), *waiting.values()]
    day = shanghai_day()
    stats = kv_get(db, "activity:" + day, {})
    local = sum(stats.get(k, 0) for k in ("unchangedCI", "repeatSync", "repeatDiscussion"))
    routed = local + stats.get("priority", 0) + stats.get("deferred", 0)
    if routed:
        stats.update(routed=routed, localOnly=local, localPercent=round(local * 100 / routed, 1))
    if tokens:
        stats["tokens"] = usage(db, day)
        previous = [(date.fromisoformat(day) - timedelta(days=i)).isoformat() for i in range(1, 7)]
        stats["previousDays"] = {d: snapshot for d in previous if (snapshot := kv_get(db, "usage:" + d))}
    return dict(stats, queued=len(rows), routing=len(waiting),
                oldestHours=max((int((time.time() - r["at"]) / 3600) for r in rows), default=0))
