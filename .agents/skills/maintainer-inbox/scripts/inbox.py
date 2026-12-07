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
import time
from urllib.parse import quote
from zoneinfo import ZoneInfo

REPO = "tisfeng/Easydict"
ROOT = Path.home() / "Library/Application Support/Easydict-Maintainer"
PAGE = "pageInfo{hasNextPage endCursor}"
COMMENT_FIELDS = "id url author{login __typename} body updatedAt"
FIELDS = {
    "labels": "name",
    "comments": COMMENT_FIELDS,
    "files": "path",
    "closingIssuesReferences": "number url repository{nameWithOwner}",
    "reviews": "id author{login} body state updatedAt",
    "reviewThreads": f"id isResolved comments(first:50){{{PAGE} nodes{{{COMMENT_FIELDS}}}}}",
}
COMMON = "number title body url state author{login} createdAt updatedAt"
ISSUE = "stateReason"
PR = """headRefOid baseRefOid baseRefName isDraft reviewDecision mergedAt mergeCommit{oid}
commits(last:1){nodes{commit{statusCheckRollup{state}}}}"""
ISSUE_CLOSE_REASONS = ("completed", "duplicate", "not_planned")
DECISION_STATES = ("shown", "author", "test", "deferred", "release", "done")
FILTER_STATES = ("active", "inflight", "unassigned") + DECISION_STATES
DEFINITE_HTTP_REJECTIONS = (400, 401, 403, 404, 410, 422)
MAX_GH_NUMBER = 2**31 - 1
REF_PATTERN = re.compile(
    r"(?<![\w/])#(\d+)|github\.com/tisfeng/Easydict/(?:issues|pull)/(\d+)|(?<![\w/])tisfeng/Easydict#(\d+)",
    re.I,
)


class ApiError(RuntimeError):
    """Structured error raised when gh api or GraphQL fails."""

    def __init__(self, message, status=None, stderr="", stdout="", graphql_errors=None):
        super().__init__(message)
        self.status = status
        self.stderr = stderr
        self.stdout = stdout
        self.graphql_errors = graphql_errors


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
    if num <= 0 or num > MAX_GH_NUMBER:
        raise ValueError(f"Issue/PR number out of range: {num}")
    return num


def _parse_json_maybe(raw):
    if not raw:
        return None
    try:
        return json.loads(raw)
    except ValueError:
        return None


def _split_http_response(raw_stdout):
    """Parse `gh api --include` stdout into (status_code, headers_text, body_text)."""
    if not raw_stdout:
        return None, "", ""
    # gh api --include prepends HTTP/x.x <code> ... followed by a blank line (\r\n\r\n or \n\n).
    sep = "\r\n\r\n" if "\r\n\r\n" in raw_stdout else "\n\n"
    if raw_stdout.startswith("HTTP/") and sep in raw_stdout:
        head, body = raw_stdout.split(sep, 1)
        status_match = re.match(r"HTTP/\S+\s+(\d{3})\b", head)
        status = int(status_match.group(1)) if status_match else None
        # Only consume subsequent header blocks for genuine 1xx interim responses.
        while status is not None and 100 <= status < 200 and body.startswith("HTTP/") and sep in body:
            head, body = body.split(sep, 1)
            status_match = re.match(r"HTTP/\S+\s+(\d{3})\b", head)
            status = int(status_match.group(1)) if status_match else None
        return status, head, body
    return None, "", raw_stdout


def api(path, payload=None, method=None):
    args = ["gh", "api", "--hostname", "github.com", "--include", path]
    if payload is not None:
        args += ["--method", method or "POST", "--input", "-"]
    result = subprocess.run(
        args,
        input=None if payload is None else encode(payload),
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=False,
        timeout=120,
    )
    status, _headers, body = _split_http_response(result.stdout)
    parsed = _parse_json_maybe(body)
    if result.returncode != 0:
        graphql_errors = parsed.get("errors") if isinstance(parsed, dict) else None
        detail = None
        if isinstance(parsed, dict):
            if graphql_errors:
                detail = "; ".join(str(e.get("message") or e) for e in graphql_errors if isinstance(e, dict))
            elif parsed.get("message"):
                detail = str(parsed["message"])
        message = detail or (result.stderr or "").strip() or f"gh api {path} failed with exit code {result.returncode}"
        raise ApiError(message, status=status, stderr=result.stderr or "", stdout=body,
                       graphql_errors=graphql_errors)
    if parsed is None:
        raise ApiError(f"Invalid JSON response from gh api {path}", status=status, stdout=body)
    return parsed


def graphql(request_query):
    result = api("graphql", {"query": request_query})
    if not isinstance(result, dict):
        raise ApiError("Unexpected GraphQL response shape")
    errors = result.get("errors")
    if errors:
        detail = "; ".join(str(e.get("message") or e) for e in errors if isinstance(e, dict)) or str(errors)
        raise ApiError(detail, status=200, graphql_errors=errors)
    return result


def query(selection):
    result = graphql('query{repository(owner:"tisfeng",name:"Easydict"){' + selection + '}}')
    return result["data"]["repository"]


def _is_not_found(err, expected_path):
    """True only when HTTP 200 GraphQL returned solely NOT_FOUND for the exact expected path."""
    if not isinstance(err, ApiError) or err.status != 200 or not err.graphql_errors:
        return False
    matched = False
    for entry in err.graphql_errors:
        if not isinstance(entry, dict):
            return False
        if entry.get("type") != "NOT_FOUND" or entry.get("path") != expected_path:
            return False
        matched = True
    return matched


def _is_definite_rejection(err):
    return isinstance(err, ApiError) and err.status in DEFINITE_HTTP_REJECTIONS


def connection(field, cursor=None):
    return f"{field}(first:50,after:{encode(cursor)}){{{PAGE} nodes{{{FIELDS[field]}}}}}"


