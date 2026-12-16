"""Release Issue/PR follow-up: batched collection, schema-v3 validation, planning, and concurrent idempotent execution."""
from __future__ import annotations
import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys
from typing import Any, Callable, Iterable
from .core import ReleaseError, atomic_write_json, atomic_write_text, file_lock, now_iso8601, read_json_object, resolve_lock_root, sha256_text
from .notes import classify_release_pr, normalize_body, verify_git_ancestry
SCHEMA_VERSION = 3
ASSOCIATIONS = {"fixes", "related", "rejected"}
RESOLUTIONS = {"resolved", "not_resolved", "not_applicable"}
OUTCOMES = {"fixed", "implemented", "not_applicable"}
LANGUAGES = {"en", "zh-Hans"}
FIXED_IN_NEXT_RELEASE = "fixed in next release"
RELEASE_CLOSE_REASON = "completed"
CLOSE_AND_NOTIFY, NOTIFY_ONLY, UNRESOLVED_RELATED = "close_and_notify", "notify_only", "unresolved_related"
VISIBLE_CATEGORIES = (CLOSE_AND_NOTIFY, NOTIFY_ONLY, UNRESOLVED_RELATED)
SUMMARY_HEADINGS = {
    CLOSE_AND_NOTIFY: "关闭 issue 并已通知",
    NOTIFY_ONLY: "仅发通知",
    UNRESOLVED_RELATED: "未关闭的相关 issue",
}
ISSUE_URL_PATTERN = re.compile(r"https://github\.com/(?P<repo>[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)/issues/(?P<number>\d+)(?:#issuecomment-\d+)?", re.IGNORECASE)
REPO_REF_PATTERN = re.compile(r"(?<![A-Za-z0-9_.-])(?P<repo>[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)#(?P<number>\d+)\b")
LOCAL_REF_PATTERN = re.compile(r"(?<![A-Za-z0-9_./-])#(?P<number>\d+)\b")
LINKED_ISSUES_HEADING = re.compile(
    r"^##(?!#)[ \t]+(?:关联[ \t]*Issues?|Linked[ \t]+Issues?)(?:[ \t]*/[ \t]*(?:关联[ \t]*Issues?|Linked[ \t]+Issues?))?[ \t]*$",
    re.IGNORECASE | re.MULTILINE,
)
H2_PATTERN = re.compile(r"^##(?!#)[ \t]+.*$", re.MULTILINE)
NON_DIGEST_FIELDS = {"source_sha256", "decision_sha256", "plan_sha256", "generated_at", "executed", "executed_at"}
IssueLoader = Callable[[str, int], dict[str, Any] | None]

class ReleaseIssueError(ReleaseError):
    """Raised when release Issue follow-up inputs or GitHub updates fail."""

def _run_json(cmd: list[str]) -> Any:
    res = subprocess.run(cmd, check=False, capture_output=True, text=True)
    if res.returncode != 0:
        raise ReleaseIssueError(f"command failed: {' '.join(cmd)}\n{res.stderr.strip() or res.stdout.strip()}")
    return json.loads(res.stdout)

def read_json(path: Path) -> dict[str, Any]:
    return read_json_object(path, error_type=ReleaseIssueError)

