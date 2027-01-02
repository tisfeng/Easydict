#!/usr/bin/env python3
"""Local Easydict maintenance queue. JSON input/output is data, never shell code."""
from __future__ import annotations
import argparse
from contextlib import ExitStack
from functools import wraps
import policy
from maintenance_time import manual_trigger, quiet_command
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
PR_SEL = "headRefOid baseRefOid baseRefName isDraft reviewDecision mergedAt closedAt mergeCommit{oid} " + CI_SEL
STATES = {"needs decision", "in progress"}
AWAITING_PR = "awaiting PR"
ISSUE = STATES | {AWAITING_PR, "need more info", "pending closure", "awaiting implementation", "investigating", "needs triage", "fixed in next release"}
PRIORITY = {"P0", "P1", "P2"}
CONFLICT = "has conflicts"
ADMITTED = "PR admitted"
INVITED = "PR invited"
PR = STATES | {"needs triage", "needs author", "needs maintainer", "needs review", "needs redesign"}
UI_LABEL = "awaiting UI verification"
OWNER_LABEL = "owner priority"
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
    text = str(raw).strip()
    if not isinstance(raw, (str, int)) or not re.fullmatch("[0-9]+", text):
        raise ValueError(f"Invalid issue/PR number: {raw!r}")
    num = int(text)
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
    return status in (502, 503, 504) or (200 <= status < 300 and status != 204 and parsed is None)

def api(path, payload=None, method=None, *, bearer=None, with_links=False):
    global _HTTP_CONN
    req_path = "/" + path.lstrip("/")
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
            if resp.headers.get("Content-Encoding") == "gzip":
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
    if not 200 <= status < 300:
        error = parsed if isinstance(parsed, dict) else {}
        gql_errs = error.get("errors")
        detail = graphql_error(gql_errs) if gql_errs else error.get("message")
        raise ApiError(detail or f"GitHub API {path} returned HTTP {status}", status=status, stdout=raw, graphql_errors=gql_errs, data=parsed)
    if status == 204 and http_method == "GET" and "/assignees/" in req_path:
        return True
    if parsed is None:
        raise ApiError(f"Invalid JSON response from GitHub API {path}", status=status, stdout=raw)
    return (parsed, resp.headers.get("Link", "")) if with_links else parsed

def graphql_error(errors):
    return "; ".join(str(e.get("message") or e) for e in errors if isinstance(e, dict)) or str(errors)


def graphql(request_query):
    res = api("graphql", {"query": request_query})
    if not isinstance(res, dict):
        raise ApiError("Unexpected GraphQL response shape")
    if errs := res.get("errors"):
        raise ApiError(graphql_error(errs), status=200, graphql_errors=errs, data=res.get("data"))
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

def connection(field, cursor=None, *, kind=None):
    selection = FIELDS[field] + (" bodyHTML" if kind == "issue" and field == "comments" else "")
    return f"{field}(first:50,after:{encode(cursor)}){{{PAGE} nodes{{{selection}}}}}"

ITEM_FIELDS = {"issue": ("labels", "comments"), "pullRequest": tuple(FIELDS)}
SELECTION = {kind: " ".join([COMMON, PR_SEL if kind == "pullRequest" else ISSUE_SEL,
                             *(connection(field, kind=kind) for field in fields)]) for kind, fields in ITEM_FIELDS.items()}


def _hydrate_item(item, kind, *, routing=False):
    for field in ITEM_FIELDS[kind]:
        if routing and field in ("files", "closingIssuesReferences"):
            continue
        part = item[field]
        values = part["nodes"]
        while part["pageInfo"]["hasNextPage"]:
            part = query(f"{kind}(number:{item['number']}){{{connection(field, part['pageInfo']['endCursor'], kind=kind)}}}")[kind][field]
            values.extend(part["nodes"])
        item[field] = values
    # Retain Markdown context only for potential Issue invitations.
    for comment in item["comments"]:
        if "/invite" not in (comment.get("body") or ""):
            comment.pop("bodyHTML", None)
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

def open_pages(kind, fields, size):
    plural, cursor = kind + "s", None
    while True:
        page = query(f"{plural}(states:OPEN,first:{size},after:{encode(cursor)}){{{PAGE} nodes{{{fields}}}}}")[plural]
        yield page["nodes"]
        if not page["pageInfo"]["hasNextPage"]:
            return
        cursor = page["pageInfo"]["endCursor"]


def fetch(kind, number=None):
    if number is None:
        for page in open_pages(kind, SELECTION[kind], 8):
            for item in page:
                yield _hydrate_item(item, kind)
        return
    number = _parse_positive_number(number)
    node = query(f"{kind}(number:{number}){{{SELECTION[kind]}}}")[kind]
    if not node:
        raise ApiError(f"{kind} #{number} returned empty node")
    yield _hydrate_item(node, kind)


def fetch_many(numbers, *, routing=False):
    """Only an explicit NOT_FOUND for the requested alias confirms deletion."""
    ordered = list(dict.fromkeys(_parse_positive_number(n) for n in numbers))
    issue_sel, pr_sel = SELECTION["issue"], SELECTION["pullRequest"]
    if routing:
        owners = " assignees(first:100){nodes{login}}"
        issue_sel += owners
        pr_sel = " ".join([COMMON, PR_SEL, *(connection(f, kind="pullRequest") for f in ("labels", "comments", "reviews", "reviewThreads"))])
        pr_sel += owners + " reviewRequests(first:100){nodes{requestedReviewer{... on User{login}}}}"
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
        missing = {e["path"][1] for e in errors}
        for i, num in enumerate(chunk):
            alias = f"n{i}"
            node = repo_data.get(alias)
            if node is None:
                if alias in missing:
                    not_found.add(num)
                    continue
                raise ApiError(f"Empty node returned for #{num}")
            kind = "pullRequest" if node.pop("__typename", None) == "PullRequest" else "issue"
            found[num] = _hydrate_item(node, kind, routing=routing)
    return found, not_found

# MARK: - Text, Fingerprinting & Normalized SQLite Storage
def _is_noise_bot_comment(comment):
    return (coord.bot(comment, "issues-translate-bot", "github-actions")
            and (comment.get("body") or "").startswith((
                "<!-- issues-translate-action:", " \n> Bot automatically translated this content.")))


def ci_state(pr):
    nodes = (pr.get("commits") or {}).get("nodes") or []
    return (nodes[-1]["commit"].get("statusCheckRollup") or {}).get("state") if nodes else None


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


def review_input(pr):
    """Queue identity only. Keep the full pr_signal for approvals, invitations and merges."""
    fields = ("id", "url", "authorAssociation", "body", "updatedAt", "state", "path")

    def note(c):
        author = c.get("author") or {}
        return [author.get("login"), author.get("__typename"), *(c.get(k) for k in fields),
                *((c.get(k) or {}).get("oid") for k in ("commit", "originalCommit")),
                (c.get("replyTo") or {}).get("id")]

    def notes(items):
        return [note(c) for c in items if (c.get("author") or {}).get("__typename") != "Bot"
                and not _is_noise_bot_comment(c)
                and (c.get("author") or {}).get("login") not in ("easydict-bot", "easydict-bot[bot]")]

    ci = ci_state(pr)
    threads = [[t.get("id"), t["isResolved"], notes(t.get("comments", []))] for t in pr["reviewThreads"]]
    return digest([pr["headRefOid"], pr["baseRefOid"], pr.get("baseRefName"), pr.get("isDraft"),
                   pr.get("title"), pr["body"], pr.get("reviewDecision"), ci, coord.codex_summary(pr),
                   notes(pr["comments"]), notes(pr["reviews"]), threads])


def fingerprint(item, strict=False):
    data = dict(item)
    # PR closure time is mail evidence only. Keep existing review and task versions stable.
    if item.get("kind") == "pullRequest":
        data.pop("closedAt", None)
    # The immutable comment timestamp is for reminder deadlines, not a change to old snapshots.
    if "comments" in data:
        data["comments"] = [{k: v for k, v in c.items() if k not in ("createdAt", "bodyHTML")} for c in data["comments"]]
    if not strict:
        data.pop("updatedAt", None)
        data.pop("baseRefOid", None)
        data["comments"] = [c for c in data.get("comments", []) if not _is_noise_bot_comment(c)]
    return digest(data)


def discussion_version(item):
    """Ordinary discussion actions tolerate only project translation noise, including after a sync."""
    comments = [c for c in item["comments"] if not _is_noise_bot_comment(c)]
    return fingerprint(dict(item, comments=comments, updatedAt=None), True)


def version_matches(item, expected):
    """Match noise-tolerant discussion_version (or legacy strict/non-strict fingerprints)."""
    return bool(expected and expected in (discussion_version(item), fingerprint(item, True), fingerprint(item)))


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