def fetch(kind, number=None):
    if number is not None:
        number = _parse_positive_number(number)
    fields = list(FIELDS) if kind == "pullRequest" else ["labels", "comments"]
    extra = PR if kind == "pullRequest" else ISSUE
    selection = COMMON + " " + extra + " " + " ".join(map(connection, fields))
    cursor = None
    while True:
        if number is not None:
            node = query(f"{kind}(number:{number}){{{selection}}}")[kind]
            if not node:
                raise ApiError(f"{kind} #{number} returned empty node")
            nodes = [node]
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
                               f'{{comments(first:50,after:{after}){{{PAGE} nodes{{{COMMENT_FIELDS}}}}}}}}}}}')
                    node = graphql(request)["data"].get("node")
                    if not node:
                        raise ApiError(f"Review thread {thread['id']} not accessible", status=404)
                    part = node["comments"]
                    comments.extend(part["nodes"])
                thread["comments"] = comments
            item["kind"] = kind
            yield item
        if number is not None or not page["pageInfo"]["hasNextPage"]:
            return
        cursor = page["pageInfo"]["endCursor"]


def _is_noise_bot_comment(comment):
    author = comment.get("author") or {}
    login = (author.get("login") or "").lower()
    return login == "issues-translate-bot" or (login == "github-actions" and author.get("__typename", "Bot") == "Bot")


def fingerprint(item, strict=False):
    data = dict(item)
    if not strict:
        data.pop("updatedAt", None)
        # Default branch movement invalidates evidence but should not wake every PR.
        data.pop("baseRefOid", None)
        data["comments"] = [c for c in data.get("comments", []) if not _is_noise_bot_comment(c)]
    return digest(data)


def get(db, key, default=None):
    row = db.execute("SELECT value FROM records WHERE key=?", (str(key),)).fetchone()
    return json.loads(row[0]) if row else default


def put(db, key, value):
    db.execute("INSERT OR REPLACE INTO records VALUES (?,?)", (str(key), encode(value)))


def delete_key(db, key):
    db.execute("DELETE FROM records WHERE key=?", (str(key),))


def _invalidate_pending_actions(db, number, reason):
    for token in get(db, f"actions{number}", []):
        rec = get(db, token)
        if isinstance(rec, dict) and rec.get("status") == "pending":
            rec["status"] = "invalidated"
            rec["invalidated_from"] = "pending"
            rec["error"] = reason
            put(db, token, rec)


def _record_item(db, number, item, fetched=False):
    old = get(db, number)
    changed = not old or fingerprint(old) != fingerprint(item)
    if changed:
        fields = sorted(k for k in item if not old or old.get(k) != item[k])
        put(db, f"delta{number}", fields)
        updates = get(db, f"updates{number}", [])
        updates.append(dict(
            observed_at=now_iso(), updated_at=item.get("updatedAt"), fields=fields,
            previous_state=(old or {}).get("state"), state=item.get("state"),
            labels=[label["name"] for label in item.get("labels", [])],
            merged_at=item.get("mergedAt"), merge_commit=(item.get("mergeCommit") or {}).get("oid"),
            closing_issues=[ref["url"] for ref in item.get("closingIssuesReferences", [])],
            references=sorted(_extract_refs(item.get("body") or "")),
        ))
        put(db, f"updates{number}", updates)
        put(db, f"wake{number}", True)
    if old != item:
        put(db, number, item)
    if fetched:
        put(db, f"syncedAt{number}", now_iso())
    if item.get("state") == "GONE":
        _invalidate_pending_actions(db, number, "Item marked GONE on sync")
    return changed


def issues(db, force_full=False):
    # Refresh fully each week to catch edits that do not advance the parent timestamp.
    week = today()[:4] + date.fromisoformat(today()).strftime("%W")
    if force_full or get(db, "week") != week:
        for item in fetch("issue"):
            yield item, True
        put(db, "week", week)
        return
    cursor = None
    while True:
        page = query(f"issues(states:OPEN,first:100,after:{encode(cursor)})"
                     f"{{{PAGE} nodes{{number updatedAt comments{{totalCount}}}}}}")["issues"]
        for row in page["nodes"]:
            old = get(db, row["number"])
            if (old and old.get("state") == "OPEN" and old.get("updatedAt") == row["updatedAt"]
                    and len(old.get("comments", [])) == row["comments"]["totalCount"]):
                yield old, False
            else:
                for item in fetch("issue", row["number"]):
                    yield item, True
        if not page["pageInfo"]["hasNextPage"]:
            return
        cursor = page["pageInfo"]["endCursor"]


def _fetch_for_sync_number(db, number):
    number = _parse_positive_number(number)
    old = get(db, number)
    kinds = [old["kind"]] if old and old.get("kind") in ("issue", "pullRequest") else ["issue", "pullRequest"]
    last_err = None
    for kind in kinds:
        try:
            return next(fetch(kind, number)), False
        except ApiError as err:
            if _is_not_found(err, ["repository", kind]):
                last_err = err
                continue
            raise
    if old:
        gone_item = dict(old, state="GONE", goneAt=today())
        return gone_item, True
    raise last_err


def _refresh_closed_evidence_members(db, opened, items):
    member_to_prs = {}
    pr_members = {}
    for pr_num in opened:
        pr_item = items.get(pr_num) or get(db, pr_num)
        if not pr_item or pr_item.get("kind") != "pullRequest":
            continue
        evidence = get(db, f"evidence{pr_num}")
        if not isinstance(evidence, dict):
            continue
        members = evidence.get("members")
        if not _is_valid_members_map(members):
            if members is not None:
                put(db, f"evidence_stale{pr_num}", True)
            continue
        parsed_members = [int(m) for m in members]
        pr_members[pr_num] = parsed_members
        for member_num in parsed_members:
            if member_num not in items:
                member_to_prs.setdefault(member_num, []).append(pr_num)

    failed_prs = set()
    for member_num, pr_nums in sorted(member_to_prs.items()):
        cached = get(db, member_num)
        if not cached or cached.get("kind") not in ("issue", "pullRequest"):
            failed_prs.update(pr_nums)
            continue
        kind = cached["kind"]
        try:
            fresh = next(fetch(kind, member_num))
            _record_item(db, member_num, fresh, fetched=True)
        except ApiError as err:
            if _is_not_found(err, ["repository", kind]):
                gone_item = dict(cached, state="GONE", goneAt=today())
                _record_item(db, member_num, gone_item, fetched=True)
            failed_prs.update(pr_nums)
        except subprocess.SubprocessError:
            failed_prs.update(pr_nums)

    for pr_num in pr_members:
        if pr_num in failed_prs:
            put(db, f"evidence_stale{pr_num}", True)
        else:
            delete_key(db, f"evidence_stale{pr_num}")

    stale_prs = {pr_num for pr_num in opened if get(db, f"evidence_stale{pr_num}")}
    return sorted(stale_prs)


