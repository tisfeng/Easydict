#!/usr/bin/env python3
"""Local Easydict maintenance queue. JSON input/output is data, never shell code."""
import argparse
from datetime import datetime, date
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import sqlite3
import subprocess
import sys
from zoneinfo import ZoneInfo

REPO = "tisfeng/Easydict"
ROOT = Path.home() / "Library/Application Support/Easydict-Maintainer"
PAGE = "pageInfo{hasNextPage endCursor}"
FIELDS = {
    "labels": "name",
    "comments": "id author{login __typename} body updatedAt",
    "files": "path",
    "reviews": "id author{login} body state updatedAt",
    "reviewThreads": "id isResolved comments(first:50){pageInfo{hasNextPage endCursor} nodes{id updatedAt}}",
}
COMMON = "number title body url state author{login} createdAt updatedAt"
PR = """headRefOid baseRefOid baseRefName isDraft reviewDecision
commits(last:1){nodes{commit{statusCheckRollup{state}}}}"""


def encode(value):
    return json.dumps(value, ensure_ascii=False, sort_keys=True)


def digest(value):
    return hashlib.sha256(encode(value).encode()).hexdigest()


def today():
    return datetime.now(ZoneInfo("Asia/Shanghai")).date().isoformat()


def api(path, payload=None, method=None):
    args = ["gh", "api", "--hostname", "github.com", path]
    if payload is not None:
        args += ["--method", method or "POST", "--input", "-"]
    result = subprocess.run(args, input=encode(payload), text=True,
                            stdout=subprocess.PIPE, check=True, timeout=120)
    return json.loads(result.stdout)


def query(selection):
    result = api("graphql", {"query": 'query{repository(owner:"tisfeng",name:"Easydict"){' + selection + '}}'})
    if result.get("errors"):
        raise ValueError(result["errors"])
    return result["data"]["repository"]


def connection(field, cursor=None):
    return f"{field}(first:50,after:{encode(cursor)}){{{PAGE} nodes{{{FIELDS[field]}}}}}"


def fetch(kind, number=None):
    fields = list(FIELDS) if kind == "pullRequest" else ["labels", "comments"]
    selection = COMMON + (" " + PR if kind == "pullRequest" else "") + " " + " ".join(map(connection, fields))
    cursor = None
    while True:
        if number:
            nodes = [query(f"{kind}(number:{number}){{{selection}}}")[kind]]
        else:
            plural = kind + "s"
            page = query(f"{plural}(states:OPEN,first:25,after:{encode(cursor)})"
                         f"{{{PAGE} nodes{{{selection}}}}}")[plural]
            nodes = page["nodes"]
        for item in nodes:
            for field in fields:
                part = item[field]
                values = part["nodes"]
                while part["pageInfo"]["hasNextPage"]:
                    more = connection(field, part["pageInfo"]["endCursor"])
                    part = query(f"{kind}(number:{item['number']}){{{more}}}")[kind][field]
                    values.extend(part["nodes"])
                item[field] = values
            for thread in item.get("reviewThreads", []):
                part = thread["comments"]
                comments = part["nodes"]
                while part["pageInfo"]["hasNextPage"]:
                    after = encode(part["pageInfo"]["endCursor"])
                    request = (f'query{{node(id:{encode(thread["id"])}){{... on PullRequestReviewThread'
                               f'{{comments(first:50,after:{after}){{{PAGE} nodes{{id updatedAt}}}}}}}}}}')
                    part = api("graphql", {"query": request})["data"]["node"]["comments"]
                    comments.extend(part["nodes"])
                thread["comments"] = comments
            item["kind"] = kind
            yield item
        if number or not page["pageInfo"]["hasNextPage"]:
            return
        cursor = page["pageInfo"]["endCursor"]


def fingerprint(item, strict=False):
    data = dict(item)
    if not strict:
        data.pop("updatedAt")
        # Default branch movement invalidates evidence but should not wake every PR.
        data.pop("baseRefOid", None)
        data["comments"] = [c for c in data["comments"]
                            if (c["author"] or {}).get("login") != "github-actions"]
    return digest(data)


