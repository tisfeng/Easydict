#!/usr/bin/env python3
"""Local Easydict maintenance queue. JSON input/output is data, never shell code."""
from __future__ import annotations
import argparse
import policy
import comment_bot
import issue_quality as quality
import coordination as coord
from datetime import date, datetime
import fcntl
import gzip
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import sqlite3
import subprocess
import sys
import time
import zlib
from urllib.parse import quote, urlsplit
from urllib.request import getproxies, proxy_bypass
from zoneinfo import ZoneInfo
REPO = "tisfeng/Easydict"
ROOT = Path.home() / "Library/Application Support/Easydict-Maintainer"
PAGE = "pageInfo{hasNextPage endCursor}"
COMMENT_FIELDS = "id url author{login __typename} authorAssociation body updatedAt"
FIELDS = {
    "labels": "name",
    "comments": COMMENT_FIELDS + " createdAt",
    "files": "path",
    "closingIssuesReferences": "number url repository{nameWithOwner}",
    "reviews": COMMENT_FIELDS + " state commit{oid}",
    "reviewThreads": f"id isResolved comments(first:50){{{PAGE} nodes{{{COMMENT_FIELDS} path replyTo{{id}} originalCommit{{oid}}}}}}",
}
COMMON = "number title body url state author{login __typename} authorAssociation createdAt updatedAt"
ISSUE_SEL = "stateReason closedAt"
CI_SEL = "commits(last:1){totalCount nodes{commit{statusCheckRollup{state}}}}"
PR_SEL = "headRefOid baseRefOid baseRefName isDraft reviewDecision mergedAt mergeCommit{oid} " + CI_SEL
STATES = {"needs decision", "in progress"}
ISSUE = STATES | {"need more info", "pending closure", "awaiting implementation", "investigating", "needs triage", "fixed in next release"}
PRIORITY = {"P0", "P1", "P2"}
CONFLICT = "has conflicts"
ADMITTED = "PR admitted"
INVITED = "PR invited"
PR = STATES | {"needs triage", "needs author", "needs maintainer", "needs review", "needs redesign"}
UI_LABEL = "awaiting UI verification"
ISSUE_CLOSE_REASONS = ("completed", "duplicate", "not_planned")
DECISION_STATES = ("shown", "author", "test", "deferred", "release", "done")
FILTER_STATES = ("active", "inflight", "unassigned") + DECISION_STATES
DEFINITE_HTTP_REJECTIONS = (400, 401, 403, 404, 410, 422)
MAX_GH_NUMBER = 2**31 - 1
REF_PATTERN = re.compile(r"(?<![\w/])#(\d+)|github\.com/tisfeng/Easydict/(?:issues|pull)/(\d+)|(?<![\w/])tisfeng/Easydict#(\d+)", re.I)
_HEX64_RE = re.compile(r"^[0-9a-f]{64}$")
_TOKEN_CACHE: str | None = None
_HTTP_CONN: http.client.HTTPSConnection | None = None

class ApiError(RuntimeError):
    """Structured error raised when GitHub REST or GraphQL fails."""
    def __init__(self, message, status=None, stderr="", stdout="", graphql_errors=None, data=None):
        super().__init__(message)
        self.status, self.stderr, self.stdout = status, stderr, stdout
        self.graphql_errors, self.data = graphql_errors, data

def encode(value):
    return json.dumps(value, ensure_ascii=False, sort_keys=True)

def digest(value):
    return hashlib.sha256(encode(value).encode()).hexdigest()

def today():
    return datetime.now(ZoneInfo("Asia/Shanghai")).date().isoformat()

def now_iso():
    return datetime.now(ZoneInfo("Asia/Shanghai")).isoformat(timespec="seconds")

def _parse_positive_number(raw):
    if isinstance(raw, bool):
        raise ValueError(f"Invalid issue/PR number: {raw!r}")
    if isinstance(raw, str):
        text = raw.strip()
        if not text.isascii() or not text.isdigit():
            raise ValueError(f"Invalid issue/PR number: {raw!r}")
        num = int(text)
    elif isinstance(raw, int):
        num = raw
    else:
        raise ValueError(f"Invalid issue/PR number: {raw!r}")
    if not 0 < num <= MAX_GH_NUMBER:
        raise ValueError(f"Issue/PR number out of range: {num}")
    return num

# MARK: - GitHub HTTPS Transport & Batched GraphQL
def _github_token():
    global _TOKEN_CACHE
    for k in ("GH_TOKEN", "GITHUB_TOKEN"):
        if v := os.environ.get(k, "").strip():
            return v
    if _TOKEN_CACHE:
        return _TOKEN_CACHE
    res = subprocess.run(["gh", "auth", "token", "--hostname", "github.com"], capture_output=True, text=True, check=False, timeout=15)
    if res.returncode != 0 or not res.stdout.strip():
        raise ApiError(res.stderr.strip() or "gh auth token failed; run gh auth login")
    _TOKEN_CACHE = res.stdout.strip()
    return _TOKEN_CACHE

def _local_proxy(url):
    try:
        proxy = urlsplit(url)
        if (proxy.scheme == "http" and proxy.hostname in ("127.0.0.1", "::1", "localhost")
                and proxy.username is None and proxy.port):
            return proxy.hostname, proxy.port
    except ValueError:
        pass
    return None

def _github_connection():
    host = "api.github.com"
    proxy = _local_proxy(getproxies().get("https", ""))
    if proxy and not proxy_bypass(host):
        # CONNECT before TLS so certificate verification and credentials stay with GitHub.
        conn = http.client.HTTPSConnection(*proxy, timeout=60)
        conn.set_tunnel(host, 443)
        return conn
    return http.client.HTTPSConnection(host, timeout=60)

def _disconnect():
    global _HTTP_CONN
    try:
        _HTTP_CONN.close()
    except OSError:
        pass
    _HTTP_CONN = None

def _read_only(method, path, payload):
    if path != "/graphql":
        return method == "GET"
    query = payload.get("query") if isinstance(payload, dict) else None
    return (method == "POST" and isinstance(query, str)
            and query.lstrip().startswith(("query", "{")) and not re.search(r"\bmutation\b", query))

def _retry_response(status, parsed):
    return status in (502, 503, 504) or (200 <= status < 300 and parsed is None)

def api(path, payload=None, method=None, *, bearer=None):
    global _HTTP_CONN
    req_path = "/graphql" if path.lstrip("/") == "graphql" else f"/{path.lstrip('/')}"
    http_method = method or ("POST" if payload is not None else "GET")
    headers = {
        "Authorization": f"Bearer {_github_token() if bearer is None else bearer}", "Accept": "application/vnd.github+json",
        "Accept-Encoding": "gzip", "User-Agent": "easydict-maintainer-inbox", "X-GitHub-Api-Version": "2022-11-28",
    }
    body_bytes = None
    if payload is not None:
        headers["Content-Type"] = "application/json"
        body_bytes = encode(payload).encode("utf-8")
    attempts = 3 if _read_only(http_method, req_path, payload) else 1
    for attempt in range(attempts):
        if _HTTP_CONN is None:
            _HTTP_CONN = _github_connection()
        status = None
        try:
            _HTTP_CONN.request(http_method, req_path, body=body_bytes, headers=headers)
            resp = _HTTP_CONN.getresponse()
            status = resp.status
            data = resp.read()
            if getattr(resp, "headers", {}).get("Content-Encoding") == "gzip":
                data = gzip.decompress(data)
            raw = data.decode("utf-8")
            try:
                parsed = json.loads(raw)
            except ValueError:
                parsed = None
            if not _retry_response(status, parsed) or attempt + 1 == attempts:
                break
        except (http.client.HTTPException, OSError, EOFError, zlib.error, UnicodeDecodeError) as exc:
            _disconnect()
            if attempt + 1 == attempts or (status is not None and not _retry_response(status, None)):
                raise ApiError(f"GitHub request failed for {path}: {exc}", status=status) from exc
        else:
            _disconnect()
        time.sleep(2 ** attempt)
    if status is None or not (200 <= status < 300):
        gql_errs = parsed.get("errors") if isinstance(parsed, dict) else None
        detail = None
        if isinstance(parsed, dict):
            if gql_errs:
                detail = "; ".join(str(e.get("message") or e) for e in gql_errs if isinstance(e, dict))
            elif parsed.get("message"):
                detail = str(parsed["message"])
        raise ApiError(detail or f"GitHub API {path} returned HTTP {status}", status=status, stdout=raw, graphql_errors=gql_errs, data=parsed)
    if parsed is None:
        raise ApiError(f"Invalid JSON response from GitHub API {path}", status=status, stdout=raw)
    return parsed

def graphql(request_query):
    res = api("graphql", {"query": request_query})
    if not isinstance(res, dict):
        raise ApiError("Unexpected GraphQL response shape")
    if errs := res.get("errors"):
        detail = "; ".join(str(e.get("message") or e) for e in errs if isinstance(e, dict)) or str(errs)
        raise ApiError(detail, status=200, graphql_errors=errs, data=res.get("data"))
    return res

def query(selection):
    return graphql('query{repository(owner:"tisfeng",name:"Easydict"){' + selection + '}}')["data"]["repository"]

def _is_not_found(err, expected_path):
    return (
        isinstance(err, ApiError) and err.status == 200 and bool(err.graphql_errors)
        and all(isinstance(e, dict) and e.get("type") == "NOT_FOUND" and e.get("path") == expected_path for e in err.graphql_errors)
    )

def _is_definite_rejection(err):
    return isinstance(err, ApiError) and err.status in DEFINITE_HTTP_REJECTIONS

def connection(field, cursor=None):
    return f"{field}(first:50,after:{encode(cursor)}){{{PAGE} nodes{{{FIELDS[field]}}}}}"

def _hydrate_item(item, kind):
    fields = list(FIELDS) if kind == "pullRequest" else ["labels", "comments"]
    for field in fields:
        part = item[field]
        values = part["nodes"]
        while part["pageInfo"]["hasNextPage"]:
            part = query(f"{kind}(number:{item['number']}){{{connection(field, part['pageInfo']['endCursor'])}}}")[kind][field]
            values.extend(part["nodes"])
        item[field] = values
    for thread in item.get("reviewThreads", []):
        part = thread["comments"]
        comments = part["nodes"]
        while part["pageInfo"]["hasNextPage"]:
            req = f'query{{node(id:{encode(thread["id"])}){{... on PullRequestReviewThread{{comments(first:50,after:{encode(part["pageInfo"]["endCursor"])}){{{PAGE} nodes{{{COMMENT_FIELDS} path replyTo{{id}} originalCommit{{oid}}}}}}}}}}}}'
            node = graphql(req)["data"].get("node")
            if not node:
                raise ApiError(f"Review thread {thread['id']} not accessible", status=404)
            part = node["comments"]
            comments.extend(part["nodes"])
        thread["comments"] = comments
    item["kind"] = kind
    return item

def fetch(kind, number=None):
    if number is not None:
        number = _parse_positive_number(number)
    fields = list(FIELDS) if kind == "pullRequest" else ["labels", "comments"]
    sel = COMMON + " " + (PR_SEL if kind == "pullRequest" else ISSUE_SEL) + " " + " ".join(map(connection, fields))
    cursor = None
    while True:
        if number is not None:
            node = query(f"{kind}(number:{number}){{{sel}}}")[kind]
            if not node:
                raise ApiError(f"{kind} #{number} returned empty node")
            nodes = [node]
        else:
            plural = kind + "s"
            page = query(f"{plural}(states:OPEN,first:8,after:{encode(cursor)}){{{PAGE} nodes{{{sel}}}}}")[plural]
            nodes = page["nodes"]
        for item in nodes:
            yield _hydrate_item(item, kind)
        if number is not None or not page["pageInfo"]["hasNextPage"]:
            return
        cursor = page["pageInfo"]["endCursor"]
_ORIG_FETCH = fetch

def fetch_many(numbers, kinds=None):
    """Batch-fetch mixed Issues/PRs via GraphQL aliases; falls back to fetch() if mocked."""
    ordered = list(dict.fromkeys(_parse_positive_number(n) for n in numbers))
    if not ordered:
        return {}, set()
    if fetch is not _ORIG_FETCH:
        found, not_found = {}, set()
        for num in ordered:
            last_err = None
            for k in ([kinds[num]] if kinds and num in kinds else ["issue", "pullRequest"]):
                try:
                    found[num] = next(fetch(k, num))
                    last_err = None
                    break
                except ApiError as err:
                    if _is_not_found(err, ["repository", k]):
                        last_err = err
                        continue
                    raise
            if last_err is not None:
                not_found.add(num)
        return found, not_found
    issue_sel = COMMON + " " + ISSUE_SEL + " " + " ".join(map(connection, ["labels", "comments"]))
    pr_sel = COMMON + " " + PR_SEL + " " + " ".join(map(connection, list(FIELDS)))
    found, not_found = {}, set()
    batch_size = 4  # Each alias includes review threads and their nested comments.
    for start in range(0, len(ordered), batch_size):
        chunk = ordered[start : start + batch_size]
        sel = " ".join(f"n{i}: issueOrPullRequest(number:{n}){{__typename ... on Issue{{{issue_sel}}} ... on PullRequest{{{pr_sel}}}}}" for i, n in enumerate(chunk))
        try:
            repo_data, errors = query(sel), []
        except ApiError as err:
            if err.status != 200 or not err.graphql_errors or not isinstance(err.data, dict):
                raise
            valid = {("repository", f"n{i}") for i in range(len(chunk))}
            if any(not isinstance(e, dict) or e.get("type") != "NOT_FOUND" or tuple(e.get("path") or ()) not in valid for e in err.graphql_errors):
                raise
            repo_data, errors = err.data.get("repository") or {}, err.graphql_errors
        missing = {tuple(e["path"])[1] for e in errors if isinstance(e, dict) and len(e.get("path") or []) == 2}
        for i, num in enumerate(chunk):
            alias = f"n{i}"
            node = repo_data.get(alias)
            if node is None:
                if alias in missing:
                    not_found.add(num)
                    continue
                raise ApiError(f"Empty node returned for #{num}")
            kind = "pullRequest" if node.pop("__typename", None) == "PullRequest" else "issue"
            found[num] = _hydrate_item(node, kind)
    return found, not_found