def _valid_open_numbers(db):
    raw = get(db, "open", [])
    if not isinstance(raw, list):
        return []
    valid = []
    for entry in raw:
        try:
            valid.append(_parse_positive_number(entry))
        except ValueError:
            continue
    return valid


def sync_numbers(db, numbers, kinds=None):
    unique = list(dict.fromkeys(_parse_positive_number(n) for n in numbers))
    opened = set(_valid_open_numbers(db))
    changed = []
    gone = []
    for number in unique:
        if kinds and not get(db, number):
            try:
                item = next(fetch(kinds[number], number))
            except ApiError as err:
                if not _is_not_found(err, ["repository", kinds[number]]):
                    raise
                # A notification can outlive an issue deleted before its first sync.
                gone.append(number)
                continue
            is_gone = False
        else:
            item, is_gone = _fetch_for_sync_number(db, number)
        if is_gone:
            gone.append(number)
        if _record_item(db, number, item, fetched=True):
            changed.append(number)
        if is_gone:
            opened.discard(number)
        elif item.get("state") == "OPEN":
            opened.add(number)
        else:
            opened.discard(number)
    opened_list = sorted(opened)
    put(db, "open", opened_list)
    return {"open": len(opened_list), "changed": sorted(changed), "gone": sorted(gone)}


def sync(db, force_full=False):
    items = {}
    fetched_flags = {}
    for item, fetched in issues(db, force_full=force_full):
        num = item["number"]
        items[num] = item
        fetched_flags[num] = fetched
    for item in fetch("pullRequest"):
        num = item["number"]
        items[num] = item
        fetched_flags[num] = True
    previous = _valid_open_numbers(db)
    gone = []
    for number in sorted(set(previous) - items.keys()):
        prev = get(db, number)
        if not prev or prev.get("kind") not in ("issue", "pullRequest"):
            continue
        kind = prev["kind"]
        try:
            items[number] = next(fetch(kind, number))
            fetched_flags[number] = True
        except ApiError as err:
            if _is_not_found(err, ["repository", kind]):
                items[number] = dict(prev, state="GONE", goneAt=today())
                fetched_flags[number] = True
                gone.append(number)
            else:
                raise
    changed = []
    for number, item in items.items():
        if _record_item(db, number, item, fetched=fetched_flags.get(number, False)):
            changed.append(number)
    opened = sorted(n for n, i in items.items() if i.get("state") == "OPEN")
    put(db, "open", opened)
    evidence_stale = _refresh_closed_evidence_members(db, opened, items)
    return {
        "open": len(opened),
        "changed": sorted(changed),
        "gone": sorted(gone),
        "evidence_stale": evidence_stale,
    }


def _extract_refs(text):
    if not text:
        return set()
    refs = set()
    for match in REF_PATTERN.findall(text):
        raw = "".join(match)
        try:
            refs.add(_parse_positive_number(raw))
        except ValueError:
            continue
    return refs


def _is_valid_members_map(members):
    if not isinstance(members, dict):
        return False
    for k, v in members.items():
        if not isinstance(k, str):
            return False
        try:
            _parse_positive_number(k)
        except ValueError:
            return False
        if not isinstance(v, str) or not v.strip():
            return False
    return True


def _evidence_current(db, number, item, evidence):
    if not isinstance(evidence, dict) or get(db, f"evidence_stale{number}"):
        return False
    if evidence.get("version") != fingerprint(item, True):
        return False
    members = evidence.get("members", {})
    if not _is_valid_members_map(members):
        return False
    for member_key, version in members.items():
        member_item = get(db, int(member_key))
        if not member_item or fingerprint(member_item, True) != version:
            return False
    return True


def description(item):
    """Extract the first substantive paragraph, skipping GitHub form boilerplate."""
    body = re.sub(r"<!--.*?-->", "", item.get("body") or "", flags=re.S)
    heading = re.search(
        r"^#{1,6} +(?:问题描述|功能描述|Problem description|Feature description|变更内容|Summary|What changed).*$",
        body, re.I | re.M,
    )
    if heading:
        body = body[heading.end():]
    for paragraph in re.split(r"\n\s*\n", body):
        lines = [line.strip() for line in paragraph.splitlines()
                 if not re.match(r"\s*(?:#+ |[-*] \[[ xX]\]|<img|!\[|_No response_)", line)]
        excerpt = " ".join(lines).strip()
        if excerpt:
            return excerpt[:240]
    return item["title"]


def search(db, term):
    term = term.strip().casefold()
    number = re.fullmatch(r"#?([1-9][0-9]*)", term)
    numbers = [int(number[1])] if number else reversed(_valid_open_numbers(db))
    rows = []
    for num in numbers:
        item = get(db, num)
        if not item:
            continue
        if term and not number:
            fields = [item["title"], item.get("body") or ""]
            fields.extend(c["body"] for c in item["comments"] if not _is_noise_bot_comment(c))
            fields.extend(c.get("body", "") for thread in item.get("reviewThreads", [])
                          for c in thread["comments"] if not _is_noise_bot_comment(c))
            if not any(term in field.casefold() for field in fields):
                continue
        rows.append(dict(number=num, kind=item["kind"], state=item["state"], title=item["title"],
                         description=description(item), url=item["url"], synced_at=get(db, f"syncedAt{num}")))
    return rows


