"""Repository webhook receiver. Run behind a body-limited HTTPS reverse proxy."""
import hashlib
import hmac
import json
import os
import sqlite3
import time
from pathlib import Path
from uuid import UUID

REPO = "tisfeng/Easydict"
VERSION = hashlib.sha256(Path(__file__).read_bytes()).hexdigest()
SECURITY = {"dependabot_alert", "code_scanning_alert"}
EVENTS = SECURITY | {"issues", "issue_comment", "pull_request", "pull_request_review",
          "pull_request_review_comment", "pull_request_review_thread", "check_suite", "push"}


def select(event, data):
    repo = data["repository"]
    if repo["id"] != 566323731 or repo["full_name"] != REPO:
        raise ValueError("Unexpected repository")
    if event == "ping" or event in SECURITY:
        return [0]
    if event not in EVENTS or event != "check_suite" and data["sender"]["login"].lower() in {
            "easydict-bot[bot]", "github-actions[bot]", "issues-translate-bot[bot]", "issues-translate-bot"}:
        return []
    if event == "push":
        return [0] if data.get("ref") == "refs/heads/dev" else []
    if event in {"issue_comment", "pull_request_review_comment"} and data.get("action") == "edited":
        old = (data.get("changes") or {}).get("body", {}).get("from")
        if isinstance(old, str) and old == data.get("comment", {}).get("body"):
            return []
    if event == "check_suite":
        if data.get("action") != "completed":
            return []
        numbers = [pr["number"] for pr in data["check_suite"]["pull_requests"]]
    else:
        numbers = [(data.get("issue") or data["pull_request"])["number"]]
    if any(type(n) is not int or not 0 < n < 2**31 for n in numbers):
        raise ValueError("Invalid number")
    return sorted(set(numbers))


def delay(event, data):
    if event in SECURITY:
        return 0
    """Scheduling hints only. Never use relay input to approve a maintenance action."""
    if event == "push":
        return 120
    if event == "check_suite":
        return 60
    actor = data["sender"]["login"].lower()
    post = data.get("issue") or data.get("pull_request") or {}
    if actor == "tisfeng" or any(label.get("name") == "P0" for label in post.get("labels", [])):
        return 0
    note = data.get("comment") or data.get("review") or post
    if actor == "chatgpt-codex-connector[bot]":
        return 60
    if note and (note.get("user") or {}).get("login", "").lower() == actor:
        if note.get("author_association") in ("OWNER", "MEMBER", "COLLABORATOR"):
            return 60
    return 180 if data.get("action") == "opened" else 120


def deliver(db, event, delivery, raw, signature, secret):
    expected = "sha256=" + hmac.new(secret, raw, hashlib.sha256).hexdigest()
    if not secret or not hmac.compare_digest(expected, signature):
        raise PermissionError
    delivery = str(UUID(delivery))
    data = json.loads(raw)
    numbers = select(event, data)
    if numbers:
        db.execute("INSERT OR IGNORE INTO queue VALUES (?,?,?,?,0)",
                   (delivery, event, json.dumps(numbers), int(time.time())))
        action = "" if event in SECURITY else str(data.get("action", ""))[:40]
        if event == "pull_request" and action == "closed" and data["pull_request"].get("merged") is True:
            action = "merged"
        if (data.get("sender") or {}).get("login", "").lower() == "tisfeng":
            action = "owner:" + action
        db.execute("INSERT OR IGNORE INTO timing VALUES (?,?,?)",
                   (delivery, action, delay(event, data) if event != "ping" else 0))
    db.execute("DELETE FROM timing WHERE id IN (SELECT id FROM queue WHERE done=1)")
    db.execute("DELETE FROM queue WHERE done=1 AND created < ?", (int(time.time()) - 30 * 86400,))


def pending(db):
    return [dict(id=i, event=e, numbers=json.loads(ns)) for i, e, ns in db.execute(
        "SELECT id,event,numbers FROM queue WHERE done=0 ORDER BY rowid LIMIT 100")]