# MARK: - Text, Fingerprinting & Normalized SQLite Storage
def _is_noise_bot_comment(comment):
    author = comment.get("author") or {}
    login = (author.get("login") or "").lower()
    return login == "issues-translate-bot" or coord.bot(comment, "issues-translate-bot", "github-actions")

def pr_signal(pr):
    """Ignore our receipts and translations while retaining human feedback and CI."""
    def human(c):
        author = c.get("author") or {}
        return (author.get("__typename") != "Bot" and not _is_noise_bot_comment(c)
                and author.get("login") not in ("easydict-bot", "easydict-bot[bot]"))

    threads = [(t.get("id"), t["isResolved"], [c for c in t.get("comments", []) if human(c)])
               for t in pr["reviewThreads"]]
    return digest([coord.codex_summary(pr), pr["headRefOid"], pr["baseRefOid"], pr.get("isDraft"), pr["body"],
                   pr.get("reviewDecision"), pr.get("commits"), threads,
                   [c for c in pr["comments"] + pr["reviews"] if human(c)]])


def fingerprint(item, strict=False):
    data = dict(item)
    # The immutable comment timestamp is for reminder deadlines, not a change to old snapshots.
    if "comments" in data:
        data["comments"] = [{k: v for k, v in c.items() if k != "createdAt"} for c in data["comments"]]
    if not strict:
        data.pop("updatedAt", None)
        data.pop("baseRefOid", None)
        data["comments"] = [c for c in data.get("comments", []) if not _is_noise_bot_comment(c)]
    return digest(data)

def discussion_version(item):
    """Ordinary discussion actions tolerate only project translation noise, including after a sync."""
    comments = [c for c in item["comments"] if not (
        coord.bot(c, "github-actions", "issues-translate-bot")
        and (c.get("body") or "").startswith("<!-- issues-translate-action:"))]
    return fingerprint(dict(item, comments=comments, updatedAt=None), True)


def _extract_refs(text):
    refs = set()
    for match in REF_PATTERN.findall(text or ""):
        try:
            refs.add(_parse_positive_number("".join(match)))
        except ValueError:
            continue
    return refs

def description(item):
    """Extract the first substantive paragraph, skipping GitHub form boilerplate."""
    body = re.sub(r"<!--.*?-->", "", item.get("body") or "", flags=re.S)
    if heading := re.search(r"^#{1,6} +(?:问题描述|功能描述|Problem description|Feature description|变更内容|Summary|What changed).*$", body, re.I | re.M):
        body = body[heading.end():]
    for paragraph in re.split(r"\n\s*\n", body):
        lines = [ln.strip() for ln in paragraph.splitlines() if not re.match(r"\s*(?:#+ |[-*] \[[ xX]\]|<img|!\[|_No response_)", ln)]
        if excerpt := " ".join(lines).strip():
            return excerpt[:240]
    return item["title"]

def _build_search_text(item):
    parts = [item.get("title") or "", item.get("body") or ""]
    parts.extend(coord.without_intro(c.get("body") or "") for c in item.get("comments", []) if not _is_noise_bot_comment(c))
    parts.extend(coord.without_intro(c.get("body") or "") for t in item.get("reviewThreads", []) for c in t.get("comments", []) if not _is_noise_bot_comment(c))
    return "\n".join(parts).casefold()

def _item_columns(item):
    body_refs = _extract_refs((item.get("title") or "") + "\n" + (item.get("body") or ""))
    comment_refs = set().union(*(_extract_refs(coord.without_intro(c.get("body") or "")) for c in item.get("comments", []) if not _is_noise_bot_comment(c))) - body_refs
    labels = [v["name"] for v in item.get("labels", []) if isinstance(v, dict) and "name" in v]
    return (
        item["number"], item["kind"], item.get("state") or "OPEN", item["title"], description(item), item["url"],
        item.get("createdAt") or "", item.get("updatedAt") or "", fingerprint(item, True),
        encode(labels), encode(sorted(body_refs)), encode(sorted(comment_refs)), _build_search_text(item), encode(item),
    )

def init_db(db):
    if db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='kv'").fetchone():
        if db.execute("SELECT value FROM kv WHERE key='schema_version'").fetchone():
            return
    db.execute("PRAGMA journal_mode=WAL")
    db.execute("PRAGMA synchronous=NORMAL")
    for ddl in (
        "CREATE TABLE IF NOT EXISTS items(number INTEGER PRIMARY KEY,kind TEXT NOT NULL,state TEXT NOT NULL,"
        "title TEXT NOT NULL,description TEXT NOT NULL,url TEXT NOT NULL,created_at TEXT NOT NULL,updated_at TEXT NOT NULL,"
        "version TEXT NOT NULL,synced_at TEXT,labels_json TEXT NOT NULL,body_refs_json TEXT NOT NULL,comment_refs_json TEXT NOT NULL,"
        "search_text TEXT NOT NULL,group_name TEXT,group_reason TEXT,decision_state TEXT,decision_until TEXT,"
        "pending_manual INTEGER NOT NULL DEFAULT 0,wake INTEGER NOT NULL DEFAULT 1,inflight_token TEXT,delta_json TEXT,"
        "evidence_json TEXT,mail_failure_json TEXT,item_json TEXT NOT NULL)",
        "CREATE INDEX IF NOT EXISTS idx_items_state ON items(state)",
        "CREATE INDEX IF NOT EXISTS idx_items_queue ON items(wake,inflight_token,pending_manual,decision_state)",
        "CREATE TABLE IF NOT EXISTS decisions(id INTEGER PRIMARY KEY AUTOINCREMENT,number INTEGER NOT NULL,entry_json TEXT NOT NULL)",
        "CREATE INDEX IF NOT EXISTS idx_decisions_num ON decisions(number)",
        "CREATE TABLE IF NOT EXISTS updates(id INTEGER PRIMARY KEY AUTOINCREMENT,number INTEGER NOT NULL,entry_json TEXT NOT NULL)",
        "CREATE INDEX IF NOT EXISTS idx_updates_num ON updates(number)",
        "CREATE TABLE IF NOT EXISTS actions(token TEXT PRIMARY KEY,number INTEGER NOT NULL,status TEXT NOT NULL,record_json TEXT NOT NULL)",
        "CREATE INDEX IF NOT EXISTS idx_actions_num ON actions(number)",
        "CREATE TABLE IF NOT EXISTS kv(key TEXT PRIMARY KEY,value TEXT NOT NULL)",
    ):
        db.execute(ddl)
    if db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='records'").fetchone():
        _migrate_from_records(db)
    else:
        db.execute("INSERT OR REPLACE INTO kv VALUES ('schema_version', '\"2\"')")
    db.commit()

def _migrate_from_records(db):
    legacy = {k: json.loads(v) for k, v in db.execute("SELECT key, value FROM records")}
    for num in sorted(int(k) for k in legacy if k.isdigit() and isinstance(legacy[k], dict)):
        cols = _item_columns(legacy[str(num)])
        grp = legacy.get(f"group{num}") if isinstance(legacy.get(f"group{num}"), dict) else {}
        hist = legacy.get(f"log{num}") if isinstance(legacy.get(f"log{num}"), list) else []
        latest = hist[-1] if hist and isinstance(hist[-1], dict) else {}
        wake = 1 if (legacy.get(f"wake{num}") is True or not hist) else 0
        db.execute(
            "INSERT OR REPLACE INTO items(number,kind,state,title,description,url,created_at,updated_at,version,synced_at,"
            "labels_json,body_refs_json,comment_refs_json,search_text,group_name,group_reason,decision_state,decision_until,"
            "pending_manual,wake,inflight_token,delta_json,evidence_json,mail_failure_json,item_json) "
            "VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
            (*cols[:9], legacy.get(f"syncedAt{num}"), *cols[9:13], grp.get("name"), grp.get("reason"), latest.get("state"),
             latest.get("until"), 1 if latest.get("pending_manual") else 0, wake, legacy.get(f"inflight{num}"),
             encode(legacy[f"delta{num}"]) if f"delta{num}" in legacy else None,
             encode(legacy[f"evidence{num}"]) if f"evidence{num}" in legacy else None,
             encode(legacy[f"mailFailure{num}"]) if f"mailFailure{num}" in legacy else None, cols[13]),
        )
        db.executemany("INSERT INTO decisions(number,entry_json) VALUES (?,?)", [(num, encode(e)) for e in hist])
        db.executemany("INSERT INTO updates(number,entry_json) VALUES (?,?)", [(num, encode(u)) for u in legacy.get(f"updates{num}") or []])
    for k, v in legacy.items():
        if _HEX64_RE.fullmatch(k) and isinstance(v, dict) and isinstance(v.get("action"), dict) and isinstance(v["action"].get("number"), int):
            db.execute("INSERT OR REPLACE INTO actions(token,number,status,record_json) VALUES (?,?,?,?)", (k, v["action"]["number"], str(v.get("status") or "pending"), encode(v)))
        elif k in ("week", "mailThrough", "mailPending") or k.startswith(("mailSeen", "mailCreated", "mailFailure")):
            db.execute("INSERT OR REPLACE INTO kv VALUES (?,?)", (k, encode(v)))
    db.execute("INSERT OR REPLACE INTO kv VALUES ('schema_version', '\"2\"')")

def kv_get(db, key, default=None):
    row = db.execute("SELECT value FROM kv WHERE key=?", (str(key),)).fetchone()
    return json.loads(row[0]) if row else default

def kv_put(db, key, value):
    db.execute("INSERT OR REPLACE INTO kv VALUES (?,?)", (str(key), encode(value)))

def request_full(db, slot):
    """Under the shared file lock, coalesce outstanding slots until a verified scan."""
    if slot <= kv_get(db, "coveredSlot", 0):
        return False
    if slot > kv_get(db, "pendingSlot", 0):
        kv_put(db, "pendingSlot", slot)
        kv_put(db, "slotRetry", 0)
        kv_put(db, "slotCooldown", 0)
    return True


def branch_check_due(db, now):
    retry = kv_get(db, "branchRetry", {})
    cooldown = kv_get(db, "branchCooldown")
    due = kv_get(db, "conflictDue")
    return bool((due and due <= now) or (retry and retry["due"] <= now) or (cooldown and cooldown <= now))


def active_tasks(db):
    # Older databases stored one number or null.
    active = kv_get(db, "heavy")
    return [active] if isinstance(active, int) else (active or [])


def development_active(record):
    return record.get("step") in ("reserve", "bind")


def current_task(db, number):
    dev = kv_get(db, f"prDevelopment:{number}", {})
    return dev if development_active(dev) else kv_get(db, f"task:{number}", {})


def get_item(db, number):
    row = db.execute("SELECT item_json FROM items WHERE number=?", (int(number),)).fetchone()
    return json.loads(row[0]) if row else None

def _invalidate_pending_actions(db, number, reason):
    for token, raw in db.execute("SELECT token, record_json FROM actions WHERE number=? AND status='pending'", (number,)):
        rec = json.loads(raw)
        if reason == "Manual review" and rec["action"].get("manualScope"):
            continue
        rec["status"], rec["error"] = "invalidated", reason
        db.execute("UPDATE actions SET status='invalidated', record_json=? WHERE token=?", (encode(rec), token))

def hard_hold(db, item):
    return (any(label["name"].casefold() == "no bot" for label in item.get("labels", []))
            or kv_get(db, f"manualHold:{item['number']}", False))


def manual_label(item):
    return any(l["name"].casefold() == coord.MANUAL for l in item.get("labels", []))


def manual_review(db, item):
    """Also gate a freshly fetched PR before the next durable sync."""
    if not item or item.get("kind") != "pullRequest":
        return None
    n = item["number"]
    state = kv_get(db, f"manualReview:{n}", {})
    if state.get("active"):
        return state
    reason = None
    if manual_label(item):
        reason = "label"
    elif kv_get(db, f"direction:{n}", {}).get("action") == "taken-over":
        reason = "taken-over"
    elif item["state"] == "OPEN":
        counts = coord.review_counts(item)
        reason = next((k for k, limit in coord.LIMITS.items()
                       if counts[k] >= limit > state.get("releasedCounts", {}).get(k, 0)), None)
    if reason:
        return dict(state, active=True, reason=reason, since=now_iso())
    return None


