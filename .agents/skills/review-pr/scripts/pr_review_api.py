#!/usr/bin/env python3
"""Paginated GitHub PR review collector, refresher, and batched thread applier."""

from __future__ import annotations

import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
from pathlib import Path
import re
import runpy
import subprocess
import sys
from typing import Any
from urllib.parse import urlparse


# Also support consumers loading this script by file path outside sys.path.
scan_closures = runpy.run_path(str(Path(__file__).with_name("issue_closure.py")))["scan"]
COMMIT_FIELDS = "commit { oid messageHeadline message }"
REPO_RE = r"[A-Za-z0-9][A-Za-z0-9_.-]*/[A-Za-z0-9][A-Za-z0-9_.-]*"
ISSUE_REF_RE = re.compile(
    rf"https://github\.com/{REPO_RE}/issues/[1-9]\d*/?(?:#issuecomment-\d+)?(?![\w/])"
    rf"|(?<![a-zA-Z0-9_/.-])(?:{REPO_RE})?#[1-9]\d*(?![a-zA-Z0-9_/-])"
)
COMMENT_FIELDS = "id databaseId url body createdAt updatedAt state viewerDidAuthor author { login } commit { oid }"
THREAD_FIELDS = "id isResolved isOutdated viewerCanResolve path line originalLine"
ISSUE_FIELDS = "id number url title body state updatedAt"
ISSUE_COMMENT_FIELDS = "id url body createdAt updatedAt author { login }"
PAGE_INFO = "pageInfo { hasNextPage endCursor }"

COLLECT_QUERY = f"""query($owner:String!,$name:String!,$number:Int!){{
  repository(owner:$owner,name:$name){{
    pullRequest(number:$number){{
      id number url title body state isDraft mergeable mergeStateStatus updatedAt
      author {{ login }}
      baseRefName baseRefOid headRefName headRefOid isCrossRepository
      baseRef {{ name prefix target {{ oid }} }}
      headRepository {{ name nameWithOwner }}
      headRepositoryOwner {{ login }}
      files(first:100){{ nodes {{ path additions deletions changeType }} {PAGE_INFO} }}
      commits(first:100){{ totalCount nodes {{ {COMMIT_FIELDS} }} {PAGE_INFO} }}
      closingIssuesReferences(first:50){{ totalCount
        nodes {{ {ISSUE_FIELDS} repository {{ nameWithOwner }} comments {{ totalCount }} }}
        {PAGE_INFO}
      }}
      comments(first:100){{ nodes {{ {ISSUE_COMMENT_FIELDS} }} {PAGE_INFO} }}
      reviews(first:100){{ nodes {{ id url body state submittedAt author {{ login }} }} {PAGE_INFO} }}
      reviewThreads(first:100){{
        nodes {{ {THREAD_FIELDS} comments(first:100){{ nodes{{{COMMENT_FIELDS}}} {PAGE_INFO} }} }}
        {PAGE_INFO}
      }}
      headRollup: commits(last:1){{
        nodes {{ commit {{ oid statusCheckRollup {{ contexts(first:100){{
          nodes {{
            __typename
            ... on CheckRun {{ name status conclusion detailsUrl checkSuite {{ workflowRun {{ workflow {{ name }} }} }} }}
            ... on StatusContext {{ context state targetUrl }}
          }}
          {PAGE_INFO}
        }} }} }} }}
      }}
    }}
  }}
}}"""

CHECKS_PAGE_QUERY = f"""query($owner:String!,$name:String!,$number:Int!,$cursor:String){{
  repository(owner:$owner,name:$name){{
    pullRequest(number:$number){{
      headRefOid
      headRollup: commits(last:1){{
        nodes {{ commit {{ oid statusCheckRollup {{ contexts(first:100,after:$cursor){{
          nodes {{
            __typename
            ... on CheckRun {{ name status conclusion detailsUrl checkSuite {{ workflowRun {{ workflow {{ name }} }} }} }}
            ... on StatusContext {{ context state targetUrl }}
          }}
          {PAGE_INFO}
        }} }} }} }}
      }}
    }}
  }}
}}"""

THREAD_COMMENTS_QUERY = f"""query($id:ID!,$cursor:String){{
  node(id:$id){{ ... on PullRequestReviewThread {{ comments(first:100,after:$cursor){{ nodes{{{COMMENT_FIELDS}}} {PAGE_INFO} }} }} }}
}}"""


class ReviewAPIError(RuntimeError):
    """Raised when PR evidence cannot be collected or updated safely."""


def sha256_json(value: Any) -> str:
    raw = json.dumps(value, ensure_ascii=False, separators=(",", ":"), sort_keys=True).encode("utf-8")
    return hashlib.sha256(raw).hexdigest()