def store_item(db, item, synced_at):
    """Persist only snapshot fields. Sync never overwrites local decisions."""
    text = [item["title"], item.get("body") or ""]
    comments = [coord.without_intro(c.get("body") or "") for c in item.get("comments", [])
                if not _is_noise_bot_comment(c)]
    reviews = [coord.without_intro(c.get("body") or "") for t in item.get("reviewThreads", [])
               for c in t.get("comments", []) if not _is_noise_bot_comment(c)]
    refs = _extract_refs("\n".join(text))
    comment_refs = set().union(*map(_extract_refs, comments)) - refs
    labels = [v["name"] for v in item.get("labels", []) if isinstance(v, dict) and "name" in v]
    fields = dict(kind=item["kind"], state=item.get("state") or "OPEN", title=item["title"],
                  description=description(item), url=item["url"], created_at=item.get("createdAt") or "",
                  updated_at=item.get("updatedAt") or "", version=discussion_version(item),
                  labels_json=encode(labels), body_refs_json=encode(sorted(refs)),
                  comment_refs_json=encode(sorted(comment_refs)), item_json=encode(item),
                  search_text="\n".join(text + comments + reviews).casefold())
    # Column names come exclusively from the fixed mapping above.
    updates = ", ".join(f"{key}=excluded.{key}" for key in fields)
    fields.update(number=item["number"], synced_at=synced_at)
    db.execute(f"INSERT INTO items ({','.join(fields)}) VALUES ({','.join(':'+k for k in fields)}) "
               f"ON CONFLICT(number) DO UPDATE SET {updates}, synced_at=COALESCE(excluded.synced_at, items.synced_at)",
               fields)


def initialized(db):
    return (db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='kv'").fetchone()
            and db.execute("SELECT value FROM kv WHERE key='schema_version'").fetchone())


def init_db(db):
    if initialized(db):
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
    kv_put(db, "schema_version", "2")
    db.commit()

def _migrate_from_records(db):
    legacy = {k: json.loads(v) for k, v in db.execute("SELECT key, value FROM records")}
    for num in sorted(int(k) for k in legacy if k.isdigit() and isinstance(legacy[k], dict)):
        store_item(db, legacy[str(num)], legacy.get(f"syncedAt{num}"))
        grp, hist = legacy.get(f"group{num}"), legacy.get(f"log{num}")
        grp = grp if isinstance(grp, dict) else {}
        hist = hist if isinstance(hist, list) else []
        latest = hist[-1] if hist and isinstance(hist[-1], dict) else {}
        details = [encode(legacy[k]) if k in legacy else None
                   for k in (f"delta{num}", f"evidence{num}", f"mailFailure{num}")]
        db.execute("""UPDATE items SET group_name=?,group_reason=?,decision_state=?,decision_until=?,
                   pending_manual=?,wake=?,inflight_token=?,delta_json=?,evidence_json=?,mail_failure_json=?
                   WHERE number=?""", (grp.get("name"), grp.get("reason"), latest.get("state"), latest.get("until"),
                   bool(latest.get("pending_manual")), legacy.get(f"wake{num}") is True or not hist,
                   legacy.get(f"inflight{num}"), *details, num))
        db.executemany("INSERT INTO decisions(number,entry_json) VALUES (?,?)", [(num, encode(e)) for e in hist])
        db.executemany("INSERT INTO updates(number,entry_json) VALUES (?,?)", [(num, encode(u)) for u in legacy.get(f"updates{num}") or []])
    for k, v in legacy.items():
        if _HEX64_RE.fullmatch(k) and isinstance(v, dict) and isinstance(v.get("action"), dict) and isinstance(v["action"].get("number"), int):
            db.execute("INSERT OR REPLACE INTO actions(token,number,status,record_json) VALUES (?,?,?,?)", (k, v["action"]["number"], str(v.get("status") or "pending"), encode(v)))
        elif k in ("week", "mailThrough", "mailPending") or k.startswith(("mailSeen", "mailCreated", "mailFailure")):
            kv_put(db, k, v)


class Report:
    """One local read under the maintenance lock. Never shared with writes or live checks."""
    def __init__(self, db):
        self.execute = db.execute
        self.values = dict(db.execute("SELECT key,value FROM kv"))
        self.items = {n: json.loads(raw) for n, raw in db.execute(
            "SELECT number,item_json FROM items WHERE state='OPEN' ORDER BY number")}
        self.results = {}


def report_value(fn):
    @wraps(fn)
    def read(db, item):
        if not isinstance(db, Report) or not item:
            return fn(db, item)
        key = (fn, item["number"])
        if key not in db.results:
            db.results[key] = fn(db, item)
        return db.results[key]
    return read


def kv_get(db, key, default=None):
    if isinstance(db, Report):
        raw = db.values.get(str(key))
        return default if raw is None else json.loads(raw)
    row = db.execute("SELECT value FROM kv WHERE key=?", (str(key),)).fetchone()
    return json.loads(row[0]) if row else default

def realtime_scope(db):
    if policy.trigger() in ("webhook", "auto"):
        patrol = kv_get(db, "patrol") or {}
        if patrol.get("realtime"):
            return patrol["numbers"]


def numbered(db, prefix, scope=None):
    """Point reads for a realtime batch. Only a full pass enumerates the prefix."""
    if scope is not None:
        for n in scope:
            if (value := kv_get(db, f"{prefix}:{n}")) is not None:
                yield n, value
        return
    for key, raw in db.execute("SELECT key,value FROM kv WHERE key GLOB ? ORDER BY key", (prefix + ":*",)):
        yield int(key.split(":")[1]), json.loads(raw)


def kv_put(db, key, value):
    db.execute("INSERT OR REPLACE INTO kv VALUES (?,?)", (str(key), encode(value)))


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


def post_link(number, kind, anchor=""):
    if anchor and not re.fullmatch(r"(?:issuecomment-|discussion_r|pullrequestreview-)[0-9]+", anchor):
        raise ValueError("Expected a GitHub comment or review anchor")
    path = "pull" if kind == "PR" else "issues"
    suffix = "#" + anchor if anchor else ""
    return f"[{kind + ' ' if kind else ''}#{int(number)}](https://github.com/{REPO}/{path}/{int(number)}{suffix})"


def get_item(db, number):
    if isinstance(db, Report) and int(number) in db.items:
        return db.items[int(number)]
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


@report_value
def manual_review(db, item):
    """Also gate a freshly fetched PR before the next durable sync."""
    if not item or item.get("kind") != "pullRequest":
        return None
    n = item["number"]
    state = kv_get(db, f"manualReview:{n}", {})
    # Old, unpublished count-based holds must never create a label on retry.
    if state.get("active") and (state.get("labeled") or state.get("reason") == "taken-over"):
        return state
    reason = None
    if manual_label(item):
        reason = "label"
    elif kv_get(db, f"direction:{n}", {}).get("action") == "taken-over":
        reason = "taken-over"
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
    for prefix in ("follow", "notice", "codex", "conflictFollowup"):
        db.execute("DELETE FROM kv WHERE key=?", (f"{prefix}:{n}",))


def direct_task(db, item):
    if item["kind"] == "pullRequest":
        task = kv_get(db, f"prDevelopment:{item['number']}", {})
        if "previousBinding" in task:
            return task


def direct_task_busy(db, item):
    task = direct_task(db, item)
    thread = os.getenv("CODEX_THREAD_ID") or os.getenv("ANTIGRAVITY_CONVERSATION_ID")
    if not task:
        return False
    if not manual_trigger():
        return True
    return task["thread"] != thread if thread else Path(task["worktree"]) != Path.cwd()


def restriction(db, item, operation, *, check_pause=True, ui=None, inflight=False):
    if direct_task_busy(db, item):
        policy.note(blockingRule="manual-task")
        return "Manual PR task in progress"
    return policy.decide(item["number"], operation, hard_hold(db, item), manual_review(db, item),
                         pause_reason(db, item, directed=manual_trigger()) if check_pause else None,
                         ui=ui, inflight=inflight)


def protected(db, item):
    """Automation discovery only. Explicit actions go through restriction()."""
    return bool(hard_hold(db, item) or manual_review(db, item) or direct_task(db, item))


def codex_label_needed(db, item):
    clock = coord.clock_for(item, kv_get(db, f"codex:{item['number']}"), time.time())
    # Keep an existing label across successive heads until review finishes.
    return coord.review(item, clock) == "waiting" and (
        any(v["name"] == coord.LABEL for v in item["labels"]) or time.time() >= coord.label_due(clock))


@report_value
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


def direction_context(db, item):
    notes = human_inputs(db, item)
    prior = kv_get(db, f"direction:{item['number']}")
    previous = prior or {}
    action = previous.get("action")
    if (notes or prior) and previous.get("snapshot") != digest(notes):
        owner = any(x["kind"] == "owner" and x not in previous.get("inputs", []) for x in notes)
        action = "owner-review" if owner else "human-review"
    return dict(prior=prior, signals=notes, action=action)


@report_value
def attention(db, item):
    return direction_context(db, item)["action"]


def owner_labeled(item):
    return any(label["name"].casefold() == OWNER_LABEL for label in item["labels"])