def get(db, key, default=None):
    row = db.execute("SELECT value FROM records WHERE key=?", (str(key),)).fetchone()
    return json.loads(row[0]) if row else default


def put(db, key, value):
    db.execute("INSERT OR REPLACE INTO records VALUES (?,?)", (str(key), encode(value)))


def issues(db):
    # Refresh fully each week to catch edits that do not advance the parent timestamp.
    week = today()[:4] + date.fromisoformat(today()).strftime("%W")
    if get(db, "week") != week:
        yield from fetch("issue")
        put(db, "week", week)
        return
    cursor = None
    while True:
        page = query(f"issues(states:OPEN,first:100,after:{encode(cursor)})"
                     f"{{{PAGE} nodes{{number updatedAt comments{{totalCount}}}}}}")["issues"]
        for row in page["nodes"]:
            old = get(db, row["number"])
            if (old and old["state"] == "OPEN" and old["updatedAt"] == row["updatedAt"]
                    and len(old["comments"]) == row["comments"]["totalCount"]):
                yield old
            else:
                yield from fetch("issue", row["number"])
        if not page["pageInfo"]["hasNextPage"]:
            return
        cursor = page["pageInfo"]["endCursor"]


def sync(db):
    items = {i["number"]: i for i in issues(db)}
    items.update({i["number"]: i for i in fetch("pullRequest")})
    previous = get(db, "open", [])
    for number in set(previous) - items.keys():
        items[number] = next(fetch(get(db, number)["kind"], number))
    changed = []
    for number, item in items.items():
        old = get(db, number)
        if not old or fingerprint(old) != fingerprint(item):
            changed.append(number)
            put(db, f"delta{number}", sorted(k for k in item if not old or old.get(k) != item[k]))
            put(db, f"wake{number}", True)
        if old != item:
            put(db, number, item)
    opened = sorted(n for n, i in items.items() if i["state"] == "OPEN")
    put(db, "open", opened)
    return {"open": len(opened), "changed": changed}


def summary(db, number):
    item = get(db, number)
    if not item:
        raise ValueError(f"Unknown item {number}")
    history = get(db, f"log{number}", [])
    decision = history[-1] if history else {}
    due = decision.get("until") and decision["until"] <= today()
    active = get(db, f"wake{number}") or due or not decision
    refs = re.findall(r"(?<![\w/])#(\d+)|github\.com/tisfeng/Easydict/(?:issues|pull)/(\d+)"
                      r"|(?<![\w/])tisfeng/Easydict#(\d+)", item["body"], re.I)
    evidence = get(db, f"evidence{number}")
    return dict(number=number, title=item["title"], kind=item["kind"], created=item["createdAt"],
                labels=[v["name"] for v in item["labels"]], version=fingerprint(item, True),
                references=sorted({int("".join(ref)) for ref in refs}),
                chat=get(db, f"chat{number}"), group=get(db, f"group{number}"), decision=decision.get("state"),
                active=bool(active), changed=get(db, f"delta{number}"),
                evidence_current=bool(evidence and evidence["version"] == fingerprint(item, True)
                                      and all(get(db, n) and fingerprint(get(db, n), True) == version
                                              for n, version in evidence.get("members", {}).items())))


def record(db, command, entries):
    for entry in entries:
        number = int(entry["number"])
        info = summary(db, number)
        if entry["version"] != info["version"] or not entry["reason"].strip():
            raise ValueError("Stale version or missing reason")
        entry["date"] = today()
        if command == "group":
            put(db, f"group{number}", {"name": entry["name"], "reason": entry["reason"]})
        elif command == "evidence":
            if info["kind"] != "pullRequest" or not entry["scenarios"]:
                raise ValueError("Expected PR scenarios")
            put(db, f"evidence{number}", entry)
        else:
            if entry["state"] not in ("shown", "author", "test", "deferred", "release", "done"):
                raise ValueError("Unknown state")
            if entry["state"] == "deferred" or entry.get("until"):
                entry["until"] = date.fromisoformat(entry["until"]).isoformat()
            key = f"log{number}"
            put(db, key, get(db, key, []) + [entry])
            put(db, f"wake{number}", False)
    return len(entries)