def thread_state_fingerprint(comments: list[dict[str, Any]], total_count: int | None = None) -> str:
    """Fingerprint a review thread's total comment count and last 20 comments."""
    count = len(comments) if total_count is None else total_count
    tail = [
        {
            "id": c.get("id"),
            "updatedAt": c.get("updatedAt"),
            "state": c.get("state"),
            "body": c.get("body"),
        }
        for c in comments[-20:]
    ]
    return sha256_json({"totalCount": count, "tail": tail})


def graphql(query: str, *, allow_partial: bool = False, **variables: Any) -> dict[str, Any]:
    cmd = ["gh", "api", "graphql", "-f", f"query={query}"]
    for key, value in variables.items():
        if value is not None:
            cmd.extend(["-f" if isinstance(value, str) else "-F", f"{key}={value}"])
    try:
        res = subprocess.run(cmd, check=False, capture_output=True, text=True, timeout=60)
    except (OSError, subprocess.SubprocessError) as error:
        raise ReviewAPIError(f"cannot run gh api graphql: {error}") from error
    if res.returncode != 0:
        raise ReviewAPIError(res.stderr.strip() or res.stdout.strip() or f"gh exited {res.returncode}")
    try:
        payload = json.loads(res.stdout)
    except json.JSONDecodeError as error:
        raise ReviewAPIError(f"gh api graphql returned invalid JSON: {error}") from error
    if not isinstance(payload.get("data"), dict):
        raise ReviewAPIError(f"GraphQL error: {json.dumps(payload.get('errors') or payload, ensure_ascii=False)}")
    if payload.get("errors"):
        if allow_partial:
            return {"_partial_errors": payload["errors"], **payload["data"]}
        raise ReviewAPIError(f"GraphQL error: {json.dumps(payload['errors'], ensure_ascii=False)}")
    return payload["data"]


def next_cursor(connection: dict[str, Any], seen: set[str]) -> str | None:
    info = connection.get("pageInfo") or {}
    if not info.get("hasNextPage"):
        return None
    cursor = info.get("endCursor")
    if not cursor or cursor in seen:
        raise ReviewAPIError("Incomplete or cyclic GraphQL pagination")
    seen.add(cursor)
    return cursor


def parse_issue_ref(ref: str, default_repo: str) -> tuple[str, int]:
    cleaned = ref.strip()
    if cleaned.startswith("https://"):
        parsed = urlparse(cleaned)
        match = re.fullmatch(rf"/({REPO_RE})/issues/([1-9]\d*)/?", parsed.path)
        if parsed.netloc.lower() != "github.com" or parsed.query or not match:
            raise ReviewAPIError(f"Invalid GitHub issue URL: {ref!r}")
        return match.group(1).lower(), int(match.group(2))
    match = re.fullmatch(rf"(?:(?P<repo>{REPO_RE})#|#?)(?P<num>[1-9]\d*)", cleaned)
    if not match:
        raise ReviewAPIError(f"Invalid issue reference: {ref!r}")
    return (match.group("repo") or default_repo).lower(), int(match.group("num"))


def find_mentioned_issues(text: str, default_repo: str) -> list[tuple[str, int]]:
    stripped = re.sub(r"(?ms)^\s*(`{3,}|~{3,}).*?^\s*\1\s*$", "", text or "")
    stripped = re.sub(r"`[^`\n]*`", "", stripped)
    # Filter only bare numeric colours. Qualified references like owner/color#123 are unambiguous.
    refs = set()
    for match in ISSUE_REF_RE.finditer(stripped):
        ref = match.group()
        if ref.startswith("#") and len(ref) - 1 in (3, 4, 6, 8):
            prefix = stripped[max(0, match.start() - 32):match.start()]
            if re.search(r"(?:颜色|色值|色号|\b(?:color|background|hex))[ \t]*[:：=]?[ \t]*$", prefix, re.I):
                continue
        refs.add(parse_issue_ref(ref, default_repo))
    return sorted(refs)