def owner_pending(db, item):
    # An explicit outcome takes precedence while its label removal is still pending.
    goal = kv_get(db, f"ownerGoal:{item['number']}")
    return not goal.get("outcome") if goal else owner_labeled(item)


@report_value
def new_owner_reply(db, item):
    context = direction_context(db, item)
    previous = (context["prior"] or {}).get("inputs", [])
    return context["action"] == "owner-review" and any(
        note["kind"] == "owner" and note["url"] != item["url"] and note not in previous
        for note in context["signals"])


def scheduling_tier(db, item):
    # Authorship affects ordering only. Never turn it into a direction or grant.
    if item["state"] == "OPEN" and not protected(db, item):
        if new_owner_reply(db, item) or owner_pending(db, item):
            return 0
        if (item.get("author") or {}).get("login", "").casefold() == "tisfeng":
            return 1
    return 2


def owner_first(db, item):
    return scheduling_tier(db, item) < 2


def queue_rank(db, item):
    return (scheduling_tier(db, item), min(classification(item)[1], default="P3"))


def end_owner_goal(db, item, outcome):
    key = f"ownerGoal:{item['number']}"
    if owner_labeled(item):
        kv_put(db, key, dict(kv_get(db, key, {}), outcome=outcome))
    else:
        db.execute("DELETE FROM kv WHERE key=?", (key,))


def closed_owner_cleanup(item, action):
    return (item["kind"] == "issue" and item["state"] == "CLOSED"
            and action.get("op") == "unlabel" and action.get("value") == OWNER_LABEL)


def manual_pause(db, item):
    return pause_reason(db, item, manual=True)


def author_blocked(db, item):
    wait = kv_get(db, f"waiting:{item['number']}", {})
    return (wait.get("state") == "author" and wait.get("authorBlocker")
            and wait.get("signal") == pr_signal(item))


def pause_reason(db, item, *, directed=False, manual=False):
    if not directed and kv_get(db, "settling", {}).get(str(item["number"]), 0) > time.time():
        return "settling"
    # Keep persisted holds active even when new participant/owner comments surface as
    # advisory human-review/owner-review signals in direction_context().
    persisted = (kv_get(db, f"direction:{item['number']}") or {}).get("action")
    if persisted in ("human-hold", "paused"):
        return persisted
    if not manual:
        if persisted == "taken-over":
            return persisted
        if codex_state(db, item) == "waiting":
            return "await-codex"


def retry_due(pending):
    return not pending.get("awaitChange") and pending.get("retryAfter", 0) <= time.time()


def awaiting_pr(db, item):
    if item["kind"] != "issue" or item["state"] != "OPEN":
        return False
    n = item["number"]
    return (n in kv_get(db, "prHandoffPending", [])
            or (AWAITING_PR in classification(item)[0]
                and kv_get(db, f"prHandoff:{n}", {}).get("target") == AWAITING_PR))


def verification_needs_decision(item, decision):
    return item["kind"] == "pullRequest" and (
        bool(decision.get("pending_manual")) or "needs decision" in classification(item)[0])


def ui_busy(db):
    return any(current_task(db, n).get("lane") == "ui" for n in active_tasks(db))


def admitted(db, pr, config):
    n = pr["number"]
    return bool(config.get("mode") == "open" or n < config.get("from", 0)
                or kv_get(db, f"prAdmitted:{n}") or any(l["name"] == ADMITTED for l in pr["labels"]))


def assignment_blocked(db, item, active):
    n = item["number"]
    task = kv_get(db, f"task:{n}", {})
    pr = task.get("pr")
    issue = task.get("issue")
    config = kv_get(db, "prDiscovery")
    return (n in active or pr in active or issue in active
            or (pr and kv_get(db, f"follow:{pr}", {}).get("stage") != "fix")
            or (issue and kv_get(db, f"follow:{n}", {}).get("stage") == "fix")
            or (item["kind"] == "pullRequest" and config and not admitted(db, item, config)))


def verification_candidates(db, *, include_blocked=False, number=None, binding=False):
    """Open queued items eligible for a foreground recheck, never write authorization."""
    active = set(active_tasks(db))
    if binding:
        active.discard(number)
    ready = []
    for n, raw, state, until, wake in db.execute("""
        SELECT number,item_json,decision_state,decision_until,wake FROM items
        JOIN kv ON kv.key='uiPending:' || items.number
        WHERE items.state='OPEN' AND inflight_token IS NULL
          AND (? IS NULL OR number=?) ORDER BY number""", (number, number)):
        if n in active or (state == "deferred" and (not until or until > today())):
            continue
        item = json.loads(raw)
        if not include_blocked and assignment_blocked(db, item, active):
            continue
        if item["kind"] == "pullRequest":
            if item.get("isDraft") or item.get("baseRefName") != "dev" or author_blocked(db, item):
                continue
        elif kv_get(db, f"qualityWarning:{n}") or (state == "author" and not wake):
            continue
        decision = latest_decision(db, n)
        if decision.get("progress") == "pending":
            continue
        if not include_blocked and (verification_needs_decision(item, decision)
                                    or not retry_due(kv_get(db, f"uiPending:{n}"))):
            continue
        if not awaiting_pr(db, item) and not protected(db, item) and not pause_reason(db, item):
            pending = kv_get(db, f"uiPending:{n}")
            tier, priority = queue_rank(db, item)
            note = kv_get(db, f"reviewNote:{n}", {})
            final_check = (item["kind"] == "pullRequest" and note.get("readyForUI")
                           and note.get("reviewed") == review_input(item))
            group = tier if tier < 2 else 2 if priority <= "P1" else 3 if final_check else 4
            ready.append((group, priority if group == 2 else "", pending.get("since") or "", n))
    yield from (row[-1] for row in sorted(ready))


def ui_queue(db, now, *, continuation=False):
    """Use the same owner priority and oldest-wait rotation for both dispatch paths."""
    cooldown = kv_get(db, "uiResumeAfter", {}) if continuation else {}
    ready, oldest = [], (0, None)
    for n in verification_candidates(db):
        pending = kv_get(db, f"uiPending:{n}")
        if cooldown.get(str(n), 0) > now:
            continue
        ready.append(n)
        try:
            age = int(now - datetime.fromisoformat(pending.get("since")).timestamp())
        except (ValueError, TypeError):
            continue
        if age > 0:
            oldest = max(oldest, (age, n))
    if (oldest[0] >= 86400 and kv_get(db, "uiStreak", 0) >= 3
            and not owner_first(db, get_item(db, ready[0]))):
        ready.remove(oldest[1])
        ready.insert(0, oldest[1])
    return ready, oldest[0]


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
    return bool(manual_review(db, item) or kv_get(db, f"direction:{item['number']}", {}).get("action") == "human-hold")


def ui_blocked(db, item):
    return ui_labeled(item) or bool(kv_get(db, f"uiPending:{item['number']}"))


def ui_result_current(db, item):
    result = kv_get(db, f"uiResult:{item['number']}", {})
    return (result.get("outcome") in ("verified", "cancelled")
            and version_matches(item, result.get("version")))


def needs_quality_check(db, item):
    if kv_get(db, f"qualityWarning:{item['number']}"):
        return quality.eligible(item, None, warned=True)
    if not quality.eligible(item, kv_get(db, "qualitySince")):
        return False
    passed = kv_get(db, f"qualityPass:{item['number']}", {})
    return not passed or (quality.is_bug(item) and not quality.sufficient(passed))


def latest_decision(db, number):
    row = db.execute("SELECT entry_json FROM decisions WHERE number=? ORDER BY id DESC LIMIT 1", (number,)).fetchone()
    return json.loads(row[0]) if row else {}


def merge_reply_url(item, expected):
    for comment in reversed(item["comments"]):
        if not _sender(comment):
            continue
        body = re.sub(r"\s*<!-- (?:maintainer-inbox|easydict-linked-pr):[^>]+-->\s*$", "", comment["body"])
        if digest(coord.without_intro(body).strip()) == expected:
            return comment["url"]


def merge_result(item, action):
    return (item["kind"] == "pullRequest" and item["state"] == "MERGED"
            and action.get("op") == "comment" and action.get("purpose") == "result")