def protect_review(db, item):
    state = manual_review(db, item)
    if not state:
        return
    n = item["number"]
    if manual_label(item):
        state["labeled"] = True
    for note in item["comments"]:
        if _sender(note) == comment_bot.SLUG and note["body"].strip() == coord.HANDOFF:
            state.pop("pending", None)
            state["receipt"] = note["url"]
            break
    if not kv_get(db, f"manualReview:{n}", {}).get("active"):
        db.execute("UPDATE items SET evidence_json=NULL WHERE number=?", (n,))
    kv_put(db, f"manualReview:{n}", state)
    _invalidate_pending_actions(db, n, "Manual review")
    for prefix in ("follow", "notice", "codex", "uiPending", "conflictFollowup"):
        db.execute("DELETE FROM kv WHERE key=?", (f"{prefix}:{n}",))


def restriction(db, item, operation, *, check_pause=True):
    return policy.decide(item["number"], operation, hard_hold(db, item), manual_review(db, item),
                         pause_reason(db, item, directed=policy.directed(item["number"], operation)) if check_pause else None)


def protected(db, item):
    """Automation discovery only. Explicit actions go through restriction()."""
    return bool(hard_hold(db, item) or manual_review(db, item))


def codex_label_needed(db, item):
    clock = coord.clock_for(item, kv_get(db, f"codex:{item['number']}"), time.time())
    # Keep an existing label across successive heads until review finishes.
    return coord.review(item, clock) == "waiting" and (
        any(v["name"] == coord.LABEL for v in item["labels"]) or time.time() >= coord.label_due(clock))


def codex_state(db, item):
    if item["kind"] != "pullRequest":
        return None
    clock = coord.clock_for(item, kv_get(db, f"codex:{item['number']}"), time.time())
    return coord.review(item, clock)


def human_inputs(db, item):
    notes = coord.signals(item)
    # Exclude legacy personal replies only on exact local proof of the original text and URL.
    if not any(n["kind"] == "owner" for n in notes):
        return notes
    original = {}
    for token, raw in db.execute("SELECT token,record_json FROM actions WHERE number=? "
                                 "AND status IN ('done','already_satisfied')", (item["number"],)):
        rec = json.loads(raw)
        action = rec["action"]
        text = action.get("comment") or (action.get("value") if action.get("op") == "comment" else None)
        if text and rec.get("receipt") and action.get("sender", "tisfeng") == "tisfeng":
            original[rec["receipt"]] = f"{text}\n\n<!-- maintainer-inbox:{token} -->"
    verified = {c["url"] for c in item["comments"] if _sender(c) == "tisfeng" and c.get("url") in original
                and c.get("body") == original[c["url"]]}
    return [n for n in notes if n["url"] not in verified]


def attention(db, item):
    notes = human_inputs(db, item)
    prior = kv_get(db, f"direction:{item['number']}", {})
    if (notes or prior) and prior.get("snapshot") != digest(notes):
        return "owner-review" if any(x["kind"] == "owner" and x not in prior.get("inputs", []) for x in notes) else "human-review"
    return prior.get("action")


def manual_pause(db, item):
    # New human restrictions still matter even while review and CI are muted.
    if kv_get(db, "settling", {}).get(str(item["number"]), 0) > time.time():
        return "settling"
    status = attention(db, item)
    if status in ("owner-review", "human-review", "human-hold", "paused"):
        return status
    return None


def author_blocked(db, item):
    wait = kv_get(db, f"waiting:{item['number']}", {})
    return (wait.get("state") == "author" and wait.get("authorBlocker")
            and wait.get("signal") == pr_signal(item))


def pause_reason(db, item, *, directed=False):
    if not directed and kv_get(db, "settling", {}).get(str(item["number"]), 0) > time.time():
        return "settling"
    status = attention(db, item)
    if status in ("owner-review", "human-review", "human-hold", "paused", "taken-over"):
        return status
    if codex_state(db, item) == "waiting":
        return "await-codex"
    return None


def verification_candidates(db, *, include_blocked=False):
    """Open queued items eligible for a foreground recheck, never write authorization."""
    active = set(active_tasks(db))
    for n, raw, state, until, wake in db.execute("""
        SELECT number,item_json,decision_state,decision_until,wake FROM items
        JOIN kv ON kv.key='uiPending:' || items.number
        WHERE items.state='OPEN' AND inflight_token IS NULL ORDER BY number"""):
        if n in active or (state == "deferred" and (not until or until > today())):
            continue
        item = json.loads(raw)
        if item["kind"] == "pullRequest":
            if item.get("isDraft") or item.get("baseRefName") != "dev" or author_blocked(db, item):
                continue
        elif kv_get(db, f"qualityWarning:{n}") or (state == "author" and not wake):
            continue
        decision = db.execute("SELECT entry_json FROM decisions WHERE number=? ORDER BY id DESC LIMIT 1", (n,)).fetchone()
        if decision and json.loads(decision[0]).get("progress") == "pending":
            continue
        if not include_blocked and kv_get(db, f"uiPending:{n}").get("retryAfter", 0) > time.time():
            continue
        if not protected(db, item) and not pause_reason(db, item):
            yield n


def ui_labeled(item):
    return any(label["name"].casefold() == UI_LABEL.casefold() for label in item["labels"])


def conflict_allowed(db, item):
    """Only factual conflict labels and mechanical repairs may cross a decision wait."""
    if item["kind"] != "pullRequest" or hard_hold(db, item):
        return False
    manual = manual_review(db, item)
    if manual and not (manual_label(item) and manual.get("labeled")):
        return False
    reason = pause_reason(db, item)
    if reason == "human-hold":
        return kv_get(db, f"direction:{item['number']}", {}).get("decisionOnly") is True
    return not reason or (reason == "taken-over" and bool(manual))


def mechanical_only(db, item):
    return bool(manual_review(db, item) or attention(db, item) == "human-hold")


def ui_blocked(db, item):
    return ui_labeled(item) or bool(kv_get(db, f"uiPending:{item['number']}"))


def ui_result_current(db, item):
    result = kv_get(db, f"uiResult:{item['number']}", {})
    return (result.get("outcome") in ("verified", "cancelled")
            and result.get("version") == fingerprint(item, True))


def needs_quality_check(db, item):
    if kv_get(db, f"qualityWarning:{item['number']}"):
        return quality.eligible(item, None, warned=True)
    if not quality.eligible(item, kv_get(db, "qualitySince")):
        return False
    passed = kv_get(db, f"qualityPass:{item['number']}", {})
    return not passed or (quality.is_bug(item) and not quality.sufficient(passed))


def _require_label_receipt(db, item, action):
    op = action["op"]
    if op == "intake":
        labels = set(action.get("labels", [])) - PRIORITY - {"needs triage", CONFLICT}
    elif op in ("label", "unlabel"):
        label = action["value"].strip().casefold()
        labels = {label} if op == "label" and label == "needs decision" else set()
    else:
        return
    if labels:
        require_explanation(item, action.get("explanation"))
    if "needs decision" in labels:
        row = db.execute("SELECT entry_json FROM decisions WHERE number=? ORDER BY id DESC LIMIT 1",
                         (item["number"],)).fetchone()
        entry = json.loads(row[0]) if row else {}
        if (entry.get("version") != fingerprint(item, True) or not decision_basis(entry)
                or entry.get("progress") != "public" or entry.get("explanation") != action["explanation"]):
            raise ValueError("Record the current owner decision and its public explanation first")


def decision_basis(entry):
    return (entry.get("expectedState") == "needs decision"
            and entry.get("state") == "shown" and entry.get("pending_manual") is True
            and all(isinstance(entry.get(k), str) and entry[k].strip()
                    for k in ("question", "options", "recommendation", "ownerOnly")))


def guard(db, item, action, *, matched=False, operation=None):
    # Release follow-up has its own verified close path (outreach.close_released).
    if (item["kind"] == "issue" and action.get("op") == "close" and not matched
            and (any(label["name"].casefold() == "fixed in next release" for label in item["labels"])
                 or summary(db, item["number"])["awaiting_release"])):
        raise ValueError("Awaiting release: use verified release follow-up")
    if action.get("op") in ("label", "unlabel") and action["value"].strip().casefold() in (ADMITTED.casefold(), INVITED.casefold()):
        raise ValueError("Use the PR admission workflow")
    if action.get("op") in ("label", "unlabel") and action["value"].strip().casefold() in quality.LABELS:
        raise ValueError("Use the verified quality workflow")
    if (not policy.scope() and action.get("op") in ("label", "unlabel") and action.get("value") == CONFLICT
            and conflict_allowed(db, item)):
        return  # preview and apply both verify the live head and mergeability
    op = operation or action.get("op")
    if action.get("op") in ("label", "unlabel") and action["value"].strip().casefold() in ("no bot", coord.MANUAL):
        raise ValueError("Manual-only label")
    reason = restriction(db, item, op, check_pause=bool(action.get("op") and not matched)
                         or policy.directed(item["number"], op))
    if reason in ("no bot/manualHold", "manual review"):
        raise ValueError("Manual-only: " + reason)
    if reason and not (reason == "await-codex" and action.get("op") in ("label", "unlabel")
                       and action["value"].strip().casefold() == coord.LABEL.casefold()):
        raise ValueError("Maintenance paused: " + reason)
    if not matched and action.get("op"):
        if (action.get("warning") or action.get("quality")) and (ui_blocked(db, item) or item["number"] in active_tasks(db)):
            raise ValueError("Finish verification and reconcile the UI queue first")
        assessment = action.get("warning") or action.get("quality")
        if assessment and (assessment.get("bug") or quality.is_bug(item)) and (
                assessment.get("attempt") not in ("not-reproduced", "insufficient-context")
                or not (assessment.get("evidence") or "").strip()):
            raise ValueError("Preview again with the current Bug investigation")
        if assessment and quality.closure_label(assessment) == quality.UNREPRODUCED:
            check_unreproduced(db, item, action)
        elif action.get("quality"):
            require_quality_deadline(db, item, action.get("warningToken"))
        elif (action["op"] == "close" and action.get("state_reason") == "not_planned"
              and kv_get(db, f"qualityWarning:{item['number']}")):
            raise ValueError("Use quality-close for a pending quality warning")
        elif action.get("warning") and (not needs_quality_check(db, item)
                                        or kv_get(db, f"qualityWarning:{item['number']}")):
            raise ValueError("Quality warning already handled")
        if item["kind"] == "pullRequest" and not item.get("isDraft") and (
                (action["op"] == "label" and action["value"].strip().casefold() == "needs author")
                or (action["op"] == "intake" and action.get("state") == "needs author")):
            if not author_blocked(db, item):
                raise ValueError("Record current author-only blocker and attempted work first")
        _require_label_receipt(db, item, action)
        if (action["op"] in ("handoff", "ui-defer", "reserve")
                or (action["op"] == "label" and action["value"].strip().casefold() in ("investigating", "in progress", "awaiting implementation"))):
            if needs_quality_check(db, item):
                checking = action["op"] == "ui-defer" or (
                    action["op"] == "reserve" and action.get("purpose") == "reproduction")
                if not checking or not quality.is_bug(item) or kv_get(db, f"qualityWarning:{item['number']}"):
                    raise ValueError("Review evidence and verify Bug logs or confirm the problem first")
        auxiliary = (action["op"] in ("label", "unlabel")
                     and action.get("value", "").strip().casefold() == coord.LABEL.casefold())
        if (action["op"] == "comment" and not action.get("warning")
                and action.get("purpose") not in ("answer", "request", "decision", "result", "notice")):
            raise ValueError("Skip routine acknowledgements; specify public comment purpose")
        if auxiliary:
            if item["kind"] != "pullRequest" or codex_label_needed(db, item) != (action["op"] == "label"):
                raise ValueError("Codex review state changed")
    if (not matched and action.get("op") in ("label", "unlabel")
            and action["value"].strip().casefold() == UI_LABEL.casefold()):
        if bool(kv_get(db, f"uiPending:{item['number']}")) != (action["op"] == "label"):
            raise ValueError("UI queue changed")
        if action["op"] == "unlabel" and not ui_result_current(db, item):
            raise ValueError("Missing current UI result")


def latest_label_event(n, label):
    last = None
    page = 1
    while True:
        events = api(f"repos/{REPO}/issues/{n}/events?per_page=100&page={page}")
        for event in events:
            if (event["event"] in ("labeled", "unlabeled")
                    and (event.get("label") or {}).get("name", "").casefold() == label):
                last = event
        if len(events) < 100:
            break
        page += 1
    return last


def maintainer_removal(n, label):
    last = latest_label_event(n, label)
    actor = (last or {}).get("actor") or {}
    if (not last or last["event"] != "unlabeled" or actor.get("type") != "User"
            or last.get("performed_via_github_app") or not actor.get("login")):
        return None
    permission = api(f"repos/{REPO}/collaborators/{quote(actor['login'], safe='')}/permission")
    if permission["permission"] not in ("admin", "maintain", "write"):
        return None
    return last


def check_release(db, item):
    """Never clear a hold on absence alone. Verify latest label event and actor."""
    n = item["number"]
    key = f"manualHold:{n}"
    if not kv_get(db, key) or any(l["name"].casefold() == "no bot" for l in item["labels"]):
        return False
    last = maintainer_removal(n, "no bot")
    if not last:
        return False
    actor = last["actor"]
    live = next(fetch(item["kind"], n))
    if fingerprint(live, True) != fingerprint(item, True):
        return False
    db.execute("DELETE FROM kv WHERE key=?", (key,))
    db.execute("UPDATE items SET wake=1 WHERE number=?", (n,))
    kv_put(db, f"releaseHold:{n}", dict(actor=actor["login"], event=last["id"]))
    return True