def schedule(db, now, grouped=False):
    # Group before applying the transport limit. A busy thread cannot hide later ready posts.
    deadlines, starts, rows, priority = {}, {}, [], {}
    owner_events = set()
    for key, event, raw, created, seconds, action in db.execute(
            "SELECT q.id,event,numbers,created,delay,t.action FROM queue q LEFT JOIN timing t ON q.id=t.id "
            "WHERE done=0 ORDER BY q.rowid"):
        if (action or "").startswith("owner:"):
            owner_events.add(key)
        numbers = json.loads(raw)
        rows.append(dict(id=key, event=event, numbers=numbers))
        hint = (action or "").removeprefix("owner:")
        if grouped and event not in SECURITY and hint in {
                "opened", "closed", "merged", "reopened", "synchronize", "created", "edited",
                "deleted", "submitted", "resolved", "unresolved", "completed", "ready_for_review"}:
            rows[-1]["action"] = hint
        if event == "ping":
            continue
        for n in numbers:
            cap = starts.setdefault(n, created) + 600
            due = min(cap, created + (seconds or 0))
            rank = seconds if seconds in (0, 30, 60) else 120
            if rank <= priority.get(n, 120):
                priority[n] = rank
                deadlines[n] = due
    waiting = {str(n): end for n, end in deadlines.items() if end > now}
    ready = [row for row in rows if row["event"] == "ping"
             or all(str(n) not in waiting for n in row["numbers"])]
    # Admit urgent threads before applying the page limit. GitHub determines authorship locally.
    ready.sort(key=lambda row: (row["id"] not in owner_events,
                                not any(priority.get(n) == 0 for n in row["numbers"])))
    result = dict(ready=ready[:100], waiting=waiting)
    if grouped:
        # Keep every GUID. Only extend the page for posts already in this batch.
        posts = {n for r in ready[:100] for n in r["numbers"]}
        result["ready"].extend(r for r in ready[100:] if posts.issuperset(r["numbers"]))
        result.update(ready=result["ready"][:500], oldest=min(starts.values(), default=None),
                      backlog=len(rows), version=VERSION)
    return result


def connect(path):
    db = sqlite3.connect(path, timeout=4)
    db.execute("CREATE TABLE IF NOT EXISTS queue(id TEXT PRIMARY KEY,event TEXT,numbers TEXT,created INTEGER,done INTEGER)")
    db.execute("CREATE TABLE IF NOT EXISTS timing(id TEXT PRIMARY KEY,action TEXT,delay INTEGER)")
    return db


def application(env, respond):
    status, result = "200 OK", {}
    db = None
    try:
        route = env["PATH_INFO"].rstrip("/").split("/")[-1]
        size = int(env.get("CONTENT_LENGTH") or 0)
        if env["REQUEST_METHOD"] != "POST" or not 0 <= size <= 26214400:
            raise ValueError
        if route != "github":
            token = os.environ["PULL_TOKEN"]
            if not token or not hmac.compare_digest(env.get("HTTP_AUTHORIZATION", ""), "Bearer " + token):
                raise PermissionError
        raw = env["wsgi.input"].read(size)
        db = connect(os.environ["RELAY_DB"])
        with db:
            if route == "github":
                deliver(db, env["HTTP_X_GITHUB_EVENT"], env["HTTP_X_GITHUB_DELIVERY"], raw,
                        env.get("HTTP_X_HUB_SIGNATURE_256", ""), os.environ["HOOK_SECRET"].encode())
            elif route == "pull":
                options = json.loads(raw or b"null")
                lookup = isinstance(options, dict) and "lookup" in options
                if lookup:
                    ids = options["lookup"]
                    if not isinstance(ids, list) or len(ids) > 100:
                        raise ValueError
                    result = {"version": VERSION, "known": [i for i in ids if db.execute(
                        "SELECT 1 FROM queue WHERE id=?", (str(UUID(i)),)).fetchone()]}
                timed = options in ({"schedule": 1}, {"schedule": 2})
                deadline = time.monotonic() + 20
                while not lookup:
                    result = schedule(db, int(time.time()), options == {"schedule": 2}) if timed else pending(db)
                    if ((result["ready"] or result["waiting"]) if timed else result) or time.monotonic() >= deadline:
                        break
                    time.sleep(1)
            elif route == "ack":
                ids = json.loads(raw)
                if not isinstance(ids, list) or len(ids) > 500:
                    raise ValueError
                keys = [str(UUID(i)) for i in ids]
                for key in keys:
                    # Start retention at first acknowledgement, even after a long offline period.
                    if not db.execute("UPDATE queue SET created=CASE WHEN done=0 THEN ? ELSE created END,"
                                      "done=1 WHERE id=?", (int(time.time()), key)).rowcount:
                        raise ValueError("Unknown delivery")
                result = {"acked": keys}
            else:
                raise ValueError
    except PermissionError:
        status = "403 Forbidden"
    except (AttributeError, KeyError, TypeError, ValueError):
        status = "400 Bad Request"
    finally:
        if db is not None:
            db.close()
    respond(status, [("Content-Type", "application/json"), ("Cache-Control", "no-store")])
    return [json.dumps(result).encode()]