def guard(db, item, action, *, matched=False, operation=None):
    # Release follow-up has its own verified close path (outreach.close_released).
    op = action.get("op")
    if (item["kind"] == "issue" and op == "close" and not matched
            and (any(label["name"].casefold() == "fixed in next release" for label in item["labels"])
                 or summary(db, item["number"])["awaiting_release"])):
        raise ValueError("Awaiting release: use verified release follow-up")
    label = action["value"].strip().casefold() if op in ("label", "unlabel") else None
    if label in (ADMITTED.casefold(), INVITED.casefold()):
        raise ValueError("Use the PR admission workflow")
    if label in quality.LABELS:
        raise ValueError("Use the verified quality workflow")
    if label in ("no bot", coord.MANUAL):
        raise ValueError("Manual-only label")
    if label and action["value"] == CONFLICT and not direct_task(db, item) and conflict_allowed(db, item):
        return  # preview and apply both verify the live head and mergeability
    auxiliary = label == coord.LABEL.casefold()
    operation = operation or op
    reason = restriction(db, item, operation, check_pause=bool(op and not matched)
                         or manual_trigger())
    if reason in ("no bot/manualHold", "manual review"):
        raise ValueError("Manual-only: " + reason)
    if reason and not (reason == "await-codex" and auxiliary):
        raise ValueError("Maintenance paused: " + reason)
    if matched or not op:
        return
    if label == OWNER_LABEL and owner_pending(db, item) != (op == "label"):
        raise ValueError("Owner priority changed; refresh the goal and label")
    if label == UI_LABEL.casefold() and bool(kv_get(db, f"uiPending:{item['number']}")) != (op == "label"):
        raise ValueError("UI queue changed; recheck verification before updating the label")
    if (not manual_trigger() and awaiting_pr(db, item)
            and (op in ("reserve", "ui-pending", "ui-defer", "handoff")
                 or (op == "label" and action["value"] == UI_LABEL))):
        raise policy.Blocked("Awaiting contributor PR")
    quality.validate(db, item, action)
    if auxiliary and (item["kind"] != "pullRequest" or codex_label_needed(db, item) != (op == "label")):
        raise ValueError("Codex review state changed")
    if (op == "comment" and not action.get("warning")
            and action.get("purpose") not in ("answer", "request", "decision", "result", "notice")):
        raise ValueError("Skip routine acknowledgements; specify public comment purpose")

    if merge_result(item, action):
        number = item["number"]
        merge = kv_get(db, f"mergeIssues:{number}", {})
        expected = merge.get("replyPlan", {}).get(str(number))
        body = coord.without_intro(action.get("value") or "").strip()
        if (not merge.get("merged") or merge["merged"] != (item.get("mergeCommit") or {}).get("oid")
                or expected != digest(body) or action.get("report") is not None):
            raise ValueError("Preview the exact merged PR reply with merge-after first")
        if merge_reply_url(item, expected):
            raise ValueError("Reuse the published PR reply")
    if item["kind"] == "issue" and op == "comment" and action.get("purpose") == "result":
        body = coord.without_intro(action.get("value") or "").strip()
        for pr in re.findall(rf"https://github\.com/{REPO}/pull/([0-9]+)\b", body):
            merge = kv_get(db, "mergeIssues:" + pr, {})
            if not merge or item["url"] not in merge["issues"]:
                continue
            planned = merge.get("replyPlan", {}).get(str(item["number"]))
            if planned == digest(body) and merge_reply_url(item, planned):
                raise ValueError("Reuse the published Issue reply")
            if (not merge.get("verifiedAt") and (merge.get("merged") or "已合并" in body)
                    and planned != digest(body)):
                raise ValueError("Preview the exact Issue replies with merge-after first")
    added = {label} if op == "label" else set()
    if op == "labels":
        added = set(action["add"])
    elif op == "intake":
        added = set(action["labels"])
    if item["kind"] == "pullRequest" and "needs maintainer" in added:
        url = action.get("explanation")
        require_explanation(item, url)
        body = next(c["body"] for c in item["comments"] if c.get("url") == url and _sender(c))
        visible = re.sub(r"<!--.*?-->", "", body, flags=re.S)
        if not re.search(r"^介入原因[：:][ \t]*\S.*$", visible, re.M) or not re.search(
                r"^维护者任务[：:][ \t]*\S.*$", visible, re.M):
            raise ValueError("Explain why and what the maintainer must do on this PR")
    if item["kind"] == "pullRequest" and "needs triage" in added and (
            classification(item)[0] - {"needs triage"} or kv_get(db, f"uiPending:{item['number']}")):
        raise ValueError("Do not return an assessed PR to triage")
    if op == "unlabel":
        states, priorities = classification(item)
        if label.upper() in PRIORITY and not priorities - {label.upper()}:
            raise ValueError("Add replacement priority first")
        if {state.casefold() for state in states} == {label}:
            raise ValueError("Add replacement state first")
    if ("needs author" in added or (op == "intake" and action.get("state") == "needs author")):
        if item["kind"] == "pullRequest" and not item.get("isDraft") and not author_blocked(db, item):
            raise ValueError("Record current author-only blocker and attempted work first")
    if op in ("handoff", "ui-pending", "ui-defer", "reserve") or added & {"investigating", "in progress", "awaiting implementation"}:
        if needs_quality_check(db, item):
            checking = op in ("ui-pending", "ui-defer") or (op == "reserve" and action.get("purpose") == "reproduction")
            if not checking or not quality.is_bug(item) or kv_get(db, f"qualityWarning:{item['number']}"):
                raise policy.Blocked("Review evidence and verify Bug logs or confirm the problem first")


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


def release_local_review(db, item):
    """Only an explicit manual release can undo an unlabelled local takeover."""
    key = f"manualReview:{item['number']}"
    state = kv_get(db, key, {})
    if state.get("reason") == "taken-over" and not state.get("labeled") and not manual_label(item):
        kv_put(db, key, dict(state, active=False, releasedAt=now_iso()))