def mail_window(db):
    now = int(time.time())
    # Overlap for delayed indexing and resume after downtime.
    after = get(db, "mailThrough", now - 7 * 86400) - 86400
    return dict(through=now, query=f'from:notifications@github.com subject:"{REPO}" after:{after}')


def mail_events(db, messages):
    """Keep only the item and an opaque delivery key, never the email content."""
    pending = get(db, "mailPending", {})
    for message in messages:
        sender = message["from_"].strip()
        if not re.search(r"(?:^|[\s<])notifications@github\.com>?$", sender, re.I):
            continue
        if re.search(r"\b(?:github-actions|issues-translate-bot)(?:\[bot\])?(?=[\s\"<])", sender, re.I):
            continue
        match = re.fullmatch(rf"(Re:\s*)?\[{re.escape(REPO)}\] .+ \((Issue|PR) #([1-9][0-9]*)\)",
                             message["subject"].strip(), re.I | re.S)
        if not match:
            continue
        number = int(match[3])
        message_id = message.get("id")
        if message_id:
            key = "mailSeen" + digest(message_id)
        elif match[1]:
            # Legacy creation-only imports lack a delivery ID.
            continue
        else:
            key = f"mailCreated{number}"
        if not get(db, key):
            pending[key] = [number, "issue" if match[2].lower() == "issue" else "pullRequest"]
    put(db, "mailPending", pending)
    return dict(pending=len(pending))


def drain_mail(db):
    pending = get(db, "mailPending", {})
    kinds = dict(pending.values())
    result = dict(refreshed=[], gone=[], failed=[])
    # Persist the entire import before committing or rolling back individual numbers.
    db.commit()
    for number in sorted(kinds):
        failure_key = f"mailFailure{number}"
        failure = get(db, failure_key)
        try:
            with db:
                outcome = sync_numbers(db, [number], kinds=kinds)
                remaining = pending.copy()
                for key, (target, _) in pending.items():
                    if target == number:
                        put(db, key, True)
                        del remaining[key]
                put(db, "mailPending", remaining)
                if failure and not failure.get("resolved_at"):
                    put(db, failure_key, dict(failure, resolved_at=now_iso()))
        except (ApiError, subprocess.SubprocessError, OSError, ValueError, KeyError, TypeError, StopIteration) as exc:
            attempts = failure["attempts"] if failure and not failure.get("resolved_at") else 0
            error = dict(number=number, kind=kinds[number], attempts=attempts + 1,
                         failed_at=now_iso(), reason=f"{type(exc).__name__}: {exc}"[:1000])
            with db:
                put(db, failure_key, error)
            result["failed"].append(error)
            continue
        pending = remaining
        result["gone" if outcome["gone"] else "refreshed"].append(number)
    return result


def sync_mail(db, messages, through):
    """Advance the manual import checkpoint only after every delivery is durably queued."""
    if not isinstance(messages, list) or not 0 < through <= int(time.time()):
        raise ValueError("Expected a message array and a valid mail-window timestamp")
    mail_events(db, messages)
    put(db, "mailThrough", max(through, get(db, "mailThrough", 0)))
    result = drain_mail(db)
    return dict(result, through=get(db, "mailThrough"))


def summary(db, number):
    number = _parse_positive_number(number)
    item = get(db, number)
    if not item:
        raise ValueError(f"Unknown item {number}")
    history = get(db, f"log{number}", [])
    decision = history[-1] if history else {}
    due = decision.get("until") and decision["until"] <= today()
    inflight = get(db, f"inflight{number}")
    manual_pending = bool(decision.get("pending_manual")) if isinstance(decision, dict) else False
    active = bool(get(db, f"wake{number}") or due or not decision or inflight or manual_pending)
    body_refs = _extract_refs((item.get("title") or "") + "\n" + (item.get("body") or ""))
    comment_refs = set()
    for c in item.get("comments", []):
        if not _is_noise_bot_comment(c):
            comment_refs |= _extract_refs(c.get("body") or "")
    comment_refs -= body_refs
    evidence = get(db, f"evidence{number}")
    return dict(
        number=number,
        title=item["title"],
        description=description(item),
        kind=item["kind"],
        state=item.get("state"),
        created=item["createdAt"],
        labels=[v["name"] for v in item.get("labels", [])],
        version=fingerprint(item, True),
        references=sorted(body_refs),
        comment_references=sorted(comment_refs),
        chat=get(db, f"chat{number}"),
        group=get(db, f"group{number}"),
        decision=decision.get("state"),
        awaiting_release=item.get("state") == "OPEN" and (
            decision.get("state") == "release"
            or any(label["name"].casefold() == "fixed in next release" for label in item.get("labels", []))
        ),
        pending_manual=manual_pending,
        active=active,
        inflight=inflight,
        synced_at=get(db, f"syncedAt{number}"),
        changed=get(db, f"delta{number}"),
        evidence_stale=bool(get(db, f"evidence_stale{number}")),
        evidence_current=_evidence_current(db, number, item, evidence),
    )


def _recovery_closed_numbers(db, open_set):
    candidates = set()
    for key, raw in db.execute("SELECT key, value FROM records WHERE key GLOB 'inflight[0-9]*'"):
        if json.loads(raw):
            try:
                num = _parse_positive_number(key[len("inflight"):])
            except ValueError:
                continue
            if num not in open_set and get(db, num):
                candidates.add(num)
    for key, raw in db.execute("SELECT key, value FROM records WHERE key GLOB 'log[0-9]*'"):
        history = json.loads(raw)
        if history and isinstance(history[-1], dict):
            latest = history[-1]
            if latest.get("state") == "shown" or latest.get("pending_manual"):
                try:
                    num = _parse_positive_number(key[len("log"):])
                except ValueError:
                    continue
                if num not in open_set and get(db, num):
                    candidates.add(num)
    return sorted(candidates)


