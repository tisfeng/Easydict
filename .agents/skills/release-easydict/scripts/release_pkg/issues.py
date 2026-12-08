"""Collect Issue/PR candidates, validate evidence decisions, plan, and execute release follow-up."""

from __future__ import annotations

import argparse
from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path
import re
import shlex
import subprocess
import sys
from typing import Any, Callable, Iterable
import xml.etree.ElementTree as ET

from .core import SPARKLE_NS, atomic_write_json, atomic_write_text, now_iso8601, read_env_file, read_json_object, sha256_text
from .locks import ReleaseLockError, acquire_python_version_writer
from .notes_sync import classify_release_pr, normalize_body, verify_git_ancestry

SCHEMA_VERSION = 3
ASSOCIATIONS = {"fixes", "related", "rejected"}
RESOLUTIONS = {"resolved", "not_resolved", "not_applicable"}
OUTCOMES = {"fixed", "implemented", "not_applicable"}
LANGUAGES = {"en", "zh-Hans"}
FIXED_IN_NEXT_RELEASE = "fixed in next release"
RELEASE_CLOSE_REASON = "completed"
CLOSE_AND_NOTIFY = "close_and_notify"
NOTIFY_ONLY = "notify_only"
UNRESOLVED_RELATED = "unresolved_related"
VISIBLE_CATEGORIES = (CLOSE_AND_NOTIFY, NOTIFY_ONLY, UNRESOLVED_RELATED)
SUMMARY_HEADINGS = {
    CLOSE_AND_NOTIFY: "关闭 issue 并已通知",
    NOTIFY_ONLY: "仅发通知",
    UNRESOLVED_RELATED: "未关闭的相关 issue",
}

PR_COMMENT_TEMPLATE = (
    "## Release Issue Follow-up Note\n"
    "<!-- Check all that apply, or remove this section if not applicable. -->\n"
    "- Related issue(s): `#...` / full issue URL\n"
    "- Issue resolution after release: `resolved` / `not_resolved` / `not_applicable`\n"
    "- Follow-up note (optional): ...\n"
)
SPARKLE_SHORT_VERSION = f"{{{SPARKLE_NS}}}shortVersionString"
SPARKLE_CHANNEL = f"{{{SPARKLE_NS}}}channel"
ISSUE_URL_PATTERN = re.compile(r"https://github\.com/(?P<repo>[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)/issues/(?P<number>\d+)(?:#issuecomment-\d+)?", re.IGNORECASE)
REPO_REFERENCE_PATTERN = re.compile(r"(?<![A-Za-z0-9_.-])(?P<repo>[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)#(?P<number>\d+)\b")
LOCAL_REFERENCE_PATTERN = re.compile(r"(?<![A-Za-z0-9_./-])#(?P<number>\d+)\b")
LINKED_ISSUES_HEADING_PATTERN = re.compile(
    r"^##(?!#)[ \t]+(?:关联[ \t]*Issues?|Linked[ \t]+Issues?)(?:[ \t]*/[ \t]*(?:关联[ \t]*Issues?|Linked[ \t]+Issues?))?[ \t]*$",
    re.IGNORECASE | re.MULTILINE,
)
SECOND_LEVEL_HEADING_PATTERN = re.compile(r"^##(?!#)[ \t]+.*$", re.MULTILINE)
NON_DIGEST_FIELDS = {"source_sha256", "decision_sha256", "plan_sha256", "generated_at", "executed", "executed_at"}

IssueLoader = Callable[[str, int], dict[str, Any] | None]


class ReleaseIssueError(RuntimeError):
    """Raised when release Issue follow-up inputs or GitHub updates fail."""


def run_command(command: list[str]) -> subprocess.CompletedProcess[str]:
    res = subprocess.run(command, check=False, capture_output=True, text=True)
    if res.returncode != 0:
        raise ReleaseIssueError(f"command failed: {' '.join(command)}\n{res.stderr.strip() or res.stdout.strip()}")
    return res


def run_json(command: list[str]) -> dict[str, Any]:
    res = run_command(command)
    try:
        payload = json.loads(res.stdout)
    except json.JSONDecodeError as err:
        raise ReleaseIssueError("command did not return valid JSON") from err
    if not isinstance(payload, dict):
        raise ReleaseIssueError("expected a JSON object")
    return payload


def run_json_items(command: list[str]) -> list[dict[str, Any]]:
    res = run_command(command)
    try:
        payload = json.loads(res.stdout)
    except json.JSONDecodeError as err:
        raise ReleaseIssueError("command did not return valid JSON array") from err
    if isinstance(payload, list):
        if payload and all(isinstance(p, list) for p in payload):
            return [item for page in payload for item in page if isinstance(item, dict)]
        if all(isinstance(item, dict) for item in payload):
            return payload
    raise ReleaseIssueError("expected a JSON list of objects")


def read_json(path: Path) -> dict[str, Any]:
    return read_json_object(path, error_type=ReleaseIssueError)