def fetch_issue(repo: str, number: int, include_comments: bool) -> dict[str, Any]:
    owner, name = repo.split("/", 1)
    comments_sel = f"nodes {{ {ISSUE_COMMENT_FIELDS} }} {PAGE_INFO}" if include_comments else ""
    cursor_decl = ",$cursor:String" if include_comments else ""
    comment_args = "(first:100,after:$cursor)" if include_comments else ""
    query = f"""query($owner:String!,$name:String!,$number:Int!{cursor_decl}){{
      repository(owner:$owner,name:$name){{
        issueOrPullRequest(number:$number){{
          __typename ... on Issue {{ {ISSUE_FIELDS} comments{comment_args} {{ totalCount {comments_sel} }} }}
        }}
      }}
    }}"""
    cursor, seen, items, header, count = None, set(), [], None, 0
    while True:
        data = graphql(query, owner=owner, name=name, number=number, **({"cursor": cursor} if cursor else {}))
        node = (data.get("repository") or {}).get("issueOrPullRequest")
        if node is None:
            return {"read_status": "unavailable", "diagnostic": "Issue not found or not visible"}
        if node.get("__typename") != "Issue":
            return {"read_status": "not_issue", "diagnostic": "Reference points to a pull request, not an issue"}
        header = {k: node[k] for k in ISSUE_FIELDS.split()}
        conn = node["comments"]
        count = int(conn.get("totalCount") or 0)
        if not include_comments:
            break
        items.extend(conn.get("nodes") or [])
        cursor = next_cursor(conn, seen)
        if cursor is None:
            break
    return {
        "read_status": "read",
        "issue": header,
        "comments": {
            "status": "complete" if include_comments or count == 0 else "not_requested",
            "totalCount": count,
            "items": items,
        },
    }


def normalize_check_nodes(contexts: list[dict[str, Any]]) -> list[dict[str, Any]]:
    items: list[dict[str, Any]] = []
    for node in contexts:
        kind = node.get("__typename")
        if kind == "CheckRun":
            conclusion = (node.get("conclusion") or "").upper()
            status = (node.get("status") or "").upper()
            if conclusion in {"SUCCESS", "NEUTRAL", "SKIPPED"}:
                bucket = "pass"
            elif conclusion in {"FAILURE", "TIMED_OUT", "ACTION_REQUIRED", "STARTUP_FAILURE"}:
                bucket = "fail"
            elif conclusion == "CANCELLED":
                bucket = "cancel"
            else:
                bucket = "pending"
            wf = (((node.get("checkSuite") or {}).get("workflowRun") or {}).get("workflow") or {}).get("name")
            items.append({
                "name": node.get("name"), "state": conclusion or status,
                "bucket": bucket, "link": node.get("detailsUrl"), "workflow": wf,
            })
        elif kind == "StatusContext":
            state = (node.get("state") or "").upper()
            bucket = "pass" if state == "SUCCESS" else "fail" if state in {"FAILURE", "ERROR"} else "pending"
            items.append({
                "name": node.get("context"), "state": state,
                "bucket": bucket, "link": node.get("targetUrl"), "workflow": None,
            })
    return items


def normalize_checks(pr: dict[str, Any], owner: str, name: str, number: int) -> dict[str, Any]:
    head_oid = pr["headRefOid"]
    rollup_nodes = (pr.get("headRollup") or {}).get("nodes") or []
    contexts: list[dict[str, Any]] = []
    if rollup_nodes:
        commit_node = (rollup_nodes[0] or {}).get("commit") or {}
        if commit_node.get("oid") and commit_node["oid"] != head_oid:
            raise ReviewAPIError("statusCheckRollup head OID mismatch; recollect")
        conn = (commit_node.get("statusCheckRollup") or {}).get("contexts") or {}
        contexts.extend(conn.get("nodes") or [])
        seen: set[str] = set()
        while (cursor := next_cursor(conn, seen)) is not None:
            page_pr = graphql(CHECKS_PAGE_QUERY, owner=owner, name=name, number=number, cursor=cursor)["repository"]["pullRequest"]
            if page_pr["headRefOid"] != head_oid:
                raise ReviewAPIError("PR head changed during checks pagination; collect again")
            page_rollup = (page_pr.get("headRollup") or {}).get("nodes") or []
            page_commit = (page_rollup[0] or {}).get("commit") or {} if page_rollup else {}
            if page_commit.get("oid") and page_commit["oid"] != head_oid:
                raise ReviewAPIError("statusCheckRollup head OID mismatch; recollect")
            next_conn = (page_commit.get("statusCheckRollup") or {}).get("contexts")
            if not isinstance(next_conn, dict) or not isinstance(next_conn.get("pageInfo"), dict):
                raise ReviewAPIError("Incomplete statusCheckRollup pagination response; collect again")
            conn = next_conn
            contexts.extend(conn.get("nodes") or [])
    items = normalize_check_nodes(contexts)
    buckets = Counter(item["bucket"] for item in items)
    return {"headRefOid": head_oid, "items": items, "summary": {"total": len(items), "buckets": dict(sorted(buckets.items()))}}