def _list_rows(db, args):
    opened = _valid_open_numbers(db)
    open_set = set(opened)
    recovery = _recovery_closed_numbers(db, open_set)
    all_numbers = sorted(open_set | set(recovery))
    rows = [summary(db, n) for n in all_numbers]
    if getattr(args, "daily", False):
        return [row for row in rows if row["state"] == "OPEN" and not row["awaiting_release"]
                and (row["active"] or row["decision"] == "shown")]
    if args.states:
        wanted = set()
        for chunk in args.states:
            for s in chunk.split(","):
                s = s.strip()
                if s:
                    if s not in FILTER_STATES:
                        raise ValueError(f"Unsupported filter state: {s}")
                    wanted.add(s)
        matched = []
        for row in rows:
            tags = set()
            if row["active"]:
                tags.add("active")
            if row["inflight"]:
                tags.add("inflight")
            if row["decision"]:
                tags.add(row["decision"])
            else:
                tags.add("unassigned")
            if tags & wanted:
                matched.append(row)
        return matched
    if args.all:
        return rows
    if args.queue:
        return [
            row for row in rows
            if row["active"] or row["inflight"] or row["decision"] == "shown" or row["pending_manual"]
        ]
    return [row for row in rows if row["active"] or row["inflight"] or row["pending_manual"]]


def _validate_entries(entries):
    if not isinstance(entries, list) or any(not isinstance(entry, dict) for entry in entries):
        raise ValueError("Expected a JSON array of objects")


def record(db, command, entries):
    _validate_entries(entries)
    for entry in entries:
        number = _parse_positive_number(entry["number"])
        info = summary(db, number)
        reason = entry.get("reason")
        if entry.get("version") != info["version"] or not isinstance(reason, str) or not reason.strip():
            raise ValueError("Stale version or missing reason")
        entry = dict(entry, number=number)
        entry["date"] = today()
        if command == "group":
            name = entry.get("name")
            if not isinstance(name, str):
                raise ValueError("Expected string group name")
            if not name.strip():
                delete_key(db, f"group{number}")
            else:
                put(db, f"group{number}", {"name": name.strip(), "reason": reason})
        elif command == "evidence":
            scenarios = entry.get("scenarios")
            if (info["kind"] != "pullRequest" or not isinstance(scenarios, list) or not scenarios
                    or any(not isinstance(s, dict) for s in scenarios)):
                raise ValueError("Expected PR scenarios list of objects")
            members = entry.get("members", {})
            if not _is_valid_members_map(members):
                raise ValueError("Invalid evidence.members: expected {number_str: version_str}")
            put(db, f"evidence{number}", entry)
            delete_key(db, f"evidence_stale{number}")
        else:
            state = entry.get("state")
            if state not in DECISION_STATES:
                raise ValueError("Unknown state")
            if state == "deferred" or entry.get("until") is not None:
                until = entry.get("until")
                if not isinstance(until, str) or not until.strip():
                    raise ValueError("deferred state requires until YYYY-MM-DD")
                entry["until"] = date.fromisoformat(until).isoformat()
            if "pending_manual" in entry and not isinstance(entry["pending_manual"], bool):
                raise ValueError("pending_manual must be boolean")
            key = f"log{number}"
            put(db, key, get(db, key, []) + [entry])
            put(db, f"wake{number}", False)
    return len(entries)


def _resolve_label_name(name):
    resp = api(f"repos/{REPO}/labels/" + quote(name, safe=""))
    canonical = resp.get("name") if isinstance(resp, dict) else None
    if not canonical:
        raise ValueError(f"Label not found: {name}")
    return canonical


def _field_digests(item):
    return {k: digest(v) for k, v in item.items()}


def _non_bot_comments_digest(item):
    return digest([c for c in item.get("comments", []) if not _is_noise_bot_comment(c)])


def closure_details(number, value, details):
    if not isinstance(details, dict) or details.get("state_reason") not in ISSUE_CLOSE_REASONS:
        raise ValueError("Expected an Issue closure reason")
    reason = details["state_reason"]
    closure = dict(state_reason=reason)
    if reason == "completed":
        release = details.get("release")
        if not isinstance(release, str) or not re.fullmatch(r"v?\d+\.\d+\.\d+(?:[-+][\w.-]+)?", release):
            raise ValueError("Expected the release that resolved the Issue")
        if not re.search(r"(?<![\d.])" + re.escape(release) + r"(?![\d.])", value):
            raise ValueError("Mention the resolving release in the reply")
        closure["release"] = release
    if reason == "duplicate":
        target = _parse_positive_number(details.get("duplicate_of"))
        if target == number or target not in _extract_refs(value):
            raise ValueError("Link the primary Issue in the reply")
        if not REF_PATTERN.sub("", value).strip(" \n。.,，"):
            raise ValueError("Explain why the Issue duplicates the primary Issue")
        closure["duplicate_of"] = target
    return closure


def verified_closure(db, item, token):
    reply = get(db, token) if token else None
    if not reply or reply.get("status") not in ("done", "already_satisfied") or not reply.get("receipt"):
        raise ValueError("A confirmed explanation comment_token is required before closing")
    action = reply["action"]
    if action["op"] != "comment" or action["number"] != item["number"]:
        raise ValueError("Explanation belongs to a different action or Issue")
    closure = closure_details(item["number"], action["value"], action.get("closure"))
    if observed(item, action)["receipt"] != reply["receipt"]:
        raise ValueError("Explanation missing or edited. Refresh and verify the original comment.")
    return closure