def classification(item):
    labels = {label["name"] for label in item["labels"]}
    return labels & (ISSUE if item["kind"] == "issue" else PR), labels & PRIORITY


def intake_labels(item, priority, state=None):
    states, priorities = classification(item)
    if priority not in PRIORITY or len(states) > 1 or len(priorities) > 1:
        raise ValueError("Invalid priority or ambiguous classification")
    if item["kind"] == "issue":
        if state not in (None, "needs triage"):
            raise ValueError("Issue intake only supports needs triage")
        state = "needs triage"
    elif item["kind"] != "pullRequest" or state not in PR:
        raise ValueError("PR intake requires an assessed state")
    elif (states and state not in states) or (priorities and priority not in priorities):
        raise ValueError("Intake cannot change existing labels")
    return ([] if states else [state]) + ([] if priorities else [priority])


def conflict_change(item, branch):
    if (item["kind"] != "pullRequest" or not branch or branch.get("state") != "OPEN"
            or branch["number"] != item["number"] or branch["headRefOid"] != item["headRefOid"]
            or branch.get("mergeable") not in ("MERGEABLE", "CONFLICTING")):
        return None
    present = any(l["name"] == CONFLICT for l in item["labels"])
    if present != (branch["mergeable"] == "CONFLICTING"):
        return "unlabel" if present else "label"
    return None


def verify_review_transition(item, action):
    if item["kind"] != "pullRequest":
        return
    op = action["op"]
    label = action.get("value", "").casefold() if op in ("label", "unlabel") else None
    # A two-step status change may finish after the base has moved.
    keeps_review = (op == "unlabel" and label in PR
                    and classification(item)[0] - {label} == {"needs review"})
    if not (keeps_review or (op == "label" and label == "needs review")
            or (op == "intake" and action["state"] == "needs review")):
        return
    if CONFLICT in action.get("labels", []) or any(l["name"] == CONFLICT for l in item["labels"]):
        raise ValueError("Remove the conflict marker before needs review")
    n = _parse_positive_number(item["number"])
    branch = query(f"pullRequest(number:{n}){{number state headRefOid baseRefName mergeable}}")["pullRequest"]
    if (not branch or branch["number"] != n or branch["state"] != "OPEN"
            or branch["headRefOid"] != item["headRefOid"] or branch["baseRefName"] != item["baseRefName"]
            or branch["mergeable"] != "MERGEABLE"):
        raise ValueError("Confirm a conflict-free PR before needs review")


def verify_conflict(item, op):
    n = _parse_positive_number(item["number"])
    branch = query(f"pullRequest(number:{n}){{number state headRefOid mergeable}}")["pullRequest"]
    if conflict_change(item, branch) != op:
        raise ValueError("Unconfirmed or changed conflict status")


def placeholder(title):
    return bool(re.fullmatch(r"(?:[🐞🚀]?\s*(?:反馈问题|功能建议|bug report|feature request|bug|help|问题|求助)[:：]?\s*)?(?:请填写标题，不要留空|Please fill in the title, don't leave it blank)?", title.strip(), re.I))


def assessment_ok(entry):
    data = entry.get("assessment") or {}
    return isinstance(data, dict) and data.get("decision") in ("product", "risk", "policy") and all(
        isinstance(data.get(key), str) and data[key].strip()
        for key in ("scenario", "maintainer", "value", "approach", "implementation", "verification",
                    "evidence", "recommendation", "question"))


def review_label_echo(db, old, item, fields):
    # Suppress only a second local wake. Still store the update and process the delivery.
    if not old or set(fields) - {"labels", "updatedAt"} or "labels" not in fields:
        return False
    before, after = ({v["name"] for v in row["labels"]} for row in (old, item))
    if before ^ after != {coord.LABEL}:
        return False
    op = "label" if coord.LABEL in after else "unlabel"
    return bool(db.execute("""
        SELECT 1 FROM actions WHERE number=? AND status='done'
        AND json_extract(record_json,'$.resolution')='executed'
        AND json_extract(record_json,'$.action.version')=?
        AND json_extract(record_json,'$.action.op')=?
        AND json_extract(record_json,'$.action.value')=?
        AND abs(julianday(json_extract(record_json,'$.verifiedAt')) - julianday(?)) * 86400 <= 60
        LIMIT 1""", (item["number"], fingerprint(old, True), op, coord.LABEL, item.get("updatedAt"))).fetchone())


def _upsert_item(db, item, fetched=False):
    number, old = item["number"], get_item(db, item["number"])
    if old and fetched and (pending := kv_get(db, f"uiPending:{number}")) and pending.get("retryAfter"):
        if old.get("headRefOid") != item.get("headRefOid") or coord.signals(old) != coord.signals(item):
            pending.pop("retryAfter")
            pending.pop("blocker", None)
            kv_put(db, f"uiPending:{number}", pending)
    if fetched and (item["state"] != "OPEN" or protected(db, item)):
        db.execute("DELETE FROM kv WHERE key=?", (f"uiPending:{number}",))
    if fetched and any(l["name"].casefold() == "no bot" for l in item.get("labels", [])):
        kv_put(db, f"manualHold:{number}", "label")
    if fetched and item["kind"] == "pullRequest":
        if (old and item["state"] == "OPEN" and any(l["name"] == CONFLICT for l in old["labels"])
                and not any(l["name"] == CONFLICT for l in item["labels"])):
            kv_put(db, f"conflictFollowup:{number}", dict(at=now_iso(), head=item.get("headRefOid")))
        protect_review(db, item)
        key = f"codex:{number}"
        clock = coord.clock_for(item, kv_get(db, key), time.time())
        if clock and not protected(db, item):
            clock["waiting"] = coord.review(item, clock) == "waiting"
            clock["nextCheck"] = clock["deadline"]
            if clock["waiting"] and time.time() < coord.label_due(clock) and not any(
                    v["name"] == coord.LABEL for v in item["labels"]):
                clock["nextCheck"] = coord.label_due(clock)
            kv_put(db, key, clock)
        else:
            db.execute("DELETE FROM kv WHERE key=?", (key,))
    changed = not old or fingerprint(old) != fingerprint(item)
    cols, synced_at = _item_columns(item), (now_iso() if fetched else None)
    if old is None:
        db.execute(
            "INSERT INTO items(number,kind,state,title,description,url,created_at,updated_at,version,synced_at,"
            "labels_json,body_refs_json,comment_refs_json,search_text,wake,item_json) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,1,?)",
            (*cols[:9], synced_at, *cols[9:13], cols[13]),
        )
    else:
        db.execute(
            "UPDATE items SET kind=?,state=?,title=?,description=?,url=?,created_at=?,updated_at=?,version=?,"
            "synced_at=COALESCE(?,synced_at),labels_json=?,body_refs_json=?,comment_refs_json=?,search_text=?,item_json=? WHERE number=?",
            (*cols[1:9], synced_at, *cols[9:13], cols[13], number),
        )
    if changed:
        fields = sorted(k for k in item if not old or old.get(k) != item[k])
        upd = dict(
            observed_at=now_iso(), updated_at=item.get("updatedAt"), fields=fields, previous_state=(old or {}).get("state"),
            state=item.get("state"), labels=[lbl["name"] for lbl in item.get("labels", [])], merged_at=item.get("mergedAt"),
            merge_commit=(item.get("mergeCommit") or {}).get("oid"), closing_issues=[r["url"] for r in item.get("closingIssuesReferences", [])],
            references=sorted(_extract_refs(item.get("body") or "")),
        )
        if fetched and review_label_echo(db, old, item, fields):
            upd["reviewLabelEcho"] = True
        else:
            db.execute("UPDATE items SET wake=1, delta_json=? WHERE number=?", (encode(fields), number))
        db.execute("INSERT INTO updates(number, entry_json) VALUES (?,?)", (number, encode(upd)))
    if item.get("state") == "GONE":
        _invalidate_pending_actions(db, number, "Item marked GONE on sync")
    return changed

# MARK: - Sync & Search
def _collect_changed_open_numbers(db, kind, force_full, branch_rows=None):
    if force_full or fetch is not _ORIG_FETCH:
        return None
    cached = {}
    for num, upd, raw in db.execute("SELECT number, updated_at, item_json FROM items WHERE state='OPEN' AND kind=?", (kind,)):
        data = json.loads(raw)
        cached[num] = (upd, len(data.get("comments", [])), data.get("headRefOid"), len(data.get("reviews", [])), len(data.get("reviewThreads", [])), data.get("commits"))
    plural = kind + "s"
    page_size = 25 if kind == "pullRequest" else 100
    extra = "headRefOid reviews{totalCount} reviewThreads{totalCount} " + CI_SEL if kind == "pullRequest" else ""
    if branch_rows is not None:
        import branch_update
        extra += " " + branch_update.FIELDS
    cursor, open_nums, to_fetch = None, set(), []
    while True:
        page = query(f"{plural}(states:OPEN,first:{page_size},after:{encode(cursor)}){{{PAGE} nodes{{number updatedAt comments{{totalCount}} {extra}}}}}")[plural]
        if branch_rows is not None:
            branch_rows.extend(page["nodes"])
        for row in page["nodes"]:
            num = row["number"]
            open_nums.add(num)
            old = cached.get(num)
            if old and old[0] == row["updatedAt"] and old[1] == row["comments"]["totalCount"] and (
                kind != "pullRequest" or (old[2] == row.get("headRefOid") and old[3] == row["reviews"]["totalCount"] and old[4] == row["reviewThreads"]["totalCount"] and old[5] == row.get("commits"))
            ):
                continue
            to_fetch.append(num)
        if not page["pageInfo"]["hasNextPage"]:
            return open_nums, to_fetch
        cursor = page["pageInfo"]["endCursor"]

def _apply_fetch_results(db, ordered, found, not_found, changed, gone, *, require_existing=False):
    for num in ordered:
        if num in found:
            if _upsert_item(db, found[num], fetched=True):
                changed.append(num)
        elif num in not_found:
            old = get_item(db, num)
            if old and _upsert_item(db, dict(old, state="GONE", goneAt=today()), fetched=True):
                changed.append(num)
            if old or not require_existing:
                gone.append(num)

def sync_numbers(db, numbers, kinds=None):
    unique = list(dict.fromkeys(_parse_positive_number(n) for n in numbers))
    found, not_found = fetch_many(unique, kinds=kinds)
    changed, gone = [], []
    _apply_fetch_results(db, unique, found, not_found, changed, gone)
    return {"open": db.execute("SELECT count(*) FROM items WHERE state='OPEN'").fetchone()[0], "changed": sorted(changed), "gone": sorted(gone)}

def evidence_members(evidence):
    members = evidence.get("members", {}) if isinstance(evidence, dict) else None
    if not isinstance(members, dict):
        return None
    try:
        return {_parse_positive_number(key): version for key, version in members.items()}
    except ValueError:
        return None

def members_current(db, evidence, *, live=False):
    members = evidence_members(evidence)
    if not members:
        return members is not None
    if live:
        found, _ = fetch_many(members)
        return all(n in found and fingerprint(found[n], True) == version for n, version in members.items())
    stale = kv_get(db, "staleEvidenceMembers", [])
    for n, version in members.items():
        row = db.execute("SELECT version,state FROM items WHERE number=?", (n,)).fetchone()
        if n in stale or not row or row[1] == "GONE" or row[0] != version:
            return False
    return True

def sync(db, force_full=False):
    week = today()[:4] + date.fromisoformat(today()).strftime("%W")
    full = force_full or (kv_get(db, "week") != week)
    previous_open = {r[0]: r[1] for r in db.execute("SELECT number, kind FROM items WHERE state='OPEN'")}
    changed, gone, live_open = [], [], set()
    for kind in ("issue", "pullRequest"):
        res = _collect_changed_open_numbers(db, kind, full)
        if res is None:
            for item in fetch(kind):
                live_open.add(item["number"])
                if _upsert_item(db, item, fetched=True):
                    changed.append(item["number"])
        else:
            open_nums, to_fetch = res
            live_open |= open_nums
            found, not_found = fetch_many(to_fetch, kinds={n: kind for n in to_fetch})
            _apply_fetch_results(db, to_fetch, found, not_found, changed, gone, require_existing=True)
    if full:
        kv_put(db, "week", week)
    if missing := sorted(set(previous_open) - live_open):
        found, not_found = fetch_many(missing, kinds=previous_open)
        _apply_fetch_results(db, missing, found, not_found, changed, gone, require_existing=True)
    # Closed evidence members are absent from the open-item scan.
    members = set()
    for (raw,) in db.execute("SELECT evidence_json FROM items WHERE state='OPEN' AND evidence_json IS NOT NULL"):
        members.update(evidence_members(json.loads(raw)) or {})
    refresh = sorted(members - live_open - previous_open.keys())
    stale = []
    if refresh:
        try:
            found, not_found = fetch_many(refresh)
        except ApiError:
            stale = refresh
        else:
            _apply_fetch_results(db, refresh, found, not_found, changed, gone)
    kv_put(db, "staleEvidenceMembers", stale)
    return {"open": db.execute("SELECT count(*) FROM items WHERE state='OPEN'").fetchone()[0], "changed": sorted(changed), "gone": sorted(gone)}