def stable_hash(payload: dict[str, Any]) -> str:
    return hashlib.sha256(json.dumps({k: v for k, v in payload.items() if k not in NON_DIGEST_FIELDS}, ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode("utf-8")).hexdigest()


def repository_matches(left: str, right: str) -> bool:
    return left.casefold() == right.casefold()


def _line_context(text: str, offset: int) -> str:
    return text[text.rfind("\n", 0, offset) + 1 : text.find("\n", offset) if text.find("\n", offset) != -1 else len(text)].strip()


def linked_issue_ranges(text: str) -> list[tuple[int, int]]:
    ranges: list[tuple[int, int]] = []
    for heading in LINKED_ISSUES_HEADING_PATTERN.finditer(text):
        next_h = SECOND_LEVEL_HEADING_PATTERN.search(text, heading.end())
        ranges.append((heading.end(), next_h.start() if next_h is not None else len(text)))
    return ranges


def extract_text_references(text: str, repository: str, source: str) -> list[dict[str, Any]]:
    if not text:
        return []
    occupied: list[tuple[int, int]] = []
    refs: list[dict[str, Any]] = []
    explicit_ranges = linked_issue_ranges(text) if source == "pr_body" else []

    def append_ref(repo: str, num: int, m: re.Match[str], kind: str) -> None:
        occupied.append(m.span())
        if not repository_matches(repo, repository):
            return
        if any(s <= m.start() < e for s, e in explicit_ranges):
            kind = "linked_issue"
        refs.append({"issue_number": num, "source": source, "kind": kind, "reference": m.group(0), "context": _line_context(text, m.start())})

    for pat, kind in ((ISSUE_URL_PATTERN, "issue_url"), (REPO_REFERENCE_PATTERN, "repository_number"), (LOCAL_REFERENCE_PATTERN, "local_number")):
        for m in pat.finditer(text):
            if any(s <= m.start() < e for s, e in occupied):
                continue
            append_ref(m.groupdict().get("repo") or repository, int(m.group("number")), m, kind)
    return refs


def deduplicate_references(refs: Iterable[dict[str, Any]]) -> list[dict[str, Any]]:
    out: list[dict[str, Any]] = []
    seen: set[tuple[Any, ...]] = set()
    for r in refs:
        k = (r.get("pr_number"), r.get("issue_number"), r.get("source"), r.get("kind"), r.get("reference"), r.get("context"))
        if k not in seen:
            seen.add(k)
            out.append(r)
    return out


# MARK: - GitHub Issue & PR API Queries


def fetch_issue_comments(repository: str, number: int) -> list[dict[str, Any]]:
    comments = run_json_items(["gh", "api", "--paginate", "--slurp", f"repos/{repository}/issues/{number}/comments?per_page=100"])
    return [{"id": c.get("id"), "author": (c.get("user") or {}).get("login"), "body": c.get("body") or "", "created_at": c.get("created_at"), "updated_at": c.get("updated_at"), "url": c.get("html_url")} for c in comments]


def fetch_issue_events(repository: str, number: int) -> list[dict[str, Any]]:
    return run_json_items(["gh", "api", "--paginate", "--slurp", f"repos/{repository}/issues/{number}/events?per_page=100"])


def _parse_iso_utc(value: Any) -> datetime | None:
    if not isinstance(value, str) or not value.strip():
        return None
    try:
        parsed = datetime.fromisoformat(value.strip().replace("Z", "+00:00"))
    except ValueError:
        return None
    return parsed.replace(tzinfo=timezone.utc) if parsed.tzinfo is None else parsed.astimezone(timezone.utc)


def was_closed_after_request_and_reopened(repository: str, number: int, requested_at: str | None, before_event_id: int | None = None) -> bool:
    events = fetch_issue_events(repository, number)
    has_cursor = isinstance(before_event_id, int) and not isinstance(before_event_id, bool)
    req_dt = None if has_cursor else _parse_iso_utc(requested_at)
    req_sec = req_dt.replace(microsecond=0) if req_dt is not None else None
    saw_close = saw_ambiguous = False
    for ev in events:
        if has_cursor:
            eid = ev.get("id")
            if not isinstance(eid, int) or isinstance(eid, bool) or eid <= before_event_id:
                continue
        kind = str(ev.get("event") or "").lower()
        if kind == "closed":
            if has_cursor:
                saw_close = True
            else:
                ev_dt = _parse_iso_utc(ev.get("created_at"))
                if req_dt is not None and ev_dt is not None:
                    if ev_dt > req_dt:
                        saw_close = True
                    elif ev_dt >= req_sec:  # type: ignore[operator]
                        saw_ambiguous = True
        elif kind == "reopened":
            if saw_close:
                return True
            if saw_ambiguous:
                raise ReleaseIssueError(f"issue #{number} has ambiguous same-second close/reopen around {requested_at}; resolve manually")
    return False


def fetch_pr(repository: str, number: int) -> dict[str, Any]:
    pr = run_json(["gh", "pr", "view", str(number), "--repo", repository, "--json", "number,title,body,mergedAt,mergeCommit,url,author,closingIssuesReferences,commits,files"])
    pr["comments"] = fetch_issue_comments(repository, number)
    return pr


def pr_references(repository: str, pr: dict[str, Any]) -> list[dict[str, Any]]:
    refs: list[dict[str, Any]] = []
    for cl in pr.get("closingIssuesReferences") or []:
        if not isinstance(cl, dict):
            continue
        cr, num = cl.get("repository") or {}, cl.get("number")
        full = f"{(cr.get('owner') or {}).get('login')}/{cr.get('name')}"
        if repository_matches(full, repository) and isinstance(num, int):
            refs.append({"issue_number": num, "source": "github_closing_reference", "kind": "closing_reference", "reference": cl.get("url"), "context": "GitHub closingIssuesReferences"})
    if isinstance(pr.get("body"), str):
        refs.extend(extract_text_references(pr["body"], repository, "pr_body"))
    for cm in pr.get("commits") or []:
        if isinstance(cm, dict):
            refs.extend(extract_text_references("\n".join(p for p in (cm.get("messageHeadline"), cm.get("messageBody")) if isinstance(p, str) and p), repository, "commit_message"))
    return deduplicate_references(refs)


def fetch_issue(repository: str, number: int) -> dict[str, Any] | None:
    issue = run_json(["gh", "api", f"repos/{repository}/issues/{number}"])
    if "pull_request" in issue:
        return None
    return {
        "number": number, "title": issue.get("title"), "body": issue.get("body") or "",
        "state": issue.get("state"), "state_reason": issue.get("state_reason"),
        "url": issue.get("html_url"), "created_at": issue.get("created_at"), "updated_at": issue.get("updated_at"), "closed_at": issue.get("closed_at"),
        "labels": [(lb or {}).get("name") for lb in issue.get("labels") or [] if isinstance(lb, dict) and lb.get("name")],
        "comments": fetch_issue_comments(repository, number),
    }


def fetch_open_labeled_issue_numbers(repository: str) -> set[int]:
    issues = run_json_items([
        "gh", "api", "--paginate", "--slurp", "--method", "GET", f"repos/{repository}/issues",
        "-f", "state=open", "-f", f"labels={FIXED_IN_NEXT_RELEASE}", "-f", "per_page=100",
    ])
    return {issue["number"] for issue in issues if "pull_request" not in issue}


def _release_pr_numbers(content: dict[str, Any]) -> list[int]:
    nums: list[int] = []
    for key in ("entries", "prs"):
        field = "pr_number" if key == "entries" else "number"
        for item in content.get(key) or []:
            if isinstance(item, dict) and isinstance(item.get(field), int) and item[field] not in nums:
                nums.append(int(item[field]))
    return nums


def verify_pr_git_ancestry(git_dir: Path, release_ref: str, pr: dict[str, Any]) -> None:
    num = pr.get("number")
    mc = (pr.get("mergeCommit") or {}).get("oid") if isinstance(pr.get("mergeCommit"), dict) else None
    oids = [mc] if isinstance(mc, str) and mc else [c.get("oid") for c in pr.get("commits") or [] if isinstance(c, dict) and c.get("oid")]
    if not oids:
        raise ReleaseIssueError(f"release PR #{num} lacks merge or commit OID for ancestry verification")
    try:
        for oid in oids:
            verify_git_ancestry(git_dir, release_ref, str(oid), f"PR #{num}")
    except Exception as err:
        raise ReleaseIssueError(str(err)) from err


# MARK: - Candidate Snapshot & Evidence Validation


def build_candidates(
    repository: str, version: str, prs: list[dict[str, Any]], issue_loader: IssueLoader = fetch_issue, *,
    provenance: dict[str, Any] | None = None, git_dir: Path | None = None, release_ref: str | None = None,
    labeled_issue_numbers: Iterable[int] = (),
) -> dict[str, Any]:
    cands: dict[int, dict[str, Any]] = {}
    norm_prs: list[dict[str, Any]] = []
    for pr in prs:
        num = pr.get("number")
        if not isinstance(num, int):
            raise ReleaseIssueError("PR payload is missing its number")
        if not isinstance(pr.get("mergedAt"), str) or not pr["mergedAt"]:
            raise ReleaseIssueError(f"release PR #{num} is not merged")
        pr_url = pr.get("url")
        if isinstance(pr_url, str) and f"github.com/{repository.lower()}/pull/{num}" not in pr_url.lower():
            raise ReleaseIssueError(f"release PR #{num} URL ({pr_url}) does not match {repository}")
        if git_dir is not None and release_ref is not None:
            verify_pr_git_ancestry(git_dir, release_ref, pr)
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
    resolved: list[dict[str, Any]] = []
    for inum in sorted(cands.keys() | labeled):
        issue = issue_loader(repository, inum)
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


def validate_evidence(items: Any, label: str, *, required: bool) -> list[dict[str, str]]:
    if items is None:
        items = []
    if not isinstance(items, list):
        raise ReleaseIssueError(f"{label} evidence must be a list")
    if required and not items:
        raise ReleaseIssueError(f"{label} needs explicit evidence")
    out: list[dict[str, str]] = []
    for item in items:
        if not isinstance(item, dict) or not isinstance(item.get("url"), str) or not item["url"].startswith("https://"):
            raise ReleaseIssueError(f"{label} evidence item requires an https URL")
        if not isinstance(item.get("summary"), str) or not item["summary"].strip():
            raise ReleaseIssueError(f"{label} evidence item requires a non-empty summary")
        out.append({"url": item["url"].strip(), "summary": item["summary"].strip()})
    return out


def validate_decisions(candidates: dict[str, Any], decisions: dict[str, Any]) -> dict[int, dict[str, Any]]:
    if candidates.get("schema_version") != SCHEMA_VERSION or candidates.get("source_sha256") != stable_hash(candidates):
        raise ReleaseIssueError("candidate source failed schema or integrity check")
    if decisions.get("schema_version") != SCHEMA_VERSION or decisions.get("source_sha256") != candidates.get("source_sha256"):
        raise ReleaseIssueError("decisions schema invalid or do not match candidate snapshot")
    cand_map = {c.get("issue_number"): c for c in candidates.get("candidates") or [] if isinstance(c, dict)}
    dec_map: dict[int, dict[str, Any]] = {}
    for dec in decisions.get("decisions") or []:
        if not isinstance(dec, dict):
            raise ReleaseIssueError("decision must be an object")
        inum = dec.get("issue_number")
        if not isinstance(inum, int) or inum not in cand_map:
            raise ReleaseIssueError(f"decision contains unknown issue: {inum}")
        if inum in dec_map:
            raise ReleaseIssueError(f"duplicate issue decision: #{inum}")
        allowed = set(cand_map[inum].get("source_prs") or [])
        sprs = dec.get("source_prs")
        if not isinstance(sprs, list) or set(sprs) != allowed:
            raise ReleaseIssueError(f"invalid source_prs for issue #{inum}")
        assocs = dec.get("associations")
        if not isinstance(assocs, list):
            raise ReleaseIssueError(f"issue #{inum} needs associations")
        amap: dict[int, dict[str, Any]] = {}
        for a in assocs:
            if not isinstance(a, dict):
                raise ReleaseIssueError(f"issue #{inum} association must be an object")
            pnum, rel = a.get("pr_number"), a.get("relationship")
            if not isinstance(pnum, int) or pnum not in allowed or pnum in amap or rel not in ASSOCIATIONS:
                raise ReleaseIssueError(f"issue #{inum} has invalid or duplicate PR association")
            validate_evidence(a.get("evidence"), f"issue #{inum} PR #{pnum}", required=True)
            amap[pnum] = a
        if set(amap) != allowed:
            raise ReleaseIssueError(f"issue #{inum} associations must cover every source PR")

        fixing = [n for n, a in amap.items() if a.get("relationship") == "fixes"]
        res, out, lang = dec.get("resolution"), dec.get("outcome"), dec.get("language")
        if res not in RESOLUTIONS or out not in OUTCOMES or lang not in LANGUAGES:
            raise ReleaseIssueError(f"issue #{inum} has invalid resolution, outcome, or language")
        labeled = cand_map[inum].get("fixed_in_next_release") is True
        label_resolution = labeled and not fixing and res == "resolved"
        release_evidence = validate_evidence(dec.get("release_evidence"), f"issue #{inum} published fix", required=label_resolution)
        if release_evidence and not label_resolution:
            raise ReleaseIssueError(f"issue #{inum} can only use published fix evidence to resolve a labeled issue without a fixing PR")
        neg = validate_evidence(dec.get("negative_evidence"), f"issue #{inum} negative", required=res == "not_resolved")
        if label_resolution:
            if out not in {"fixed", "implemented"} or neg:
                raise ReleaseIssueError(f"issue #{inum} labeled release resolution requires fixed/implemented and no negative evidence")
        elif fixing:
            if res not in {"resolved", "not_resolved"} or out not in {"fixed", "implemented"}:
                raise ReleaseIssueError(f"issue #{inum} fixing PRs require resolved/not_resolved and fixed/implemented")
            if res == "resolved" and neg:
                raise ReleaseIssueError(f"issue #{inum} cannot be resolved with negative evidence")
        else:
            if res != "not_applicable" or out != "not_applicable":
                raise ReleaseIssueError(f"issue #{inum} without fixing PRs must be not_applicable")
            if neg:
                raise ReleaseIssueError(f"issue #{inum} without fixing PRs cannot use negative evidence")
        if not isinstance(dec.get("reason"), str) or not dec["reason"].strip():
            raise ReleaseIssueError(f"issue #{inum} decision requires a non-empty reason")
        dec_map[inum] = dec
    if set(dec_map) != set(cand_map):
        raise ReleaseIssueError("decisions must cover every candidate issue cleanly")
    return dec_map


# MARK: - Provenance & Channel Verification


def load_published_release(repository: str, version: str, input_json: Path | None = None) -> dict[str, Any]:
    rel = read_json(input_json) if input_json is not None else run_json(["gh", "release", "view", version, "--repo", repository, "--json", "databaseId,isDraft,isPrerelease,tagName,url,name,body"])
    if rel.get("tagName") != version or rel.get("isDraft") is not False or not isinstance(rel.get("isPrerelease"), bool):
        raise ReleaseIssueError("release is not published for the requested version")
    url = rel.get("url")
    if not isinstance(url, str) or not url:
        raise ReleaseIssueError("published release URL is missing")
    if input_json is None and url.rstrip("/").lower() != f"https://github.com/{repository.lower()}/releases/tag/{version.lower()}":
        raise ReleaseIssueError(f"published release URL ({url}) does not match expected tag URL for {repository}@{version}")
    body = rel.get("body")
    body_sha = sha256_text(normalize_body(body)) if isinstance(body, str) and body.strip() else None
    db_id = rel.get("databaseId")
    vid = db_id if isinstance(db_id, int) and not isinstance(db_id, bool) and db_id > 0 else None
    if input_json is None and (vid is None or body_sha is None):
        raise ReleaseIssueError("live GitHub Release lacks positive databaseId or non-empty body")
    return {"database_id": vid, "tag_name": version, "url": url, "name": rel.get("name"), "channel": "beta" if rel["isPrerelease"] else "stable", "body_sha256": body_sha}


def _env_prev_beta_matches(path: Path, version: str) -> bool:
    return read_env_file(path, ignore_invalid_lines=True).get("RELEASE_PREVIOUS_BETA_VERSION") == version


def has_verified_beta_promotion_evidence(repository: str, version: str, *, appcast_file: Path | None = None, promotion_transition: Path | None = None, state_root: Path | None = None) -> bool:
    if promotion_transition is not None and promotion_transition.is_file() and _env_prev_beta_matches(promotion_transition, version):
        return True
    if state_root is not None and state_root.is_dir():
        for ef in state_root.glob("*/state/channel-transition.env"):
            if _env_prev_beta_matches(ef, version):
                return True
    xml_bytes: bytes | None = appcast_file.read_bytes() if (appcast_file is not None and appcast_file.is_file()) else None
    if xml_bytes is None:
        probe = subprocess.run(["gh", "api", "-H", "Accept: application/vnd.github.raw+json", f"repos/{repository}/contents/appcast.xml?ref=main"], capture_output=True, check=False)
        if probe.returncode == 0 and probe.stdout:
            xml_bytes = probe.stdout
    if xml_bytes:
        try:
            for item in ET.fromstring(xml_bytes).findall("./channel/item"):
                if (item.findtext(SPARKLE_SHORT_VERSION) or "").strip() == version:
                    ch = item.find(SPARKLE_CHANNEL)
                    if ch is None or (ch.text or "").strip().lower() != "beta":
                        return True
        except ET.ParseError:
            return False
    return False


def verify_release_provenance(
    repository: str, version: str, candidates: dict[str, Any], release: dict[str, Any], *,
    requested_channel: str | None = None, published_evidence_path: Path | None = None,
    notes_sync_state_path: Path | None = None, appcast_file: Path | None = None,
    promotion_transition: Path | None = None, state_root: Path | None = None, execute: bool = False,
) -> str:
    obs_ch = release["channel"]
    approved_shas: set[str] = set()
    pub_init: str | None = None
    cand_init: str | None = None

    if published_evidence_path is not None and published_evidence_path.is_file():
        pub = read_json(published_evidence_path)
        if pub.get("repository") != repository or pub.get("version") != version:
            raise ReleaseIssueError("published-release evidence belongs to another repository/version")
        pub_rid = pub.get("release_id")
        if not isinstance(pub_rid, int) or isinstance(pub_rid, bool) or pub_rid <= 0:
            raise ReleaseIssueError("published-release evidence lacks valid release_id")
        if release.get("database_id") != pub_rid:
            raise ReleaseIssueError(f"live GitHub Release ID ({release.get('database_id')}) differs from published evidence ({pub_rid})")
        if pub.get("initial_channel") in {"beta", "stable"}:
            pub_init = pub["initial_channel"]
        for k in ("body_sha256", "release_notes_sha256"):
            if isinstance(pub.get(k), str) and pub[k]:
                approved_shas.add(pub[k])

    prov_obs: str | None = None
    prov = candidates.get("provenance")
    if isinstance(prov, dict):
        crid = prov.get("release_id")
        valid_crid = isinstance(crid, int) and not isinstance(crid, bool) and crid > 0
        if valid_crid and release.get("database_id") != crid:
            raise ReleaseIssueError(f"live GitHub Release ID ({release.get('database_id')}) differs from candidate snapshot ({crid})")
        if prov.get("initial_channel") in {"beta", "stable"}:
            cand_init = prov["initial_channel"]
        if prov.get("observed_channel") in {"beta", "stable"}:
            prov_obs = prov["observed_channel"]
        if isinstance(prov.get("body_sha256"), str) and prov["body_sha256"]:
            if not valid_crid:
                raise ReleaseIssueError("candidate provenance carries body_sha256 without a positive numeric release_id")
            approved_shas.add(prov["body_sha256"])

    if pub_init is not None and cand_init is not None and pub_init != cand_init:
        raise ReleaseIssueError(f"published evidence initial_channel ({pub_init}) conflicts with candidate provenance ({cand_init})")
    initial_ch = pub_init or cand_init or requested_channel or prov_obs or obs_ch

    if notes_sync_state_path is not None and notes_sync_state_path.is_file():
        ss = read_json(notes_sync_state_path)
        sr = ss.get("repo") or ss.get("repository")
        srid = ss.get("release_id")
        if sr == repository and ss.get("version") == version and isinstance(srid, int) and not isinstance(srid, bool) and srid == release.get("database_id") and ss.get("status") == "completed" and isinstance(ss.get("after_body_sha256"), str) and ss["after_body_sha256"]:
            approved_shas.add(ss["after_body_sha256"])
        elif ss.get("version") == version and ss.get("status") == "completed":
            raise ReleaseIssueError("notes-sync completion state does not match repository, version, or Release ID")

    if execute:
        lrid = release.get("database_id")
        if not isinstance(lrid, int) or isinstance(lrid, bool) or lrid <= 0 or not release.get("body_sha256"):
            raise ReleaseIssueError("execute requires verified positive GitHub Release ID and body digest")
        if not approved_shas or release["body_sha256"] not in approved_shas:
            raise ReleaseIssueError("live GitHub Release body digest does not match verified release notes or completed sync-notes state")

    if initial_ch == "stable" and obs_ch == "beta":
        raise ReleaseIssueError("GitHub Release downgraded from stable to beta; manual check required")
    if initial_ch == "beta" and obs_ch == "stable" and not has_verified_beta_promotion_evidence(repository, version, appcast_file=appcast_file, promotion_transition=promotion_transition, state_root=state_root):
        raise ReleaseIssueError(f"beta Release {version} switched to stable without verified promotion evidence")
    return initial_ch


# MARK: - Trusted Marker Verification, Planning, Execution & Summary


def resolve_authenticated_actor() -> str | None:
    probe = subprocess.run(["gh", "api", "user", "--jq", ".login"], capture_output=True, text=True, check=False)
    login = (probe.stdout or "").strip() if probe.returncode == 0 else ""
    return login if login else None


def build_trusted_authors(repository: str, extra: Iterable[str] = (), *, actor: str | None = None) -> set[str]:
    trusted = {repository.split("/", 1)[0].casefold()}
    if actor and actor.strip():
        trusted.add(actor.strip().casefold())
    for item in extra:
        if item.strip():
            trusted.add(item.strip().casefold())
    return trusted


def marker_for(version: str, target: str = "issue", target_number: int | None = None) -> str:
    if target == "pr":
        return f"<!-- easydict-release-notification:{version}:pr:{target_number} -->"
    return f"<!-- easydict-release-notification:{version} -->"


def _has_marker_line(body: str, marker: str) -> bool:
    return any(ln.strip() == marker for ln in body.splitlines())


def find_marker_comment(comments: list[dict[str, Any]], marker: str, *, trusted_authors: set[str] | None = None, recorded_comment_id: int | None = None) -> dict[str, Any] | None:
    for c in comments:
        if not isinstance(c, dict):
            continue
        cid = c.get("id")
        if recorded_comment_id is not None and cid == recorded_comment_id and _has_marker_line(str(c.get("body") or ""), marker):
            return c
        if not _has_marker_line(str(c.get("body") or ""), marker):
            continue
        if trusted_authors is not None:
            author = str(c.get("author") or "").strip().casefold()
            if not author or author not in trusted_authors:
                continue
        return c
    return None


def find_trusted_marker_comment(comments: list[dict[str, Any]], version: str, target: str, target_number: int, *, trusted_authors: set[str], recorded_comment_id: int | None = None) -> dict[str, Any] | None:
    if target == "pr":
        exact = find_marker_comment(comments, marker_for(version, "pr", target_number), trusted_authors=trusted_authors, recorded_comment_id=recorded_comment_id)
        if exact is not None:
            return exact
    return find_marker_comment(comments, marker_for(version), trusted_authors=trusted_authors, recorded_comment_id=recorded_comment_id)


def marker_present(comments: list[dict[str, Any]], version: str, target: str, target_number: int, *, trusted_authors: set[str] | None = None, recorded_comment_id: int | None = None) -> bool:
    return find_trusted_marker_comment(comments, version, target, target_number, trusted_authors=trusted_authors or set(), recorded_comment_id=recorded_comment_id) is not None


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
    candidates: dict[str, Any], decisions: dict[str, Any], release: dict[str, Any], issue_loader: IssueLoader | None = None, *,
    trusted_authors: set[str] | None = None, initial_channel: str | None = None,
) -> dict[str, Any]:
    loader = fetch_issue if issue_loader is None else issue_loader
    dec_map = validate_decisions(candidates, decisions)
    repo, version = candidates.get("repository"), candidates.get("version")
    if not isinstance(repo, str) or not isinstance(version, str):
        raise ReleaseIssueError("candidate repository/version is missing")
    trusted = trusted_authors if trusted_authors is not None else build_trusted_authors(repo)
    pr_map = {p["number"]: p for p in candidates.get("prs") or [] if isinstance(p, dict) and isinstance(p.get("number"), int)}
    labeled = {c["issue_number"] for c in candidates.get("candidates") or [] if c.get("fixed_in_next_release") is True}
    items, audit, effective_prs = [], [], set()
    for inum in sorted(dec_map):
        dec = dec_map[inum]
        issue = loader(repo, inum)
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
            raise ReleaseIssueError(f"issue #{inum} has an invalid state")
        cat = (CLOSE_AND_NOTIFY if st == "open" else NOTIFY_ONLY) if resolved else UNRESOLVED_RELATED
        prs = [{"number": a["pr_number"], "url": pr_map[a["pr_number"]].get("url"), "title": pr_map[a["pr_number"]].get("title"), "relationship": a["relationship"]} for a in assocs if a["relationship"] != "rejected"]
        items.append({
            "issue_number": inum, "issue_title": issue.get("title"), "issue_url": issue.get("url"), "initial_state": st,
            "category": cat, "resolution": dec["resolution"], "outcome": dec["outcome"], "language": dec["language"], "reason": dec["reason"].strip(), "prs": prs,
            "comment_needed": resolved and not marker_present(issue.get("comments") or [], version, "issue", inum, trusted_authors=trusted),
            "close_needed": resolved and st == "open",
        })
    pr_notes = [
        {
            "pr_number": p["number"], "pr_title": p.get("title"), "pr_url": p.get("url"),
            "language": "zh-Hans" if any("\u4e00" <= ch <= "\u9fff" for ch in str(p.get("title") or "")) else "en",
            "reason": "已并入当前发布版本且无关联 issue",
            "comment_needed": not marker_present(p.get("comments") or [], version, "pr", p["number"], trusted_authors=trusted),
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
            reference = f" ← {prs}" if prs else ""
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
            lines.append(f"- [#{it['issue_number']}]({it['issue_url']}){reference}：{act}。{it['reason']}")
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


def _default_state_root(args: argparse.Namespace) -> Path | None:
    if getattr(args, "candidates", None):
        return next((p for p in args.candidates.resolve().parents if p.name == "release" and p.parent.name == ".tmp"), None)
    return None


def _prepare_plan(args: argparse.Namespace, *, execute: bool = False, trusted_authors: set[str] | None = None) -> tuple[dict[str, Any], dict[str, Any], dict[str, Any]]:
    cands, decs = read_json(args.candidates), read_json(args.decisions)
    if cands.get("repository") != args.repo or cands.get("version") != args.version:
        raise ReleaseIssueError("candidate source does not match repository/version")
    if execute and args.release_json is not None:
        raise ReleaseIssueError("--release-json cannot be used with execute")
    rel = load_published_release(args.repo, args.version, None if execute else args.release_json)
    init_ch = verify_release_provenance(
        args.repo, args.version, cands, rel, requested_channel=getattr(args, "channel", None),
        published_evidence_path=getattr(args, "published_evidence", None), notes_sync_state_path=getattr(args, "notes_sync_state", None),
        appcast_file=getattr(args, "appcast_file", None), promotion_transition=getattr(args, "promotion_transition", None),
        state_root=_default_state_root(args), execute=execute,
    )
    if getattr(args, "channel", None) is not None and rel["channel"] != args.channel and init_ch != args.channel:
        raise ReleaseIssueError("published release channel does not match requested channel")
    return build_plan(cands, decs, rel, trusted_authors=trusted_authors, initial_channel=init_ch), decs, cands


def post_comment_and_verify(repository: str, target_kind: str, target_number: int, version: str, body: str, trusted_authors: set[str], recorded_comment_id: int | None) -> dict[str, Any]:
    try:
        res = run_json(["gh", "api", "--method", "POST", "-H", "Accept: application/vnd.github+json", f"repos/{repository}/issues/{target_number}/comments", "-f", f"body={body}"])
        cid, curl, cauth = res.get("id"), res.get("html_url"), (res.get("user") or {}).get("login")
    except ReleaseIssueError:
        found = find_trusted_marker_comment(fetch_issue_comments(repository, target_number), version, target_kind, target_number, trusted_authors=trusted_authors, recorded_comment_id=recorded_comment_id)
        if found is None:
            raise
        return {"id": found.get("id"), "url": found.get("url"), "author": found.get("author")}
    ver = find_trusted_marker_comment(fetch_issue_comments(repository, target_number), version, target_kind, target_number, trusted_authors=trusted_authors, recorded_comment_id=cid if isinstance(cid, int) else recorded_comment_id)
    if ver is None:
        raise ReleaseIssueError(f"posted release notification on {target_kind} #{target_number} failed post-write verification")
    return {"id": ver.get("id") or cid, "url": ver.get("url") or curl, "author": ver.get("author") or cauth}


def _verify_recorded_marker_comment(*, target: str, target_number: int, comments: list[dict[str, Any]], version: str, trusted: set[str], recorded_cid: Any) -> None:
    lbl = f"issue #{target_number}" if target == "issue" else f"PR #{target_number}"
    if not isinstance(recorded_cid, int) or isinstance(recorded_cid, bool) or recorded_cid <= 0:
        raise ReleaseIssueError(f"{lbl} lacks verified comment_id after execution")
    ver = find_trusted_marker_comment(comments, version, target, target_number, trusted_authors=trusted, recorded_comment_id=recorded_cid)
    if ver is None or ver.get("id") != recorded_cid:
        raise ReleaseIssueError(f"{lbl} release marker comment #{recorded_cid} missing or untrusted on final verification")


def _record_comment(repo: str, target: str, tnum: int, ver: str, ch: str, rurl: str, lang: str, outc: str, trusted: set[str], status: dict[str, Any], result: dict[str, Any], existing: dict[str, Any] | None, rec_cid: int | None) -> None:
    if existing is None:
        body = release_comment(ver, ch, rurl, lang, outc, target=target, target_number=tnum)
        posted = post_comment_and_verify(repo, target, tnum, ver, body, trusted, rec_cid)
        status.update({"commented": True, "comment_id": posted["id"], "comment_url": posted["url"], "comment_author": posted["author"], "commented_at": now_iso8601()})
    else:
        status.update({"commented": True, "comment_already_present": True})
        for sk, dk in (("id", "comment_id"), ("url", "comment_url"), ("author", "comment_author")):
            if existing.get(sk) not in (None, ""):
                status[dk] = existing[sk]
    result["comment_id"] = status.get("comment_id")
    result["comment_url"] = status.get("comment_url")


def collect_command(args: argparse.Namespace) -> None:
    content = read_json(args.content)
    if content.get("repository") != args.repo or content.get("version") != args.version:
        raise ReleaseIssueError("content snapshot does not match repository/version")
    prs = [fetch_pr(args.repo, n) for n in _release_pr_numbers(content)]
    cr = content.get("release") or {}
    prov = {k: cr.get(sk) for k, sk in (("release_id", "database_id"), ("tag_name", "tag_name"), ("release_url", "url")) if cr.get(sk) is not None}
    prov["observed_channel"] = "beta" if cr.get("is_prerelease") else ("stable" if cr.get("is_prerelease") is False else None)
    if content.get("body_sha256"):
        prov["body_sha256"] = content["body_sha256"]
    cands = build_candidates(
        args.repo, args.version, prs, provenance=prov,
        git_dir=getattr(args, "git_dir", None), release_ref=getattr(args, "release_ref", None),
        labeled_issue_numbers=fetch_open_labeled_issue_numbers(args.repo),
    )
    atomic_write_json(args.output, cands)
    print(json.dumps({"output": str(args.output), "prs": len(cands["prs"]), "ignored_prs": len(cands["ignored_prs"]), "candidates": len(cands["candidates"])}))


def validate_command(args: argparse.Namespace) -> None:
    cands, decs = read_json(args.candidates), read_json(args.decisions)
    dec_map = validate_decisions(cands, decs)
    print(json.dumps({"candidates": len(dec_map), "source_sha256": cands["source_sha256"], "decision_sha256": stable_hash(decs)}))


def plan_command(args: argparse.Namespace) -> None:
    actor = resolve_authenticated_actor()
    trusted = build_trusted_authors(args.repo, getattr(args, "trusted_author", None) or (), actor=actor)
    plan, _, _ = _prepare_plan(args, execute=False, trusted_authors=trusted)
    atomic_write_json(args.plan, plan)
    atomic_write_text(args.summary, render_summary(plan))
    print(json.dumps({"plan": str(args.plan), "summary": str(args.summary), "channel": plan["channel"], "counts": plan_counts(plan)}, ensure_ascii=False, indent=2))


def apply_command(args: argparse.Namespace) -> None:
    if not args.execute:
        if args.plan.exists() and read_json(args.plan).get("executed") is True:
            raise ReleaseIssueError("existing plan is already executed; preview refused so executed evidence is not overwritten")
        plan_command(args)
        return
    if args.release_json is not None:
        raise ReleaseIssueError("--release-json cannot be used with apply --execute")

    probe = subprocess.run(["git", "-C", str(args.state.resolve().parent), "rev-parse", "--show-toplevel"], capture_output=True, text=True, check=False)
    lock_base = Path(probe.stdout.strip()).resolve() if probe.returncode == 0 and probe.stdout.strip() else args.state.resolve().parent

    with acquire_python_version_writer(lock_base, args.version, "issue-apply"):
        trusted = build_trusted_authors(args.repo, getattr(args, "trusted_author", None) or (), actor=resolve_authenticated_actor())
        plan, decs, cands = _prepare_plan(args, execute=True, trusted_authors=trusted)
        dec_map = validate_decisions(cands, decs)
        src_sha, dec_sha = cands["source_sha256"], stable_hash(decs)

        if args.state.exists():
            ast = read_json(args.state)
            if ast.get("schema_version") != SCHEMA_VERSION or ast.get("repository") != args.repo or ast.get("version") != args.version:
                raise ReleaseIssueError("action state schema/release mismatch")
            if (ast.get("source_sha256") and ast["source_sha256"] != src_sha) or (ast.get("decision_sha256") and ast["decision_sha256"] != dec_sha) or not isinstance(ast.get("issues"), dict):
                raise ReleaseIssueError("action state snapshot or issue data invalid")
            ast.setdefault("prs", {})
            ast["source_sha256"], ast["decision_sha256"] = src_sha, dec_sha
        else:
            ast = {"schema_version": SCHEMA_VERSION, "repository": args.repo, "version": args.version, "source_sha256": src_sha, "decision_sha256": dec_sha, "issues": {}, "prs": {}}

        atomic_write_json(args.plan, plan)
        atomic_write_text(args.summary, render_summary(plan))

        for item in plan["items"]:
            inum = item["issue_number"]
            if item["resolution"] != "resolved":
                item["result"] = {"comment": "not_applicable", "close": "not_applicable"}
                continue
            st = ast["issues"].setdefault(str(inum), {})
            rec_cid = st.get("comment_id") if isinstance(st.get("comment_id"), int) else None
            issue = fetch_issue(args.repo, inum)
            if issue is None or str(issue.get("state") or "").lower() not in {"open", "closed"}:
                raise ReleaseIssueError(f"issue #{inum} invalid or resolved to PR")
            istate = str(issue["state"]).lower()
            existing = find_trusted_marker_comment(issue.get("comments") or [], args.version, "issue", inum, trusted_authors=trusted, recorded_comment_id=rec_cid)
            prev_closed = st.get("closed") is True
            if istate == "open" and not prev_closed and st.get("close_pending") is True:
                if was_closed_after_request_and_reopened(args.repo, inum, st.get("close_requested_at"), st.get("close_before_event_id")):
                    prev_closed = st["closed"] = True
                    st["close_pending"] = False
            close_need = (istate == "open") and not prev_closed
            if close_need and dec_map[inum].get("release_evidence") and FIXED_IN_NEXT_RELEASE not in (issue.get("labels") or []):
                item.update({
                    "category": UNRESOLVED_RELATED, "comment_needed": False, "close_needed": False,
                    "reason": f"执行前已移除 `{FIXED_IN_NEXT_RELEASE}` 标签，已保留开放",
                    "result": {"comment": "not_applicable", "close": "label_removed"},
                })
                continue
            res: dict[str, Any] = {
                "comment": "created" if existing is None else "already_present",
                "close": "reopened_after_release_close" if (istate == "open" and prev_closed) else ("closed" if close_need else "already_closed"),
            }
            closed_by_run = prev_closed and istate == "closed" and issue.get("state_reason") == RELEASE_CLOSE_REASON
            item["category"] = CLOSE_AND_NOTIFY if close_need or closed_by_run else NOTIFY_ONLY
            item["comment_needed"], item["close_needed"] = existing is None, close_need

            _record_comment(args.repo, "issue", inum, args.version, plan["channel"], plan["release"]["url"], dec_map[inum]["language"], dec_map[inum]["outcome"], trusted, st, res, existing, rec_cid)
            atomic_write_json(args.state, ast)

            if close_need:
                st["close_before_event_id"] = max((e["id"] for e in fetch_issue_events(args.repo, inum) if isinstance(e.get("id"), int) and not isinstance(e.get("id"), bool)), default=0)
                st["close_pending"], st["close_requested_at"] = True, now_iso8601()
                atomic_write_json(args.state, ast)
                run_command(["gh", "issue", "close", str(inum), "--repo", args.repo, "--reason", RELEASE_CLOSE_REASON])
                v_issue = fetch_issue(args.repo, inum)
                if v_issue is None or str(v_issue.get("state") or "").lower() != "closed" or str(v_issue.get("state_reason") or "").lower() != RELEASE_CLOSE_REASON:
                    raise ReleaseIssueError(f"issue #{inum} failed post-close verification (expected closed/completed)")
                st.update({"closed": True, "close_pending": False, "final_state": v_issue.get("state"), "state_reason": v_issue.get("state_reason"), "closed_at": now_iso8601()})
                res.update({"final_state": v_issue.get("state"), "state_reason": v_issue.get("state_reason")})
            else:
                st.update({"final_state": issue.get("state"), "state_reason": issue.get("state_reason"), ("already_closed" if istate == "closed" else "reopened_after_release_close"): True})
                res.update({"final_state": issue.get("state"), "state_reason": issue.get("state_reason")})
            atomic_write_json(args.state, ast)
            item["result"] = res

        for item in plan.get("pr_notifications") or []:
            pnum = item["pr_number"]
            pst = ast["prs"].setdefault(str(pnum), {})
            rec_pcid = pst.get("comment_id") if isinstance(pst.get("comment_id"), int) else None
            ex_pc = find_trusted_marker_comment(fetch_issue_comments(args.repo, pnum), args.version, "pr", pnum, trusted_authors=trusted, recorded_comment_id=rec_pcid)
            item["comment_needed"] = ex_pc is None
            pres: dict[str, Any] = {"comment": "created" if ex_pc is None else "already_present"}
            _record_comment(args.repo, "pr", pnum, args.version, plan["channel"], plan["release"]["url"], item["language"], "implemented", trusted, pst, pres, ex_pc, rec_pcid)
            item["result"] = pres
            atomic_write_json(args.state, ast)

        for item in plan["items"]:
            if item["category"] == UNRESOLVED_RELATED:
                continue
            inum = item["issue_number"]
            st = ast["issues"][str(inum)]
            ref = fetch_issue(args.repo, inum)
            if ref is None:
                raise ReleaseIssueError(f"issue #{inum} unavailable during final refresh")
            _verify_recorded_marker_comment(target="issue", target_number=inum, comments=ref.get("comments") or [], version=args.version, trusted=trusted, recorded_cid=st.get("comment_id"))
            st["final_state"], st["state_reason"] = ref.get("state"), ref.get("state_reason")
            item["result"]["final_state"], item["result"]["state_reason"] = ref.get("state"), ref.get("state_reason")
            if item["category"] == CLOSE_AND_NOTIFY and (str(ref.get("state") or "").lower() != "closed" or str(ref.get("state_reason") or "").lower() != RELEASE_CLOSE_REASON):
                raise ReleaseIssueError(f"issue #{inum} did not remain closed/completed on final verification")

        for item in plan.get("pr_notifications") or []:
            pnum = item["pr_number"]
            _verify_recorded_marker_comment(target="pr", target_number=pnum, comments=fetch_issue_comments(args.repo, pnum), version=args.version, trusted=trusted, recorded_cid=ast["prs"][str(pnum)].get("comment_id"))

        atomic_write_json(args.state, ast)
        plan.update({"executed": True, "executed_at": now_iso8601()})
        plan["plan_sha256"] = stable_hash(plan)
        atomic_write_json(args.plan, plan)
        atomic_write_text(args.summary, render_summary(plan))
        print(json.dumps({"plan": str(args.plan), "summary": str(args.summary), "state": str(args.state), "channel": plan["channel"], "counts": plan_counts(plan), "execute": True}, ensure_ascii=False, indent=2))


def issues_cli(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description="Collect, validate, plan, and apply release Issue follow-up.")
    sp = p.add_subparsers(dest="command", required=True)

    col = sp.add_parser("collect", help="collect issue candidates")
    for flag, kw in (("--repo", {"required": True}), ("--version", {"required": True}), ("--content", {"type": Path, "required": True}), ("--output", {"type": Path, "required": True}), ("--git-dir", {"type": Path}), ("--release-ref", {})):
        col.add_argument(flag, **kw)
    col.set_defaults(handler=collect_command)

    val = sp.add_parser("validate", help="validate evidence decisions")
    val.add_argument("--candidates", type=Path, required=True)
    val.add_argument("--decisions", type=Path, required=True)
    val.set_defaults(handler=validate_command)

    def add_plan_args(sub: argparse.ArgumentParser) -> None:
        for flag, kw in (
            ("--repo", {"required": True}), ("--version", {"required": True}), ("--channel", {"choices": ("beta", "stable")}),
            ("--candidates", {"type": Path, "required": True}), ("--decisions", {"type": Path, "required": True}),
            ("--plan", {"type": Path, "required": True}), ("--summary", {"type": Path, "required": True}),
            ("--release-json", {"type": Path}), ("--published-evidence", {"type": Path}), ("--notes-sync-state", {"type": Path}),
            ("--appcast-file", {"type": Path}), ("--promotion-transition", {"type": Path}), ("--trusted-author", {"action": "append", "default": []}),
        ):
            sub.add_argument(flag, **kw)
    pl = sp.add_parser("plan", help="generate frozen follow-up plan")
    add_plan_args(pl)
    pl.set_defaults(handler=plan_command)
    ap = sp.add_parser("apply", help="preview or apply frozen follow-up plan")
    add_plan_args(ap)
    ap.add_argument("--state", type=Path, required=True)
    ap.add_argument("--execute", action="store_true")
    ap.set_defaults(handler=apply_command)
    a = p.parse_args(argv)
    try:
        a.handler(a)
        return 0
    except (ReleaseIssueError, ReleaseLockError, OSError, subprocess.SubprocessError) as err:
        print(f"error: {err}", file=sys.stderr)
        return 1