def preview(db, entries):
    _validate_entries(entries)
    actions = []
    for entry in entries:
        number = _parse_positive_number(entry["number"])
        item = get(db, number)
        if not item:
            raise ValueError(f"Unknown item {number}")
        if item.get("state") != "OPEN" or entry.get("version") != fingerprint(item, True):
            raise ValueError("Closed item or stale preview")
        operation = entry.get("op")
        action = dict(number=number, version=entry["version"], op=operation, url=item["url"])
        if operation in ("comment", "label"):
            raw_value = entry.get("value")
            if not isinstance(raw_value, str) or not raw_value.strip():
                raise ValueError("Empty action")
            value = raw_value.strip()
            if operation == "label":
                value = _resolve_label_name(value)
            action["value"] = value
            if operation == "comment" and "closure" in entry:
                if item["kind"] != "issue":
                    raise ValueError("Expected an Issue for a closure explanation")
                action["closure"] = closure_details(number, value, entry["closure"])
                # A refresh changes the snapshot token but not the explanation already sent.
                for previous in reversed(get(db, f"actions{number}", [])):
                    record = get(db, previous)
                    if (record["action"].get("closure") == action["closure"]
                            and record["status"] in ("uncertain", "done", "already_satisfied")):
                        if record["action"]["value"] != value:
                            raise ValueError(f"Review the existing explanation {previous} before changing it")
                        action = record["action"]
                        break
                if "token" in action:
                    actions.append(get(db, action["token"]))
                    continue
        elif operation == "close":
            if item["kind"] == "issue":
                closure = verified_closure(db, item, entry.get("comment_token"))
                if any(k in entry and entry[k] != closure.get(k) for k in ("state_reason", "release", "duplicate_of")):
                    raise ValueError("Closure differs from the confirmed explanation")
                action.update(closure, comment_token=entry["comment_token"])
            elif entry.get("state_reason") is not None:
                raise ValueError("state_reason is only supported for issues")
        else:
            raise ValueError("Unsupported operation")

        # Deterministic token per action + attempt. Mint a fresh attempt only when the previous
        # attempt ended in a definite failure ('failed') or was a never-executed 'pending' action
        # invalidated by GONE; keep 'pending', 'uncertain', 'done', and 'already_satisfied' idempotent.
        token = digest(action)
        attempt = 0
        while True:
            candidate_action = action if attempt == 0 else dict(action, attempt=attempt)
            candidate_token = digest(candidate_action)
            existing = get(db, candidate_token)
            if not existing:
                token = candidate_token
                action = dict(candidate_action, token=token)
                put(
                    db,
                    token,
                    dict(
                        action=action,
                        status="pending",
                        field_digests=_field_digests(item),
                        non_bot_comments_digest=_non_bot_comments_digest(item),
                    ),
                )
                break
            if existing.get("status") == "failed" or (
                existing.get("status") == "invalidated" and existing.get("invalidated_from") == "pending"
            ):
                attempt += 1
                continue
            token = candidate_token
            break

        key = f"actions{number}"
        tokens = get(db, key, [])
        if token not in tokens:
            put(db, key, tokens + [token])
        actions.append(get(db, token))
    return actions


def observed(item, action):
    op = action["op"]
    if op == "comment":
        marker = f"<!-- maintainer-inbox:{action['token']} -->"
        for c in item.get("comments", []):
            body = (c.get("body") or "").replace("\r\n", "\n").strip()
            if "closure" in action:
                visible = re.sub(r"\s*<!-- maintainer-inbox:[0-9a-f]{64} -->$", "", body)
                matches = visible == action["value"].replace("\r\n", "\n")
            else:
                matches = marker in body
            if matches and (c.get("author") or {}).get("login") == "tisfeng":
                return {"matched": True, "receipt": c.get("url"), "merged": False}
        return {"matched": False, "receipt": None, "merged": False}
    if op == "label":
        target = action["value"].casefold()
        matched = any((label.get("name") or "").casefold() == target for label in item.get("labels", []))
        return {"matched": matched, "receipt": None, "merged": False}
    if item.get("kind") == "issue":
        if item.get("state") != "CLOSED":
            return {"matched": False, "receipt": None, "merged": False}
        expected_reason = action.get("state_reason")
        if expected_reason:
            actual_reason = (item.get("stateReason") or "").lower()
            if actual_reason == expected_reason == "duplicate":
                target = query(f"issue(number:{item['number']}){{duplicateOf{{url}}}}")["issue"]["duplicateOf"]
                if not target or target["url"] != f"https://github.com/{REPO}/issues/{action['duplicate_of']}":
                    raise ValueError("GitHub duplicate target differs from the approved Issue")
            return {"matched": actual_reason == expected_reason, "receipt": None, "merged": False}
        return {"matched": True, "receipt": None, "merged": False}
    state = item.get("state")
    if state == "MERGED":
        return {"matched": False, "receipt": None, "merged": True}
    return {"matched": state == "CLOSED", "receipt": None, "merged": False}


def _describe_diff(record, cached, live):
    saved_digests = record.get("field_digests")
    if isinstance(saved_digests, dict):
        live_digests = _field_digests(live)
        diffs = sorted(k for k in set(saved_digests) | set(live_digests) if saved_digests.get(k) != live_digests.get(k))
    elif cached:
        diffs = sorted(k for k in live if cached.get(k) != live[k])
    else:
        return "version mismatch"
    saved_non_bot = record.get("non_bot_comments_digest")
    if saved_non_bot and diffs in (["comments"], ["comments", "updatedAt"]):
        if saved_non_bot == _non_bot_comments_digest(live):
            return "comments(automation bot only), updatedAt"
    return ", ".join(diffs) if diffs else "version mismatch"