def search(db, term):
    term = term.strip().casefold()
    cols = "number, kind, state, title, description, url, synced_at"
    if m := re.fullmatch(r"#?([1-9][0-9]*)", term):
        try:
            num = _parse_positive_number(m[1])
        except ValueError:
            return []
        rows = db.execute(f"SELECT {cols} FROM items WHERE number=?", (num,)).fetchall()
    elif not term:
        rows = db.execute(f"SELECT {cols} FROM items WHERE state='OPEN' ORDER BY number DESC").fetchall()
    else:
        rows = db.execute(f"SELECT {cols} FROM items WHERE state='OPEN' AND instr(search_text, ?) > 0 ORDER BY number DESC", (term,)).fetchall()
    return [dict(number=r[0], kind=r[1], state=r[2], title=r[3], description=r[4], url=r[5], synced_at=r[6]) for r in rows]

# MARK: - Mail Updates
def _get_mail_failure(db, number):
    row = db.execute("SELECT mail_failure_json FROM items WHERE number=?", (number,)).fetchone()
    return json.loads(row[0]) if row and row[0] else kv_get(db, f"mailFailure{number}")

def mail_window(db, full=False):
    now = int(time.time())
    overlap = 86400 if full else 300
    return dict(through=now, query=f'from:notifications@github.com subject:"{REPO}" after:{kv_get(db, "mailThrough", now - 7 * 86400) - overlap}')

def mail_events(db, messages):
    """Keep only the item and an opaque delivery key, never email content."""
    pending = kv_get(db, "mailPending", {})
    for msg in messages:
        sender = msg["from_"].strip()
        if not re.search(r"(?:^|[\s<])notifications@github\.com>?$", sender, re.I):
            continue
        match = re.fullmatch(rf"(Re:\s*)?\[{re.escape(REPO)}\] .+ \((Issue|PR) #([1-9][0-9]*)\)", msg["subject"].strip(), re.I | re.S)
        if not match:
            continue
        num, mid = int(match[3]), msg.get("id")
        if mid:
            key = "mailSeen" + digest(mid)
            if not kv_get(db, key) and not kv_get(db, "gmail:" + mid):
                rec = dict(number=num, status="new", received=now_iso())
                if (re.fullmatch(r'["]?github-actions\[bot\]["]?\s+<?notifications@github\.com>?', sender, re.I)
                        and (re.match(r"^github-actions\[bot\] (?:left a comment|commented) "
                                     + re.escape(f"({REPO}#{num})") + r"\s+Bot automatically translated this content\.",
                                     msg.get("snippet") or "")
                             or (msg.get("snippet") or "").startswith("@github-actions[bot] commented on this pull request."))):
                    rec["candidate"] = "translation"
                kv_put(db, "gmail:" + mid, rec)
            if re.search(r"\b(?:github-actions|issues-translate-bot)\[bot\]", sender, re.I):
                kv_put(db, key, True)
                continue
        elif match[1]:
            continue
        else:
            key = f"mailCreated{num}"
        if not kv_get(db, key):
            pending[key] = [num, "issue" if match[2].lower() == "issue" else "pullRequest"]
    kv_put(db, "mailPending", pending)
    return dict(pending=len(pending))

def drain_mail(db):
    pending = kv_get(db, "mailPending", {})
    kinds = dict(pending.values())
    result = dict(refreshed=[], gone=[], failed=[])
    db.commit()
    for number in sorted(kinds):
        failure = _get_mail_failure(db, number)
        try:
            with db:
                outcome = sync_numbers(db, [number], kinds=kinds)
                remaining = {k: v for k, v in pending.items() if v[0] != number}
                for key, (target, _) in pending.items():
                    if target == number:
                        kv_put(db, key, True)
                kv_put(db, "mailPending", remaining)
                if failure and not failure.get("resolved_at"):
                    resolved = dict(failure, resolved_at=now_iso())
                    db.execute("UPDATE items SET mail_failure_json=? WHERE number=?", (encode(resolved), number))
                    kv_put(db, f"mailFailure{number}", resolved)
        except (ApiError, subprocess.SubprocessError, OSError, ValueError, KeyError, TypeError, StopIteration) as exc:
            err = dict(number=number, kind=kinds[number], attempts=(failure["attempts"] if failure and not failure.get("resolved_at") else 0) + 1,
                       failed_at=now_iso(), reason=f"{type(exc).__name__}: {exc}"[:1000])
            with db:
                db.execute("UPDATE items SET mail_failure_json=? WHERE number=?", (encode(err), number))
                kv_put(db, f"mailFailure{number}", err)
            result["failed"].append(err)
            continue
        pending = remaining
        result["gone" if outcome["gone"] else "refreshed"].append(number)
    return result

def sync_mail(db, messages, through):
    if not isinstance(messages, list) or not 0 < through <= int(time.time()):
        raise ValueError("Expected a message array and a valid mail-window timestamp")
    if any(not isinstance(m, dict) or not isinstance(m.get("id"), str) or not m["id"].strip() for m in messages):
        raise ValueError("Missing Gmail message ID")
    mail_events(db, messages)
    kv_put(db, "mailThrough", max(through, kv_get(db, "mailThrough", 0)))
    return dict(drain_mail(db), through=kv_get(db, "mailThrough"))

# MARK: - Summaries, Listing & Recording
_SUMMARY_COLS = (
    "number, kind, state, title, description, url, created_at, version, synced_at, "
    "labels_json, body_refs_json, comment_refs_json, group_name, group_reason, "
    "decision_state, decision_until, pending_manual, wake, inflight_token, delta_json, evidence_json, item_json"
)

def _row_to_summary(db, row, today_str):
    (num, kind, state, title, desc, _url, created_at, version, synced_at, labels_j, body_j, cmt_j,
     grp_n, grp_r, dec_s, dec_u, pending_m, wake, inflight, delta_j, ev_j, item_j) = row
    labels = json.loads(labels_j)
    active = bool(wake or (dec_u and dec_u <= today_str) or not dec_s or inflight or pending_m)
    awaiting = state == "OPEN" and (dec_s == "release" or any(lbl.casefold() == "fixed in next release" for lbl in labels))
    ev_current = False
    if ev_j:
        ev = json.loads(ev_j)
        head = (json.loads(item_j) or {}).get("headRefOid") if kind == "pullRequest" else None
        ev_current = bool(isinstance(ev, dict) and ev.get("version") == version and (not head or ev.get("head") == head)
                          and members_current(db, ev))
    return dict(
        number=num, title=title, description=desc, kind=kind, state=state, created=created_at, labels=labels,
        require_app_version=kind == "issue" and "bug" in labels and created_at >= "2026-12-08T10:08:02Z",
        version=version, references=json.loads(body_j), comment_references=json.loads(cmt_j), chat=None,
        group={"name": grp_n, "reason": grp_r} if grp_n else None, decision=dec_s, awaiting_release=awaiting,
        pending_manual=bool(pending_m), active=active, inflight=inflight, synced_at=synced_at,
        changed=json.loads(delta_j) if delta_j else None, evidence_current=ev_current,
    )

def summary(db, number):
    row = db.execute(f"SELECT {_SUMMARY_COLS} FROM items WHERE number=?", (_parse_positive_number(number),)).fetchone()
    if not row:
        raise ValueError(f"Unknown item {number}")
    info = _row_to_summary(db, row, today())
    info["chat"] = current_task(db, number).get("thread")
    return info

def decision_current(db, number):
    item = get_item(db, number)
    if ui_blocked(db, item) or attention(db, item) not in (None, "assessed"):
        return False
    row = db.execute("SELECT entry_json FROM decisions WHERE number=? ORDER BY id DESC LIMIT 1", (number,)).fetchone()
    entry = json.loads(row[0]) if row else {}
    return (entry.get("state") == "shown" and entry.get("pending_manual") is True
            and entry.get("version") == fingerprint(get_item(db, number), True) and assessment_ok(entry))


def _list_rows(db, args):
    today_str = today()
    extra = " OR wake=1" if getattr(args, "queue", False) else ""
    rows = db.execute(f"SELECT {_SUMMARY_COLS} FROM items WHERE state='OPEN' OR inflight_token IS NOT NULL OR decision_state='shown' OR pending_manual=1{extra} ORDER BY number").fetchall()
    items = [_row_to_summary(db, r, today_str) for r in rows]
    tasks = {k: json.loads(v).get("thread") for k, v in db.execute("SELECT key,value FROM kv WHERE key GLOB 'task:*'")}
    for number in active_tasks(db):
        tasks[f"task:{number}"] = current_task(db, number).get("thread")
    for item in items:
        item["chat"] = tasks.get("task:" + str(item["number"]))
    if getattr(args, "daily", False) or not getattr(args, "all", False):
        items = [r for r in items if not protected(db, get_item(db, r["number"]))]
    if getattr(args, "daily", False):
        items = [r for r in items if r["kind"] != "issue" or decision_current(db, r["number"])]
        return [r for r in items if r["state"] == "OPEN" and not r["awaiting_release"] and (r["active"] or r["decision"] == "shown")]
    if getattr(args, "states", None):
        wanted = {s.strip() for c in args.states for s in c.split(",") if s.strip()}
        if bad := (wanted - set(FILTER_STATES)):
            raise ValueError(f"Unsupported filter state: {next(iter(bad))}")
        return [r for r in items if ({r["decision"] or "unassigned"} | ({"active"} if r["active"] else set()) | ({"inflight"} if r["inflight"] else set())) & wanted]
    if getattr(args, "all", False):
        return items
    if getattr(args, "queue", False):
        return [r for r in items if r["active"] or r["inflight"] or r["decision"] == "shown" or r["pending_manual"]]
    return [r for r in items if r["active"] or r["inflight"] or r["pending_manual"]]

def _validate_entries(entries):
    if not isinstance(entries, list) or any(not isinstance(e, dict) for e in entries):
        raise ValueError("Expected a JSON array of objects")

def record(db, command, entries):
    _validate_entries(entries)
    for entry in entries:
        num = _parse_positive_number(entry["number"])
        info, reason = summary(db, num), entry.get("reason")
        if entry.get("version") != info["version"] or not isinstance(reason, str) or not reason.strip():
            raise ValueError("Stale version or missing reason")
        if reason_blocked := restriction(db, get_item(db, num), command, check_pause=command == "evidence"):
            raise ValueError("Maintenance paused: " + reason_blocked)
        entry = dict(entry, number=num, date=today())
        if command == "group":
            name = entry.get("name")
            if not isinstance(name, str):
                raise ValueError("Expected string group name")
            val = (name.strip(), reason, num) if name.strip() else (None, None, num)
            db.execute("UPDATE items SET group_name=?, group_reason=? WHERE number=?", val)
        elif command == "evidence":
            scenarios = entry.get("scenarios")
            if info["kind"] != "pullRequest" or not isinstance(scenarios, list) or not scenarios or any(not isinstance(s, dict) for s in scenarios):
                raise ValueError("Expected PR scenarios list of objects")
            entry["signal"] = pr_signal(get_item(db, num))
            db.execute("UPDATE items SET evidence_json=? WHERE number=?", (encode(entry), num))
        else:
            if info["kind"] == "issue" and (entry.get("state") == "shown" or entry.get("pending_manual")
                                             or entry.get("public_owner_question")) and not assessment_ok(entry):
                raise ValueError("Issue decision requires assessment")
            if "expectedState" in entry and entry["expectedState"] not in (ISSUE if info["kind"] == "issue" else PR):
                raise ValueError("Invalid expected workflow state")
            if "triageEvidence" in entry and (info["kind"] != "issue" or not isinstance(entry["triageEvidence"], str)
                                               or not entry["triageEvidence"].strip()):
                raise ValueError("Document the Issue investigation and next step")
            progress = entry.get("progress")
            if progress not in ("public", "private", "unchanged", "pending"):
                raise ValueError("Missing or unknown progress classification")
            if progress == "private" and not (isinstance(entry.get("privateReason"), str) and entry["privateReason"].strip()):
                raise ValueError("Explain why even a redacted update cannot be shared")
            if entry.get("expectedState") == "needs decision" and not decision_basis(entry):
                raise ValueError("Specify question, options, recommendation and ownerOnly")
            previous = db.execute("SELECT entry_json FROM decisions WHERE number=? ORDER BY id DESC LIMIT 1", (num,)).fetchone()
            if previous and json.loads(previous[0]).get("progress") == "pending" and progress == "unchanged":
                raise ValueError("Outstanding explanation cannot be cleared as unchanged")
            if progress == "public":
                require_explanation(get_item(db, num), entry.get("explanation"))
            if entry.get("public_owner_question") and progress != "pending":
                raise ValueError("Register the owner question as pending before posting")
            state, until = entry.get("state"), entry.get("until")
            if state not in DECISION_STATES:
                raise ValueError("Unknown state")
            if state == "deferred" or until is not None:
                if not isinstance(until, str) or not until.strip():
                    raise ValueError("deferred state requires until YYYY-MM-DD")
                entry["until"] = date.fromisoformat(until).isoformat()
            if "pending_manual" in entry and not isinstance(entry["pending_manual"], bool):
                raise ValueError("pending_manual must be boolean")
            if info["kind"] == "pullRequest":
                blocker = entry.get("authorBlocker")
                if state == "author" and not get_item(db, num).get("isDraft"):
                    if not isinstance(blocker, str) or not blocker.strip():
                        raise ValueError("Explain why the author is required")
                kv_put(db, f"waiting:{num}", dict(signal=pr_signal(get_item(db, num)), at=now_iso(), authorBlocker=blocker,
                                                   state=state, reason=reason, progress=progress))
            if (kv_get(db, f"conflictFollowup:{num}") and progress in ("public", "unchanged")
                    and entry.get("expectedState") in classification(get_item(db, num))[0]):
                kv_put(db, f"conflictFollowup:{num}", None)
            db.execute("INSERT INTO decisions(number, entry_json) VALUES (?,?)", (num, encode(entry)))
            db.execute("UPDATE items SET decision_state=?, decision_until=?, pending_manual=?, wake=? WHERE number=?",
                       (state, entry.get("until"), 1 if entry.get("pending_manual") else 0, int(progress == "pending"), num))
    return len(entries)