def preview(db, entries):
    actions = []
    for entry in entries:
        number = int(entry["number"])
        item = get(db, number)
        if item["state"] != "OPEN" or entry["version"] != fingerprint(item, True):
            raise ValueError("Closed item or stale preview")
        operation = entry["op"]
        action = dict(number=number, version=entry["version"], op=operation, url=item["url"])
        if operation in ("comment", "label"):
            value = entry["value"].strip()
            if not value:
                raise ValueError("Empty action")
            action["value"] = value
        elif operation != "close":
            raise ValueError("Unsupported operation")
        token = digest(action)
        action["token"] = token
        if not get(db, token):
            put(db, token, dict(action=action, status="pending"))
        key = f"actions{number}"
        tokens = get(db, key, [])
        if token not in tokens:
            put(db, key, tokens + [token])
        actions.append(get(db, token))
    return actions


def observed(item, action):
    if action["op"] == "comment":
        marker = f"<!-- maintainer-inbox:{action['token']} -->"
        return any(marker in c["body"] and (c["author"] or {}).get("login") == "tisfeng"
                   for c in item["comments"])
    if action["op"] == "label":
        return any(label["name"] == action["value"] for label in item["labels"])
    return item["state"] == "CLOSED"


def apply_one(db, token):
    record = get(db, token)
    action = record["action"]
    if record["status"] == "done":
        return record
    number = action["number"]
    item = next(fetch(get(db, number)["kind"], number))
    if not observed(item, action):
        if record["status"] != "pending":
            raise ValueError("Unknown outcome. Check GitHub manually before retrying.")
        if fingerprint(item, True) != action["version"]:
            raise ValueError("Item changed. Sync and request fresh approval.")
        key = f"inflight{number}"
        if get(db, key):
            raise ValueError("Reconcile outstanding action " + get(db, key))
        path = f"repos/{REPO}/issues/{number}"
        operation = action["op"]
        if operation == "label":
            from urllib.parse import quote
            api(f"repos/{REPO}/labels/" + quote(action["value"], safe=""))
        record["status"] = "uncertain"
        put(db, token, record)
        put(db, key, token)
        db.commit()
        if operation == "comment":
            body = action["value"] + f"\n\n<!-- maintainer-inbox:{token} -->"
            record["receipt"] = api(path + "/comments", {"body": body})["html_url"]
        elif operation == "label":
            api(path + "/labels", {"labels": [action["value"]]})
        else:
            if item["kind"] == "pullRequest":
                path = f"repos/{REPO}/pulls/{number}"
            api(path, {"state": "closed"}, "PATCH")
    if get(db, f"inflight{number}") == token:
        put(db, f"inflight{number}", None)
    record["status"] = "done"
    put(db, token, record)
    db.commit()
    return record