def apply_one(db, token):
    record = get(db, token)
    if not record:
        raise ValueError(f"Unknown token {token}")
    action = record["action"]
    if record["status"] in ("done", "already_satisfied"):
        return record
    number = action["number"]
    cached = get(db, number)
    if not cached:
        raise ValueError(f"Unknown item {number}")
    if cached.get("state") == "GONE" or record["status"] == "invalidated":
        raise ValueError(f"Action invalidated because item #{number} was marked GONE; re-sync and re-approve.")
    kind = cached["kind"]
    try:
        item = next(fetch(kind, number))
    except ApiError as err:
        if _is_not_found(err, ["repository", kind]):
            raise ValueError(f"Item #{number} not found on GitHub") from err
        raise
    obs = observed(item, action)
    if obs["merged"]:
        if record["status"] != "pending":
            raise ValueError(
                f"PR #{number} is MERGED, but prior close attempt {token} had status {record['status']}; "
                "inspect GitHub and reconcile manually."
            )
        record["status"] = "invalidated"
        record["resolution"] = "already_merged"
        record["error"] = f"PR #{number} was already merged on GitHub; close action not executed."
        put(db, token, record)
        db.commit()
        raise ValueError(record["error"])
    if obs["matched"]:
        if record["status"] == "pending":
            record["status"] = "already_satisfied"
            record["resolution"] = "already_satisfied"
        else:
            record["status"] = "done"
            record["resolution"] = "recovered"
        if obs["receipt"] and not record.get("receipt"):
            record["receipt"] = obs["receipt"]
    else:
        if record["status"] != "pending":
            raise ValueError("Unknown outcome. Check GitHub manually before retrying.")
        if fingerprint(item, True) != action["version"]:
            diff_summary = _describe_diff(record, cached, item)
            raise ValueError(
                f"Item #{number} changed ({diff_summary}). Run `sync --numbers {number}` and request fresh approval."
            )
        key = f"inflight{number}"
        if get(db, key):
            raise ValueError("Reconcile outstanding action " + get(db, key))
        path = f"repos/{REPO}/issues/{number}"
        operation = action["op"]
        if operation == "label":
            _resolve_label_name(action["value"])
        if operation == "close" and kind == "issue":
            closure = verified_closure(db, item, action.get("comment_token"))
            if any(action.get(k) != value for k, value in closure.items()):
                raise ValueError("Closure differs from the confirmed explanation")
            payload = {"state": "closed", "state_reason": closure["state_reason"]}
            if closure["state_reason"] == "duplicate":
                primary = api(f"repos/{REPO}/issues/{closure['duplicate_of']}")
                if primary["state"] != "open" or "pull_request" in primary:
                    raise ValueError("Expected an open primary Issue")
                payload["duplicate_issue_id"] = primary["id"]
        record["status"] = "uncertain"
        put(db, token, record)
        put(db, key, token)
        db.commit()
        try:
            if operation == "comment":
                body = action["value"] + f"\n\n<!-- maintainer-inbox:{token} -->"
                record["receipt"] = api(path + "/comments", {"body": body})["html_url"]
            elif operation == "label":
                api(path + "/labels", {"labels": [action["value"]]})
            else:
                if item["kind"] == "pullRequest":
                    path = f"repos/{REPO}/pulls/{number}"
                    api(path, {"state": "closed"}, "PATCH")
                else:
                    api(path, payload, "PATCH")
        except ApiError as err:
            if _is_definite_rejection(err):
                record["status"] = "failed"
                record["http_status"] = err.status
                record["error"] = str(err)
                put(db, token, record)
                if get(db, key) == token:
                    delete_key(db, key)
                db.commit()
                raise ValueError(f"GitHub rejected ({err.status}): {err}") from err
            raise
        record["status"] = "done"
        record["resolution"] = "executed"
    if get(db, f"inflight{number}") == token:
        delete_key(db, f"inflight{number}")
    put(db, token, record)
    db.commit()
    return record


def _all_chat_routes(db):
    return {
        key: json.loads(value)
        for key, value in db.execute("SELECT key,value FROM records WHERE key GLOB 'chat[0-9]*'")
    }


def chat(db, entry):
    """Reserve before calling the desktop API. Never expire an ambiguous creation."""
    if not isinstance(entry, dict):
        raise ValueError("Expected a JSON object")
    primary = get(db, "primaryChat")
    operation = entry.get("op")
    if operation == "lookup":
        return {"primary": primary, "routes": {
            n: get(db, f"chat{_parse_positive_number(n)}") for n in entry.get("numbers", [])
        }}
    if operation == "primary":
        identity = {k: entry[k].strip() for k in ("hostId", "threadId", "projectId")}
        routes = _all_chat_routes(db)
        if not all(identity.values()) or (primary and primary != identity):
            raise ValueError("Missing identity or another primary chat already registered")
        if any(route.get("threadId") == identity["threadId"] for route in routes.values()):
            raise ValueError("Target threadId is already bound to a dedicated issue/PR chat")
        put(db, "primaryChat", identity)
        return identity
    if operation == "migrate-primary":
        if entry.get("confirmedByMaintainer") is not True:
            raise ValueError("Primary migration requires confirmedByMaintainer=true")
        if not primary:
            raise ValueError("No primary chat registered")
        if (entry.get("oldThreadId") or "").strip() != primary["threadId"]:
            raise ValueError("oldThreadId does not match registered primary chat")
        routes = _all_chat_routes(db)
        if any("token" in route for route in routes.values()):
            raise ValueError("Cannot migrate primary while reservations are in flight")
        identity = {k: entry[k].strip() for k in ("hostId", "threadId", "projectId")}
        if not all(identity.values()):
            raise ValueError("Missing identity")
        if any(route.get("threadId") == identity["threadId"] for route in routes.values()):
            raise ValueError("Target threadId is already bound to a dedicated issue/PR chat")
        put(db, "primaryChat", identity)
        return identity
    if not primary or entry.get("caller") != primary["threadId"]:
        raise ValueError("Dispatch from the registered primary chat")
    if operation == "reserve":
        numbers = list(dict.fromkeys(_parse_positive_number(n) for n in entry["numbers"]))
        if not numbers or any(not get(db, n) for n in numbers):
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
    routes = _all_chat_routes(db)
    if operation == "unbind":
        if entry.get("confirmedByMaintainer") is not True:
            raise ValueError("Unbind requires confirmedByMaintainer=true")
        expected_thread = (entry.get("expectedThreadId") or "").strip()
        if not expected_thread:
            raise ValueError("Unbind requires expectedThreadId matching the bound route")
        raw_numbers = entry.get("numbers")
        if not isinstance(raw_numbers, list) or not raw_numbers:
            raise ValueError("Expected non-empty numbers list")
        numbers = list(dict.fromkeys(_parse_positive_number(n) for n in raw_numbers))
        target_keys = [f"chat{n}" for n in numbers]
        for key in target_keys:
            route = routes.get(key)
            if not route:
                raise ValueError(f"No chat binding for {key}")
            if "token" in route:
                raise ValueError("Cannot unbind in-flight reservation; use cancel instead")
            if route.get("threadId") != expected_thread:
                raise ValueError(f"{key} threadId does not match expectedThreadId")
        target_key_set = set(target_keys)
        for n, key in zip(numbers, target_keys):
            route = routes[key]
            if route.get("main") == n:
                thread_id = route.get("threadId")
                remaining = [
                    other_key for other_key, other_route in routes.items()
                    if other_key not in target_key_set and other_route.get("threadId") == thread_id
                ]
                if remaining:
                    raise ValueError(
                        f"Cannot unbind main #{n} while aliases remain ({', '.join(sorted(remaining))})"
                    )
        db.executemany("DELETE FROM records WHERE key=?", [(key,) for key in target_keys])
        return {"unbound": numbers}
    if operation not in ("bind", "cancel"):
        raise ValueError("Unknown chat operation")
    token = entry.get("token")
    pending = [key for key, route in routes.items() if route.get("token") == token]
    if not token or not pending:
        raise ValueError("Unknown reservation. Look up the current route.")
    if operation == "cancel":
        if entry.get("confirmedAbsent") is not True:
            raise ValueError("Confirm that no chat was created")
        db.executemany("DELETE FROM records WHERE key=?", [(key,) for key in pending])
        return {"cancelled": pending}
    target = entry["threadId"].strip()
    if not target or target == primary["threadId"] or entry.get("hostId") != primary["hostId"]:
        raise ValueError("Invalid target chat")
    if any(route.get("threadId") == target for route in routes.values()):
        raise ValueError("Already bound. Reserve with the existing main number.")
    route = routes[pending[0]]
    del route["token"]
    route.update(hostId=primary["hostId"], threadId=target)
    for key in pending:
        put(db, key, route)
    return route