# MARK: - Safe Preview & Idempotent Apply
def _resolve_label_name(name):
    resp = api(f"repos/{REPO}/labels/" + quote(name, safe=""))
    canonical = resp.get("name") if isinstance(resp, dict) else None
    if not canonical:
        raise ValueError(f"Label not found: {name}")
    return canonical

def _validate_close_spec(number, entry):
    reason = entry.get("state_reason")
    if reason not in ISSUE_CLOSE_REASONS:
        raise ValueError("Expected an Issue closure state_reason (completed, duplicate, or not_planned)")
    spec = {"state_reason": reason}
    if reason == "duplicate":
        target = _parse_positive_number(entry.get("duplicate_of"))
        if target == number:
            raise ValueError("duplicate_of cannot equal Issue number")
        spec["duplicate_of"] = target
    elif entry.get("release") is not None:
        rel = entry["release"]
        if not isinstance(rel, str) or not re.fullmatch(r"v?\d+\.\d+\.\d+(?:[-+][\w.-]+)?", rel):
            raise ValueError("Invalid release version")
        spec["release"] = rel
    return spec

def _sender(comment):
    author = comment.get("author") or {}
    if author.get("__typename") == "Bot":
        if author.get("login") in (comment_bot.SLUG, comment_bot.SLUG + "[bot]"):
            return comment_bot.SLUG
    elif author.get("login") == "tisfeng":
        return "tisfeng"
    return None


def _observed_comment(item, token, action=None):
    marker = f"<!-- maintainer-inbox:{token} -->"
    for c in item.get("comments", []):
        if action:
            body = action.get("comment") or action.get("value")
            if (_sender(c) == action.get("sender", "tisfeng")
                    and ((c.get("body") or "").strip() == f"{body}\n\n{marker}"
                         or (action.get("sender") == comment_bot.SLUG and not body.startswith(coord.INTRODUCTIONS)
                             and coord.without_intro(c.get("body") or "") == f"{body}\n\n{marker}"))):
                return c.get("url")
        elif _sender(c) and marker in (c.get("body") or ""):
            return c.get("url")
    return None

def observed(item, action):
    op = action["op"]
    if op == "quality-tag":
        matched = (quality.active(item) and quality.matches(item, action["quality"])
                   and item.get("closedAt") == action["quality"]["closedAt"]
                   and action["explanation"] in explanation_urls(item))
        return dict(matched=matched, receipt=action["explanation"] if matched else None, merged=False)
    if op == "quality-reopen":
        matched = item["state"] == "OPEN" and all(l["name"].lower() not in quality.LABELS for l in item["labels"])
        return dict(matched=matched, receipt=item["url"] if matched else None, merged=False)
    if op in ("title", "intake"):
        matched = (item["title"] == action["value"] if op == "title" else
                   set(action["labels"]).issubset(l["name"] for l in item["labels"]))
        if op == "intake" and item["kind"] == "pullRequest":
            matched = matched and classification(item) == ({action["state"]}, {action["priority"]})
        return dict(matched=matched, receipt=item["url"] if matched else None, merged=False)
    if op == "comment":
        url = _observed_comment(item, action["token"], action)
        return {"matched": bool(url), "receipt": url, "merged": False}
    if op in ("label", "unlabel"):
        target = action["value"].casefold()
        return {"matched": (op == "label") == any((l.get("name") or "").casefold() == target for l in item.get("labels", [])), "receipt": None, "merged": False}
    receipt = _observed_comment(item, action.get("comment_token") or action["token"], action) if action.get("comment") else None
    if item.get("kind") == "issue":
        exp = action.get("state_reason")
        if item.get("state") != "CLOSED" or (exp and (item.get("stateReason") or "").lower() != exp):
            return {"matched": False, "receipt": receipt, "merged": False}
        if action.get("quality") and (
                not receipt or not quality.active(item) or not quality.matches(item, action["quality"])
                or any(l["name"].casefold() == quality.WAITING for l in item["labels"])):
            return dict(matched=False, receipt=receipt, merged=False)
        if exp == "duplicate":
            target = query(f"issue(number:{item['number']}){{duplicateOf{{url}}}}")["issue"]["duplicateOf"]
            if not target or target["url"] != f"https://github.com/{REPO}/issues/{action['duplicate_of']}":
                raise ValueError("GitHub duplicate target differs from approved Issue")
        return {"matched": True, "receipt": receipt, "merged": False}
    state = item.get("state")
    return {"matched": False, "receipt": None, "merged": True} if state == "MERGED" else {"matched": state == "CLOSED", "receipt": receipt, "merged": False}

def _save_action(db, rec):
    if rec["status"] == "done":
        rec.setdefault("verifiedAt", now_iso())
    t = rec["action"]["token"]
    db.execute("INSERT OR REPLACE INTO actions(token,number,status,record_json) VALUES (?,?,?,?)", (t, rec["action"]["number"], rec["status"], encode(rec)))

def _check_status_explanation(item, action):
    label = action["value"].casefold()
    states = ISSUE if item["kind"] == "issue" else PR
    if action["op"] == "unlabel" and label in {"p0", "p1", "p2"}:
        if not any(l["name"].casefold() in {"p0", "p1", "p2"} - {label} for l in item["labels"]):
            raise ValueError("Add replacement priority first")
    if action["op"] == "unlabel" and label in states:
        if not any(l["name"] in states - {label} for l in item["labels"]):
            raise ValueError("Add replacement state first")
    # Pending closure has its own notice and 24-hour receipt check.
    if label == "needs triage":
        return
    if label not in ISSUE | PR or (label == "pending closure" and action["op"] == "label"):
        return
    if action["op"] == "unlabel" and any(
        l["name"] in states - {label} for l in item["labels"]
    ):
        return  # Cleanup after adding the new status.
    require_explanation(item, action.get("explanation"))


def explanation_urls(item):
    return {c["url"] for c in item["comments"] if c.get("url") and _sender(c)
            and re.sub(r"<!--.*?-->", "", c.get("body") or "", flags=re.S).strip()}


def require_explanation(item, url):
    """Check the receipt here; the maintainer reviews its relevance to this change."""
    if not isinstance(url, str) or url not in explanation_urls(item):
        raise ValueError("Status change requires a verified maintainer explanation on this item")


def _verified_explanation(db, item, token):
    row = db.execute("SELECT record_json FROM actions WHERE token=?", (token,)).fetchone()
    rec = json.loads(row[0]) if row else {}
    action = rec.get("action", {})
    body = action.get("comment") or action.get("value")
    confirmed = rec.get("status") in ("done", "already_satisfied") or (
        rec.get("status") == "failed" and action.get("op") == "close")
    if not confirmed or not body or not rec.get("receipt") or action.get("number") != item["number"]:
        return False
    expected = f"{body}\n\n<!-- maintainer-inbox:{token} -->"
    return any(c.get("url") == rec["receipt"] and _sender(c) == action.get("sender", "tisfeng")
               and (c.get("body") or "").strip() == expected for c in item["comments"])


def _prior_close_comment(db, action):
    # Posting a comment changes the snapshot and therefore the next preview token.
    rows = db.execute("SELECT token,record_json FROM actions WHERE number=? AND status='failed' ORDER BY rowid DESC",
                      (action["number"],))
    for token, data in rows:
        rec = json.loads(data)
        if (rec.get("receipt") and coord.without_intro(rec["action"].get("comment") or "") == action.get("comment")
                and all(rec["action"].get(k) == action.get(k)
                        for k in ("op", "state_reason", "release", "duplicate_of"))):
            return rec["action"].get("comment_token") or token
    return None


OWNER_MENTION = re.compile(r"@tisfeng(?![a-z0-9-])", re.I)


def _check_owner_notice(db, item, action):
    text = action.get("comment") or action.get("value") or ""
    text = coord.without_intro(text)
    if not OWNER_MENTION.search(text):
        return
    number = item["number"]
    if ui_blocked(db, get_item(db, number)):
        raise ValueError("Pending UI verification")
    row = db.execute("SELECT entry_json FROM decisions WHERE number=? ORDER BY id DESC LIMIT 1",
                     (number,)).fetchone()
    decision = json.loads(row[0]) if row else {}
    if item["kind"] == "issue" and (not decision_current(db, number)
                                    or decision["assessment"]["question"] != decision.get("public_owner_question")):
        raise ValueError("Unverified owner question")
    question = decision.get("public_owner_question")
    if (action["op"] != "comment" or decision.get("state") != "shown"
            or decision.get("pending_manual") is not True or decision.get("version") != fingerprint(item, True)
            or not isinstance(question, str) or not question.strip() or len(question) > 200
            or "@" in question or "\n" in question or text != "@tisfeng " + question):
        raise ValueError("Owner mention requires a current public decision question")
    # Ignore edits, new commits and lost receipts. Never use a contributor's mention as our own.
    for comment in item.get("comments", []):
        if _sender(comment) == comment_bot.SLUG and OWNER_MENTION.search(comment.get("body") or ""):
            raise ValueError("Owner already notified: " + str(comment.get("url")))
    for (raw,) in db.execute("SELECT record_json FROM actions WHERE number=? AND "
                             "status IN ('done','already_satisfied','uncertain')", (number,)):
        prior = json.loads(raw)
        previous = prior["action"]
        if OWNER_MENTION.search(previous.get("comment") or previous.get("value") or ""):
            raise ValueError("Check previous owner notification: " + (prior.get("receipt") or previous["token"]))


def missing_intro(item):
    """GitHub returns discussion comments in creation order. Ignore translation copies."""
    first = None
    for note in item.get("comments", []):
        if _sender(note) != comment_bot.SLUG:
            continue
        if (note.get("body") or "").replace("\r\n", "\n").startswith(tuple(p.rstrip() for p in coord.INTRODUCTIONS)):
            return None
        if first is None:
            first = note
    return first


def discussion_body(db, item, body):
    # Existing discussions receive the disclosure on the original comment via introductions.py.
    if item.get("state") == "OPEN" and missing_intro(item):
        raise ValueError("Repair the first Bot introduction before replying")
    seen = any(_sender(c) == comment_bot.SLUG for c in item.get("comments", []))
    return ("" if seen else coord.INTRO) + coord.without_intro(body)


def require_quality_deadline(db, item, token):
    notice = kv_get(db, f"qualityWarning:{item['number']}")
    if (not notice or notice["token"] != token or not needs_quality_check(db, item)
            or quality.warning_state(db, item, notice) != "due"):
        raise ValueError("Expected a verified 24-hour warning and reviewed current submission")


def check_unreproduced(db, item, action):
    n = item["number"]
    record = action["quality"]
    passed = kv_get(db, f"qualityPass:{n}", {})
    if (kv_get(db, f"qualityWarning:{n}") or kv_get(db, f"quality:{n}")
            or record["submission"] != digest(quality.submitted(item))
            or quality.confirmed(passed)
            or any(l["name"].casefold() in quality.LABELS | {"fixed in next release"} for l in item["labels"])):
        raise ValueError("Conflicting closure or changed report")
    if action["op"] == "quality-tag":
        if not policy.directed(n, "quality-tag") or item["state"] != "CLOSED":
            raise ValueError("Backfill requires a directed manual request")
        require_explanation(item, action["explanation"])
        check_quality_closure(item, record)
        return
    if policy.directed(n, "close"):
        return
    if passed.get("logsVerified") is not True:
        raise ValueError("Verify Bug logs before automatic closure")
    test = kv_get(db, f"uiResult:{n}", {})
    if (policy.trigger() not in ("scheduled", "webhook") or record["safeToClose"] is not True
            or not quality.eligible(item, None) or any(l["name"].casefold() == "p0" for l in item["labels"])
            or test.get("channel") != "stable" or test.get("outcome") != "verified" or test.get("attempt") != "not-reproduced"
            or test.get("submission") != record["submission"] or test != record["test"]):
        raise ValueError("Automatic closure requires a current, low-risk reproduction result")
    latest = api(f"repos/{REPO}/releases/latest")["tag_name"]
    if not quality.version(record["reportedVersion"]) < quality.version(test["testedVersion"]) == quality.version(latest):
        raise ValueError("Only historical reports tested on the latest stable release qualify")