def chat(db, entry):
    """Reserve before calling the desktop API. Never expire an ambiguous creation."""
    primary = get(db, "primaryChat")
    operation = entry["op"]
    if operation == "lookup":
        return {"primary": primary, "routes": {
            n: get(db, f"chat{int(n)}") for n in entry.get("numbers", [])
        }}
    if operation == "primary":
        identity = {k: entry[k].strip() for k in ("hostId", "threadId", "projectId")}
        if not all(identity.values()) or (primary and primary != identity):
            raise ValueError("Missing identity or another primary chat already registered")
        put(db, "primaryChat", identity)
        return identity
    if not primary or entry["caller"] != primary["threadId"]:
        raise ValueError("Dispatch from the registered primary chat")
    if operation == "reserve":
        numbers = list(dict.fromkeys(int(n) for n in entry["numbers"]))
        if not numbers or any(n <= 0 or not get(db, n) for n in numbers):
            raise ValueError("Expected known issue or PR numbers")
        existing = [get(db, f"chat{n}") for n in numbers if get(db, f"chat{n}")]
        if existing:
            route = existing[0]
            if any(other != route for other in existing):
                raise ValueError("Conflicting chats. Recheck problem boundaries.")
            action = "reuse" if "threadId" in route else "wait"
        else:
            main = numbers[0]
            kind = "PR" if get(db, main)["kind"] == "pullRequest" else "Issue"
            topic = entry["topic"].strip()
            if not topic or len(topic) > 30 or not topic.isprintable():
                raise ValueError("Expected a short single-line topic")
            route = dict(main=main, title=f"Easydict · {kind} #{main} · {topic}",
                         token=secrets.token_hex(16))
            action = "create"
        for n in numbers:
            put(db, f"chat{n}", route)
        return dict(action=action, route=route)
    if operation not in ("bind", "cancel"):
        raise ValueError("Unknown chat operation")
    routes = {key: json.loads(value) for key, value in db.execute(
        "SELECT key,value FROM records WHERE key GLOB 'chat[0-9]*'")}
    token = entry["token"]
    pending = [key for key, route in routes.items() if route.get("token") == token]
    if not token or not pending:
        raise ValueError("Unknown reservation. Look up the current route.")
    if operation == "cancel":
        if entry.get("confirmedAbsent") is not True:
            raise ValueError("Confirm that no chat was created")
        db.executemany("DELETE FROM records WHERE key=?", [(key,) for key in pending])
        return {"cancelled": pending}
    target = entry["threadId"].strip()
    if not target or target == primary["threadId"] or entry["hostId"] != primary["hostId"]:
        raise ValueError("Invalid target chat")
    if any(route.get("threadId") == target for route in routes.values()):
        raise ValueError("Already bound. Reserve with the existing main number.")
    route = routes[pending[0]]
    del route["token"]
    route.update(hostId=primary["hostId"], threadId=target)
    for key in pending:
        put(db, key, route)
    return route


def run(db, args):
    command = args.command
    if command == "sync":
        return sync(db)
    if command == "list":
        rows = [summary(db, n) for n in get(db, "open", [])]
        return [row for row in rows if args.all or row["active"]]
    if command == "show":
        return [dict(summary=summary(db, n), item=get(db, n), history=get(db, f"log{n}", []),
                     actions=[get(db, token) for token in get(db, f"actions{n}", [])],
                     evidence=get(db, f"evidence{n}"), inflight=get(db, f"inflight{n}"))
                for n in args.numbers]
    if command == "reconcile":
        token = args.confirmed_unsent
        outcome = get(db, token)
        number = outcome["action"]["number"]
        if get(db, f"inflight{number}") != token:
            raise ValueError("No matching uncertain action")
        item = next(fetch(get(db, number)["kind"], number))
        outcome["status"] = "done" if observed(item, outcome["action"]) else "pending"
        put(db, token, outcome)
        put(db, f"inflight{number}", None)
        return outcome
    if command == "apply":
        if api("user")["login"] != "tisfeng":
            raise ValueError("Expected maintainer account")
        results = []
        for token in args.approved:
            try:
                results.append(apply_one(db, token))
            except (ValueError, KeyError, TypeError, subprocess.SubprocessError) as error:
                db.rollback()
                results.append(dict(token=token, error=str(error)))
        return results
    if command == "chat":
        return chat(db, json.load(sys.stdin))
    entries = json.load(sys.stdin)
    if command == "preview":
        return preview(db, entries)
    return record(db, command, entries)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    for name in ("chat", "sync", "group", "decide", "evidence", "preview"):
        commands.add_parser(name)
    commands.add_parser("list").add_argument("--all", action="store_true")
    commands.add_parser("show").add_argument("numbers", type=int, nargs="+")
    commands.add_parser("apply").add_argument("--approved", nargs="+", required=True)
    commands.add_parser("reconcile").add_argument("--confirmed-unsent", required=True)
    args = parser.parse_args()
    os.umask(0o077)
    ROOT.mkdir(parents=True, exist_ok=True)
    with (ROOT / "lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        with sqlite3.connect(ROOT / "inbox.sqlite3") as db:
            db.execute("CREATE TABLE IF NOT EXISTS records(key TEXT PRIMARY KEY, value TEXT NOT NULL)")
            result = run(db, args)
    print(encode(result))
    if args.command == "apply" and any("error" in row for row in result):
        sys.exit(1)


if __name__ == "__main__":
    main()