def paginate_pr_connection(
    owner: str, name: str, number: int, head_oid: str,
    field: str, selection: str, conn: dict[str, Any] | None, page_size: int = 100,
) -> list[dict[str, Any]]:
    current = conn
    nodes = []
    seen: set[str] = set()
    while True:
        if (not isinstance(current, dict) or not isinstance(current.get("nodes"), list)
                or not isinstance(current.get("pageInfo"), dict)
                or not isinstance(current["pageInfo"].get("hasNextPage"), bool)
                or not all(isinstance(node, dict) for node in current["nodes"])):
            raise ReviewAPIError(f"Incomplete {field} pagination response; collect again")
        nodes.extend(current["nodes"])
        cursor = next_cursor(current, seen)
        if cursor is None:
            return nodes
        query = (
            f"query($owner:String!,$name:String!,$number:Int!,$cursor:String){{"
            f"repository(owner:$owner,name:$name){{pullRequest(number:$number){{"
            f"headRefOid {field}(first:{page_size},after:$cursor){{nodes{{{selection}}} {PAGE_INFO}}}"
            f"}}}}}}"
        )
        page_pr = graphql(query, owner=owner, name=name, number=number, cursor=cursor)["repository"]["pullRequest"]
        if page_pr["headRefOid"] != head_oid:
            raise ReviewAPIError(f"PR head changed during {field} pagination; collect again")
        current = page_pr.get(field)


def closure_evidence(repo: str, pr: dict, commits: list[dict], closing: list[dict]) -> dict:
    """Keep matches and coverage, never the full commit messages."""
    gaps = []
    matches = []
    for field, ids in (("commits", [c["oid"] for c in commits]),
                       ("closingIssuesReferences", [i["id"] for i in closing])):
        if len(ids) != pr[field].get("totalCount") or len(set(ids)) != len(ids) or not all(ids):
            gaps.append({"source": field, "reason": "count_or_identity_mismatch"})

    def inspect(source: str, text: str | None, **location: str) -> None:
        if not isinstance(text, str):
            gaps.append({"source": source, "reason": "missing_text", **location})
            return
        for hit in scan_closures(text, repo):
            matches.append({"source": source, **location, **hit})

    inspect("title", pr.get("title"))
    inspect("body", pr.get("body"))
    for commit in commits:
        inspect("commit", commit.get("message"), sha=commit["oid"])
    return {
        "coverage": "partial" if gaps else "complete", "gaps": gaps,
        "commit_count": len(commits), "matches": matches,
        "closingIssuesReferences": [
            {"repo": node["repository"]["nameWithOwner"], "number": node["number"], "url": node["url"]}
            for node in closing
        ],
    }


def paginate_thread_comments(thread: dict[str, Any]) -> dict[str, Any]:
    conn = thread["comments"]
    nodes = list(conn.get("nodes") or [])
    seen: set[str] = set()
    while (cursor := next_cursor(conn, seen)) is not None:
        conn = graphql(THREAD_COMMENTS_QUERY, id=thread["id"], cursor=cursor)["node"]["comments"]
        nodes.extend(conn.get("nodes") or [])
    return {**thread, "comments": nodes}