def unreproduced_action(db, item, entry):
    n = item["number"]
    if (not quality.is_bug(item) or entry.get("reviewed") is not True or entry.get("attempt") != "not-reproduced"
            or not entry.get("evidence", "").strip() or quality.confirmed(entry)):
        raise ValueError("Review the Bug and provide actual reproduction evidence")
    tag = entry["op"] == "quality-tag"
    if tag and (not policy.directed(n, "quality-tag") or item.get("stateReason") != "NOT_PLANNED"
                or not item.get("closedAt") or any(l["name"].casefold() == quality.WAITING for l in item["labels"])):
        raise ValueError("Only explicitly requested not-planned closures can be tagged")
    remote = api(f"repos/{REPO}/issues/{n}")
    if remote["user"]["login"] != item["author"]["login"] or remote["state"] != item["state"].lower():
        raise ValueError("Issue author or state changed")
    record = dict(label=quality.UNREPRODUCED, userId=remote["user"]["id"], reason="实测未复现",
                  submission=digest(quality.submitted(item)), bug=True, attempt=entry["attempt"], evidence=entry["evidence"])
    if tag:
        record["closedAt"] = item["closedAt"]
        return dict(quality=record, explanation=entry["explanation"])
    if not entry.get("comment", "").strip():
        raise ValueError("Explain the test environment, result and next step")
    record.update(reportedVersion=entry.get("reportedVersion"), safeToClose=entry.get("safeToClose"),
                  test=kv_get(db, f"uiResult:{n}"))
    return dict(op="close", state_reason="not_planned", comment=entry["comment"].strip(), quality=record)


def quality_action(db, item, entry):
    n = item["number"]
    key = f"quality:{n}"
    guard(db, item, entry, operation="close" if entry["op"] == "quality-close" else None)
    if item["kind"] != "issue" or ui_blocked(db, item):
        raise ValueError("Expected an Issue outside the UI queue")
    record = kv_get(db, key)
    if entry["op"] == "quality-tag" or (entry["op"] == "quality-close" and entry.get("problem") == "unreproduced"):
        return unreproduced_action(db, item, entry)
    if entry["op"] == "quality-reopen":
        if (not record or not quality.active(item) or not quality.matches(item, record) or entry.get("complete") is not True
                or not (entry.get("evidence") or "").strip()
                or (digest(quality.submitted(item)) == record["submission"] and not quality.confirmed(entry))
                or ((record["bug"] or quality.is_bug(item)) and not quality.sufficient(entry))):
            raise ValueError("Reopening requires verified new evidence for this quality closure")
        check_quality_closure(item, record)
        return dict(closure=record, **quality.assessment(entry))
    if (not needs_quality_check(db, item) or record
            or entry.get("reviewed") is not True or entry.get("problem") not in ("logs", "missing", "description")):
        raise ValueError("Review the report and its attachments first")
    reason = entry.get("reason", "")
    notice = kv_get(db, f"qualityWarning:{n}")
    bug = quality.is_bug(item) or entry["problem"] == "logs" or bool(notice and notice["bug"])
    if bug and (entry["problem"] != "logs" or entry.get("logsVerified") is not False
                or entry.get("attempt") not in ("not-reproduced", "insufficient-context")
                or not (entry.get("evidence") or "").strip() or quality.confirmed(entry)):
        raise ValueError("Review context and confirm missing logs and an inconclusive investigation")
    warning = entry["op"] == "quality-warn"
    comment = quality.explanation(item, entry, warning)
    if warning:
        if notice:
            raise ValueError("Already warned; reassess without resetting the deadline")
        return dict(op="comment", value=comment, warning=dict(reason=reason, bug=bug, attempt=entry.get("attempt"),
                    evidence=entry.get("evidence"),
                    submission=digest(quality.submitted(item))))
    token = notice and notice["token"]
    require_quality_deadline(db, item, token)
    remote = api(f"repos/{REPO}/issues/{n}")
    if remote["user"]["login"] != item["author"]["login"] or remote["state"] != "open":
        raise ValueError("Issue author or state changed")
    return dict(op="close", state_reason="not_planned", comment=comment, warningToken=token,
                quality=dict(userId=remote["user"]["id"], reason=reason, submission=digest(quality.submitted(item)),
                             bug=bug, attempt=entry.get("attempt"), evidence=entry.get("evidence")))


def check_quality_closure(item, record):
    remote = api(f"repos/{REPO}/issues/{item['number']}")
    if (remote["user"]["id"] != record["userId"] or not remote.get("closed_at")
            or remote["closed_at"] != record["closedAt"] or remote["state_reason"] != "not_planned"):
        raise ValueError("Closure changed; review manually")


def preview(db, entries):
    _validate_entries(entries)
    out = []
    for entry in entries:
        num = _parse_positive_number(entry["number"])
        item = get_item(db, num)
        if not item:
            raise ValueError(f"Unknown item {num}")
        expected_state = "CLOSED" if entry.get("op") in ("quality-reopen", "quality-tag") else "OPEN"
        if item.get("state") != expected_state or entry.get("version") != fingerprint(item, True):
            raise ValueError("Closed item or stale preview")
        op = entry.get("op")
        action = dict(number=num, version=entry["version"], op=op, url=item["url"])
        if op == "comment":
            action["purpose"] = entry.get("purpose")
        if op in ("quality-warn", "quality-close", "quality-reopen", "quality-tag"):
            action.update(quality_action(db, item, entry))
            if action["op"] == "close" and (prior := _prior_close_comment(db, action)):
                if not _verified_explanation(db, item, prior):
                    raise ValueError("Previously sent explanation changed; review manually")
                action["comment_token"] = prior
            op = action["op"]
        elif op == "intake":
            if entry.get("explanation"):
                action["explanation"] = entry["explanation"]
            action["labels"] = intake_labels(item, entry["priority"], entry.get("state"))
            if item["kind"] == "pullRequest":
                if not entry.get("reason", "").strip():
                    raise ValueError("PR intake requires an assessment reason")
                action.update(state=entry["state"], priority=entry["priority"], reason=entry["reason"])
                if entry.get("conflict") is True:
                    guard(db, item, action)
                    verify_conflict(item, "label")
                    action["labels"].append(CONFLICT)
            if not set(action["labels"]) - {CONFLICT}:
                raise ValueError("Already classified")
        elif op == "title":
            value = entry["value"].strip()
            if (item["kind"] != "issue" or entry["old"] != item["title"] or not item["body"].strip()
                    or placeholder(value) or len(value) > 120 or any(c in value for c in "\r\n@")
                    or not entry.get("reason", "").strip()):
                raise ValueError("Unsafe title change")
            action.update(old=item["title"], value=value, reason=entry["reason"])
        elif op in ("comment", "label", "unlabel"):
            guard(db, item, entry)
            raw = entry.get("value")
            if not isinstance(raw, str) or not raw.strip():
                raise ValueError("Empty action")
            action["value"] = _resolve_label_name(raw.strip()) if op != "comment" else raw.strip()
            if op != "comment":
                if entry.get("explanation"):
                    action["explanation"] = entry["explanation"]
                _check_status_explanation(item, action)
                if action["value"] == CONFLICT:
                    verify_conflict(item, op)
        elif op == "close":
            if item["kind"] == "issue":
                action.update(_validate_close_spec(num, entry))
            elif entry.get("state_reason") is not None:
                raise ValueError("state_reason is only supported for issues")
            c_raw, c_tok = entry.get("comment") or entry.get("value"), entry.get("comment_token")
            if isinstance(c_raw, str) and c_raw.strip():
                c_text = c_raw.strip()
                if action.get("state_reason") == "duplicate" and action["duplicate_of"] not in _extract_refs(c_text):
                    raise ValueError("Duplicate close comment must reference duplicate_of Issue number")
                if action.get("release") and action["release"].lstrip("v") not in c_text:
                    raise ValueError("Release close comment must mention release version")
                action["comment"] = c_text
                c_tok = _prior_close_comment(db, action)
            if c_tok:
                if not _verified_explanation(db, item, c_tok):
                    raise ValueError("Confirmed explanation comment_token is required before closing")
                action.pop("comment", None)
                action["comment_token"] = c_tok
            elif "comment" not in action:
                raise ValueError("Close requires an explanation comment or confirmed comment_token")
        else:
            raise ValueError("Unsupported operation")
        if op == "comment" or action.get("comment"):
            _check_owner_notice(db, item, action)
            action["sender"] = comment_bot.SLUG
            field = "comment" if op == "close" else "value"
            if not action.get("comment_token"):
                action[field] = discussion_body(db, item, action[field])
        guard(db, item, action)
        verify_review_transition(item, action)
        if policy.directed(num, op):
            action["manualScope"] = op
        if (op in ("label", "unlabel") or (op == "comment" and action.get("purpose") in ("answer", "request", "result"))):
            action["discussionVersion"] = discussion_version(item)
        base_token = digest(action)
        row = db.execute("SELECT record_json FROM actions WHERE token=?", (base_token,)).fetchone()
        existing = json.loads(row[0]) if row else None
        if existing and existing.get("status") not in ("failed", "invalidated"):
            out.append(existing)
            continue
        action["token"] = digest(dict(action, nonce=now_iso() + str(time.monotonic_ns()))) if existing else base_token
        rec = dict(action=action, status="pending", before=fingerprint(item))
        _save_action(db, rec)
        out.append(rec)
    return out

def apply_one(db, token):
    row = db.execute("SELECT record_json FROM actions WHERE token=?", (token,)).fetchone()
    if not row:
        raise ValueError(f"Unknown token {token}")
    rec = json.loads(row[0])
    if rec["status"] in ("done", "already_satisfied"):
        return rec
    action = rec["action"]
    num, cached = action["number"], get_item(db, action["number"])
    if not cached:
        raise ValueError(f"Unknown item {num}")
    if cached.get("state") == "GONE" or rec["status"] == "invalidated":
        raise ValueError(f"Action invalidated because item #{num} was marked GONE; re-sync and re-approve.")
    if action.get("manualScope") and not policy.directed(num, action["op"]):
        raise ValueError("Manual preview requires fresh matching authority")
    kind = cached["kind"]
    try:
        item = next(fetch(kind, num))
    except ApiError as err:
        if _is_not_found(err, ["repository", kind]):
            raise ValueError(f"Item #{num} not found on GitHub") from err
        raise
    obs = observed(item, action)
    guard(db, item, action, matched=obs["matched"])
    if obs["merged"]:
        if rec["status"] != "pending":
            raise ValueError(f"PR #{num} is MERGED, but prior close attempt {token} had status {rec['status']}.")
        rec.update(status="invalidated", resolution="already_merged", error=f"PR #{num} was already merged on GitHub; close action not executed.")
        _save_action(db, rec)
        db.commit()
        raise ValueError(rec["error"])
    if obs["matched"]:
        rec["status"] = "already_satisfied" if rec["status"] == "pending" else "done"
        rec["resolution"] = "already_satisfied" if rec["status"] == "already_satisfied" else "recovered"
        if obs["receipt"] and not rec.get("receipt"):
            rec["receipt"] = obs["receipt"]
    else:
        if rec["status"] not in ("pending", "uncertain"):
            raise ValueError("Unknown outcome. Check GitHub manually before retrying.")
        if rec["status"] == "uncertain":
            raise ValueError("No confirmed result. Reconcile before retrying.")
        if (fingerprint(item, True) != action["version"]
                and action.get("discussionVersion") != discussion_version(item)):
            raise ValueError(f"Item #{num} changed. Run `sync --numbers {num}` and request fresh approval.")
        if (cur := db.execute("SELECT inflight_token FROM items WHERE number=?", (num,)).fetchone()[0]) and cur != token:
            raise ValueError("Reconcile outstanding action " + cur)
        if action["op"] == "quality-reopen":
            if (kv_get(db, f"quality:{num}") != action["closure"] or not quality.active(item)
                    or not quality.matches(item, action["closure"])):
                raise ValueError("Quality closure changed")
            check_quality_closure(item, action["closure"])
        elif action["op"] != "quality-tag" and item["state"] != "OPEN":
            raise ValueError("Item no longer open")
        if action.get("comment_token") and not _verified_explanation(db, item, action["comment_token"]):
            raise ValueError("Missing explanation")
        path, op, close_payload = f"repos/{REPO}/issues/{num}", action["op"], None
        if op in ("label", "unlabel"):
            _check_status_explanation(item, action)
            _resolve_label_name(action["value"])
            if action["value"] == CONFLICT:
                verify_conflict(item, op)
        if op == "intake" and kind == "pullRequest":
            expected = intake_labels(item, action["priority"], action["state"])
            if CONFLICT in action["labels"]:
                verify_conflict(item, "label")
                expected.append(CONFLICT)
            if not expected or expected != action["labels"]:
                raise ValueError("PR intake changed")
        verify_review_transition(item, action)
        if op == "close" and not (action.get("comment") or action.get("comment_token")):
            raise ValueError("Missing close explanation")
        if op == "close" and kind == "issue":
            close_payload = {"state": "closed", "state_reason": action["state_reason"]}
            if action.get("quality"):
                replaced = quality.LABELS | {quality.WAITING}
                close_payload["labels"] = [l["name"] for l in item["labels"] if l["name"].casefold() not in replaced]
                close_payload["labels"].append(quality.closure_label(action["quality"]))
            if action["state_reason"] == "duplicate":
                primary = api(f"repos/{REPO}/issues/{action['duplicate_of']}")
                if primary["state"] != "open" or "pull_request" in primary:
                    raise ValueError("Expected an open primary Issue")
                close_payload["duplicate_issue_id"] = primary["id"]
        if op == "comment" or (action.get("comment") and not obs["receipt"] and not rec.get("receipt")):
            if action.get("sender") != comment_bot.SLUG:
                raise ValueError("Refresh legacy preview before sending as easydict-bot")
            _check_owner_notice(db, item, action)
            credential = comment_bot.installation_token(api, ROOT, kind)
        rec["status"] = "uncertain"
        _save_action(db, rec)
        db.execute("UPDATE items SET inflight_token=? WHERE number=?", (token, num))
        db.commit()
        try:
            if action.get("quality"):
                try:
                    _resolve_label_name(quality.closure_label(action["quality"]))
                except ApiError as err:
                    if err.status != 404 or quality.closure_label(action["quality"]) != quality.LABEL:
                        raise
                    api(f"repos/{REPO}/labels", {"name": quality.LABEL, "color": "CFD3D7", "description": quality.DESCRIPTION})
            if op == "comment":
                rec["receipt"] = comment_bot.post(api, path, f"{action['value']}\n\n<!-- maintainer-inbox:{token} -->", credential)
            elif op == "quality-tag":
                api(path + "/labels", {"labels": [quality.UNREPRODUCED]})
            elif op == "quality-reopen":
                labels = [l["name"] for l in item["labels"] if l["name"].lower() not in quality.LABELS]
                api(path, {"state": "open", "state_reason": "reopened", "labels": labels}, "PATCH")
            elif op == "title":
                api(path, {"title": action["value"]}, "PATCH", bearer=comment_bot.installation_token(api, ROOT, kind))
            elif op == "intake":
                api(path + "/labels", {"labels": action["labels"]})
            elif op == "unlabel":
                api(path + "/labels/" + quote(action["value"], safe=""), method="DELETE")
            elif op == "label":
                api(path + "/labels", {"labels": [action["value"]]})
            else:
                if action.get("comment") and not obs["receipt"] and not rec.get("receipt"):
                    rec["receipt"] = comment_bot.post(api, path, f"{action['comment']}\n\n<!-- maintainer-inbox:{token} -->", credential)
                    _save_action(db, rec)
                    db.commit()
                    latest = dict(next(fetch(kind, num)))
                    guard(db, latest, {}, operation=action["op"])
                    if _observed_comment(latest, token, action) != rec["receipt"]:
                        raise ValueError("Cannot confirm published explanation")
                    latest["comments"] = [c for c in latest["comments"] if c.get("url") != rec["receipt"]]
                    if fingerprint(latest) != fingerprint(item):
                        # Receipt verified and no close request has been sent.
                        rec.update(status="failed", resolution="comment_only")
                        _save_action(db, rec)
                        db.execute("UPDATE items SET inflight_token=NULL WHERE number=? AND inflight_token=?", (num, token))
                        db.commit()
                        raise ValueError("New activity after explanation. Reassess before closing.")
                    guard(db, latest, action)
                if kind == "issue":
                    result = api(path, close_payload, "PATCH")
                    if action.get("quality"):
                        rec["closedAt"] = result["closed_at"]
                        _save_action(db, rec)
                        db.commit()
                else:
                    api(f"repos/{REPO}/pulls/{num}", {"state": "closed"}, "PATCH")
        except ApiError as err:
            if _is_definite_rejection(err):
                rec.update(status="failed", http_status=err.status, error=str(err))
                _save_action(db, rec)
                db.execute("UPDATE items SET inflight_token=NULL WHERE number=? AND inflight_token=?", (num, token))
                db.commit()
                raise ValueError(f"GitHub rejected ({err.status}): {err}") from err
            raise
        if op in ("title", "intake"):
            live = next(fetch(kind, num))
            obs = observed(live, action)
            if not obs["matched"]:
                raise ValueError("Unconfirmed change")
            _upsert_item(db, live, fetched=True)
            rec["verifiedAt"] = now_iso()
        if obs["receipt"] and not rec.get("receipt"):
            rec["receipt"] = obs["receipt"]
        rec["status"], rec["resolution"] = "done", "executed"
    if action.get("warning") or action.get("quality") or action["op"] == "quality-reopen":
        _record_quality_transition(db, rec, next(fetch(kind, num)))
    db.execute("UPDATE items SET inflight_token=NULL WHERE number=? AND inflight_token=?", (num, token))
    _save_action(db, rec)
    db.commit()
    return rec