def _show_item(db, number):
    number = _parse_positive_number(number)
    info = summary(db, number)
    evidence = get(db, f"evidence{number}")
    member_synced_at = {}
    if isinstance(evidence, dict) and _is_valid_members_map(evidence.get("members")):
        for m in evidence["members"]:
            member_synced_at[m] = get(db, f"syncedAt{int(m)}")
    return dict(
        summary=info,
        updates=get(db, f"updates{number}", []),
        mail_failure=get(db, f"mailFailure{number}"),
        item=get(db, number),
        history=get(db, f"log{number}", []),
        actions=[get(db, token) for token in get(db, f"actions{number}", [])],
        evidence=evidence,
        member_synced_at=member_synced_at,
        inflight=get(db, f"inflight{number}"),
    )


def run(db, args):
    command = args.command
    if command == "search":
        return search(db, args.term)
    if command == "mail-window":
        return mail_window(db)
    if command == "mail-event":
        if not args.message_id.strip():
            raise ValueError("Missing Mail message ID")
        return mail_events(db, [dict(id=args.message_id, from_=args.sender, subject=args.subject)])
    if command == "mail-drain":
        return drain_mail(db)
    if command == "mail-status":
        pending = dict(get(db, "mailPending", {}).values())
        return [dict(number=n, kind=pending[n], failure=get(db, f"mailFailure{n}")) for n in sorted(pending)]
    if command == "mail-sync":
        return sync_mail(db, json.load(sys.stdin), args.through)
    if command == "sync":
        if args.numbers:
            return sync_numbers(db, args.numbers)
        return sync(db, force_full=args.full)
    if command == "list":
        return _list_rows(db, args)
    if command == "show":
        return [_show_item(db, n) for n in args.numbers]
    if command == "reconcile":
        token = args.confirmed_unsent
        outcome = get(db, token)
        if not outcome:
            raise ValueError(f"Unknown token {token}")
        number = outcome["action"]["number"]
        if get(db, f"inflight{number}") != token:
            raise ValueError("No matching uncertain action")
        cached = get(db, number)
        if not cached:
            raise ValueError(f"Unknown item {number}")
        item = next(fetch(cached["kind"], number))
        obs = observed(item, outcome["action"])
        if obs["merged"]:
            outcome["status"] = "invalidated"
            outcome["resolution"] = "already_merged"
        elif obs["matched"]:
            outcome["status"] = "done"
            outcome["resolution"] = "recovered"
            if obs["receipt"] and not outcome.get("receipt"):
                outcome["receipt"] = obs["receipt"]
        else:
            outcome["status"] = "pending"
        put(db, token, outcome)
        delete_key(db, f"inflight{number}")
        return outcome
    if command == "apply":
        if api("user")["login"] != "tisfeng":
            raise ValueError("Expected maintainer account")
        results = []
        for token in args.approved:
            try:
                results.append(apply_one(db, token))
            except (ApiError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as error:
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
    commands.add_parser("search", help="Search local snapshots").add_argument("term", nargs="?", default="")
    commands.add_parser("mail-window", help="Get the Gmail search and checkpoint")
    event = commands.add_parser("mail-event", help="Queue a single Mail notification")
    for field in ("message_id", "sender", "subject"):
        event.add_argument(field)
    commands.add_parser("mail-drain", help="Refresh queued numbers and acknowledge deliveries")
    commands.add_parser("mail-status", help="Inspect pending deliveries and last errors offline")
    commands.add_parser("mail-sync", help="Import a complete manual Gmail search").add_argument(
        "--through", type=int, required=True)
    for name in ("chat", "group", "decide", "evidence", "preview"):
        commands.add_parser(name)
    sync_parser = commands.add_parser("sync")
    sync_parser.add_argument("--numbers", type=int, nargs="+")
    sync_parser.add_argument("--full", action="store_true")
    list_parser = commands.add_parser("list")
    list_parser.add_argument("--all", action="store_true")
    list_parser.add_argument("--queue", action="store_true")
    list_parser.add_argument("--daily", action="store_true", help="Open daily candidates excluding pending releases")
    list_parser.add_argument("--states", action="append")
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
    if args.command in ("mail-drain", "mail-sync") and result["failed"]:
        sys.exit(1)
    if args.command == "apply" and any("error" in row for row in result):
        sys.exit(1)


if __name__ == "__main__":
    main()
