#!/usr/bin/env python3
"""Fast, single-query GitHub PR review collector, refresher, and batched thread applier."""

from __future__ import annotations

import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys
from typing import Any
from urllib.parse import urlparse


REPO_RE = r"[A-Za-z0-9][A-Za-z0-9_.-]*/[A-Za-z0-9][A-Za-z0-9_.-]*"
ISSUE_REF_RE = re.compile(
    rf"https://github\.com/{REPO_RE}/issues/[1-9]\d*(?:#issuecomment-\d+)?(?![\w/])"
    rf"|(?<![\w/.-])(?:{REPO_RE})?#[1-9]\d*(?![\w/-])"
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
      headRepository {{ name nameWithOwner }}
      headRepositoryOwner {{ login }}
      files(first:100){{ nodes {{ path additions deletions changeType }} {PAGE_INFO} }}
      commits(first:100){{ nodes {{ commit {{ oid messageHeadline }} }} }}
      closingIssuesReferences(first:50){{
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
        }} }} }} }}
      }}
    }}
  }}
}}"""

THREADS_PAGE_QUERY = f"""query($owner:String!,$name:String!,$number:Int!,$cursor:String){{
  repository(owner:$owner,name:$name){{
    pullRequest(number:$number){{
      headRefOid
      reviewThreads(first:100,after:$cursor){{
        nodes {{ {THREAD_FIELDS} comments(first:100){{ nodes{{{COMMENT_FIELDS}}} {PAGE_INFO} }} }}
        {PAGE_INFO}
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


def graphql(query: str, **variables: Any) -> dict[str, Any]:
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
    if payload.get("errors") or not isinstance(payload.get("data"), dict):
        raise ReviewAPIError(f"GraphQL error: {json.dumps(payload.get('errors') or payload, ensure_ascii=False)}")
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
    return sorted({parse_issue_ref(m.group(0), default_repo) for m in ISSUE_REF_RE.finditer(stripped)})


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


def normalize_checks(pr: dict[str, Any]) -> dict[str, Any]:
    rollup_nodes = (pr.get("headRollup") or {}).get("nodes") or []
    items: list[dict[str, Any]] = []
    if rollup_nodes:
        commit_node = (rollup_nodes[0] or {}).get("commit") or {}
        if commit_node.get("oid") and commit_node["oid"] != pr["headRefOid"]:
            raise ReviewAPIError("statusCheckRollup head OID mismatch; recollect")
        contexts = ((commit_node.get("statusCheckRollup") or {}).get("contexts") or {}).get("nodes") or []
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
    buckets = Counter(item["bucket"] for item in items)
    return {"headRefOid": pr["headRefOid"], "items": items, "summary": {"total": len(items), "buckets": dict(sorted(buckets.items()))}}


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

    # Paginate reviewThreads only if the PR exceeds 100 threads.
    threads_conn = pr.pop("reviewThreads")
    raw_threads = list(threads_conn.get("nodes") or [])
    seen_pages: set[str] = set()
    while (cursor := next_cursor(threads_conn, seen_pages)) is not None:
        page_pr = graphql(THREADS_PAGE_QUERY, owner=owner, name=name, number=number, cursor=cursor)["repository"]["pullRequest"]
        if page_pr["headRefOid"] != head_oid:
            raise ReviewAPIError("PR head changed during thread pagination; collect again")
        threads_conn = page_pr["reviewThreads"]
        raw_threads.extend(threads_conn.get("nodes") or [])

    # Paginate comments only for threads with >100 replies.
    threads = []
    for t in raw_threads:
        if ((t.get("comments") or {}).get("pageInfo") or {}).get("hasNextPage"):
            threads.append(paginate_thread_comments(t))
        else:
            threads.append({**t, "comments": list((t.get("comments") or {}).get("nodes") or [])})

    checks = normalize_checks(pr)
    pr.pop("headRollup", None)

    # Flatten PR connections for clean JSON output.
    closing_nodes = (pr.get("closingIssuesReferences") or {}).get("nodes") or []
    pr_clean = {
        **pr,
        "files": (pr.get("files") or {}).get("nodes") or [],
        "commits": [c["commit"] for c in ((pr.get("commits") or {}).get("nodes") or [])],
        "comments": (pr.get("comments") or {}).get("nodes") or [],
        "reviews": (pr.get("reviews") or {}).get("nodes") or [],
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
        "pr": sha256_json(pr_clean),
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
    }
    return {
        "schema_version": 2,
        "mode": "collect",
        "repo": repo,
        "number": number,
        "headRefOid": head_oid,
        "baseRefName": pr["baseRefName"],
        "baseRefOid": pr["baseRefOid"],
        "updatedAt": pr["updatedAt"],
        "state": pr["state"],
        "mergeStateStatus": pr["mergeStateStatus"],
        "fingerprints": fingerprints,
        "summary": summary,
        "pr": pr_clean,
        "context": context,
        "threads": threads_payload,
        "checks": checks,
    }


def refresh_snapshot(args: argparse.Namespace) -> dict[str, Any]:
    snap = collect_snapshot(args.repo, args.pr, args.issue, args.issue_comments)
    expected = {
        "pr": args.expected_pr_fp,
        "context": args.expected_context_fp,
        "threads": args.expected_threads_fp,
        "checks": args.expected_checks_fp,
    }
    changed: list[str] = []
    if snap["headRefOid"] != args.expected_head:
        changed.append("head")
    if args.expected_base_sha and snap["baseRefOid"] != args.expected_base_sha:
        changed.append("base")
    for sec, fp in expected.items():
        if fp and snap["fingerprints"][sec] != fp:
            changed.append(sec)

    out: dict[str, Any] = {
        key: snap[key]
        for key in ("schema_version", "repo", "number", "headRefOid", "baseRefName", "baseRefOid", "updatedAt", "state", "mergeStateStatus", "fingerprints", "summary")
    }
    out.update(mode="refresh", unchanged=not changed, changed_fields=changed)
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
        for req in ("evidence", "permalink", "reply_body"):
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
          comments(last:20){{ nodes {{ id url body state viewerDidAuthor }} }}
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
        existing = next(
            (c for c in reversed((thread.get("comments") or {}).get("nodes") or [])
             if c.get("viewerDidAuthor") and c.get("state") == "SUBMITTED" and c.get("body") == d["reply_body"]),
            None,
        )
        if existing is not None:
            rec.update(reply_status="reused", reply_id=existing["id"], reply_url=existing["url"])
        else:
            to_reply.append((idx, d))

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
        reply_data = graphql(f"mutation({','.join(var_decls)}){{{' '.join(fields)}}}", **vars_dict)
        for pos, (idx, d) in enumerate(to_reply):
            comment = (reply_data.get(f"r{pos}") or {}).get("comment")
            if comment and comment.get("viewerDidAuthor") and comment.get("state") == "SUBMITTED" and comment.get("body") == d["reply_body"]:
                results[idx].update(reply_status="posted", reply_id=comment["id"], reply_url=comment["url"])
            else:
                results[idx].update(status="reply_failed", reply_status="unknown")

    # Batch all eligible resolves in one aliased GraphQL mutation.
    to_resolve = [(idx, d) for idx, d in enumerate(decisions) if results[idx]["reply_status"] in ("posted", "reused")]
    if to_resolve:
        var_decls = [f"$s{pos}:ID!" for pos in range(len(to_resolve))]
        fields = [f"s{pos}:resolveReviewThread(input:{{threadId:$s{pos}}}){{thread{{id isResolved}}}}" for pos in range(len(to_resolve))]
        vars_dict = {f"s{pos}": d["thread_id"] for pos, (_, d) in enumerate(to_resolve)}
        resolve_data = graphql(f"mutation({','.join(var_decls)}){{{' '.join(fields)}}}", **vars_dict)
        for pos, (idx, _) in enumerate(to_resolve):
            thread_res = (resolve_data.get(f"s{pos}") or {}).get("thread") or {}
            results[idx]["status"] = "resolved" if thread_res.get("isResolved") else "resolve_failed"
            results[idx]["isResolved"] = bool(thread_res.get("isResolved"))
    return results


def emit_output(payload: Any, out_file: str | None) -> None:
    if out_file:
        path = Path(out_file)
        path.write_text(json.dumps(payload, ensure_ascii=False, indent=2), encoding="utf-8")
        compact = {
            k: payload[k]
            for k in ("schema_version", "mode", "repo", "number", "headRefOid", "baseRefName", "baseRefOid", "updatedAt", "state", "fingerprints", "summary", "unchanged", "changed_fields")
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
        p.add_argument("--repo", required=True)
        p.add_argument("--pr", type=int, required=True)
        p.add_argument("--issue", action="append", default=[])
        p.add_argument("--issue-comments", action="append", default=[])
        p.add_argument("--out")
        if name == "refresh":
            p.add_argument("--expected-head", required=True)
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