def _record_quality_transition(db, rec, live):
    action = rec["action"]
    num = action["number"]
    if action.get("warning"):
        receipt = _observed_comment(live, action["token"], action)
        if not receipt or (rec.get("receipt") and rec["receipt"] != receipt):
            raise ValueError("Unconfirmed quality warning")
        comment = next(c for c in live["comments"] if c["url"] == receipt)
        sent = datetime.fromisoformat(comment["createdAt"].replace("Z", "+00:00")).timestamp()
        kv_put(db, f"qualityWarning:{num}", dict(action["warning"], token=action["token"],
                                               receipt=receipt, deadline=sent + 86400))
        _upsert_item(db, live, fetched=True)
    elif action.get("quality") or action["op"] == "quality-reopen":
        if not observed(live, action)["matched"]:
            raise ValueError("Unconfirmed quality transition")
        if action.get("quality"):
            if action["op"] == "quality-tag":
                rec["closedAt"] = action["quality"]["closedAt"]
            if not rec.get("closedAt") or live.get("closedAt") != rec["closedAt"]:
                raise ValueError("Missing quality closure receipt; reconcile manually")
            db.execute("DELETE FROM kv WHERE key=?", (f"qualityWarning:{num}",))
            kv_put(db, f"quality:{num}", dict(action["quality"], closedAt=rec["closedAt"]))
        else:
            kv_put(db, f"qualityPass:{num}", quality.assessment(action))
            db.execute("DELETE FROM kv WHERE key=?", (f"quality:{num}",))
        _upsert_item(db, live, fetched=True)

def _show_item(db, number):
    num = _parse_positive_number(number)
    info = summary(db, num)
    ev, mf, inf, raw = db.execute("SELECT evidence_json, mail_failure_json, inflight_token, item_json FROM items WHERE number=?", (num,)).fetchone()
    return dict(
        summary=info,
        updates=[json.loads(r[0]) for r in db.execute("SELECT entry_json FROM updates WHERE number=? ORDER BY id", (num,))],
        mail_failure=json.loads(mf) if mf else None, item=json.loads(raw),
        direction=kv_get(db, f"direction:{num}"),
        history=[json.loads(r[0]) for r in db.execute("SELECT entry_json FROM decisions WHERE number=? ORDER BY id", (num,))],
        actions=[json.loads(r[0]) for r in db.execute("SELECT record_json FROM actions WHERE number=? ORDER BY rowid", (num,))],
        evidence=json.loads(ev) if ev else None, inflight=inf,
    )

def run(db, args):
    cmd = args.command
    if policy.trigger() == "daily" and cmd not in ("flow", "list", "search", "show", "mail-status", "mail-window"):
        raise ValueError("Report only")
    if cmd == "flow":
        import workflow
        req = json.load(sys.stdin)
        policy.note(operation=req["op"], number=req.get("number"), wake=req.get("wake"), dispatch=req.get("thread"))
        if policy.trigger() == "daily" and req["op"] not in ("digest", "status", "reported", "issue-progress"):
            raise ValueError("Report only")
        return workflow.run(db, req)
    if cmd == "search":
        return search(db, args.term)
    if cmd == "mail-window":
        return mail_window(db, args.full)
    if cmd == "mail-drain":
        return drain_mail(db)
    if cmd == "mail-status":
        pending = dict(kv_get(db, "mailPending", {}).values())
        return [dict(number=n, kind=pending[n], failure=_get_mail_failure(db, n)) for n in sorted(pending)]
    if cmd == "mail-sync":
        import workflow
        result = sync_mail(db, json.load(sys.stdin), args.through)
        # The search window can move past synced messages before triage finishes.
        mail = workflow.pending_mail(db)
        result["outstanding"] = {state: mail[state] for state in ("new", "processed") if state in mail}
        return result
    if cmd == "sync":
        policy.note(numbers=args.numbers)
        return sync_numbers(db, args.numbers) if args.numbers else sync(db, force_full=args.full)
    if cmd == "list":
        return _list_rows(db, args)
    if cmd == "show":
        return [_show_item(db, n) for n in args.numbers]
    if cmd == "reconcile":
        token = args.confirmed_unsent
        row = db.execute("SELECT record_json FROM actions WHERE token=?", (token,)).fetchone()
        if not row:
            raise ValueError(f"Unknown token {token}")
        rec = json.loads(row[0])
        num = rec["action"]["number"]
        cur = db.execute("SELECT inflight_token FROM items WHERE number=?", (num,)).fetchone()
        if not cur or cur[0] != token:
            raise ValueError("No matching uncertain action")
        cached = get_item(db, num)
        if not cached:
            raise ValueError(f"Unknown item {num}")
        live = next(fetch(cached["kind"], num))
        obs = observed(live, rec["action"])
        if obs["merged"]:
            rec["status"], rec["resolution"] = "invalidated", "already_merged"
        elif obs["matched"]:
            _record_quality_transition(db, rec, live)
            rec["status"], rec["resolution"] = "done", "recovered"
            if obs["receipt"] and not rec.get("receipt"):
                rec["receipt"] = obs["receipt"]
        elif rec["action"]["op"] == "close" and (obs["receipt"] or rec.get("receipt")):
            rec["status"], rec["resolution"] = "failed", "comment_only"
            rec["receipt"] = rec.get("receipt") or obs["receipt"]
        else:
            rec["status"] = "pending"
        _save_action(db, rec)
        db.execute("UPDATE items SET inflight_token=NULL WHERE number=? AND inflight_token=?", (num, token))
        return rec
    if cmd == "apply":
        if api("user")["login"] != "tisfeng":
            raise ValueError("Expected maintainer account")
        results = []
        for token in args.approved:
            try:
                results.append(apply_one(db, token))
            except (ApiError, ValueError, KeyError, TypeError, OSError, subprocess.SubprocessError) as err:
                db.rollback()
                results.append(dict(token=token, error=str(err)))
        return results
    entries = json.load(sys.stdin)
    if isinstance(entries, list):
        policy.note(numbers=[e.get("number") for e in entries if isinstance(e, dict)])
    return preview(db, entries) if cmd == "preview" else record(db, cmd, entries)

def _needs_init(db_path: Path) -> bool:
    if not db_path.exists():
        return True
    try:
        with sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=1.0) as db:
            return not (db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='kv'").fetchone() and db.execute("SELECT value FROM kv WHERE key='schema_version'").fetchone())
    except sqlite3.Error:
        return True

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    cmds = parser.add_subparsers(dest="command", required=True)
    cmds.add_parser("history", help="Recent local maintenance decisions").add_argument("number", nargs="?", type=int)
    cmds.add_parser("flow", help="Maintenance workflow operation (JSON object on stdin)")
    cmds.add_parser("search", help="Search local snapshots").add_argument("term", nargs="?", default="")
    cmds.add_parser("mail-window", help="Get the Gmail search and checkpoint").add_argument("--full", action="store_true")
    cmds.add_parser("mail-drain", help="Refresh queued numbers and acknowledge deliveries")
    cmds.add_parser("mail-status", help="Inspect pending deliveries and last errors offline")
    cmds.add_parser("mail-sync", help="Import a complete manual Gmail search").add_argument("--through", type=int, required=True)
    for name in ("group", "decide", "evidence", "preview"):
        cmds.add_parser(name)
    sp = cmds.add_parser("sync")
    sp.add_argument("--numbers", type=int, nargs="+")
    sp.add_argument("--full", action="store_true")
    lp = cmds.add_parser("list")
    for fl in ("--all", "--queue", "--daily"):
        lp.add_argument(fl, action="store_true")
    lp.add_argument("--states", action="append")
    cmds.add_parser("show").add_argument("numbers", type=int, nargs="+")
    cmds.add_parser("apply").add_argument("--approved", nargs="+", required=True)
    cmds.add_parser("reconcile").add_argument("--confirmed-unsent", required=True)
    args = parser.parse_args()
    os.umask(0o077)
    ROOT.mkdir(parents=True, exist_ok=True)
    db_path = ROOT / "inbox.sqlite3"
    read_only = args.command in ("history", "search", "list", "show", "mail-status", "mail-window")
    def _exec():
        with sqlite3.connect(db_path, timeout=10.0) as db:
            if args.command == "history":
                if not db.execute("SELECT 1 FROM sqlite_master WHERE name='maintenance_log'").fetchone():
                    return []
                return [json.loads(raw) for raw, in db.execute("""
                    SELECT entry_json FROM maintenance_log WHERE ? IS NULL OR json_extract(entry_json,'$.number')=?
                    OR EXISTS(SELECT 1 FROM json_each(entry_json,'$.checks') WHERE json_extract(value,'$.number')=?)
                    OR EXISTS(SELECT 1 FROM json_each(entry_json,'$.numbers') WHERE value=?)
                    ORDER BY rowid DESC LIMIT 50""", (args.number,) * 4)]
            init_db(db)
            if read_only:
                return run(db, args)
            with policy.audit(db, args.command) as log:
                result = run(db, args)
                if isinstance(result, dict):
                    log["result"] = result.get("status", "completed")
                    log["receipt"] = result.get("id")
                elif isinstance(result, list):
                    log["results"] = [dict(number=r.get("number") or r.get("action", {}).get("number"),
                                           status="failed" if "error" in r else r.get("status"))
                                      for r in result if isinstance(r, dict)]
                return result
    if read_only and not _needs_init(db_path):
        result = _exec()
    else:
        with (ROOT / "lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            result = _exec()
    print(encode(result))
    if args.command in ("mail-drain", "mail-sync") and result["failed"]:
        sys.exit(1)
    if args.command == "apply" and any("error" in row for row in result):
        sys.exit(1)
if __name__ == "__main__":
    sys.modules["inbox"] = sys.modules[__name__]
    main()