def collect_snapshot(repo: str, number: int, issue_refs: list[str], discussion_refs: list[str]) -> dict[str, Any]:
    owner, name = repo.split("/", 1)
    pr = (graphql(COLLECT_QUERY, owner=owner, name=name, number=number).get("repository") or {}).get("pullRequest")
    if not isinstance(pr, dict):
        raise ReviewAPIError(f"Pull request {repo}#{number} not found")
    head_oid = pr["headRefOid"]
    ref = pr.pop("baseRef", None) or {}
    base_tip = (ref.get("target") or {}).get("oid")
    if ref.get("prefix") != "refs/heads/" or ref.get("name") != pr["baseRefName"] or not base_tip:
        raise ReviewAPIError(f"Cannot verify live base branch {repo}:{pr['baseRefName']}")

    # Paginate reviewThreads and other review-critical connections only when >1 page.
    raw_threads = paginate_pr_connection(
        owner, name, number, head_oid, "reviewThreads",
        f"{THREAD_FIELDS} comments(first:100){{ nodes{{{COMMENT_FIELDS}}} {PAGE_INFO} }}",
        pr.pop("reviewThreads"),
    )
    commits = [node["commit"] for node in paginate_pr_connection(
        owner, name, number, head_oid, "commits", COMMIT_FIELDS, pr.get("commits"),
    )]
    closing_nodes = paginate_pr_connection(
        owner, name, number, head_oid, "closingIssuesReferences",
        f"{ISSUE_FIELDS} repository {{ nameWithOwner }} comments {{ totalCount }}",
        pr.get("closingIssuesReferences"),
        page_size=50,
    )
    pr_comments = paginate_pr_connection(
        owner, name, number, head_oid, "comments", ISSUE_COMMENT_FIELDS, pr.get("comments"),
    )
    pr_reviews = paginate_pr_connection(
        owner, name, number, head_oid, "reviews",
        "id url body state submittedAt author { login }", pr.get("reviews"),
    )

    # Paginate comments only for threads with >100 replies, and attach per-thread fingerprints.
    threads = []
    for t in raw_threads:
        if ((t.get("comments") or {}).get("pageInfo") or {}).get("hasNextPage"):
            item = paginate_thread_comments(t)
        else:
            item = {**t, "comments": list((t.get("comments") or {}).get("nodes") or [])}
        item["fingerprint"] = thread_state_fingerprint(item["comments"])
        threads.append(item)

    checks = normalize_checks(pr, owner, name, number)
    pr.pop("headRollup", None)

    files_truncated = bool(((pr.get("files") or {}).get("pageInfo") or {}).get("hasNextPage"))
    closure = closure_evidence(repo, pr, commits, closing_nodes)

    # Flatten PR connections for clean JSON output.
    pr_clean = {
        **pr,
        "files": (pr.get("files") or {}).get("nodes") or [],
        "commits": [{"oid": c["oid"], "messageHeadline": c["messageHeadline"]} for c in commits],
        "comments": pr_comments,
        "reviews": pr_reviews,
        "closingIssuesReferences": [{"id": n["id"], "number": n["number"], "url": n["url"]} for n in closing_nodes],
    }

    # Build issue context, reusing closingIssuesReferences bodies already fetched in the main query.
    sources: dict[tuple[str, int], set[str]] = {}
    prefetched: dict[tuple[str, int], dict[str, Any]] = {}
    for node in closing_nodes:
        key = ((node.get("repository") or {}).get("nameWithOwner", repo).lower(), int(node["number"]))
        sources.setdefault(key, set()).add("closing")
        prefetched[key] = node
    for key in find_mentioned_issues(f"{pr.get('title') or ''}\n{pr.get('body') or ''}", repo):
        sources.setdefault(key, set()).add("mentioned")
    requested = {parse_issue_ref(r, repo) for r in issue_refs}
    discussions = {parse_issue_ref(r, repo) for r in discussion_refs}
    for key in requested:
        sources.setdefault(key, set()).add("requested")
    for key in discussions:
        sources.setdefault(key, set()).add("discussion")

    def resolve_issue(entry: tuple[tuple[str, int], set[str]]) -> dict[str, Any]:
        (irepo, inum), relations = entry
        need_comments = (irepo, inum) in discussions
        rec: dict[str, Any] = {
            "repo": irepo, "number": inum,
            "url": f"https://github.com/{irepo}/issues/{inum}",
            "relations": sorted(relations),
        }
        cached = prefetched.get((irepo, inum))
        if cached is not None and (not need_comments or (cached.get("comments") or {}).get("totalCount", 0) == 0):
            count = int((cached.get("comments") or {}).get("totalCount") or 0)
            rec.update({
                "read_status": "read",
                "issue": {k: cached[k] for k in ISSUE_FIELDS.split()},
                "comments": {"status": "complete" if need_comments or count == 0 else "not_requested", "totalCount": count, "items": []},
            })
            return rec
        try:
            rec.update(fetch_issue(irepo, inum, need_comments))
        except ReviewAPIError as error:
            msg = str(error)
            status = "permission_denied" if re.search(r"FORBIDDEN|UNAUTHORIZED|401|403", msg, re.I) else "unavailable" if re.search(r"NOT_FOUND|404", msg, re.I) else "read_failed"
            rec.update(read_status=status, diagnostic=msg)
        return rec

    issues: list[dict[str, Any]] = []
    if sources:
        with ThreadPoolExecutor(max_workers=4) as pool:
            issues = list(pool.map(resolve_issue, sorted(sources.items())))

    context = {"issues": issues}
    threads_payload = {"headRefOid": head_oid, "state": pr["state"], "threads": threads}
    fingerprints = {
        "pr": sha256_json({"pr": pr_clean, "issue_closure": closure}),
        "context": sha256_json([{k: v for k, v in i.items() if k != "diagnostic"} for i in issues]),
        "threads": sha256_json(sorted(threads, key=lambda x: x["id"])),
        "checks": sha256_json(sorted(checks["items"], key=sha256_json)),
    }
    coverage = "partial" if any(i.get("read_status") != "read" for i in issues) else "bodies_collected"
    summary = {
        "context": {"coverage": coverage, "issues": len(issues)},
        "threads": {
            "total": len(threads),
            "open": sum(not t["isResolved"] for t in threads),
            "resolved": sum(t["isResolved"] for t in threads),
            "outdated": sum(t["isOutdated"] for t in threads),
        },
        "checks": checks["summary"],
        "issue_closure": closure,
        "truncated": {"files": files_truncated, "commits": any(g["source"] == "commits" for g in closure["gaps"])},
    }
    return {
        "schema_version": 2,
        "mode": "collect",
        "repo": repo,
        "number": number,
        "headRefOid": head_oid,
        "baseRefName": pr["baseRefName"],
        # Existing callers pass the top-level value to --expected-base-sha.
        "baseRefOid": base_tip,
        "prBaseRefOid": pr["baseRefOid"],
        "updatedAt": pr["updatedAt"],
        "state": pr["state"],
        "mergeStateStatus": pr["mergeStateStatus"],
        "inputs": {"issue": list(issue_refs), "issue_comments": list(discussion_refs)},
        "fingerprints": fingerprints,
        "summary": summary,
        "pr": pr_clean,
        "context": context,
        "threads": threads_payload,
        "checks": checks,
    }