def stable_hash(payload: dict[str, Any]) -> str:
    clean = {k: v for k, v in payload.items() if k not in NON_DIGEST_FIELDS}
    return hashlib.sha256(json.dumps(clean, ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode("utf-8")).hexdigest()

def extract_text_references(text: str, repository: str, source: str) -> list[dict[str, Any]]:
    if not text:
        return []
    occupied: list[tuple[int, int]] = []
    refs: list[dict[str, Any]] = []
    ranges: list[tuple[int, int]] = []
    if source == "pr_body":
        for h in LINKED_ISSUES_HEADING.finditer(text):
            nxt = H2_PATTERN.search(text, h.end())
            ranges.append((h.end(), nxt.start() if nxt else len(text)))
    for pat, kind in ((ISSUE_URL_PATTERN, "issue_url"), (REPO_REF_PATTERN, "repository_number"), (LOCAL_REF_PATTERN, "local_number")):
        for m in pat.finditer(text):
            if any(s <= m.start() < e for s, e in occupied):
                continue
            occupied.append(m.span())
            repo = m.groupdict().get("repo") or repository
            if repo.casefold() != repository.casefold():
                continue
            k = "linked_issue" if any(s <= m.start() < e for s, e in ranges) else kind
            line = text[text.rfind("\n", 0, m.start()) + 1 : text.find("\n", m.start()) if text.find("\n", m.start()) != -1 else len(text)].strip()
            refs.append({"issue_number": int(m.group("number")), "source": source, "kind": k, "reference": m.group(0), "context": line})
    return refs

def deduplicate_references(refs: Iterable[dict[str, Any]]) -> list[dict[str, Any]]:
    out, seen = [], set()
    for r in refs:
        k = (r.get("pr_number"), r.get("issue_number"), r.get("source"), r.get("kind"), r.get("reference"), r.get("context"))
        if k not in seen:
            seen.add(k)
            out.append(r)
    return out

# MARK: - GitHub Queries
def _norm_comments(raw_list: Any) -> list[dict[str, Any]]:
    if not isinstance(raw_list, list):
        return []
    out = []
    for c in raw_list:
        if not isinstance(c, dict):
            continue
        author = (c.get("user") or c.get("author") or {}).get("login")
        out.append({"id": c.get("id"), "author": author, "body": c.get("body") or "", "created_at": c.get("created_at") or c.get("createdAt"), "url": c.get("html_url") or c.get("url")})
    return out

def fetch_issue_comments(repository: str, number: int) -> list[dict[str, Any]]:
    pages = _run_json(["gh", "api", "--paginate", "--slurp", f"repos/{repository}/issues/{number}/comments?per_page=100"])
    flat = [item for p in pages for item in (p if isinstance(p, list) else [p]) if isinstance(item, dict)] if isinstance(pages, list) else []
    return _norm_comments(flat)

def latest_issue_transition(repository: str, number: int) -> int:
    pages = _run_json(["gh", "api", "--paginate", "--slurp", f"repos/{repository}/issues/{number}/events?per_page=100"])
    if not isinstance(pages, list) or not pages or not all(isinstance(page, list) for page in pages):
        raise ReleaseIssueError(f"cannot verify issue #{number} history")
    return max((int(event["id"]) for page in pages for event in page
                if event["event"] in ("closed", "reopened")), default=0)

def fetch_pr(repository: str, number: int) -> dict[str, Any]:
    pr = _run_json(["gh", "pr", "view", str(number), "--repo", repository, "--json", "number,title,body,mergedAt,mergeCommit,url,author,closingIssuesReferences,commits,files,comments"])
    pr["comments"] = _norm_comments(pr.get("comments"))
    return pr

def fetch_issue(repository: str, number: int) -> dict[str, Any] | None:
    issue = _run_json(["gh", "api", f"repos/{repository}/issues/{number}"])
    if "pull_request" in issue:
        return None
    comments = fetch_issue_comments(repository, number) if (issue.get("comments") or 0) > 0 else []
    return {
        "number": number, "title": issue.get("title"), "body": issue.get("body") or "",
        "state": issue.get("state"), "state_reason": issue.get("state_reason"),
        "url": issue.get("html_url"), "created_at": issue.get("created_at"), "updated_at": issue.get("updated_at"), "closed_at": issue.get("closed_at"),
        "labels": [(lb or {}).get("name") for lb in issue.get("labels") or [] if isinstance(lb, dict) and lb.get("name")],
        "comments": comments,
    }

def fetch_open_labeled_issue_numbers(repository: str) -> set[int]:
    pages = _run_json(["gh", "api", "--paginate", "--slurp", "--method", "GET", f"repos/{repository}/issues", "-f", "state=open", "-f", f"labels={FIXED_IN_NEXT_RELEASE}", "-f", "per_page=100"])
    flat = [item for p in pages for item in (p if isinstance(p, list) else [p]) if isinstance(item, dict)] if isinstance(pages, list) else []
    return {issue["number"] for issue in flat if "pull_request" not in issue and isinstance(issue.get("number"), int)}

def pr_references(repository: str, pr: dict[str, Any]) -> list[dict[str, Any]]:
    refs: list[dict[str, Any]] = []
    for cl in pr.get("closingIssuesReferences") or []:
        if isinstance(cl, dict):
            cr, num = cl.get("repository") or {}, cl.get("number")
            full = f"{(cr.get('owner') or {}).get('login')}/{cr.get('name')}"
            if full.casefold() == repository.casefold() and isinstance(num, int):
                refs.append({"issue_number": num, "source": "github_closing_reference", "kind": "closing_reference", "reference": cl.get("url"), "context": "GitHub closingIssuesReferences"})
    if isinstance(pr.get("body"), str):
        refs.extend(extract_text_references(pr["body"], repository, "pr_body"))
    for cm in pr.get("commits") or []:
        if isinstance(cm, dict):
            refs.extend(extract_text_references("\n".join(p for p in (cm.get("messageHeadline"), cm.get("messageBody")) if isinstance(p, str) and p), repository, "commit_message"))
    return deduplicate_references(refs)

# MARK: - Candidate Collection & Decision Validation
def build_candidates(
    repository: str, version: str, prs: list[dict[str, Any]], issue_loader: IssueLoader = fetch_issue, *,
    provenance: dict[str, Any] | None = None, git_dir: Path | None = None, release_ref: str | None = None,
    labeled_issue_numbers: Iterable[int] = (),
) -> dict[str, Any]:
    cands: dict[int, dict[str, Any]] = {}
    norm_prs: list[dict[str, Any]] = []
    for pr in prs:
        num = pr.get("number")
        if not isinstance(num, int) or not pr.get("mergedAt"):
            raise ReleaseIssueError(f"release PR #{num} is missing number or not merged")
        pr_url = pr.get("url")
        if isinstance(pr_url, str) and f"github.com/{repository.lower()}/pull/{num}" not in pr_url.lower():
            raise ReleaseIssueError(f"release PR #{num} URL does not match {repository}")
        if git_dir is not None and release_ref is not None:
            mc = (pr.get("mergeCommit") or {}).get("oid") if isinstance(pr.get("mergeCommit"), dict) else None
            oids = [mc] if mc else [c.get("oid") for c in pr.get("commits") or [] if isinstance(c, dict) and c.get("oid")]
            for oid in oids:
                verify_git_ancestry(git_dir, release_ref, str(oid), f"PR #{num}")
        cls = classify_release_pr(pr)
        refs = pr_references(repository, pr) if cls["decision"] == "included" else []
        mc = (pr.get("mergeCommit") or {}).get("oid") if isinstance(pr.get("mergeCommit"), dict) else None
        norm_prs.append({
            "number": num, "title": pr.get("title"), "body": pr.get("body") or "", "merged_at": pr.get("mergedAt"),
            "merge_commit": mc, "url": pr.get("url"), "author": pr.get("author"), "comments": pr.get("comments") or [],
            "commits": pr.get("commits") or [], "files": pr.get("files") or [], "references": refs,
            "release_decision": cls["decision"], "release_decision_reason": cls["reason"],
        })
        for r in refs:
            c = cands.setdefault(r["issue_number"], {"issue_number": r["issue_number"], "source_prs": [], "references": []})
            if num not in c["source_prs"]:
                c["source_prs"].append(num)
            c["references"].append({**r, "pr_number": num})
    labeled = set(labeled_issue_numbers)
    inums = sorted(cands.keys() | labeled)
    if inums and issue_loader is fetch_issue:
        with ThreadPoolExecutor(max_workers=min(8, len(inums))) as pool:
            fetched_issues = dict(zip(inums, pool.map(lambda i: issue_loader(repository, i), inums)))
    else:
        fetched_issues = {i: issue_loader(repository, i) for i in inums}
    resolved = []
    for inum in inums:
        issue = fetched_issues[inum]
        if issue is None:
            continue
        candidate = cands.get(inum)
        if inum in labeled and issue.get("state") == "open" and FIXED_IN_NEXT_RELEASE in (issue.get("labels") or []):
            candidate = candidate or {"issue_number": inum, "source_prs": [], "references": []}
            candidate["fixed_in_next_release"] = True
        if candidate is not None:
            candidate["references"] = deduplicate_references(candidate["references"])
            candidate["issue"] = issue
            resolved.append(candidate)
    payload: dict[str, Any] = {
        "schema_version": SCHEMA_VERSION, "repository": repository, "version": version, "generated_at": now_iso8601(),
        "prs": norm_prs, "candidates": resolved,
        "ignored_prs": [{"number": p["number"], "url": p.get("url"), "title": p.get("title"), "reason": p["release_decision_reason"]} for p in norm_prs if p["release_decision"] == "ignored"],
    }
    if provenance is not None:
        payload["provenance"] = provenance
    payload["source_sha256"] = stable_hash(payload)
    return payload

def _validate_evidence(items: Any, label: str, *, required: bool) -> list[dict[str, str]]:
    items = [] if items is None else items
    if not isinstance(items, list) or (required and not items):
        raise ReleaseIssueError(f"{label} requires a non-empty evidence list" if required else f"{label} evidence must be a list")
    out = []
    for item in items:
        if not isinstance(item, dict) or not str(item.get("url") or "").startswith("https://") or not str(item.get("summary") or "").strip():
            raise ReleaseIssueError(f"{label} evidence item requires https url and non-empty summary")
        out.append({"url": item["url"].strip(), "summary": item["summary"].strip()})
    return out

def candidate_provenance(content: dict[str, Any], repo: str, version: str) -> dict[str, Any]:
    if content.get("source_sha256") != stable_hash(content):
        raise ReleaseIssueError("release content integrity check failed")
    release = content.get("release") or {}
    if (content.get("repository") != repo or content.get("version") != version
            or release.get("tag_name") != version or release.get("is_draft") is not False
            or not release.get("database_id") or not content.get("body_sha256")):
        raise ReleaseIssueError("release content does not match published repository/version")
    return {"database_id": release["database_id"], "body_sha256": content["body_sha256"]}

def validate_source(candidates: dict[str, Any], repo: str, version: str, release: dict[str, Any]) -> None:
    if (candidates.get("repository") != repo or candidates.get("version") != version
            or release.get("tag_name") != version or not release.get("database_id") or not release.get("body_sha256")
            or candidates.get("provenance") != {k: release[k] for k in ("database_id", "body_sha256")}):
        raise ReleaseIssueError("candidate source does not match published release; regenerate candidates and decisions")

def validate_decisions(candidates: dict[str, Any], decisions: dict[str, Any]) -> dict[int, dict[str, Any]]:
    if candidates.get("schema_version") != SCHEMA_VERSION or decisions.get("schema_version") != SCHEMA_VERSION:
        raise ReleaseIssueError("candidates/decisions must use schema_version 3")
    if candidates.get("source_sha256") != stable_hash(candidates):
        raise ReleaseIssueError("candidate snapshot integrity check failed")
    if decisions.get("source_sha256") != candidates.get("source_sha256"):
        raise ReleaseIssueError("decisions source_sha256 does not match candidate snapshot")
    cand_map = {c.get("issue_number"): c for c in candidates.get("candidates") or [] if isinstance(c, dict)}
    dec_map: dict[int, dict[str, Any]] = {}
    for dec in decisions.get("decisions") or []:
        if not isinstance(dec, dict):
            raise ReleaseIssueError("decision must be an object")
        inum = dec.get("issue_number")
        if not isinstance(inum, int) or inum not in cand_map or inum in dec_map:
            raise ReleaseIssueError(f"unknown or duplicate decision issue: {inum}")
        allowed = set(cand_map[inum].get("source_prs") or [])
        if set(dec.get("source_prs") or []) != allowed:
            raise ReleaseIssueError(f"invalid source_prs for issue #{inum}")
        amap: dict[int, dict[str, Any]] = {}
        for a in dec.get("associations") or []:
            if not isinstance(a, dict) or a.get("pr_number") not in allowed or a["pr_number"] in amap or a.get("relationship") not in ASSOCIATIONS:
                raise ReleaseIssueError(f"issue #{inum} has invalid PR association")
            _validate_evidence(a.get("evidence"), f"issue #{inum} PR #{a['pr_number']}", required=True)
            amap[a["pr_number"]] = a
        if set(amap) != allowed:
            raise ReleaseIssueError(f"issue #{inum} associations must cover all source PRs")
        fixing = [n for n, a in amap.items() if a["relationship"] == "fixes"]
        res, out, lang = dec.get("resolution"), dec.get("outcome"), dec.get("language")
        if res not in RESOLUTIONS or out not in OUTCOMES or lang not in LANGUAGES:
            raise ReleaseIssueError(f"issue #{inum} has invalid resolution/outcome/language")
        labeled = cand_map[inum].get("fixed_in_next_release") is True
        label_res = labeled and not fixing and res == "resolved"
        rel_ev = _validate_evidence(dec.get("release_evidence"), f"issue #{inum} published fix", required=label_res)
        if rel_ev and not label_res:
            raise ReleaseIssueError(f"issue #{inum} can only use release_evidence to resolve a labeled issue without fixing PR")
        neg = _validate_evidence(dec.get("negative_evidence"), f"issue #{inum} negative", required=res == "not_resolved")
        if label_res:
            if out not in {"fixed", "implemented"} or neg:
                raise ReleaseIssueError(f"issue #{inum} labeled release resolution requires fixed/implemented and no negative_evidence")
        elif fixing:
            if res not in {"resolved", "not_resolved"} or out not in {"fixed", "implemented"} or (res == "resolved" and neg):
                raise ReleaseIssueError(f"issue #{inum} invalid resolved/not_resolved fields for fixing PR")
        elif res != "not_applicable" or out != "not_applicable" or neg:
            raise ReleaseIssueError(f"issue #{inum} without fixing PRs must use not_applicable")
        if not str(dec.get("reason") or "").strip():
            raise ReleaseIssueError(f"issue #{inum} decision requires a non-empty reason")
        dec_map[inum] = dec
    if set(dec_map) != set(cand_map):
        raise ReleaseIssueError("decisions must cover every candidate issue")
    return dec_map

# MARK: - Planning, Notifications & Concurrent Execution
def load_published_release(repository: str, version: str, input_json: Path | None = None) -> dict[str, Any]:
    rel = read_json(input_json) if input_json is not None else _run_json(["gh", "release", "view", version, "--repo", repository, "--json", "databaseId,isDraft,isPrerelease,tagName,url,name,body"])
    if rel.get("tagName") != version or rel.get("isDraft") is not False or not isinstance(rel.get("isPrerelease"), bool):
        raise ReleaseIssueError(f"release {version} is not published")
    url = rel.get("url")
    if not isinstance(url, str) or not url:
        raise ReleaseIssueError("published release URL is missing")
    if input_json is None:
        expected_url = f"https://github.com/{repository.lower()}/releases/tag/{version.lower()}"
        if url.rstrip("/").lower() != expected_url:
            raise ReleaseIssueError(f"published release URL mismatch: {url}")
    body = rel.get("body")
    body_sha = sha256_text(normalize_body(body)) if isinstance(body, str) and body.strip() else None
    return {"database_id": rel.get("databaseId"), "tag_name": version, "url": url, "name": rel.get("name"), "channel": "beta" if rel["isPrerelease"] else "stable", "body_sha256": body_sha}

def marker_for(version: str, target: str = "issue", target_number: int | None = None) -> str:
    return f"<!-- easydict-release-notification:{version}:pr:{target_number} -->" if target == "pr" else f"<!-- easydict-release-notification:{version} -->"

def default_trusted_authors(repo: str, extra: Iterable[str] = ()) -> set[str]:
    owner = repo.split("/", 1)[0].strip().lower()
    out = {a for a in (owner, "github-actions[bot]") if a}
    out.update(str(x).strip().lower() for x in extra if str(x).strip())
    return out

def find_marker_comment(comments: list[dict[str, Any]], version: str, target: str, target_number: int, trusted_authors: set[str] | None = None) -> dict[str, Any] | None:
    markers = [marker_for(version, "pr", target_number), marker_for(version)] if target == "pr" else [marker_for(version)]
    for marker in markers:
        for c in comments:
            if not isinstance(c, dict):
                continue
            author = str(((c.get("author") or {}).get("login") if isinstance(c.get("author"), dict) else (c.get("user") or {}).get("login")) or "").strip().lower()
            if trusted_authors is not None and author not in trusted_authors:
                continue
            if any(ln.strip() == marker for ln in str(c.get("body") or "").splitlines()):
                return c
    return None

def release_comment(version: str, channel: str, release_url: str, language: str, outcome: str, *, target: str = "issue", target_number: int | None = None) -> str:
    marker = marker_for(version, target, target_number)
    if language == "zh-Hans":
        opening = f"该变更已在 Easydict {version} 中发布。" if target == "pr" else (f"该问题已在 Easydict {version} 中修复。" if outcome == "fixed" else f"该功能已在 Easydict {version} 中实现。")
        if channel == "beta":
            opening = opening.replace(version, f"{version} Beta 版本")
            instr = "请更新至最新版本。若要接收 Beta 更新，请前往 Easydict 设置 → 通用，开启“包括 Beta 版本”。"
        else:
            instr = "请更新至最新版本。"
    else:
        sfx = " beta" if channel == "beta" else ""
        opening = f"This change has been released in Easydict {version}{sfx}." if target == "pr" else f"This issue has been {'fixed' if outcome == 'fixed' else 'implemented'} in Easydict {version}{sfx}."
        instr = "Please update to the latest version. To receive beta updates, open Easydict Settings → General and enable “Include Beta versions”." if channel == "beta" else "Please update to the latest version."
    return f"{opening}\n\n{instr}\n\n{release_url}\n\n{marker}"

def build_plan(
    candidates: dict[str, Any], decisions: dict[str, Any], release: dict[str, Any],
    issue_loader: IssueLoader | None = None, *, initial_channel: str | None = None, trusted_authors: set[str] | None = None,
) -> dict[str, Any]:
    loader = fetch_issue if issue_loader is None else issue_loader
    dec_map = validate_decisions(candidates, decisions)
    repo, version = candidates["repository"], candidates["version"]
    t_authors = trusted_authors if trusted_authors is not None else default_trusted_authors(repo)
    labeled = {c["issue_number"] for c in candidates.get("candidates") or [] if c.get("fixed_in_next_release") is True}
    pr_map = {p["number"]: p for p in candidates.get("prs") or [] if isinstance(p, dict) and isinstance(p.get("number"), int)}
    inums = sorted(dec_map)
    if inums and loader is fetch_issue:
        with ThreadPoolExecutor(max_workers=min(8, len(inums))) as pool:
            issues_by_num = dict(zip(inums, pool.map(lambda i: loader(repo, i), inums)))
    else:
        issues_by_num = {i: loader(repo, i) for i in inums}
    items, audit, effective_prs = [], [], set()
    for inum in inums:
        dec = dec_map[inum]
        issue = issues_by_num[inum]
        if issue is None:
            raise ReleaseIssueError(f"issue #{inum} resolved to a pull request")
        assocs = dec["associations"]
        fixing = [a for a in assocs if a["relationship"] == "fixes"]
        related = [a for a in assocs if a["relationship"] == "related"]
        effective_prs.update(a["pr_number"] for a in assocs if a["relationship"] in {"fixes", "related"})
        audit.extend(
            {"issue_number": inum, "issue_url": issue.get("url"), "pr_number": a["pr_number"], "pr_url": pr_map[a["pr_number"]].get("url"), "relationship": "rejected", "evidence": a["evidence"]}
            for a in assocs if a["relationship"] == "rejected"
        )
        if not fixing and not related and inum not in labeled:
            continue
        resolved = dec["resolution"] == "resolved"
        st = str(issue.get("state") or "").lower()
        if st not in {"open", "closed"}:
            raise ReleaseIssueError(f"issue #{inum} has invalid state")
        cat = (CLOSE_AND_NOTIFY if st == "open" else NOTIFY_ONLY) if resolved else UNRESOLVED_RELATED
        prs = [{"number": a["pr_number"], "url": pr_map[a["pr_number"]].get("url"), "title": pr_map[a["pr_number"]].get("title"), "relationship": a["relationship"]} for a in assocs if a["relationship"] != "rejected"]
        items.append({
            "issue_number": inum, "issue_title": issue.get("title"), "issue_url": issue.get("url"), "initial_state": st,
            "category": cat, "resolution": dec["resolution"], "outcome": dec["outcome"], "language": dec["language"], "reason": dec["reason"].strip(), "prs": prs,
            "comment_needed": resolved and find_marker_comment(issue.get("comments") or [], version, "issue", inum, t_authors) is None,
            "close_needed": resolved and st == "open",
        })
    pr_notes = [
        {
            "pr_number": p["number"], "pr_title": p.get("title"), "pr_url": p.get("url"),
            "language": "zh-Hans" if any("\u4e00" <= ch <= "\u9fff" for ch in str(p.get("title") or "")) else "en",
            "reason": "已并入当前发布版本且无关联 issue",
            "comment_needed": find_marker_comment(p.get("comments") or [], version, "pr", p["number"], t_authors) is None,
        }
        for p in candidates.get("prs") or []
        if isinstance(p, dict) and isinstance(p.get("number"), int) and p.get("release_decision") != "ignored" and p["number"] not in effective_prs
    ]
    plan: dict[str, Any] = {
        "schema_version": SCHEMA_VERSION, "repository": repo, "version": version,
        "initial_channel": initial_channel or release["channel"], "channel": release["channel"],
        "source_sha256": candidates["source_sha256"], "decision_sha256": stable_hash(decisions),
        "release": release, "items": items, "audit": audit, "pr_notifications": pr_notes,
        "ignored_prs": candidates.get("ignored_prs") or [], "executed": False,
    }
    plan["plan_sha256"] = stable_hash(plan)
    return plan

def render_summary(plan: dict[str, Any]) -> str:
    grouped = {c: [i for i in plan.get("items") or [] if i.get("category") == c] for c in VISIBLE_CATEGORIES}
    lines: list[str] = []
    executed, ver = plan.get("executed") is True, plan.get("version")
    for cat in VISIBLE_CATEGORIES:
        lines.extend([f"## {SUMMARY_HEADINGS[cat]}", ""])
        if not grouped[cat]:
            lines.append("- 无")
        for it in grouped[cat]:
            prs = ", ".join(f"[PR #{p['number']}]({p['url']})" for p in it["prs"])
            ref = f" ← {prs}" if prs else ""
            res = it.get("result") or {}
            if cat == CLOSE_AND_NOTIFY:
                act = "已按 Done 关闭并完成版本通知" if executed else f"计划发送 {ver} 版本通知并按 Done 关闭"
            elif cat == NOTIFY_ONLY:
                if executed and res.get("close") == "reopened_after_release_close":
                    act = "已发版本通知（发布关闭后曾被人工重开，已保留开启状态）"
                elif executed and res.get("comment") == "already_present":
                    act = "已有版本通知，无需重复评论"
                else:
                    act = "已发布版本通知" if executed else f"计划发布 {ver} 版本通知"
            else:
                act = "未执行关闭"
            lines.append(f"- [#{it['issue_number']}]({it['issue_url']}){ref}：{act}。{it['reason']}")
        lines.append("")
    lines.extend(["## 无关联 issue 的 PR 通知", ""])
    notes = plan.get("pr_notifications") or []
    if not notes:
        lines.append("- 无")
    for it in notes:
        res = it.get("result") or {}
        act = "已有版本通知，无需重复评论" if (executed and (res.get("comment") == "already_present" or not it.get("comment_needed"))) else ("已发布版本通知" if executed else f"计划发布 {ver} 版本通知")
        lines.append(f"- [PR #{it['pr_number']}]({it['pr_url']})：{act}。{it['reason']}")
    return "\n".join(lines).rstrip() + "\n"

def plan_counts(plan: dict[str, Any]) -> dict[str, int]:
    c = {cat: sum(i.get("category") == cat for i in plan.get("items") or []) for cat in VISIBLE_CATEGORIES}
    c["pr_notifications"] = len(plan.get("pr_notifications") or [])
    return c

def _post_comment(repo: str, number: int, body: str) -> dict[str, Any]:
    res = _run_json(["gh", "api", "--method", "POST", "-H", "Accept: application/vnd.github+json", f"repos/{repo}/issues/{number}/comments", "-f", f"body={body}"])
    return {"id": res.get("id"), "url": res.get("html_url"), "author": (res.get("user") or {}).get("login")}

def execute_plan(
    repo: str, version: str, plan: dict[str, Any], dec_map: dict[int, dict[str, Any]],
    cands: dict[str, Any], decs: dict[str, Any], state_path: Path, plan_path: Path, summary_path: Path,
    *, issue_loader: IssueLoader = fetch_issue, comment_poster: Callable[[str, int, str], dict[str, Any]] = _post_comment,
    comments_loader: Callable[[str, int], list[dict[str, Any]]] = fetch_issue_comments,
    issue_closer: Callable[[str, int], None] | None = None, trusted_authors: set[str] | None = None,
) -> dict[str, Any]:
    validate_source(cands, repo, version, plan["release"])
    if (plan.get("repository") != repo or plan.get("version") != version
            or plan.get("source_sha256") != cands["source_sha256"] or plan.get("decision_sha256") != stable_hash(decs)
            or validate_decisions(cands, decs) != dec_map):
        raise ReleaseIssueError("execution plan does not match candidates and decisions")
    t_authors = trusted_authors if trusted_authors is not None else default_trusted_authors(repo)
    src_sha, dec_sha = cands["source_sha256"], stable_hash(decs)
    if state_path.exists():
        ast = read_json(state_path)
        if ast.get("repository") != repo or ast.get("version") != version:
            raise ReleaseIssueError("action state repository/version mismatch")
        ast.setdefault("issues", {})
        ast.setdefault("prs", {})
        ast["source_sha256"], ast["decision_sha256"] = src_sha, dec_sha
    else:
        ast = {"schema_version": SCHEMA_VERSION, "repository": repo, "version": version, "source_sha256": src_sha, "decision_sha256": dec_sha, "issues": {}, "prs": {}}
    closer = issue_closer or (lambda r, n: subprocess.run(["gh", "issue", "close", str(n), "--repo", r, "--reason", RELEASE_CLOSE_REASON], check=True, capture_output=True, text=True))
    def _process_issue(item: dict[str, Any]) -> None:
        if item["resolution"] != "resolved":
            item["result"] = {"comment": "not_applicable", "close": "not_applicable"}
            return
        inum = item["issue_number"]
        st = ast["issues"].setdefault(str(inum), {})
        issue = issue_loader(repo, inum)
        if issue is None or str(issue.get("state") or "").lower() not in {"open", "closed"}:
            raise ReleaseIssueError(f"issue #{inum} invalid or resolved to PR")
        istate = str(issue["state"]).lower()
        existing = find_marker_comment(issue.get("comments") or [], version, "issue", inum, t_authors)
        prev_closed = st.get("closed") is True
        transition = None
        if "close_pending" in st:
            transition = latest_issue_transition(repo, inum)
            if istate == "closed" or transition != st["close_pending"]:
                prev_closed = st["closed"] = True
                st.pop("close_pending")
        close_need = (istate == "open") and not prev_closed
        if close_need and dec_map[inum].get("release_evidence") and FIXED_IN_NEXT_RELEASE not in (issue.get("labels") or []):
            item.update({
                "category": UNRESOLVED_RELATED, "comment_needed": False, "close_needed": False,
                "reason": f"执行前已移除 `{FIXED_IN_NEXT_RELEASE}` 标签，已保留开放",
                "result": {"comment": "not_applicable", "close": "label_removed"},
            })
            return
        item["category"] = CLOSE_AND_NOTIFY if close_need else NOTIFY_ONLY
        item["comment_needed"], item["close_needed"] = existing is None, close_need
        res: dict[str, Any] = {
            "comment": "created" if existing is None else "already_present",
            "close": "reopened_after_release_close" if (istate == "open" and prev_closed) else ("closed" if close_need else "already_closed"),
        }
        if existing is None:
            posted = comment_poster(repo, inum, release_comment(version, plan["channel"], plan["release"]["url"], dec_map[inum]["language"], dec_map[inum]["outcome"]))
            st.update({"commented": True, "comment_id": posted["id"], "comment_url": posted["url"], "commented_at": now_iso8601()})
        else:
            st.update({"commented": True, "comment_already_present": True, "comment_id": existing.get("id"), "comment_url": existing.get("url")})
        res.update({"comment_id": st.get("comment_id"), "comment_url": st.get("comment_url")})
        if close_need:
            st["close_pending"] = transition if transition is not None else latest_issue_transition(repo, inum)
            atomic_write_json(state_path, ast)
            closer(repo, inum)
            verified = issue_loader(repo, inum)
            if not verified or verified.get("state", "").lower() != "closed" or verified.get("state_reason") != RELEASE_CLOSE_REASON:
                raise ReleaseIssueError(f"issue #{inum} failed post-close verification")
            st.pop("close_pending")
            st.update({"closed": True, "final_state": "CLOSED", "state_reason": RELEASE_CLOSE_REASON, "closed_at": now_iso8601()})
            res.update({"final_state": "CLOSED", "state_reason": RELEASE_CLOSE_REASON})
        else:
            st.update({"final_state": issue.get("state"), "state_reason": issue.get("state_reason")})
            res.update({"final_state": issue.get("state"), "state_reason": issue.get("state_reason")})
        item["result"] = res
        atomic_write_json(state_path, ast)
    def _process_pr(item: dict[str, Any]) -> None:
        pnum = item["pr_number"]
        pst = ast["prs"].setdefault(str(pnum), {})
        ex = find_marker_comment(comments_loader(repo, pnum), version, "pr", pnum, t_authors)
        item["comment_needed"] = ex is None
        if ex is None:
            posted = comment_poster(repo, pnum, release_comment(version, plan["channel"], plan["release"]["url"], item["language"], "implemented", target="pr", target_number=pnum))
            pst.update({"commented": True, "comment_id": posted["id"], "comment_url": posted["url"], "commented_at": now_iso8601()})
            item["result"] = {"comment": "created", "comment_id": posted["id"], "comment_url": posted["url"]}
        else:
            pst.update({"commented": True, "comment_already_present": True, "comment_id": ex.get("id"), "comment_url": ex.get("url")})
            item["result"] = {"comment": "already_present", "comment_id": ex.get("id"), "comment_url": ex.get("url")}
    resolved_items = [it for it in plan["items"] if it["resolution"] == "resolved"]
    pr_items = list(plan.get("pr_notifications") or [])
    for it in plan["items"]:
        if it["resolution"] != "resolved":
            it["result"] = {"comment": "not_applicable", "close": "not_applicable"}
    try:
        # Serialize close checkpoints. PR notifications do not modify issue state.
        for it in resolved_items:
            _process_issue(it)
        if len(pr_items) > 1 and issue_loader is fetch_issue:
            with ThreadPoolExecutor(max_workers=6) as pool:
                list(pool.map(_process_pr, pr_items))
        else:
            for it in pr_items:
                _process_pr(it)
    finally:
        atomic_write_json(state_path, ast)
    plan.update({"executed": True, "executed_at": now_iso8601()})
    plan["plan_sha256"] = stable_hash(plan)
    atomic_write_json(plan_path, plan)
    atomic_write_text(summary_path, render_summary(plan))
    return plan

def issues_cli(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description="Collect, validate, plan, and apply release Issue follow-up.")
    sp = p.add_subparsers(dest="command", required=True)
    col = sp.add_parser("collect")
    for fl, kw in (("--repo", {"required": True}), ("--version", {"required": True}), ("--content", {"type": Path, "required": True}), ("--output", {"type": Path, "required": True}), ("--git-dir", {"type": Path}), ("--release-ref", {})):
        col.add_argument(fl, **kw)
    val = sp.add_parser("validate")
    val.add_argument("--candidates", type=Path, required=True)
    val.add_argument("--decisions", type=Path, required=True)
    def add_plan_args(sub: argparse.ArgumentParser) -> None:
        for fl, kw in (
            ("--repo", {"required": True}), ("--version", {"required": True}), ("--channel", {"choices": ("beta", "stable")}),
            ("--candidates", {"type": Path, "required": True}), ("--decisions", {"type": Path, "required": True}),
            ("--plan", {"type": Path, "required": True}), ("--summary", {"type": Path, "required": True}),
            ("--release-json", {"type": Path}), ("--trusted-author", {"action": "append", "default": []}),
        ):
            sub.add_argument(fl, **kw)
    add_plan_args(sp.add_parser("plan"))
    ap = sp.add_parser("apply")
    add_plan_args(ap)
    ap.add_argument("--state", type=Path, required=True)
    ap.add_argument("--execute", action="store_true")
    a = p.parse_args(argv)
    try:
        if a.command == "collect":
            content = read_json(a.content)
            provenance = candidate_provenance(content, a.repo, a.version)
            pr_nums = [int(x.get("pr_number") or x.get("number")) for k in ("entries", "prs") for x in (content.get(k) or []) if isinstance(x, dict) and (x.get("pr_number") or x.get("number"))]
            unique_prs = list(dict.fromkeys(pr_nums))
            with ThreadPoolExecutor(max_workers=min(8, max(1, len(unique_prs)))) as pool:
                prs = list(pool.map(lambda n: fetch_pr(a.repo, n), unique_prs)) if unique_prs else []
            cands = build_candidates(a.repo, a.version, prs, provenance=provenance, git_dir=a.git_dir, release_ref=a.release_ref, labeled_issue_numbers=fetch_open_labeled_issue_numbers(a.repo))
            atomic_write_json(a.output, cands)
            print(json.dumps({"output": str(a.output), "prs": len(cands["prs"]), "ignored_prs": len(cands["ignored_prs"]), "candidates": len(cands["candidates"])}))
            return 0
        if a.command == "validate":
            cands, decs = read_json(a.candidates), read_json(a.decisions)
            dec_map = validate_decisions(cands, decs)
            print(json.dumps({"candidates": len(dec_map), "source_sha256": cands["source_sha256"], "decision_sha256": stable_hash(decs)}))
            return 0
        execute = a.command == "apply" and a.execute
        if a.command == "apply" and not a.execute and a.plan.exists() and read_json(a.plan).get("executed") is True:
            raise ReleaseIssueError("existing plan is already executed; preview refused")
        if execute and a.release_json is not None:
            raise ReleaseIssueError("--release-json cannot be used with execute")
        t_authors = default_trusted_authors(a.repo, a.trusted_author)
        cands, decs = read_json(a.candidates), read_json(a.decisions)
        rel = load_published_release(a.repo, a.version, None if execute else a.release_json)
        validate_source(cands, a.repo, a.version, rel)
        dec_map = validate_decisions(cands, decs)
        plan = build_plan(cands, decs, rel, initial_channel=a.channel or rel["channel"], trusted_authors=t_authors)
        if not execute:
            atomic_write_json(a.plan, plan)
            atomic_write_text(a.summary, render_summary(plan))
            print(json.dumps({"plan": str(a.plan), "summary": str(a.summary), "channel": plan["channel"], "counts": plan_counts(plan)}, ensure_ascii=False, indent=2))
            return 0
        with file_lock(resolve_lock_root(), a.version, {"version": a.version, "action": "issue-apply"}):
            execute_plan(a.repo, a.version, plan, dec_map, cands, decs, a.state, a.plan, a.summary, trusted_authors=t_authors)
            print(json.dumps({"plan": str(a.plan), "summary": str(a.summary), "state": str(a.state), "channel": plan["channel"], "counts": plan_counts(plan), "execute": True}, ensure_ascii=False, indent=2))
            return 0
    except (ReleaseIssueError, OSError, subprocess.SubprocessError) as err:
        print(f"error: {err}", file=sys.stderr)
        return 1
