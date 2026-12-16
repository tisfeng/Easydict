"""Repository webhook receiver. Run behind a body-limited HTTPS reverse proxy."""
import hashlib
import hmac
import json
import os
import sqlite3
import time
from uuid import UUID

REPO = "tisfeng/Easydict"
EVENTS = {"issues", "issue_comment", "pull_request", "pull_request_review",
          "pull_request_review_comment", "pull_request_review_thread", "check_suite", "push"}


def select(event, data):
    repo = data["repository"]
    if repo["id"] != 566323731 or repo["full_name"] != REPO:
        raise ValueError("Unexpected repository")
    if event == "ping":
        return [0]
    if event not in EVENTS or data["sender"]["login"] in {"easydict-bot[bot]", "github-actions[bot]"}:
        return []
    if event == "push":
        return [0] if data.get("ref") == "refs/heads/dev" else []
    if event == "check_suite":
        if data.get("action") != "completed":
            return []
        numbers = [pr["number"] for pr in data["check_suite"]["pull_requests"]]
    else:
        numbers = [(data.get("issue") or data["pull_request"])["number"]]
    if any(type(n) is not int or not 0 < n < 2**31 for n in numbers):
        raise ValueError("Invalid number")
    return sorted(set(numbers))


def deliver(db, event, delivery, raw, signature, secret):
    expected = "sha256=" + hmac.new(secret, raw, hashlib.sha256).hexdigest()
    if not secret or not hmac.compare_digest(expected, signature):
        raise PermissionError
    delivery = str(UUID(delivery))
    numbers = select(event, json.loads(raw))
    if numbers:
        db.execute("INSERT OR IGNORE INTO queue VALUES (?,?,?,?,0)",
                   (delivery, event, json.dumps(numbers), int(time.time())))
    db.execute("DELETE FROM queue WHERE done=1 AND created < ?", (int(time.time()) - 30 * 86400,))


def pending(db):
    return [dict(id=i, event=e, numbers=json.loads(ns)) for i, e, ns in db.execute(
        "SELECT id,event,numbers FROM queue WHERE done=0 ORDER BY rowid LIMIT 100")]


def connect(path):
    db = sqlite3.connect(path, timeout=4)
    db.execute("CREATE TABLE IF NOT EXISTS queue(id TEXT PRIMARY KEY,event TEXT,numbers TEXT,created INTEGER,done INTEGER)")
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
                deadline = time.monotonic() + 20
                while True:
                    result = pending(db)
                    if result or time.monotonic() >= deadline:
                        break
                    time.sleep(1)
            elif route == "ack":
                ids = json.loads(raw)
                if not isinstance(ids, list) or len(ids) > 100:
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