def refresh_snapshot(args: argparse.Namespace) -> dict[str, Any]:
    repo = getattr(args, "repo", None)
    pr_num = getattr(args, "pr", None)
    expected_head = getattr(args, "expected_head", None)
    expected_base_sha = getattr(args, "expected_base_sha", None)
    expected = {
        "pr": getattr(args, "expected_pr_fp", None),
        "context": getattr(args, "expected_context_fp", None),
        "threads": getattr(args, "expected_threads_fp", None),
        "checks": getattr(args, "expected_checks_fp", None),
    }
    issues = list(getattr(args, "issue", None) or [])
    issue_comments = list(getattr(args, "issue_comments", None) or [])

    snapshot_path = getattr(args, "snapshot", None)
    expected_branch = None
    if snapshot_path:
        base_snap = json.loads(Path(snapshot_path).read_text(encoding="utf-8"))
        if not isinstance(base_snap, dict) or not isinstance(base_snap.get("fingerprints"), dict):
            raise ReviewAPIError(f"Invalid snapshot file: {snapshot_path}")
        repo = repo or base_snap.get("repo")
        pr_num = pr_num if pr_num is not None else base_snap.get("number")
        expected_head = expected_head or base_snap.get("headRefOid")
        expected_base_sha = expected_base_sha or base_snap.get("baseRefOid")
        expected_branch = base_snap.get("baseRefName")
        snap_fps = base_snap["fingerprints"]
        for sec in expected:
            expected[sec] = expected[sec] or snap_fps.get(sec)
        snap_inputs = base_snap.get("inputs") or {}
        issues = list(dict.fromkeys([*(snap_inputs.get("issue") or []), *issues]))
        issue_comments = list(dict.fromkeys([*(snap_inputs.get("issue_comments") or []), *issue_comments]))

    if not repo or pr_num is None or not expected_head:
        raise ReviewAPIError("refresh requires --snapshot or --repo, --pr, and --expected-head")

    snap = collect_snapshot(repo, int(pr_num), issues, issue_comments)
    changed: list[str] = []
    unchecked: list[str] = []
    if snap["headRefOid"] != expected_head:
        changed.append("head")
    if expected_base_sha:
        if snap["baseRefOid"] != expected_base_sha or (expected_branch and snap["baseRefName"] != expected_branch):
            changed.append("base")
    else:
        unchecked.append("base")
    for sec, fp in expected.items():
        if fp:
            if snap["fingerprints"][sec] != fp:
                changed.append(sec)
        else:
            unchecked.append(sec)

    if snap["summary"]["issue_closure"]["gaps"]:
        unchecked.append("issue_closure")

    out: dict[str, Any] = {
        key: snap[key]
        for key in ("schema_version", "repo", "number", "headRefOid", "baseRefName", "baseRefOid", "prBaseRefOid", "updatedAt", "state", "mergeStateStatus", "inputs", "fingerprints", "summary")
    }
    out.update(
        mode="refresh",
        unchanged=(not changed and not unchecked),
        full_check=not unchecked,
        changed_fields=changed,
        unchecked_fields=unchecked,
    )
    if "head" in changed:
        for sec in ("pr", "context", "threads", "checks"):
            out[sec] = snap[sec]
    else:
        for sec in ("pr", "context", "threads", "checks"):
            if sec in changed:
                out[sec] = snap[sec]
    return out


def validate_plan(plan: dict[str, Any]) -> None:
    for key in ("repo", "number", "headRefOid", "decisions"):
        if key not in plan:
            raise ReviewAPIError(f"Missing plan field: {key}")
    seen: set[str] = set()
    for d in plan["decisions"]:
        tid = d.get("thread_id")
        if not tid or tid in seen:
            raise ReviewAPIError(f"Invalid or duplicate thread_id: {tid!r}")
        seen.add(tid)
        if d.get("assessment") not in ("fixed", "not_applicable"):
            raise ReviewAPIError("Only fixed/not_applicable can be resolved")
        for req in ("evidence", "permalink", "reply_body", "expected_thread_fp"):
            if not isinstance(d.get(req), str) or not d[req].strip():
                raise ReviewAPIError(f"Missing decision field: {req}")
        if d.get("evidence_head") != plan["headRefOid"]:
            raise ReviewAPIError("evidence_head must equal remote headRefOid")