def check_release(db, item, label="no bot"):
    """A missing label is only a hint. Verify the last event and reread the live item."""
    n = item["number"]
    review = label == coord.MANUAL
    key = f"manualReview:{n}" if review else f"manualHold:{n}"
    state = kv_get(db, key)
    if not state or any(l["name"].casefold() == label for l in item["labels"]):
        return False
    if review and (not state.get("active") or not state.get("labeled")):
        return False
    event = maintainer_removal(n, label)
    last = state.get("releaseEvent") if review else kv_get(db, f"releaseHold:{n}", {}).get("event")
    if not event or event["id"] == last:
        return False
    live = next(fetch(item["kind"], n))
    if (discussion_version(live) != discussion_version(item)
            or any(l["name"].casefold() == label for l in live["labels"])):
        return False
    actor = event["actor"]["login"]
    if review:
        state.update(active=False, labeled=False,
                     releaseEvent=event["id"], releasedBy=actor, releasedAt=now_iso())
        kv_put(db, key, state)
        prior = kv_get(db, f"direction:{n}", {})
        if prior.get("action") == "taken-over":
            kv_put(db, f"direction:{n}", dict(prior, action="assessed", releaseEvent=event["id"]))
    else:
        db.execute("DELETE FROM kv WHERE key=?", (key,))
        kv_put(db, f"releaseHold:{n}", dict(actor=actor, event=event["id"]))
    db.execute("UPDATE items SET wake=1 WHERE number=?", (n,))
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
    op = action["op"]
    if op == "labels":
        for name in action["add"] + action["remove"]:
            if _resolve_label_name(name) != name:
                raise ValueError("Workflow label renamed")
        review = "needs review" in action["add"] or (
            set(action["remove"]) & PR and "needs review" in action["final"])
    elif op == "unlabel":
        # Removing the old status can complete a previous two-step transition.
        label = action["value"].casefold()
        review = label in PR and classification(item)[0] - {label} == {"needs review"}
    elif op == "label":
        review = action["value"].casefold() == "needs review"
    else:
        review = op == "intake" and action.get("state") == "needs review"
    if item["kind"] != "pullRequest" or not review:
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
        AND json_extract(record_json,'$.action.version') IN (?,?)
        AND json_extract(record_json,'$.action.op')=?
        AND json_extract(record_json,'$.action.value')=?
        AND abs(julianday(json_extract(record_json,'$.verifiedAt')) - julianday(?)) * 86400 <= 60
        LIMIT 1""", (item["number"], discussion_version(old), fingerprint(old, True), op, coord.LABEL, item.get("updatedAt"))).fetchone())


def _upsert_item(db, item, fetched=False):
    number, old = item["number"], get_item(db, item["number"])
    if fetched and item["kind"] == "pullRequest":
        import branch_sync
        if old and old.get("headRefOid") != item["headRefOid"] and (record := local_verification(db, old)):
            kv_put(db, f"priorVerification:{number}", record["head"])
        if (ci_state(item) == "SUCCESS"
                and (kv_get(db, f"follow:{number}") or {}).get("stage") == "ci"):
            db.execute("DELETE FROM kv WHERE key=?", (f"follow:{number}",))
            task = kv_get(db, f"task:{number}") or {}
            if task.get("step") == "finish" and task.get("stage") == "ci":
                kv_put(db, f"task:{number}", dict(task, stage="review"))
        if branch_sync.accept_echo(db, item):
            return False
        if not old or review_input(old) != review_input(item):
            kv_put(db, f"reviewSince:{number}", now_iso())
    if old and fetched and (pending := kv_get(db, f"uiPending:{number}")) and pending.get("retryAfter"):
        if old.get("headRefOid") != item.get("headRefOid") or coord.signals(old) != coord.signals(item):
            pending.pop("retryAfter")
            pending.pop("awaitChange", None)
            pending.pop("blocker", None)
            pending["progressAt"] = now_iso()
            kv_put(db, f"uiPending:{number}", pending)
    if fetched and item["state"] != "OPEN":
        db.execute("DELETE FROM kv WHERE key=?", (f"uiPending:{number}",))
        if owner_labeled(item) or kv_get(db, f"ownerGoal:{number}"):
            end_owner_goal(db, item, item["state"])
    # Respect a manual removal, including after a completed delivery.
    if fetched and old and owner_labeled(old) and not owner_labeled(item):
        db.execute("DELETE FROM kv WHERE key=?", (f"ownerGoal:{number}",))
    if fetched and any(l["name"].casefold() == "no bot" for l in item.get("labels", [])):
        kv_put(db, f"manualHold:{number}", "label")
    if fetched and item["kind"] == "pullRequest":
        if old and old["state"] == "OPEN" and item["state"] in ("MERGED", "CLOSED"):
            kv_put(db, f"linkTransition:{number}", item["state"])
        if (old and item["state"] == "OPEN" and any(l["name"] == CONFLICT for l in old["labels"])
                and not any(l["name"] == CONFLICT for l in item["labels"])):
            kv_put(db, f"conflictFollowup:{number}", dict(at=now_iso(), head=item.get("headRefOid")))
        protect_review(db, item)
        key = f"codex:{number}"
        clock = coord.clock_for(item, kv_get(db, key), time.time())
        if clock and not hard_hold(db, item) and not manual_review(db, item):
            clock["waiting"] = coord.review(item, clock) == "waiting"
            clock["nextCheck"] = clock["deadline"]
            if clock["waiting"] and time.time() < coord.label_due(clock) and not any(
                    v["name"] == coord.LABEL for v in item["labels"]):
                clock["nextCheck"] = coord.label_due(clock)
            kv_put(db, key, clock)
        else:
            db.execute("DELETE FROM kv WHERE key=?", (key,))
    changed = not old or fingerprint(old) != fingerprint(item)
    store_item(db, item, now_iso() if fetched else None)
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
def _collect_changed_open_numbers(db, kind, branch_rows=None):
    cached = {}
    for num, upd, raw in db.execute("SELECT number, updated_at, item_json FROM items WHERE state='OPEN' AND kind=?", (kind,)):
        data = json.loads(raw)
        cached[num] = (upd, len(data.get("comments", [])), data.get("headRefOid"), len(data.get("reviews", [])), len(data.get("reviewThreads", [])), data.get("commits"))
    page_size = 25 if kind == "pullRequest" else 100
    extra = "headRefOid reviews{totalCount} reviewThreads{totalCount} " + CI_SEL if kind == "pullRequest" else ""
    if branch_rows is not None:
        import branch_update
        extra += " " + branch_update.FIELDS
    open_nums, to_fetch = set(), []
    for page in open_pages(kind, "number updatedAt comments{totalCount} " + extra, page_size):
        if branch_rows is not None:
            branch_rows.extend(page)
        for row in page:
            num = row["number"]
            open_nums.add(num)
            old = cached.get(num)
            if old and old[0] == row["updatedAt"] and old[1] == row["comments"]["totalCount"] and (
                kind != "pullRequest" or (old[2] == row.get("headRefOid") and old[3] == row["reviews"]["totalCount"] and old[4] == row["reviewThreads"]["totalCount"] and old[5] == row.get("commits"))
            ):
                continue
            to_fetch.append(num)
    return open_nums, to_fetch


def refresh_items(db, numbers, changed, gone, *, require_existing=False):
    found, missing = fetch_many(numbers)
    store_fetched(db, found, missing, changed, gone, require_existing=require_existing)


def store_fetched(db, found, missing, changed, gone, *, require_existing=False):
    for n, item in found.items():
        if _upsert_item(db, item, fetched=True):
            changed.append(n)
    for n in missing:
        old = get_item(db, n)
        if old and _upsert_item(db, dict(old, state="GONE", goneAt=today()), fetched=True):
            changed.append(n)
        if old or not require_existing:
            gone.append(n)


def sync_result(db, changed, gone, targets=None, *, all_holds=False):
    patrol = kv_get(db, "patrol")
    if targets and patrol and (patrol.get("deliveries") or patrol.get("recovery") or "nightIds" in patrol):
        synced = set(patrol.get("synced", [])) | set(targets).intersection(patrol["numbers"])
        kv_put(db, "patrol", dict(patrol, synced=sorted(synced)))
    pending = []
    # Retry missing-label checks even when a prior sync already stored the new version.
    for n, raw, key in db.execute("""
            SELECT number, item_json, key FROM items JOIN kv
            ON key='manualHold:' || number OR key='manualReview:' || number
            WHERE state='OPEN' AND (key LIKE 'manualHold:%' OR
                (json_extract(value,'$.active') AND json_extract(value,'$.labeled')))"""):
        if not all_holds and targets is not None and n not in targets:
            continue
        label = coord.MANUAL if key.startswith("manualReview:") else "no bot"
        item = json.loads(raw)
        if any(l["name"].casefold() == label for l in item["labels"]):
            continue
        try:
            if check_release(db, item, label):
                changed.append(n)
                continue
        except (ApiError, OSError, StopIteration):
            pass  # Retain protection until a subsequent sync can verify removal.
        pending.append(dict(number=n, label=label))
    count = db.execute("SELECT count(*) FROM items WHERE state='OPEN'").fetchone()[0]
    import pr_admission
    # A closing keyword may already have removed the associated issue from the open queue.
    missing = sorted(n for n in set(changed) if kv_get(db, f"linkTransition:{n}") == "MERGED"
                     and not kv_get(db, f"mergeIssues:{n}") and (pr := get_item(db, n))
                     and pr["state"] == "MERGED" and not protected(db, pr))
    return dict(open=count, changed=sorted(set(changed)), gone=sorted(gone), releasePending=pending,
                missingMergeSnapshot=missing,
                prInvitations=pr_admission.refresh_invitations(db))


def sync_numbers(db, numbers, *, all_holds=False, fetched=None):
    numbers = list(numbers)
    changed, gone = [], []
    if fetched is None:
        refresh_items(db, numbers, changed, gone)
    else:
        found, missing = fetched
        if set(found) | set(missing) != set(numbers) or set(found).intersection(missing):
            raise ValueError("Incomplete snapshot")
        store_fetched(db, found, missing, changed, gone)
    return sync_result(db, changed, gone, set(numbers), all_holds=all_holds)


def review_evidence(db, n):
    row = db.execute("SELECT evidence_json FROM items WHERE number=?", (n,)).fetchone()
    return json.loads(row[0]) if row and row[0] else {}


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
        return all(n in found and version_matches(found[n], version) for n, version in members.items())
    stale = kv_get(db, "staleEvidenceMembers", [])
    for n, version in members.items():
        row = db.execute("SELECT version,state,item_json FROM items WHERE number=?", (n,)).fetchone()
        if n in stale or not row or row[1] == "GONE" or not version_matches(json.loads(row[2]), version):
            return False
    return True

def sync(db, force_full=False):
    week = today()[:4] + date.fromisoformat(today()).strftime("%W")
    full = force_full or (kv_get(db, "week") != week)
    previous_open = {n for n, in db.execute("SELECT number FROM items WHERE state='OPEN'")}
    changed, gone, live_open = [], [], set()
    for kind in ("issue", "pullRequest"):
        if full:
            for item in fetch(kind):
                live_open.add(item["number"])
                if _upsert_item(db, item, fetched=True):
                    changed.append(item["number"])
        else:
            opened, dirty = _collect_changed_open_numbers(db, kind)
            live_open.update(opened)
            refresh_items(db, dirty, changed, gone, require_existing=True)
    if full:
        kv_put(db, "week", week)
    if missing := sorted(previous_open - live_open):
        refresh_items(db, missing, changed, gone, require_existing=True)
    # Closed evidence members are absent from the open-item scan.
    members = set()
    for (raw,) in db.execute("SELECT evidence_json FROM items WHERE state='OPEN' AND evidence_json IS NOT NULL"):
        members.update(evidence_members(json.loads(raw)) or {})
    refresh = sorted(members - live_open - previous_open)
    stale = []
    if refresh:
        try:
            refresh_items(db, refresh, changed, gone)
        except ApiError:
            stale = refresh
    kv_put(db, "staleEvidenceMembers", stale)
    return sync_result(db, changed, gone)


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
    scope = f'from:notifications@github.com subject:"{REPO}"'
    return dict(through=now, query=f'{scope} after:{kv_get(db, "mailThrough", now - 7 * 86400) - overlap}',
                ciQuery=f'{scope} is:unread subject:"run failed"')


def github_sender(sender):
    return re.fullmatch(r'(?:[^<>@\r\n]+\s+)?(?:notifications@github\.com|<notifications@github\.com>)',
                        sender.strip(), re.I)

def mail_target(msg):
    if not github_sender(msg["from_"]):
        return None
    match = re.fullmatch(rf"(Re:\s*)?\[{re.escape(REPO)}\] .+ \((Issue|PR) #([1-9][0-9]*)\)",
                         msg["subject"].strip(), re.I | re.S)
    if match:
        return int(match[3]), "issue" if match[2].lower() == "issue" else "pullRequest", bool(match[1])


def mail_blocked(db, item):
    return (not item or item.get("state") == "GONE" or hard_hold(db, item)
            or manual_review(db, item) or pause_reason(db, item))


def queue_mail_review(db, number, event, *, item=None, activity=None):
    """Queue a search, never permission to clear a whole conversation."""
    item = item or get_item(db, number)
    if not item or item["state"] == "GONE" or hard_hold(db, item):
        return
    key = f"mailReview:{number}"
    kind = "Issue" if item["kind"] == "issue" else "PR"
    cutoff = activity or item["updatedAt"]
    token = digest([number, event, cutoff, time.time_ns()])
    kv_put(db, key, dict(number=number, token=token, event=event, activity=cutoff,
                         nextCheck=int(time.time()) + 900,
                         query=f'is:unread from:notifications@github.com subject:"{REPO}" subject:"{kind} #{number}"'))
    return kv_get(db, key)


def mail_events(db, messages):
    """Keep only the item and an opaque delivery key, never email content."""
    pending = kv_get(db, "mailPending", {})
    for msg in messages:
        target = mail_target(msg)
        if not target:
            continue
        num, kind, reply = target
        mid, sender = msg.get("id"), msg["from_"].strip()
        if mid:
            key = "mailSeen" + digest(mid)
            if not kv_get(db, key) and not kv_get(db, "gmail:" + mid):
                rec = dict(number=num, status="new", received=now_iso())
                if (re.fullmatch(r'["]?github-actions\[bot\]["]?\s+<?notifications@github\.com>?', sender, re.I)
                        and (re.match(r"^github-actions\[bot\] (?:left a comment|commented) "
                                     + re.escape(f"({REPO}#{num})")
                                     + r"\s+(?:Bot automatically translated this content\.|🌐\s*(?:Automatically translated|此.+?已自动翻译))",
                                     msg.get("snippet") or "")
                             or (msg.get("snippet") or "").startswith("@github-actions[bot] commented on this pull request."))):
                    rec["candidate"] = "translation"
                kv_put(db, "gmail:" + mid, rec)
            if re.search(r"\b(?:github-actions|issues-translate-bot)\[bot\]", sender, re.I):
                kv_put(db, key, True)
                continue
        elif reply:
            continue
        else:
            key = f"mailCreated{num}"
        if not kv_get(db, key):
            pending[key] = [num, kind]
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
                outcome = sync_numbers(db, [number])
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
    # Keep the decision history, but a merged PR no longer awaits product approval.
    if (kind == "pullRequest" and state == "MERGED" and dec_s == "shown" and pending_m
            and latest_decision(db, num).get("expectedState") == "needs decision"):
        pending_m = False
    active = bool(wake or (dec_u and dec_u <= today_str) or not dec_s or inflight or pending_m)
    awaiting = state == "OPEN" and (dec_s == "release" or any(lbl.casefold() == "fixed in next release" for lbl in labels))
    ev_current = False
    if ev_j:
        ev = json.loads(ev_j)
        item_obj = json.loads(item_j) or {}
        head = item_obj.get("headRefOid") if kind == "pullRequest" else None
        ev_current = bool(isinstance(ev, dict) and version_matches(item_obj, ev.get("version"))
                          and (not head or ev.get("head") == head) and members_current(db, ev))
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
    if not item or ui_blocked(db, item):
        return False
    entry = latest_decision(db, number)
    return (entry.get("state") == "shown" and entry.get("pending_manual") is True
            and version_matches(item, entry.get("version")))


def _list_rows(db, args):
    today_str = today()
    extra = " OR wake=1" if getattr(args, "queue", False) else ""
    rows = db.execute(f"SELECT {_SUMMARY_COLS} FROM items WHERE state='OPEN' OR inflight_token IS NOT NULL OR decision_state='shown' OR pending_manual=1{extra} ORDER BY number").fetchall()
    items = [_row_to_summary(db, r, today_str) for r in rows]
    db = Report(db)
    for item in items:
        item["chat"] = current_task(db, item["number"]).get("thread")
    if getattr(args, "daily", False) or not getattr(args, "all", False):
        items = [r for r in items if not protected(db, get_item(db, r["number"]))]
    if not getattr(args, "daily", False):
        items.sort(key=lambda r: queue_rank(db, get_item(db, r["number"])))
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
    queue = getattr(args, "queue", False)
    return [r for r in items if r["active"] or (queue and r["state"] != "MERGED" and r["decision"] == "shown")]

def _validate_entries(entries):
    if not isinstance(entries, list) or any(not isinstance(e, dict) for e in entries):
        raise ValueError("Expected a JSON array of objects")

def record(db, command, entries):
    _validate_entries(entries)
    for entry in entries:
        num = _parse_positive_number(entry["number"])
        info, reason = summary(db, num), entry.get("reason")
        item = get_item(db, num)
        if not version_matches(item, entry.get("version")) or not isinstance(reason, str) or not reason.strip():
            raise ValueError("Stale version or missing reason")
        if reason_blocked := restriction(db, item, command, check_pause=command == "evidence"):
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
            entry["signal"] = pr_signal(item)
            db.execute("UPDATE items SET evidence_json=? WHERE number=?", (encode(entry), num))
        else:
            if "expectedState" in entry and entry["expectedState"] not in (ISSUE if info["kind"] == "issue" else PR):
                raise ValueError("Invalid expected workflow state")
            if entry.get("expectedState") == "needs decision":
                entry.setdefault("pending_manual", True)
                entry.setdefault("state", "shown")
            progress = entry.setdefault("progress", "public" if entry.get("explanation") else "unchanged")
            if progress not in ("public", "private", "unchanged", "pending"):
                raise ValueError("Unknown progress classification")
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
                if state == "test" and entry.get("expectedState") == "needs triage":
                    raise ValueError("Testing requires an assessed PR status")
                blocker = entry.get("authorBlocker")
                if state == "author" and not item.get("isDraft"):
                    if not isinstance(blocker, str) or not blocker.strip():
                        raise ValueError("Explain why the author is required")
                kv_put(db, f"waiting:{num}", dict(signal=pr_signal(item), reviewed=review_input(item),
                                                   at=now_iso(), authorBlocker=blocker,
                                                   state=state, reason=reason, progress=progress))
            if (kv_get(db, f"conflictFollowup:{num}") and progress in ("public", "unchanged")
                    and entry.get("expectedState") in classification(item)[0]):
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


def label_plan(item, entry):
    """Only replace requested classification groups. Never send a whole label set."""
    old = {label["name"] for label in item["labels"]}
    add, remove = [], []
    states = ISSUE if item["kind"] == "issue" else PR
    for key, group in (("state", states), ("priority", PRIORITY)):
        if key in entry:
            target = entry[key]
            if target not in group:
                raise ValueError("Invalid workflow label")
            if target not in old:
                add.append(target)
            remove.extend(sorted((old & group) - {target}))
    return dict(add=add, remove=remove, explanation=entry.get("explanation"),
                final=sorted((old | set(add)) - set(remove)))


def apply_plan(db, item, rec, path):
    action = rec["action"]
    if action["add"]:
        api(path + "/labels", {"labels": action["add"]})
        rec["labelsWritten"] = True
    for remove in action["remove"]:
        verify_review_transition(item, dict(op="unlabel", value=remove))
        api(path + "/labels/" + quote(remove, safe=""), method="DELETE")
        rec["labelsWritten"] = True
    live = next(fetch(item["kind"], item["number"]))
    if reason := restriction(db, live, "labels"):
        raise ValueError("Maintenance paused: " + reason)
    return live


def observed(item, action):
    op = action["op"]
    if op == "labels":
        matched = sorted(l["name"] for l in item["labels"]) == action["final"]
        return dict(matched=matched, receipt=item["url"] if matched else None, merged=False)
    if op == "quality-tag":
        matched = (quality.matches(item, action["quality"])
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
        present = any(l["name"].casefold() == action["value"].casefold() for l in item["labels"])
        return dict(matched=(op == "label") == present, receipt=None, merged=False)
    receipt = _observed_comment(item, action.get("comment_token") or action["token"], action) if action.get("comment") else None
    if item.get("kind") == "issue":
        exp = action.get("state_reason")
        if item.get("state") != "CLOSED" or (exp and (item.get("stateReason") or "").lower() != exp):
            return {"matched": False, "receipt": receipt, "merged": False}
        if action.get("quality") and (
                not receipt or not quality.matches(item, action["quality"])
                or any(l["name"].casefold() == quality.WAITING for l in item["labels"])):
            return dict(matched=False, receipt=receipt, merged=False)
        if exp == "duplicate":
            target = query(f"issue(number:{item['number']}){{duplicateOf{{url}}}}")["issue"]["duplicateOf"]
            if not target or target["url"] != f"https://github.com/{REPO}/issues/{action['duplicate_of']}":
                raise ValueError("GitHub duplicate target differs from approved Issue")
        return {"matched": True, "receipt": receipt, "merged": False}
    state = item.get("state")
    return {"matched": False, "receipt": None, "merged": True} if state == "MERGED" else {"matched": state == "CLOSED", "receipt": receipt, "merged": False}

def load_action(db, token, *, required=True):
    row = db.execute("SELECT record_json FROM actions WHERE token=?", (token,)).fetchone()
    if not row and required:
        raise ValueError(f"Unknown token {token}")
    return json.loads(row[0]) if row else {}


def _save_action(db, rec):
    if rec["status"] == "done":
        rec.setdefault("verifiedAt", now_iso())
    t = rec["action"]["token"]
    db.execute("INSERT OR REPLACE INTO actions(token,number,status,record_json) VALUES (?,?,?,?)", (t, rec["action"]["number"], rec["status"], encode(rec)))

def finish_action(db, rec):
    action = rec["action"]
    if rec["status"] == "done":
        op = action["op"]
        labels = [action.get("value")] if op == "label" else action.get("add", action.get("labels", []))
        if op in ("comment", "close") or "fixed in next release" in labels:
            queue_mail_review(db, action["number"], op, activity=rec.get("mailActivity"))
    db.execute("UPDATE items SET inflight_token=NULL WHERE number=? AND inflight_token=?",
               (action["number"], action["token"]))
    _save_action(db, rec)
    db.commit()
    if action["op"] == "close" and rec["status"] in ("done", "already_satisfied"):
        import closed_pr_labels
        rec["closedPRLabels"] = closed_pr_labels.on_close(db, action["number"])
        _save_action(db, rec)
        db.commit()


def explanation_urls(item):
    return {c["url"] for c in item["comments"] if c.get("url") and _sender(c)
            and re.sub(r"<!--.*?-->", "", c.get("body") or "", flags=re.S).strip()}


def require_explanation(item, url):
    """Check the receipt here; the maintainer reviews its relevance to this change."""
    if not isinstance(url, str) or url not in explanation_urls(item):
        raise ValueError("Status change requires a verified maintainer explanation on this item")


def _verified_explanation(db, item, token):
    rec = load_action(db, token, required=False)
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


def owner_pr(item):
    return item["kind"] == "pullRequest" and (item.get("author") or {}).get("login", "").casefold() == "tisfeng"


def _check_owner_notice(db, item, action):
    """Lightweight dedup: prevent repeating @tisfeng on the same day or same discussion version."""
    text = coord.without_intro(action.get("comment") or action.get("value") or "")
    if not OWNER_MENTION.search(text):
        return
    if owner_pr(item) and not manual_trigger():
        raise ValueError("Omit the owner mention on the owner's own PR")
    number = item["number"]
    current_day = today()
    current_ver = discussion_version(item)
    for comment in item.get("comments", []):
        if _sender(comment) == comment_bot.SLUG and OWNER_MENTION.search(comment.get("body") or ""):
            stamp = comment.get("createdAt") or comment.get("updatedAt") or ""
            if stamp[:10] == current_day:
                raise ValueError("Owner already notified today: " + str(comment.get("url")))
    for (raw,) in db.execute("SELECT record_json FROM actions WHERE number=? AND "
                             "status IN ('done','already_satisfied','uncertain')", (number,)):
        prior = json.loads(raw)
        previous = prior["action"]
        if not OWNER_MENTION.search(previous.get("comment") or previous.get("value") or ""):
            continue
        verified_day = (prior.get("verifiedAt") or "")[:10]
        if verified_day == current_day or previous.get("version") == current_ver or prior.get("status") == "uncertain":
            raise ValueError("Owner already notified for current state: " + (prior.get("receipt") or previous["token"]))


def introduced(note):
    return (note.get("body") or "").replace("\r\n", "\n").startswith(tuple(p.rstrip() for p in coord.INTRODUCTIONS))


def discussion_body(db, item, body):
    seen = any(_sender(c) == comment_bot.SLUG and introduced(c) for c in item.get("comments", []))
    return ("" if seen else coord.INTRO) + coord.without_intro(body)


def preview(db, entries):
    _validate_entries(entries)
    out = []
    for entry in entries:
        num = _parse_positive_number(entry["number"])
        item = get_item(db, num)
        if not item:
            raise ValueError(f"Unknown item {num}")
        expected_state = "CLOSED" if entry.get("op") in ("quality-reopen", "quality-tag") else "OPEN"
        if closed_owner_cleanup(item, entry):
            expected_state = "CLOSED"
        if merge_result(item, entry):
            expected_state = "MERGED"
        if item.get("state") != expected_state or not version_matches(item, entry.get("version")):
            raise ValueError("Closed item or stale preview")
        op = entry.get("op")
        action = dict(number=num, version=discussion_version(item), op=op, url=item["url"])
        if op == "comment":
            action["purpose"] = entry.get("purpose")
        if op in ("quality-warn", "quality-close", "quality-reopen", "quality-tag"):
            action.update(quality.prepare(db, item, entry))
            if action["op"] == "close" and (prior := _prior_close_comment(db, action)):
                if not _verified_explanation(db, item, prior):
                    raise ValueError("Previously sent explanation changed; review manually")
                action["comment_token"] = prior
            op = action["op"]
        elif op == "labels":
            action.update(label_plan(item, entry))
            if not action["add"] and not action["remove"]:
                continue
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
            if op == "comment" and "report" in entry:
                import pr_review
                import review_report
                if item["kind"] != "pullRequest" or raw is not None:
                    raise ValueError("Supply report instead of value for a PR review")
                raw = review_report.current(item, pr_review.evidence(db, num), entry["report"], db=db,
                                            automatic=not manual_trigger())
            if not isinstance(raw, str) or not raw.strip():
                raise ValueError("Empty action")
            action["value"] = _resolve_label_name(raw.strip()) if op != "comment" else raw.strip()
            if op != "comment":
                if entry.get("explanation"):
                    action["explanation"] = entry["explanation"]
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
        if manual_trigger():
            action["manualScope"] = op
        if (op in ("label", "unlabel", "labels") or (op == "comment" and action.get("purpose") in ("answer", "request", "result"))):
            action["discussionVersion"] = discussion_version(item)
        base_token = digest(action)
        existing = load_action(db, base_token, required=False)
        if existing and existing.get("status") not in ("failed", "invalidated"):
            out.append(existing)
            continue
        action["token"] = digest(dict(action, nonce=now_iso() + str(time.monotonic_ns()))) if existing else base_token
        rec = dict(action=action, status="pending", before=fingerprint(item), mailActivity=item["updatedAt"])
        _save_action(db, rec)
        out.append(rec)
    return out

def apply_one(db, token):
    rec = load_action(db, token)
    if rec["status"] in ("done", "already_satisfied"):
        return rec
    action = rec["action"]
    num, cached = action["number"], get_item(db, action["number"])
    if not cached:
        raise ValueError(f"Unknown item {num}")
    if cached.get("state") == "GONE" or rec["status"] == "invalidated":
        raise ValueError(f"Action invalidated because item #{num} was marked GONE; re-sync and re-approve.")
    if action.get("manualScope") and not manual_trigger():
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
    else:
        if rec["status"] != "pending":
            raise ValueError("No confirmed result. Reconcile before retrying.")
        if not version_matches(item, action["version"]):
            raise ValueError(f"Item #{num} changed. Run `sync --numbers {num}` and request fresh approval.")
        if (cur := db.execute("SELECT inflight_token FROM items WHERE number=?", (num,)).fetchone()[0]) and cur != token:
            raise ValueError("Reconcile outstanding action " + cur)
        if action["op"] == "quality-reopen":
            if (kv_get(db, f"quality:{num}") != action["closure"]
                    or not quality.matches(item, action["closure"])):
                raise ValueError("Quality closure changed")
            quality.verified_author(item, action["closure"])
        elif action["op"] == "quality-tag":
            quality.verified_author(item, action["quality"])
        elif item["state"] != "OPEN" and not merge_result(item, action) and not closed_owner_cleanup(item, action):
            raise ValueError("Item no longer open")
        if action.get("comment_token") and not _verified_explanation(db, item, action["comment_token"]):
            raise ValueError("Missing explanation")
        path, op, close_payload = f"repos/{REPO}/issues/{num}", action["op"], None
        if op in ("label", "unlabel"):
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
            if kind == "pullRequest" and op == "comment" and "<!-- easydict-review:" in action["value"]:
                import review_report
                review_report.check_publication(item, action["value"], automatic=not manual_trigger())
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
            elif op == "labels":
                live = apply_plan(db, item, rec, path)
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
                        finish_action(db, rec)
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
            if _is_definite_rejection(err) and not rec.get("labelsWritten"):
                rec.update(status="failed", http_status=err.status, error=str(err))
                finish_action(db, rec)
                raise ValueError(f"GitHub rejected ({err.status}): {err}") from err
            raise
        if op in ("title", "intake", "labels"):
            if op != "labels":
                live = next(fetch(kind, num))
            obs = observed(live, action)
            if not obs["matched"]:
                raise ValueError("Unconfirmed change")
            _upsert_item(db, live, fetched=True)
            rec["verifiedAt"] = now_iso()
        rec["status"], rec["resolution"] = "done", "executed"
    if obs["receipt"] and not rec.get("receipt"):
        rec["receipt"] = obs["receipt"]
    if action.get("warning") or action.get("quality") or action["op"] == "quality-reopen":
        quality.record_transition(db, rec, next(fetch(kind, num)))
    finish_action(db, rec)
    return rec

def manual_progress(db, item):
    """Reuse the latest direct delivery as context, never as merge evidence."""
    if item["kind"] != "pullRequest":
        return None
    row = db.execute("""SELECT value FROM kv WHERE key GLOB ? AND json_extract(value,'$.current')
                        AND json_extract(value,'$.head') IS NOT NULL ORDER BY rowid DESC LIMIT 1""",
                     (f"delivery:{item['number']}:*",)).fetchone()
    if row:
        delivery = json.loads(row[0])
        return dict(head=delivery["head"], sameHead=delivery["head"] == item["headRefOid"],
                    result=delivery["result"], at=delivery["at"])


def local_verification(db, item):
    """Local evidence is never a review, merge decision or build authorization."""
    if item["kind"] != "pullRequest" or (item.get("author") or {}).get("login") != "tisfeng":
        return None
    head = item.get("headRefOid")
    record = kv_get(db, f"verifiedHead:{head}")
    if not record and (prior := kv_get(db, f"priorVerification:{item['number']}")):
        record = kv_get(db, f"verifiedHead:{prior}")
    if not record:
        return None
    exact = record["head"] == head and record["base"] == item["baseRefOid"] and item["baseRefName"] == "dev"
    return dict(record, match="exact" if exact else "impact_review")


def save_verification(db, args):
    import runpy
    script = Path(__file__).resolve().parents[3] / "scripts" / "xcode_verification.py"
    root = args.worktree.resolve()
    if not manual_trigger() or not (root / "Easydict.xcodeproj").is_dir():
        raise ValueError("Expected a trusted Easydict worktree")
    sys.path.insert(0, str(script.parent))
    try:
        tree = runpy.run_path(str(script))["source_tree"](root)
    finally:
        sys.path.pop(0)
    if args.snapshot:
        return dict(tree=tree)
    data = json.load(sys.stdin)

    def git(*args):
        return subprocess.check_output(["git", *args], cwd=root, text=True).strip()

    head = git("rev-parse", "HEAD")
    if tree != data["tree"] or tree != git("rev-parse", head + "^{tree}"):
        raise ValueError("Verified snapshot differs from committed source")
    base = data["base"]
    if not re.fullmatch("[0-9a-f]{40}", base) or git("rev-parse", base + "^{commit}") != base:
        raise ValueError("Use the full target commit")
    checks = data["checks"]
    if (not isinstance(checks, dict) or not checks or
            not all(isinstance(v, str) and v.strip() and k.strip() for k, v in checks.items())):
        raise ValueError("Describe the result and evidence for each completed check")
    task = (args.session or os.getenv("EASYDICT_UI_SESSION") or os.getenv("EASYDICT_MAINTENANCE_TASK")
            or os.getenv("CODEX_THREAD_ID") or os.getenv("ANTIGRAVITY_CONVERSATION_ID"))
    if not task:
        raise ValueError("Supply a verification session")
    if git("rev-parse", "--show-toplevel") != str(root) or git("ls-files", "-u"):
        raise ValueError("Expected a resolved repository root")
    record = dict(head=head, base=base, tree=tree, repository=REPO, branch=git("branch", "--show-current"),
                  worktree=str(root), session=task, at=now_iso(), checks=checks)
    key = "verifiedHead:" + head
    kv_put(db, key, record)
    return record


def _show_item(db, number):
    num = _parse_positive_number(number)
    info = summary(db, num)
    ev, mf, inf, raw = db.execute("SELECT evidence_json, mail_failure_json, inflight_token, item_json FROM items WHERE number=?", (num,)).fetchone()
    item = json.loads(raw)
    return dict(
        summary=info, manualProgress=manual_progress(db, item), localVerification=local_verification(db, item),
        updates=[json.loads(r[0]) for r in db.execute("SELECT entry_json FROM updates WHERE number=? ORDER BY id", (num,))],
        mail_failure=json.loads(mf) if mf else None, item=item, context=direction_context(db, item),
        history=[json.loads(r[0]) for r in db.execute("SELECT entry_json FROM decisions WHERE number=? ORDER BY id", (num,))],
        actions=[json.loads(r[0]) for r in db.execute("SELECT record_json FROM actions WHERE number=? ORDER BY rowid", (num,))],
        evidence=json.loads(ev) if ev else None, inflight=inf,
    )

def run(db, args):
    cmd = args.command
    if realtime_scope(db) is not None:
        if cmd.startswith("mail-") or (cmd == "sync" and not args.numbers):
            raise ValueError("Global sync belongs to the nightly batch")
    if policy.trigger() == "daily" and cmd not in ("flow", "list", "search", "show", "mail-status", "mail-window"):
        raise ValueError("Report only")
    if cmd == "verification":
        return save_verification(db, args)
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
        rec = load_action(db, token)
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
            if rec["action"]["op"] == "labels":
                _upsert_item(db, live, fetched=True)
            else:
                quality.record_transition(db, rec, live)
            rec["status"], rec["resolution"] = "done", "recovered"
            if obs["receipt"] and not rec.get("receipt"):
                rec["receipt"] = obs["receipt"]
        elif rec["action"]["op"] == "labels":
            _upsert_item(db, live, fetched=True)
            rec.update(status="invalidated", resolution="replan")
        elif rec["action"]["op"] == "close" and (obs["receipt"] or rec.get("receipt")):
            rec["status"], rec["resolution"] = "failed", "comment_only"
            rec["receipt"] = rec.get("receipt") or obs["receipt"]
        else:
            rec["status"] = "pending"
        finish_action(db, rec)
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

def audited_run(db, args):
    with policy.audit(db, args.command) as log:
        result = run(db, args)
        if isinstance(result, dict):
            log.update(result=result.get("status", "completed"), receipt=result.get("id"))
        elif isinstance(result, list):
            log["results"] = [dict(number=r.get("number") or r.get("action", {}).get("number"),
                                   status="failed" if "error" in r else r.get("status"))
                              for r in result if isinstance(r, dict)]
        return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--scope", help="Deprecated, ignored. Use EASYDICT_MAINTENANCE_TRIGGER.")
    cmds = parser.add_subparsers(dest="command", required=True)
    quiet = cmds.add_parser("quiet", help="Use weekend UI hours (03:00–09:00 Shanghai) or restore the schedule")
    quiet.add_argument("action", nargs="?", default="status", choices=("status", "today", "until", "on", "off"))
    quiet.add_argument("through", nargs="?", metavar="YYYY-MM-DD", help="Last day for quiet until, inclusive")
    cmds.add_parser("history", help="Recent local maintenance decisions").add_argument("number", nargs="?", type=int)
    cmds.add_parser("flow", help="Maintenance workflow operation (JSON object on stdin)")
    verify = cmds.add_parser("verification", help="Capture or hand off local validation before submitting a PR")
    verify.add_argument("--worktree", type=Path, default=Path.cwd())
    verify.add_argument("--session")
    verify.add_argument("--snapshot", action="store_true")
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
    if args.command == "quiet":
        try:
            print(json.dumps(quiet_command(args.action, args.through)))
        except (ValueError, OSError) as exc:
            parser.error(str(exc))
        return
    ROOT.mkdir(parents=True, exist_ok=True)
    db_path = ROOT / "inbox.sqlite3"
    read_only = args.command in ("history", "search", "list", "show", "mail-status", "mail-window")
    with ExitStack() as resources, sqlite3.connect(db_path, timeout=10) as db:
        if not read_only or not initialized(db):
            lock = resources.enter_context((ROOT / "lock").open("a"))
            fcntl.flock(lock, fcntl.LOCK_EX)
        if args.command == "history":
            result = policy.history(db, args.number)
        else:
            init_db(db)
            if read_only:
                result = run(db, args)
            else:
                result = audited_run(db, args)
    print(encode(result))
    if args.command in ("mail-drain", "mail-sync") and result["failed"]:
        sys.exit(1)
    if args.command == "apply" and any("error" in row for row in result):
        sys.exit(1)
if __name__ == "__main__":
    sys.modules["inbox"] = sys.modules[__name__]
    main()