def apply_threads(plan: dict[str, Any]) -> list[dict[str, Any]]:
    validate_plan(plan)
    decisions = plan["decisions"]
    if not decisions:
        return []
    owner, name = plan["repo"].split("/", 1)
    id_vars = {f"i{pos}": d["thread_id"] for pos, d in enumerate(decisions)}
    id_decls = ",".join(f"${k}:ID!" for k in id_vars)
    id_refs = ",".join(f"${k}" for k in id_vars)
    pre_query = f"""query($owner:String!,$name:String!,$number:Int!,{id_decls}){{
      repository(owner:$owner,name:$name){{ pullRequest(number:$number){{ id state headRefOid }} }}
      nodes(ids:[{id_refs}]){{
        ... on PullRequestReviewThread {{
          id isResolved viewerCanResolve pullRequest {{ id }}
          comments(last:21){{ totalCount nodes {{ id url body state updatedAt viewerDidAuthor }} }}
        }}
      }}
    }}"""
    data = graphql(pre_query, owner=owner, name=name, number=plan["number"], **id_vars)
    pr = (data.get("repository") or {}).get("pullRequest")
    if not pr or pr["state"] != "OPEN" or pr["headRefOid"] != plan["headRefOid"]:
        return [dict(d, status="stale_pr", reply_status="not_attempted") for d in decisions]

    by_id = {n["id"]: n for n in (data.get("nodes") or []) if isinstance(n, dict) and n.get("id")}
    results: list[dict[str, Any]] = []
    to_reply: list[tuple[int, dict[str, Any]]] = []

    for idx, d in enumerate(decisions):
        rec = dict(d, reply_status="not_attempted")
        results.append(rec)
        thread = by_id.get(d["thread_id"])
        if thread is None:
            rec["status"] = "missing_thread"
            continue
        if (thread.get("pullRequest") or {}).get("id") != pr["id"]:
            rec["status"] = "wrong_pr"
            continue
        if thread.get("isResolved"):
            rec["status"] = "already_resolved"
            continue
        if not thread.get("viewerCanResolve"):
            rec["status"] = "cannot_resolve"
            continue
        comments_conn = thread.get("comments") or {}
        live_comments = list(comments_conn.get("nodes") or [])
        live_total = comments_conn.get("totalCount")
        if live_total is None:
            live_total = len(live_comments)
        last_comment = live_comments[-1] if live_comments else None
        is_latest_same_reply = (
            last_comment is not None
            and last_comment.get("viewerDidAuthor")
            and last_comment.get("state") == "SUBMITTED"
            and last_comment.get("body") == d["reply_body"]
        )
        expected_fp = d["expected_thread_fp"]
        live_fp = thread_state_fingerprint(live_comments, live_total)
        if live_fp == expected_fp:
            if is_latest_same_reply:
                rec.update(reply_status="reused", reply_id=last_comment["id"], reply_url=last_comment["url"])
            else:
                to_reply.append((idx, d))
        elif is_latest_same_reply and live_total > 0 and thread_state_fingerprint(live_comments[:-1], live_total - 1) == expected_fp:
            # Safe retry when our reply was already posted and no follow-up arrived after it.
            rec.update(reply_status="reused", reply_id=last_comment["id"], reply_url=last_comment["url"])
        else:
            rec["status"] = "stale_thread"

    # Batch all required replies in one aliased GraphQL mutation.
    if to_reply:
        var_decls, fields, vars_dict = [], [], {}
        for pos, (_, d) in enumerate(to_reply):
            var_decls.extend([f"$t{pos}:ID!", f"$b{pos}:String!"])
            fields.append(
                f"r{pos}:addPullRequestReviewThreadReply(input:{{pullRequestReviewThreadId:$t{pos},body:$b{pos}}})"
                "{comment{id url body state viewerDidAuthor}}"
            )
            vars_dict[f"t{pos}"] = d["thread_id"]
            vars_dict[f"b{pos}"] = d["reply_body"]
        try:
            reply_data = graphql(f"mutation({','.join(var_decls)}){{{' '.join(fields)}}}", allow_partial=True, **vars_dict)
        except ReviewAPIError as err:
            for _, (idx, _) in enumerate(to_reply):
                results[idx].update(status="reply_failed", reply_status="unknown", error=str(err))
        else:
            partial_err = json.dumps(reply_data["_partial_errors"], ensure_ascii=False) if "_partial_errors" in reply_data else None
            for pos, (idx, d) in enumerate(to_reply):
                comment = (reply_data.get(f"r{pos}") or {}).get("comment")
                if comment and comment.get("viewerDidAuthor") and comment.get("state") == "SUBMITTED" and comment.get("body") == d["reply_body"]:
                    results[idx].update(reply_status="posted", reply_id=comment["id"], reply_url=comment["url"])
                else:
                    results[idx].update(status="reply_failed", reply_status="unknown")
                    if partial_err:
                        results[idx]["error"] = partial_err

    # Batch all eligible resolves in one aliased GraphQL mutation, preserving reply receipts on error.
    to_resolve = [(idx, d) for idx, d in enumerate(decisions) if results[idx]["reply_status"] in ("posted", "reused")]
    if to_resolve:
        var_decls = [f"$s{pos}:ID!" for pos in range(len(to_resolve))]
        fields = [f"s{pos}:resolveReviewThread(input:{{threadId:$s{pos}}}){{thread{{id isResolved}}}}" for pos in range(len(to_resolve))]
        vars_dict = {f"s{pos}": d["thread_id"] for pos, (_, d) in enumerate(to_resolve)}
        try:
            resolve_data = graphql(f"mutation({','.join(var_decls)}){{{' '.join(fields)}}}", allow_partial=True, **vars_dict)
        except ReviewAPIError as err:
            for _, (idx, _) in enumerate(to_resolve):
                results[idx].update(status="resolve_failed", isResolved=None, error=str(err))
        else:
            partial_err = json.dumps(resolve_data["_partial_errors"], ensure_ascii=False) if "_partial_errors" in resolve_data else None
            for pos, (idx, _) in enumerate(to_resolve):
                thread_res = (resolve_data.get(f"s{pos}") or {}).get("thread")
                if isinstance(thread_res, dict) and thread_res.get("isResolved") is True:
                    results[idx]["status"] = "resolved"
                    results[idx]["isResolved"] = True
                else:
                    results[idx]["status"] = "resolve_failed"
                    results[idx]["isResolved"] = False if isinstance(thread_res, dict) and thread_res.get("isResolved") is False else None
                    if partial_err:
                        results[idx]["error"] = partial_err
    return results


def emit_output(payload: Any, out_file: str | None) -> None:
    if out_file:
        path = Path(out_file)
        path.write_text(json.dumps(payload, ensure_ascii=False, indent=2), encoding="utf-8")
        compact = {
            k: payload[k]
            for k in ("schema_version", "mode", "repo", "number", "headRefOid", "baseRefName", "baseRefOid", "prBaseRefOid", "updatedAt", "state", "fingerprints", "summary", "unchanged", "full_check", "changed_fields", "unchecked_fields")
            if k in payload
        }
        compact["out_file"] = str(path.resolve())
        print(json.dumps(compact, ensure_ascii=False, separators=(",", ":")))
    else:
        print(json.dumps(payload, ensure_ascii=False, separators=(",", ":")))


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    for name in ("collect", "refresh"):
        p = sub.add_parser(name)
        p.add_argument("--repo", required=(name == "collect"))
        p.add_argument("--pr", type=int, required=(name == "collect"))
        p.add_argument("--issue", action="append", default=[])
        p.add_argument("--issue-comments", action="append", default=[])
        p.add_argument("--out")
        if name == "refresh":
            p.add_argument("--snapshot", help="Path to saved collect JSON snapshot")
            p.add_argument("--expected-head")
            p.add_argument("--expected-base-sha")
            p.add_argument("--expected-pr-fp")
            p.add_argument("--expected-context-fp")
            p.add_argument("--expected-threads-fp")
            p.add_argument("--expected-checks-fp")
    apply_p = sub.add_parser("apply-threads")
    apply_p.add_argument("--plan", required=True)
    apply_p.add_argument("--allow-reply", action="store_true")
    apply_p.add_argument("--allow-resolve", action="store_true")
    args = parser.parse_args()

    try:
        if args.command == "collect":
            emit_output(collect_snapshot(args.repo, args.pr, args.issue, args.issue_comments), args.out)
            return 0
        if args.command == "refresh":
            emit_output(refresh_snapshot(args), args.out)
            return 0
        if not args.allow_reply or not args.allow_resolve:
            parser.error("apply-threads requires --allow-reply and --allow-resolve")
        plan = json.loads(Path(args.plan).read_text(encoding="utf-8"))
        results = apply_threads(plan)
        print(json.dumps(results, ensure_ascii=False, indent=2))
        return 0 if all(r["status"] in ("resolved", "already_resolved") for r in results) else 1
    except (ReviewAPIError, ValueError, KeyError, TypeError, OSError) as error:
        print(json.dumps({"error": str(error)}, ensure_ascii=False), file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
