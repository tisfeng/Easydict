#!/usr/bin/env python3
"""Collect, plan, and apply Easydict release issue follow-up operations."""

from __future__ import annotations

import argparse
from contextlib import nullcontext
from copy import deepcopy
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
import tempfile
from typing import Any, Callable, Iterable
import xml.etree.ElementTree as ET

SCRIPT_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPT_DIR))
from release_lock import ReleaseLockError, acquire_python_version_writer  # noqa: E402
from release_notes import normalize_body  # noqa: E402
from release_pr_policy import classify_release_pr  # noqa: E402


SCHEMA_VERSION = 3
ASSOCIATIONS = {"fixes", "related", "rejected"}
RESOLUTIONS = {"resolved", "not_resolved", "not_applicable"}
OUTCOMES = {"fixed", "implemented", "not_applicable"}
LANGUAGES = {"en", "zh-Hans"}
CLOSE_AND_NOTIFY = "close_and_notify"
NOTIFY_ONLY = "notify_only"
UNRESOLVED_RELATED = "unresolved_related"
VISIBLE_CATEGORIES = (
    CLOSE_AND_NOTIFY,
    NOTIFY_ONLY,
    UNRESOLVED_RELATED,
)
SUMMARY_HEADINGS = {
    CLOSE_AND_NOTIFY: "关闭 issue 并已通知",
    NOTIFY_ONLY: "仅发通知",
    UNRESOLVED_RELATED: "未关闭的相关 issue",
}
ISSUE_URL_PATTERN = re.compile(
    r"https://github\.com/(?P<repo>[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)"
    r"/issues/(?P<number>\d+)(?:#issuecomment-\d+)?",
    re.IGNORECASE,
)
REPO_REFERENCE_PATTERN = re.compile(
    r"(?<![A-Za-z0-9_.-])"
    r"(?P<repo>[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)#(?P<number>\d+)\b"
)
LOCAL_REFERENCE_PATTERN = re.compile(r"(?<![A-Za-z0-9_./-])#(?P<number>\d+)\b")
LINKED_ISSUES_HEADING_PATTERN = re.compile(
    r"^##(?!#)[ \t]+"
    r"(?:关联[ \t]*Issues?|Linked[ \t]+Issues?)"
    r"(?:[ \t]*/[ \t]*(?:关联[ \t]*Issues?|Linked[ \t]+Issues?))?"
    r"[ \t]*$",
    re.IGNORECASE | re.MULTILINE,
)
SECOND_LEVEL_HEADING_PATTERN = re.compile(
    r"^##(?!#)[ \t]+.*$",
    re.MULTILINE,
)
SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
SPARKLE_SHORT_VERSION = f"{{{SPARKLE_NS}}}shortVersionString"
SPARKLE_CHANNEL = f"{{{SPARKLE_NS}}}channel"


class ReleaseIssueError(RuntimeError):
    """Raised when issue follow-up data is incomplete or unsafe."""


IssueLoader = Callable[[str, int], dict[str, Any] | None]


def now_iso8601() -> str:
    return datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")


def sha256_text(value: str) -> str:
    return hashlib.sha256(value.encode("utf-8")).hexdigest()


def run_command(command: list[str]) -> subprocess.CompletedProcess[str]:
    result = subprocess.run(
        command,
        check=False,
        capture_output=True,
        text=True,
    )
    if result.returncode != 0:
        detail = result.stderr.strip() or result.stdout.strip()
        raise ReleaseIssueError(f"command failed: {' '.join(command)}\n{detail}")
    return result


def run_json(command: list[str]) -> dict[str, Any]:
    result = run_command(command)
    try:
        payload = json.loads(result.stdout)
    except json.JSONDecodeError as error:
        raise ReleaseIssueError("command did not return valid JSON") from error
    if not isinstance(payload, dict):
        raise ReleaseIssueError("expected a JSON object")
    return payload


def run_json_items(command: list[str]) -> list[dict[str, Any]]:
    result = run_command(command)
    try:
        payload = json.loads(result.stdout)
    except json.JSONDecodeError as error:
        raise ReleaseIssueError("command did not return valid JSON") from error
    if not isinstance(payload, list):
        raise ReleaseIssueError("expected a JSON array")
    if payload and all(isinstance(item, list) for item in payload):
        flattened: list[Any] = []
        for page in payload:
            flattened.extend(page)
        payload = flattened
    if not all(isinstance(item, dict) for item in payload):
        raise ReleaseIssueError("expected an array of JSON objects")
    return payload


def read_json(path: Path) -> dict[str, Any]:
    try:
        payload = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        raise ReleaseIssueError(f"cannot read JSON file: {path}") from error
    if not isinstance(payload, dict):
        raise ReleaseIssueError(f"expected a JSON object: {path}")
    return payload


def atomic_write_text(path: Path, contents: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    descriptor, temporary_name = tempfile.mkstemp(
        prefix=f".{path.name}.",
        dir=path.parent,
        text=True,
    )
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
            handle.write(contents)
        os.replace(temporary_name, path)
    except Exception:
        try:
            os.unlink(temporary_name)
        except FileNotFoundError:
            pass
        raise


def atomic_write_json(path: Path, payload: dict[str, Any]) -> None:
    atomic_write_text(
        path,
        json.dumps(payload, ensure_ascii=False, indent=2, sort_keys=True) + "\n",
    )


def stable_hash(payload: dict[str, Any]) -> str:
    source = deepcopy(payload)
    for key in ("source_sha256", "decision_sha256", "plan_sha256"):
        source.pop(key, None)
    encoded = json.dumps(
        source,
        ensure_ascii=False,
        sort_keys=True,
        separators=(",", ":"),
    ).encode("utf-8")
    return hashlib.sha256(encoded).hexdigest()


def repository_matches(left: str, right: str) -> bool:
    return left.casefold() == right.casefold()


def line_context(text: str, offset: int) -> str:
    line_start = text.rfind("\n", 0, offset) + 1
    line_end = text.find("\n", offset)
    if line_end == -1:
        line_end = len(text)
    return text[line_start:line_end].strip()[:500]


def linked_issue_ranges(text: str) -> list[tuple[int, int]]:
    ranges: list[tuple[int, int]] = []
    for heading in LINKED_ISSUES_HEADING_PATTERN.finditer(text):
        next_heading = SECOND_LEVEL_HEADING_PATTERN.search(text, heading.end())
        ranges.append(
            (
                heading.end(),
                next_heading.start() if next_heading is not None else len(text),
            )
        )
    return ranges


def extract_text_references(
    text: str,
    repository: str,
    source: str,
) -> list[dict[str, Any]]:
    references: list[dict[str, Any]] = []
    occupied: list[tuple[int, int]] = []
    explicit_ranges = linked_issue_ranges(text) if source == "pr_body" else []

    def append_reference(
        repo: str,
        number: int,
        match: re.Match[str],
        kind: str,
    ) -> None:
        occupied.append(match.span())
        if not repository_matches(repo, repository):
            return
        if any(start <= match.start() < end for start, end in explicit_ranges):
            kind = "linked_issue"
        references.append(
            {
                "issue_number": number,
                "source": source,
                "kind": kind,
                "reference": match.group(0),
                "context": line_context(text, match.start()),
            }
        )

    for match in ISSUE_URL_PATTERN.finditer(text):
        append_reference(
            match.group("repo"),
            int(match.group("number")),
            match,
            "issue_url",
        )
    for match in REPO_REFERENCE_PATTERN.finditer(text):
        if any(start <= match.start() < end for start, end in occupied):
            continue
        append_reference(
            match.group("repo"),
            int(match.group("number")),
            match,
            "repository_number",
        )
    for match in LOCAL_REFERENCE_PATTERN.finditer(text):
        if any(start <= match.start() < end for start, end in occupied):
            continue
        append_reference(
            repository,
            int(match.group("number")),
            match,
            "local_number",
        )
    return references


def deduplicate_references(
    references: Iterable[dict[str, Any]],
) -> list[dict[str, Any]]:
    result: list[dict[str, Any]] = []
    seen: set[tuple[Any, ...]] = set()
    for reference in references:
        key = (
            reference.get("pr_number"),
            reference.get("issue_number"),
            reference.get("source"),
            reference.get("kind"),
            reference.get("reference"),
            reference.get("context"),
        )
        if key in seen:
            continue
        seen.add(key)
        result.append(reference)
    return result


def fetch_issue_comments(repository: str, number: int) -> list[dict[str, Any]]:
    """Fetch paginated REST comments (uniform for both Issues and PRs)."""
    comments = run_json_items(
        [
            "gh",
            "api",
            "--paginate",
            "--slurp",
            f"repos/{repository}/issues/{number}/comments?per_page=100",
        ]
    )
    return [
        {
            "id": comment.get("id"),
            "author": (comment.get("user") or {}).get("login"),
            "body": comment.get("body") or "",
            "created_at": comment.get("created_at"),
            "updated_at": comment.get("updated_at"),
            "url": comment.get("html_url"),
        }
        for comment in comments
    ]


def fetch_issue_events(repository: str, number: int) -> list[dict[str, Any]]:
    """Fetch paginated REST issue timeline/events to disambiguate ambiguous closes."""
    return run_json_items(
        [
            "gh",
            "api",
            "--paginate",
            "--slurp",
            f"repos/{repository}/issues/{number}/events?per_page=100",
        ]
    )


def _parse_iso_utc(value: Any) -> datetime | None:
    if not isinstance(value, str) or not value.strip():
        return None
    try:
        parsed = datetime.fromisoformat(value.strip().replace("Z", "+00:00"))
    except ValueError:
        return None
    if parsed.tzinfo is None:
        return parsed.replace(tzinfo=timezone.utc)
    return parsed.astimezone(timezone.utc)


def was_closed_after_request_and_reopened(
    repository: str,
    number: int,
    requested_at: str | None,
    before_event_id: int | None = None,
) -> bool:
    events = fetch_issue_events(repository, number)
    has_cursor = isinstance(before_event_id, int) and not isinstance(before_event_id, bool)
    req_dt = None if has_cursor else _parse_iso_utc(requested_at)
    req_second = req_dt.replace(microsecond=0) if req_dt is not None else None
    saw_release_close = False
    saw_ambiguous_close = False
    for event in events:
        if has_cursor:
            eid = event.get("id")
            if not isinstance(eid, int) or isinstance(eid, bool) or eid <= before_event_id:
                continue
        kind = str(event.get("event") or "").lower()
        if kind == "closed":
            if has_cursor:
                saw_release_close = True
            else:
                ev_dt = _parse_iso_utc(event.get("created_at"))
                if req_dt is not None and ev_dt is not None:
                    if ev_dt > req_dt:
                        saw_release_close = True
                    elif ev_dt >= req_second:
                        saw_ambiguous_close = True
        elif kind == "reopened":
            if saw_release_close:
                return True
            if saw_ambiguous_close:
                raise ReleaseIssueError(
                    f"issue #{number} has ambiguous same-second close/reopen around {requested_at}; resolve manually"
                )
    return False


def fetch_pr(repository: str, number: int) -> dict[str, Any]:
    pr = run_json(
        [
            "gh",
            "pr",
            "view",
            str(number),
            "--repo",
            repository,
            "--json",
            "number,title,body,mergedAt,mergeCommit,url,author,closingIssuesReferences,commits,files",
        ]
    )
    pr["comments"] = fetch_issue_comments(repository, number)
    return pr


def pr_references(repository: str, pr: dict[str, Any]) -> list[dict[str, Any]]:
    references: list[dict[str, Any]] = []
    for closing in pr.get("closingIssuesReferences") or []:
        if not isinstance(closing, dict):
            continue
        closing_repository = closing.get("repository") or {}
        owner = closing_repository.get("owner") or {}
        full_name = f"{owner.get('login')}/{closing_repository.get('name')}"
        if not repository_matches(full_name, repository):
            continue
        number = closing.get("number")
        if isinstance(number, int):
            references.append(
                {
                    "issue_number": number,
                    "source": "github_closing_reference",
                    "kind": "closing_reference",
                    "reference": closing.get("url"),
                    "context": "GitHub closingIssuesReferences",
                }
            )
    body = pr.get("body") or ""
    if isinstance(body, str):
        references.extend(extract_text_references(body, repository, "pr_body"))
    for commit in pr.get("commits") or []:
        if not isinstance(commit, dict):
            continue
        message = "\n".join(
            part
            for part in (commit.get("messageHeadline"), commit.get("messageBody"))
            if isinstance(part, str) and part
        )
        references.extend(
            extract_text_references(message, repository, "commit_message")
        )
    return deduplicate_references(references)


def fetch_issue(repository: str, number: int) -> dict[str, Any] | None:
    issue = run_json(["gh", "api", f"repos/{repository}/issues/{number}"])
    if "pull_request" in issue:
        return None
    return {
        "number": number,
        "title": issue.get("title"),
        "body": issue.get("body") or "",
        "state": issue.get("state"),
        "state_reason": issue.get("state_reason"),
        "url": issue.get("html_url"),
        "created_at": issue.get("created_at"),
        "updated_at": issue.get("updated_at"),
        "closed_at": issue.get("closed_at"),
        "labels": [
            label.get("name")
            for label in issue.get("labels") or []
            if isinstance(label, dict) and isinstance(label.get("name"), str)
        ],
        "comments": fetch_issue_comments(repository, number),
    }


def release_pr_numbers(content: dict[str, Any]) -> list[int]:
    entries = content.get("entries")
    direct_commits = content.get("direct_commits") or []
    if not isinstance(entries, list):
        raise ReleaseIssueError("release content has no entries")
    if not entries and not direct_commits:
        raise ReleaseIssueError("release content has neither PR entries nor direct commits")
    repository = str(content.get("repository") or "")
    numbers: list[int] = []
    for entry in entries:
        number = entry.get("pr_number") if isinstance(entry, dict) else None
        if not isinstance(number, int):
            raise ReleaseIssueError("release content contains an invalid PR number")
        pr_url = entry.get("pr_url") if isinstance(entry, dict) else None
        if (
            repository
            and isinstance(pr_url, str)
            and f"github.com/{repository.lower()}/pull/{number}" not in pr_url.lower()
        ):
            raise ReleaseIssueError(
                f"release content PR #{number} URL ({pr_url}) does not match {repository}"
            )
        numbers.append(number)
    if len(numbers) != len(set(numbers)):
        raise ReleaseIssueError("release content contains duplicate PR numbers")
    return numbers


def verify_pr_git_ancestry(
    git_dir: Path,
    release_ref: str,
    pr: dict[str, Any],
) -> None:
    merge_commit = (pr.get("mergeCommit") or {}).get("oid") if isinstance(pr.get("mergeCommit"), dict) else None
    if not isinstance(merge_commit, str) or not merge_commit:
        raise ReleaseIssueError(
            f"release PR #{pr.get('number')} lacks mergeCommit.oid for release ancestry verification"
        )
    ref_probe = subprocess.run(
        ["git", "-C", str(git_dir), "rev-parse", "--verify", "--quiet", f"{release_ref}^{{commit}}"],
        capture_output=True,
        text=True,
        check=False,
    )
    if ref_probe.returncode != 0:
        raise ReleaseIssueError(f"release ref {release_ref!r} is unavailable in {git_dir}")
    commit_probe = subprocess.run(
        ["git", "-C", str(git_dir), "cat-file", "-t", merge_commit],
        capture_output=True,
        text=True,
        check=False,
    )
    if commit_probe.returncode != 0:
        raise ReleaseIssueError(
            f"PR #{pr.get('number')} merge commit {merge_commit} is missing in {git_dir}; unshallow repository"
        )
    anc = subprocess.run(
        ["git", "-C", str(git_dir), "merge-base", "--is-ancestor", merge_commit, ref_probe.stdout.strip()],
        capture_output=True,
        text=True,
        check=False,
    )
    if anc.returncode != 0:
        raise ReleaseIssueError(
            f"PR #{pr.get('number')} merge commit {merge_commit} is not an ancestor of {release_ref}"
        )


def build_candidates(
    repository: str,
    version: str,
    prs: list[dict[str, Any]],
    issue_loader: IssueLoader = fetch_issue,
    *,
    provenance: dict[str, Any] | None = None,
    git_dir: Path | None = None,
    release_ref: str | None = None,
) -> dict[str, Any]:
    candidates: dict[int, dict[str, Any]] = {}
    normalized_prs: list[dict[str, Any]] = []
    for pr in prs:
        number = pr.get("number")
        if not isinstance(number, int):
            raise ReleaseIssueError("PR payload is missing its number")
        if not isinstance(pr.get("mergedAt"), str) or not pr.get("mergedAt"):
            raise ReleaseIssueError(f"release PR #{number} is not merged")
        pr_url = pr.get("url")
        if isinstance(pr_url, str) and f"github.com/{repository.lower()}/pull/{number}" not in pr_url.lower():
            raise ReleaseIssueError(
                f"release PR #{number} URL ({pr_url}) does not match {repository}"
            )
        if git_dir is not None and release_ref is not None:
            verify_pr_git_ancestry(git_dir, release_ref, pr)
        classification = classify_release_pr(pr)
        references = (
            pr_references(repository, pr)
            if classification["decision"] == "included"
            else []
        )
        normalized_prs.append(
            {
                "number": number,
                "title": pr.get("title"),
                "body": pr.get("body") or "",
                "merged_at": pr.get("mergedAt"),
                "merge_commit": (pr.get("mergeCommit") or {}).get("oid")
                if isinstance(pr.get("mergeCommit"), dict)
                else None,
                "url": pr.get("url"),
                "author": pr.get("author"),
                "comments": pr.get("comments") or [],
                "commits": pr.get("commits") or [],
                "files": pr.get("files") or [],
                "references": references,
                "release_decision": classification["decision"],
                "release_decision_reason": classification["reason"],
            }
        )
        for reference in references:
            issue_number = reference["issue_number"]
            candidate = candidates.setdefault(
                issue_number,
                {
                    "issue_number": issue_number,
                    "source_prs": [],
                    "references": [],
                },
            )
            if number not in candidate["source_prs"]:
                candidate["source_prs"].append(number)
            candidate["references"].append({**reference, "pr_number": number})

    resolved_candidates: list[dict[str, Any]] = []
    for issue_number in sorted(candidates):
        issue = issue_loader(repository, issue_number)
        if issue is None:
            continue
        candidate = candidates[issue_number]
        candidate["references"] = deduplicate_references(candidate["references"])
        candidate["issue"] = issue
        resolved_candidates.append(candidate)

    payload: dict[str, Any] = {
        "schema_version": SCHEMA_VERSION,
        "repository": repository,
        "version": version,
        "generated_at": now_iso8601(),
        "prs": normalized_prs,
        "candidates": resolved_candidates,
        "ignored_prs": [
            {
                "number": pr["number"],
                "url": pr.get("url"),
                "title": pr.get("title"),
                "reason": pr["release_decision_reason"],
            }
            for pr in normalized_prs
            if pr["release_decision"] == "ignored"
        ],
    }
    if provenance is not None:
        payload["provenance"] = provenance
    payload["source_sha256"] = stable_hash(payload)
    return payload


def collect_command(args: argparse.Namespace) -> None:
    content = read_json(args.content)
    if content.get("repository") != args.repo or content.get("version") != args.version:
        raise ReleaseIssueError("release content does not match repository/version")
    if content.get("source_sha256") != stable_hash(content):
        raise ReleaseIssueError("release content failed its integrity check")
    pr_numbers = release_pr_numbers(content)
    prs = [fetch_pr(args.repo, number) for number in pr_numbers]
    release_meta = content.get("release") or {}
    provenance = {
        "content_sha256": content.get("source_sha256"),
        "release_id": release_meta.get("database_id"),
        "body_sha256": content.get("body_sha256"),
        "version_commit": content.get("version_commit"),
        "expected_pr_numbers": pr_numbers,
        "direct_commits": content.get("direct_commits") or [],
    }
    payload = build_candidates(
        args.repo,
        args.version,
        prs,
        provenance=provenance,
        git_dir=getattr(args, "git_dir", None),
        release_ref=getattr(args, "release_ref", None),
    )
    atomic_write_json(args.output, payload)
    print(
        json.dumps(
            {
                "output": str(args.output),
                "prs": len(prs),
                "candidates": len(payload["candidates"]),
            }
        )
    )


def validate_evidence(
    evidence: Any,
    context: str,
    *,
    required: bool,
) -> list[dict[str, str]]:
    if not isinstance(evidence, list):
        raise ReleaseIssueError(f"{context} evidence must be an array")
    if required and not evidence:
        raise ReleaseIssueError(f"{context} needs explicit evidence")
    normalized: list[dict[str, str]] = []
    for item in evidence:
        if not isinstance(item, dict):
            raise ReleaseIssueError(f"{context} evidence must be objects")
        url = item.get("url")
        summary = item.get("summary")
        if (
            not isinstance(url, str)
            or not url.startswith("https://github.com/")
            or not isinstance(summary, str)
            or not summary.strip()
        ):
            raise ReleaseIssueError(
                f"{context} evidence needs a GitHub URL and summary"
            )
        normalized.append({"url": url, "summary": summary.strip()})
    return normalized


def validate_decisions(
    candidates: dict[str, Any],
    decisions: dict[str, Any],
) -> dict[int, dict[str, Any]]:
    if candidates.get("schema_version") != SCHEMA_VERSION:
        raise ReleaseIssueError("unsupported candidate schema version")
    if candidates.get("source_sha256") != stable_hash(candidates):
        raise ReleaseIssueError("candidate source failed its integrity check")
    if decisions.get("schema_version") != SCHEMA_VERSION:
        raise ReleaseIssueError("unsupported decision schema version")
    if decisions.get("source_sha256") != candidates.get("source_sha256"):
        raise ReleaseIssueError("decisions do not match the candidate snapshot")

    candidate_map = {
        candidate.get("issue_number"): candidate
        for candidate in candidates.get("candidates") or []
        if isinstance(candidate, dict)
    }
    decision_map: dict[int, dict[str, Any]] = {}
    for decision in decisions.get("decisions") or []:
        if not isinstance(decision, dict):
            raise ReleaseIssueError("decision must be an object")
        issue_number = decision.get("issue_number")
        if not isinstance(issue_number, int) or issue_number not in candidate_map:
            raise ReleaseIssueError(f"decision contains unknown issue: {issue_number}")
        if issue_number in decision_map:
            raise ReleaseIssueError(f"duplicate issue decision: #{issue_number}")

        allowed_prs = set(candidate_map[issue_number].get("source_prs") or [])
        source_prs = decision.get("source_prs")
        if not isinstance(source_prs, list) or set(source_prs) != allowed_prs:
            raise ReleaseIssueError(f"invalid source_prs for issue #{issue_number}")

        associations = decision.get("associations")
        if not isinstance(associations, list):
            raise ReleaseIssueError(f"issue #{issue_number} needs associations")
        association_map: dict[int, dict[str, Any]] = {}
        for association in associations:
            if not isinstance(association, dict):
                raise ReleaseIssueError(
                    f"issue #{issue_number} association must be an object"
                )
            pr_number = association.get("pr_number")
            relationship = association.get("relationship")
            if not isinstance(pr_number, int) or pr_number not in allowed_prs:
                raise ReleaseIssueError(
                    f"issue #{issue_number} association contains an unknown PR"
                )
            if pr_number in association_map:
                raise ReleaseIssueError(
                    f"issue #{issue_number} has duplicate PR association #{pr_number}"
                )
            if relationship not in ASSOCIATIONS:
                raise ReleaseIssueError(
                    f"issue #{issue_number} has an invalid PR relationship"
                )
            validate_evidence(
                association.get("evidence"),
                f"issue #{issue_number} PR #{pr_number}",
                required=True,
            )
            association_map[pr_number] = association
        if set(association_map) != allowed_prs:
            raise ReleaseIssueError(
                f"issue #{issue_number} associations must cover every source PR"
            )

        fixing_prs = [
            number
            for number, association in association_map.items()
            if association.get("relationship") == "fixes"
        ]
        resolution = decision.get("resolution")
        outcome = decision.get("outcome")
        language = decision.get("language")
        if resolution not in RESOLUTIONS or outcome not in OUTCOMES:
            raise ReleaseIssueError(
                f"issue #{issue_number} has an invalid resolution/outcome"
            )
        if language not in LANGUAGES:
            raise ReleaseIssueError(f"issue #{issue_number} has an invalid language")

        negative_evidence = validate_evidence(
            decision.get("negative_evidence"),
            f"issue #{issue_number} negative",
            required=resolution == "not_resolved",
        )
        if fixing_prs:
            if resolution not in {"resolved", "not_resolved"}:
                raise ReleaseIssueError(
                    f"issue #{issue_number} fixing PRs require a resolution"
                )
            if outcome not in {"fixed", "implemented"}:
                raise ReleaseIssueError(
                    f"issue #{issue_number} fixing PRs require an outcome"
                )
            if resolution == "resolved" and negative_evidence:
                raise ReleaseIssueError(
                    f"issue #{issue_number} cannot be resolved with negative evidence"
                )
        else:
            if resolution != "not_applicable" or outcome != "not_applicable":
                raise ReleaseIssueError(
                    f"issue #{issue_number} without fixing PRs must be not_applicable"
                )
            if negative_evidence:
                raise ReleaseIssueError(
                    f"issue #{issue_number} without fixing PRs cannot use negative evidence"
                )

        reason = decision.get("reason")
        if not isinstance(reason, str) or not reason.strip():
            raise ReleaseIssueError(f"issue #{issue_number} needs a reason")
        decision_map[issue_number] = decision

    if set(decision_map) != set(candidate_map):
        missing = sorted(set(candidate_map) - set(decision_map))
        extra = sorted(set(decision_map) - set(candidate_map))
        raise ReleaseIssueError(
            f"decisions must cover every candidate; missing={missing}, extra={extra}"
        )
    return decision_map


def validate_command(args: argparse.Namespace) -> None:
    candidates = read_json(args.candidates)
    decisions = read_json(args.decisions)
    decision_map = validate_decisions(candidates, decisions)
    counts = {relationship: 0 for relationship in ASSOCIATIONS}
    for decision in decision_map.values():
        for association in decision["associations"]:
            counts[association["relationship"]] += 1
    print(json.dumps({"valid": True, "issues": len(decision_map), **counts}))


def load_published_release(
    repository: str,
    version: str,
    input_json: Path | None = None,
) -> dict[str, Any]:
    release = (
        read_json(input_json)
        if input_json is not None
        else run_json(
            [
                "gh",
                "release",
                "view",
                version,
                "--repo",
                repository,
                "--json",
                "databaseId,isDraft,isPrerelease,tagName,url,name,body",
            ]
        )
    )
    if release.get("tagName") != version or release.get("isDraft") is not False:
        raise ReleaseIssueError("release is not published for the requested version")
    if not isinstance(release.get("isPrerelease"), bool):
        raise ReleaseIssueError("release prerelease state is missing")
    url = release.get("url")
    if not isinstance(url, str) or not url:
        raise ReleaseIssueError("published release URL is missing")
    if input_json is None:
        expected_url = f"https://github.com/{repository.lower()}/releases/tag/{version.lower()}"
        if url.rstrip("/").lower() != expected_url:
            raise ReleaseIssueError(
                f"published release URL ({url}) does not match expected tag URL for {repository}@{version}"
            )
    body = release.get("body")
    body_sha = sha256_text(normalize_body(body)) if isinstance(body, str) and body.strip() else None
    db_id = release.get("databaseId")
    valid_db_id = db_id if isinstance(db_id, int) and not isinstance(db_id, bool) and db_id > 0 else None
    if input_json is None and valid_db_id is None:
        raise ReleaseIssueError("live GitHub Release is missing a positive numeric databaseId")
    if input_json is None and body_sha is None:
        raise ReleaseIssueError("live GitHub Release body is empty")
    return {
        "database_id": valid_db_id,
        "tag_name": version,
        "url": url,
        "name": release.get("name"),
        "channel": "beta" if release["isPrerelease"] else "stable",
        "body_sha256": body_sha,
    }


def _env_previous_beta_matches(path: Path, version: str) -> bool:
    try:
        text = path.read_text(encoding="utf-8")
    except OSError:
        return False
    for line in text.splitlines():
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, raw = line.split("=", 1)
        if k.strip() == "RELEASE_PREVIOUS_BETA_VERSION":
            try:
                val = shlex.split(raw)[0]
            except (ValueError, IndexError):
                continue
            if val == version:
                return True
    return False


def has_verified_beta_promotion_evidence(
    repository: str,
    version: str,
    *,
    appcast_file: Path | None = None,
    promotion_transition: Path | None = None,
    state_root: Path | None = None,
) -> bool:
    """Confirm positive evidence that an older beta was promoted to stable."""
    if promotion_transition is not None and promotion_transition.is_file():
        if _env_previous_beta_matches(promotion_transition, version):
            return True

    if state_root is not None and state_root.is_dir():
        for env_file in state_root.glob("*/state/channel-transition.env"):
            if _env_previous_beta_matches(env_file, version):
                return True

    xml_bytes: bytes | None = None
    if appcast_file is not None and appcast_file.is_file():
        xml_bytes = appcast_file.read_bytes()
    else:
        probe = subprocess.run(
            ["gh", "api", "-H", "Accept: application/vnd.github.raw+json", f"repos/{repository}/contents/appcast.xml?ref=main"],
            capture_output=True,
            check=False,
        )
        if probe.returncode == 0 and probe.stdout:
            xml_bytes = probe.stdout

    if xml_bytes:
        try:
            root = ET.fromstring(xml_bytes)
            for item in root.findall("./channel/item"):
                if (item.findtext(SPARKLE_SHORT_VERSION) or "").strip() == version:
                    channel_el = item.find(SPARKLE_CHANNEL)
                    if channel_el is None or (channel_el.text or "").strip().lower() != "beta":
                        return True
        except ET.ParseError:
            return False
    return False


def verify_release_provenance(
    repository: str,
    version: str,
    candidates: dict[str, Any],
    release: dict[str, Any],
    *,
    requested_channel: str | None = None,
    published_evidence_path: Path | None = None,
    notes_sync_state_path: Path | None = None,
    appcast_file: Path | None = None,
    promotion_transition: Path | None = None,
    state_root: Path | None = None,
    execute: bool = False,
) -> str:
    """Verify release provenance and channel transitions; return initial_channel."""
    observed_channel = release["channel"]
    approved_body_shas: set[str] = set()
    pub_initial: str | None = None
    cand_initial: str | None = None

    if published_evidence_path is not None and published_evidence_path.is_file():
        pub = read_json(published_evidence_path)
        if pub.get("repository") != repository or pub.get("version") != version:
            raise ReleaseIssueError("published-release evidence belongs to another repository/version")
        pub_rid = pub.get("release_id")
        if not isinstance(pub_rid, int) or isinstance(pub_rid, bool) or pub_rid <= 0:
            raise ReleaseIssueError("published-release evidence lacks valid release_id")
        if release.get("database_id") != pub_rid:
            raise ReleaseIssueError(
                f"live GitHub Release ID ({release.get('database_id')}) differs from published evidence ({pub_rid})"
            )
        if isinstance(pub.get("initial_channel"), str) and pub["initial_channel"] in {"beta", "stable"}:
            pub_initial = pub["initial_channel"]
        for k in ("body_sha256", "release_notes_sha256"):
            if isinstance(pub.get(k), str) and pub[k]:
                approved_body_shas.add(pub[k])

    provenance = candidates.get("provenance")
    if isinstance(provenance, dict):
        cand_rid = provenance.get("release_id")
        cand_has_valid_rid = isinstance(cand_rid, int) and not isinstance(cand_rid, bool) and cand_rid > 0
        if cand_has_valid_rid and release.get("database_id") != cand_rid:
            raise ReleaseIssueError(
                f"live GitHub Release ID ({release.get('database_id')}) differs from candidate snapshot ({cand_rid})"
            )
        raw_cand_initial = provenance.get("initial_channel")
        if isinstance(raw_cand_initial, str) and raw_cand_initial in {"beta", "stable"}:
            cand_initial = raw_cand_initial
        if isinstance(provenance.get("body_sha256"), str) and provenance["body_sha256"]:
            if not cand_has_valid_rid:
                raise ReleaseIssueError(
                    "candidate provenance carries body_sha256 without a positive numeric release_id"
                )
            approved_body_shas.add(provenance["body_sha256"])

    if pub_initial is not None and cand_initial is not None and pub_initial != cand_initial:
        raise ReleaseIssueError(
            f"published evidence initial_channel ({pub_initial}) conflicts with candidate provenance ({cand_initial})"
        )
    initial_channel = pub_initial or cand_initial or requested_channel or observed_channel

    if notes_sync_state_path is not None and notes_sync_state_path.is_file():
        sync_state = read_json(notes_sync_state_path)
        sync_repo = sync_state.get("repo") or sync_state.get("repository")
        sync_rid = sync_state.get("release_id")
        if (
            sync_repo == repository
            and sync_state.get("version") == version
            and isinstance(sync_rid, int)
            and not isinstance(sync_rid, bool)
            and sync_rid == release.get("database_id")
            and sync_state.get("status") == "completed"
            and isinstance(sync_state.get("after_body_sha256"), str)
            and sync_state["after_body_sha256"]
        ):
            approved_body_shas.add(sync_state["after_body_sha256"])
        elif (
            sync_state.get("version") == version
            and sync_state.get("status") == "completed"
        ):
            raise ReleaseIssueError(
                "notes-sync completion state does not match repository, version, or Release ID"
            )

    if execute:
        live_rid = release.get("database_id")
        if not isinstance(live_rid, int) or isinstance(live_rid, bool) or live_rid <= 0:
            raise ReleaseIssueError("execute requires a positive verified GitHub Release ID")
        if not release.get("body_sha256"):
            raise ReleaseIssueError("execute requires a non-empty verified GitHub Release body digest")
        if not approved_body_shas:
            raise ReleaseIssueError(
                "execute requires frozen release-notes provenance or verified sync-notes digest"
            )
        if release["body_sha256"] not in approved_body_shas:
            raise ReleaseIssueError(
                "live GitHub Release body digest does not match verified release notes or completed sync-notes state"
            )

    if initial_channel == "stable" and observed_channel == "beta":
        raise ReleaseIssueError("cannot downgrade verified stable release to beta")
    if initial_channel == "beta" and observed_channel == "stable":
        if not has_verified_beta_promotion_evidence(
            repository,
            version,
            appcast_file=appcast_file,
            promotion_transition=promotion_transition,
            state_root=state_root,
        ):
            raise ReleaseIssueError(
                "beta release appears as stable without verified promotion evidence"
            )
    elif requested_channel is not None and requested_channel != observed_channel:
        raise ReleaseIssueError("requested channel does not match the published Release")

    return initial_channel


def resolve_authenticated_actor() -> str | None:
    probe = subprocess.run(
        ["gh", "api", "user", "--jq", ".login"],
        capture_output=True,
        text=True,
        check=False,
    )
    if probe.returncode == 0 and probe.stdout.strip():
        return probe.stdout.strip()
    return None


def build_trusted_authors(
    repository: str,
    extra: Iterable[str] = (),
    actor: str | None = None,
) -> set[str]:
    authors: set[str] = set()
    if "/" in repository:
        owner = repository.split("/", 1)[0].strip()
        if owner:
            authors.add(owner.casefold())
    if actor:
        authors.add(actor.strip().casefold())
    for item in extra:
        if item and item.strip():
            authors.add(item.strip().casefold())
    return authors


def marker_for(
    version: str,
    target: str = "issue",
    target_number: int | None = None,
) -> str:
    if target_number is None:
        return f"<!-- easydict-release-notification:{version} -->"
    return (
        f"<!-- easydict-release-notification:{version}:"
        f"{target}:{target_number} -->"
    )


def comment_has_standalone_marker(body: str, marker: str) -> bool:
    return any(line.strip() == marker for line in body.splitlines())


def find_marker_comment(
    comments: list[dict[str, Any]],
    marker: str,
    *,
    trusted_authors: set[str] | None = None,
    recorded_comment_id: int | None = None,
) -> dict[str, Any] | None:
    for comment in comments:
        body = comment.get("body") or ""
        if not comment_has_standalone_marker(body, marker):
            continue
        if trusted_authors is not None:
            author = str(comment.get("author") or "").strip().casefold()
            cid = comment.get("id")
            if author not in trusted_authors and (recorded_comment_id is None or cid != recorded_comment_id):
                continue
        return comment
    return None


def find_trusted_marker_comment(
    comments: list[dict[str, Any]],
    version: str,
    target: str,
    target_number: int,
    *,
    trusted_authors: set[str] | None = None,
    recorded_comment_id: int | None = None,
) -> dict[str, Any] | None:
    exact = find_marker_comment(
        comments,
        marker_for(version, target, target_number),
        trusted_authors=trusted_authors,
        recorded_comment_id=recorded_comment_id,
    )
    if exact is not None:
        return exact
    return find_marker_comment(
        comments,
        marker_for(version),
        trusted_authors=trusted_authors,
        recorded_comment_id=recorded_comment_id,
    )


def marker_present(
    comments: list[dict[str, Any]],
    version: str,
    target: str,
    target_number: int,
    *,
    trusted_authors: set[str] | None = None,
    recorded_comment_id: int | None = None,
) -> bool:
    return (
        find_trusted_marker_comment(
            comments,
            version,
            target,
            target_number,
            trusted_authors=trusted_authors,
            recorded_comment_id=recorded_comment_id,
        )
        is not None
    )


def release_comment(
    version: str,
    channel: str,
    release_url: str,
    language: str,
    outcome: str,
    *,
    target: str = "issue",
    target_number: int | None = None,
) -> str:
    marker = marker_for(version, target, target_number)
    if language == "zh-Hans":
        if target == "pr":
            opening = f"该变更已在 Easydict {version} 中发布。"
        else:
            opening = (
                f"该问题已在 Easydict {version} 中修复。"
                if outcome == "fixed"
                else f"该功能已在 Easydict {version} 中实现。"
            )
        if channel == "beta":
            opening = opening.replace(f"{version}", f"{version} Beta 版本")
            instruction = (
                "请更新至最新版本。若要接收 Beta 更新，请前往 Easydict 设置 → 通用，"
                "开启“包括 Beta 版本”。"
            )
        else:
            instruction = "请更新至最新版本。"
    else:
        if target == "pr":
            opening = f"This change has been released in Easydict {version}"
            if channel == "beta":
                opening += " beta"
            opening += "."
        else:
            verb = "fixed" if outcome == "fixed" else "implemented"
            suffix = " beta" if channel == "beta" else ""
            opening = f"This issue has been {verb} in Easydict {version}{suffix}."
        if channel == "beta":
            instruction = (
                "Please update to the latest version. To receive beta updates, open "
                "Easydict Settings → General and enable “Include Beta versions”."
            )
        else:
            instruction = "Please update to the latest version."
    return f"{opening}\n\n{instruction}\n\n{release_url}\n\n{marker}"


def pr_links(
    decision: dict[str, Any],
    pr_map: dict[int, dict[str, Any]],
) -> list[dict[str, Any]]:
    links: list[dict[str, Any]] = []
    for association in decision["associations"]:
        if association["relationship"] == "rejected":
            continue
        number = association["pr_number"]
        pr = pr_map[number]
        links.append(
            {
                "number": number,
                "url": pr.get("url"),
                "title": pr.get("title"),
                "relationship": association["relationship"],
            }
        )
    return links


def build_plan(
    candidates: dict[str, Any],
    decisions: dict[str, Any],
    release: dict[str, Any],
    issue_loader: IssueLoader | None = None,
    *,
    trusted_authors: set[str] | None = None,
    initial_channel: str | None = None,
) -> dict[str, Any]:
    if issue_loader is None:
        issue_loader = fetch_issue
    decision_map = validate_decisions(candidates, decisions)
    repository = candidates.get("repository")
    version = candidates.get("version")
    if not isinstance(repository, str) or not isinstance(version, str):
        raise ReleaseIssueError("candidate repository/version is missing")
    effective_trusted = trusted_authors if trusted_authors is not None else build_trusted_authors(repository)
    pr_map = {
        pr.get("number"): pr
        for pr in candidates.get("prs") or []
        if isinstance(pr, dict) and isinstance(pr.get("number"), int)
    }
    items: list[dict[str, Any]] = []
    audit: list[dict[str, Any]] = []
    effective_prs: set[int] = set()

    for issue_number in sorted(decision_map):
        decision = decision_map[issue_number]
        issue = issue_loader(repository, issue_number)
        if issue is None:
            raise ReleaseIssueError(f"issue #{issue_number} resolved to a pull request")
        associations = decision["associations"]
        fixing = [item for item in associations if item["relationship"] == "fixes"]
        related = [item for item in associations if item["relationship"] == "related"]
        rejected = [item for item in associations if item["relationship"] == "rejected"]
        effective_prs.update(
            association["pr_number"]
            for association in associations
            if association["relationship"] in {"fixes", "related"}
        )
        for association in rejected:
            pr_number = association["pr_number"]
            audit.append(
                {
                    "issue_number": issue_number,
                    "issue_url": issue.get("url"),
                    "pr_number": pr_number,
                    "pr_url": pr_map[pr_number].get("url"),
                    "relationship": "rejected",
                    "evidence": association["evidence"],
                }
            )

        if not fixing and not related:
            continue
        resolved = bool(fixing) and decision["resolution"] == "resolved"
        state = str(issue.get("state") or "").lower()
        if state not in {"open", "closed"}:
            raise ReleaseIssueError(f"issue #{issue_number} has an invalid state")
        if resolved:
            category = CLOSE_AND_NOTIFY if state == "open" else NOTIFY_ONLY
        else:
            category = UNRESOLVED_RELATED
        item = {
            "issue_number": issue_number,
            "issue_title": issue.get("title"),
            "issue_url": issue.get("url"),
            "initial_state": state,
            "category": category,
            "resolution": decision["resolution"],
            "outcome": decision["outcome"],
            "language": decision["language"],
            "reason": decision["reason"].strip(),
            "prs": pr_links(decision, pr_map),
            "comment_needed": resolved
            and not marker_present(
                issue.get("comments") or [],
                version,
                "issue",
                issue_number,
                trusted_authors=effective_trusted,
            ),
            "close_needed": resolved and state == "open",
        }
        items.append(item)

    pr_notifications: list[dict[str, Any]] = []
    for pr in candidates.get("prs") or []:
        if not isinstance(pr, dict) or not isinstance(pr.get("number"), int):
            continue
        if pr.get("release_decision") == "ignored":
            continue
        number = pr["number"]
        if number in effective_prs:
            continue
        comments = pr.get("comments") or []
        pr_notifications.append(
            {
                "pr_number": number,
                "pr_title": pr.get("title"),
                "pr_url": pr.get("url"),
                "language": "en",
                "reason": "No valid issue association was found.",
                "comment_needed": not marker_present(
                    comments,
                    version,
                    "pr",
                    number,
                    trusted_authors=effective_trusted,
                ),
            }
        )

    plan: dict[str, Any] = {
        "schema_version": SCHEMA_VERSION,
        "repository": repository,
        "version": version,
        "initial_channel": initial_channel or release["channel"],
        "channel": release["channel"],
        "release": release,
        "generated_at": now_iso8601(),
        "source_sha256": candidates["source_sha256"],
        "decision_sha256": stable_hash(decisions),
        "executed": False,
        "items": items,
        "pr_notifications": pr_notifications,
        "audit": audit,
    }
    plan["plan_sha256"] = stable_hash(plan)
    return plan


def markdown_prs(prs: list[dict[str, Any]]) -> str:
    return "、".join(
        f"[PR #{pr['number']}]({pr['url']})"
        for pr in prs
        if isinstance(pr.get("url"), str)
    )


def render_summary(plan: dict[str, Any]) -> str:
    grouped = {
        category: [
            item
            for item in plan.get("items") or []
            if item.get("category") == category
        ]
        for category in VISIBLE_CATEGORIES
    }
    lines: list[str] = []
    executed = plan.get("executed") is True
    version = plan.get("version")
    for category in VISIBLE_CATEGORIES:
        lines.append(f"## {SUMMARY_HEADINGS[category]}")
        lines.append("")
        items = grouped[category]
        if not items:
            lines.append("- 无")
        for item in items:
            issue = f"[#{item['issue_number']}]({item['issue_url']})"
            prs = markdown_prs(item["prs"])
            result = item.get("result") or {}
            if category == CLOSE_AND_NOTIFY:
                action = (
                    "已关闭并完成版本通知"
                    if executed
                    else f"计划关闭并发布 {version} 版本通知"
                )
            elif category == NOTIFY_ONLY:
                if executed and result.get("close") == "reopened_after_release_close":
                    action = "已发版本通知（发布关闭后曾被人工重开，已保留开启状态）"
                elif executed and result.get("comment") == "already_present":
                    action = "已有版本通知，无需重复评论"
                else:
                    action = (
                        "已发布版本通知"
                        if executed
                        else f"计划发布 {version} 版本通知"
                    )
            else:
                action = "未执行关闭"
            lines.append(f"- {issue} ← {prs}：{action}。{item['reason']}")
        lines.append("")
    lines.append("## 无关联 issue 的 PR 通知")
    lines.append("")
    notifications = plan.get("pr_notifications") or []
    if not notifications:
        lines.append("- 无")
    for item in notifications:
        pr = f"[PR #{item['pr_number']}]({item['pr_url']})"
        result = item.get("result") or {}
        if plan.get("executed") is True and result.get("comment") == "already_present":
            action = "已有版本通知，无需重复评论"
        elif plan.get("executed") is True and not item.get("comment_needed"):
            action = "已有版本通知，无需重复评论"
        elif plan.get("executed") is True:
            action = "已发布版本通知"
        else:
            action = f"计划发布 {plan.get('version')} 版本通知"
        lines.append(f"- {pr}：{action}。{item['reason']}")
    return "\n".join(lines).rstrip() + "\n"


def write_plan_outputs(plan_path: Path, summary_path: Path, plan: dict[str, Any]) -> None:
    atomic_write_json(plan_path, plan)
    atomic_write_text(summary_path, render_summary(plan))


def plan_counts(plan: dict[str, Any]) -> dict[str, int]:
    counts = {
        category: sum(
            item.get("category") == category for item in plan.get("items") or []
        )
        for category in VISIBLE_CATEGORIES
    }
    counts["pr_notifications"] = len(plan.get("pr_notifications") or [])
    return counts


def default_state_root(args: argparse.Namespace) -> Path | None:
    if args.candidates:
        resolved = args.candidates.resolve()
        # Expected .tmp/release/<version>/state/issue-followup/candidates.json
        for parent in resolved.parents:
            if parent.name == "release" and parent.parent.name == ".tmp":
                return parent
    return None


def prepare_plan(
    args: argparse.Namespace,
    *,
    execute: bool = False,
    trusted_authors: set[str] | None = None,
) -> tuple[dict[str, Any], dict[str, Any], dict[str, Any]]:
    candidates = read_json(args.candidates)
    decisions = read_json(args.decisions)
    if candidates.get("repository") != args.repo or candidates.get("version") != args.version:
        raise ReleaseIssueError("candidate source does not match repository/version")
    if execute and args.release_json is not None:
        raise ReleaseIssueError("--release-json cannot be used with apply --execute")

    release = load_published_release(
        args.repo,
        args.version,
        None if execute else args.release_json,
    )
    initial_channel = verify_release_provenance(
        args.repo,
        args.version,
        candidates,
        release,
        requested_channel=args.channel,
        published_evidence_path=getattr(args, "published_evidence", None),
        notes_sync_state_path=getattr(args, "notes_sync_state", None),
        appcast_file=getattr(args, "appcast_file", None),
        promotion_transition=getattr(args, "promotion_transition", None),
        state_root=default_state_root(args),
        execute=execute,
    )
    plan = build_plan(
        candidates,
        decisions,
        release,
        trusted_authors=trusted_authors,
        initial_channel=initial_channel,
    )
    return plan, decisions, candidates


def plan_command(args: argparse.Namespace) -> None:
    actor = resolve_authenticated_actor()
    trusted = build_trusted_authors(
        args.repo,
        getattr(args, "trusted_author", None) or (),
        actor=actor,
    )
    plan, _, _ = prepare_plan(args, execute=False, trusted_authors=trusted)
    write_plan_outputs(args.plan, args.summary, plan)
    print(
        json.dumps(
            {
                "plan": str(args.plan),
                "summary": str(args.summary),
                "channel": plan["channel"],
                "counts": plan_counts(plan),
                "execute": False,
            },
            ensure_ascii=False,
            indent=2,
        )
    )


def load_action_state(
    path: Path,
    repository: str,
    version: str,
    source_sha256: str,
    decision_sha256: str,
) -> dict[str, Any]:
    if not path.exists():
        return {
            "schema_version": SCHEMA_VERSION,
            "repository": repository,
            "version": version,
            "source_sha256": source_sha256,
            "decision_sha256": decision_sha256,
            "issues": {},
            "prs": {},
        }
    state = read_json(path)
    if state.get("schema_version") != SCHEMA_VERSION:
        raise ReleaseIssueError("unsupported action state schema version")
    if state.get("repository") != repository or state.get("version") != version:
        raise ReleaseIssueError("action state belongs to another release")
    if state.get("source_sha256") and state.get("source_sha256") != source_sha256:
        raise ReleaseIssueError("action state belongs to another candidate snapshot")
    if state.get("decision_sha256") and state.get("decision_sha256") != decision_sha256:
        raise ReleaseIssueError("action state belongs to another decision snapshot")
    state["source_sha256"] = source_sha256
    state["decision_sha256"] = decision_sha256
    if not isinstance(state.get("issues"), dict):
        raise ReleaseIssueError("action state has invalid issue data")
    if not isinstance(state.get("prs"), dict):
        state["prs"] = {}
    return state


def post_comment_and_verify(
    repository: str,
    target_kind: str,
    target_number: int,
    version: str,
    body: str,
    trusted_authors: set[str],
    recorded_comment_id: int | None,
) -> dict[str, Any]:
    try:
        result = run_json(
            [
                "gh",
                "api",
                "--method",
                "POST",
                "-H",
                "Accept: application/vnd.github+json",
                f"repos/{repository}/issues/{target_number}/comments",
                "-f",
                f"body={body}",
            ]
        )
        comment_id = result.get("id")
        comment_url = result.get("html_url")
        comment_author = (result.get("user") or {}).get("login")
    except ReleaseIssueError:
        comments = fetch_issue_comments(repository, target_number)
        found = find_trusted_marker_comment(
            comments,
            version,
            target_kind,
            target_number,
            trusted_authors=trusted_authors,
            recorded_comment_id=recorded_comment_id,
        )
        if found is None:
            raise
        return {
            "id": found.get("id"),
            "url": found.get("url"),
            "author": found.get("author"),
        }

    refetched = fetch_issue_comments(repository, target_number)
    verified = find_trusted_marker_comment(
        refetched,
        version,
        target_kind,
        target_number,
        trusted_authors=trusted_authors,
        recorded_comment_id=comment_id if isinstance(comment_id, int) else recorded_comment_id,
    )
    if verified is None:
        raise ReleaseIssueError(
            f"posted release notification on {target_kind} #{target_number} failed post-write verification"
        )
    return {
        "id": verified.get("id") or comment_id,
        "url": verified.get("url") or comment_url,
        "author": verified.get("author") or comment_author,
    }


def resolve_lock_base(args: argparse.Namespace) -> Path:
    probe = subprocess.run(
        ["git", "-C", str(args.state.resolve().parent), "rev-parse", "--show-toplevel"],
        capture_output=True,
        text=True,
        check=False,
    )
    if probe.returncode == 0 and probe.stdout.strip():
        return Path(probe.stdout.strip()).resolve()
    return args.state.resolve().parent


def apply_command(args: argparse.Namespace) -> None:
    if not args.execute:
        actor = resolve_authenticated_actor()
        trusted = build_trusted_authors(
            args.repo,
            getattr(args, "trusted_author", None) or (),
            actor=actor,
        )
        if args.plan.exists():
            existing_plan = read_json(args.plan)
            if existing_plan.get("executed") is True:
                raise ReleaseIssueError(
                    "existing plan is already executed; preview refused so executed evidence is not overwritten"
                )
        plan, _, _ = prepare_plan(args, execute=False, trusted_authors=trusted)
        write_plan_outputs(args.plan, args.summary, plan)
        print(
            json.dumps(
                {
                    "plan": str(args.plan),
                    "summary": str(args.summary),
                    "channel": plan["channel"],
                    "counts": plan_counts(plan),
                    "execute": False,
                },
                ensure_ascii=False,
                indent=2,
            )
        )
        return

    if args.release_json is not None:
        raise ReleaseIssueError("--release-json cannot be used with apply --execute")

    lock_base = resolve_lock_base(args)
    with acquire_python_version_writer(lock_base, args.version, "issue-apply"):
        actor = resolve_authenticated_actor()
        trusted = build_trusted_authors(
            args.repo,
            getattr(args, "trusted_author", None) or (),
            actor=actor,
        )
        plan, decisions, candidates = prepare_plan(
            args, execute=True, trusted_authors=trusted
        )
        decision_map = validate_decisions(candidates, decisions)
        action_state = load_action_state(
            args.state,
            args.repo,
            args.version,
            candidates["source_sha256"],
            stable_hash(decisions),
        )
        write_plan_outputs(args.plan, args.summary, plan)

        for item in plan["items"]:
            issue_number = item["issue_number"]
            if item["resolution"] != "resolved":
                item["result"] = {"comment": "not_applicable", "close": "not_applicable"}
                continue

            status = action_state["issues"].setdefault(str(issue_number), {})
            recorded_comment_id = status.get("comment_id") if isinstance(status.get("comment_id"), int) else None
            issue = fetch_issue(args.repo, issue_number)
            if issue is None:
                raise ReleaseIssueError(f"issue #{issue_number} resolved to a pull request")
            issue_state = str(issue.get("state") or "").lower()
            if issue_state not in {"open", "closed"}:
                raise ReleaseIssueError(f"issue #{issue_number} has an invalid state")

            existing_comment = find_trusted_marker_comment(
                issue.get("comments") or [],
                args.version,
                "issue",
                issue_number,
                trusted_authors=trusted,
                recorded_comment_id=recorded_comment_id,
            )
            comment_needed = existing_comment is None
            previously_closed_by_release = status.get("closed") is True
            if issue_state == "open" and not previously_closed_by_release and status.get("close_pending") is True:
                if was_closed_after_request_and_reopened(
                    args.repo,
                    issue_number,
                    status.get("close_requested_at"),
                    status.get("close_before_event_id"),
                ):
                    previously_closed_by_release = True
                    status["closed"] = True
                    status["close_pending"] = False
            close_needed = (issue_state == "open") and not previously_closed_by_release

            result: dict[str, Any] = {
                "comment": "created" if comment_needed else "already_present",
                "close": (
                    "reopened_after_release_close"
                    if (issue_state == "open" and previously_closed_by_release)
                    else ("closed" if close_needed else "already_closed")
                ),
            }
            item["category"] = CLOSE_AND_NOTIFY if close_needed else NOTIFY_ONLY
            item["comment_needed"] = comment_needed
            item["close_needed"] = close_needed

            if comment_needed:
                decision = decision_map[issue_number]
                comment = release_comment(
                    args.version,
                    plan["channel"],
                    plan["release"]["url"],
                    decision["language"],
                    decision["outcome"],
                    target="issue",
                    target_number=issue_number,
                )
                posted = post_comment_and_verify(
                    args.repo,
                    "issue",
                    issue_number,
                    args.version,
                    comment,
                    trusted,
                    recorded_comment_id,
                )
                status["commented"] = True
                status["comment_id"] = posted["id"]
                status["comment_url"] = posted["url"]
                status["comment_author"] = posted["author"]
                status["commented_at"] = now_iso8601()
                result["comment_id"] = posted["id"]
                result["comment_url"] = posted["url"]
                atomic_write_json(args.state, action_state)
            else:
                assert existing_comment is not None
                status["commented"] = True
                status["comment_already_present"] = True
                if existing_comment.get("id") is not None:
                    status["comment_id"] = existing_comment["id"]
                if existing_comment.get("url"):
                    status["comment_url"] = existing_comment["url"]
                if existing_comment.get("author"):
                    status["comment_author"] = existing_comment["author"]
                result["comment_id"] = status.get("comment_id")
                result["comment_url"] = status.get("comment_url")
                atomic_write_json(args.state, action_state)

            if close_needed:
                pre_close_events = fetch_issue_events(args.repo, issue_number)
                status["close_before_event_id"] = max(
                    (
                        event["id"]
                        for event in pre_close_events
                        if isinstance(event.get("id"), int) and not isinstance(event.get("id"), bool)
                    ),
                    default=0,
                )
                status["close_pending"] = True
                status["close_requested_at"] = now_iso8601()
                atomic_write_json(args.state, action_state)
                run_command(
                    [
                        "gh",
                        "issue",
                        "close",
                        str(issue_number),
                        "--repo",
                        args.repo,
                        "--reason",
                        "completed",
                    ]
                )
                verified_issue = fetch_issue(args.repo, issue_number)
                if (
                    verified_issue is None
                    or str(verified_issue.get("state") or "").lower() != "closed"
                    or str(verified_issue.get("state_reason") or "").lower() != "completed"
                ):
                    raise ReleaseIssueError(
                        f"issue #{issue_number} failed post-close verification (expected closed/completed)"
                    )
                status["closed"] = True
                status["close_pending"] = False
                status["final_state"] = verified_issue.get("state")
                status["state_reason"] = verified_issue.get("state_reason")
                status["closed_at"] = now_iso8601()
                result["final_state"] = verified_issue.get("state")
                result["state_reason"] = verified_issue.get("state_reason")
            else:
                status["final_state"] = issue.get("state")
                status["state_reason"] = issue.get("state_reason")
                if issue_state == "closed":
                    status["already_closed"] = True
                else:
                    status["reopened_after_release_close"] = True
                result["final_state"] = issue.get("state")
                result["state_reason"] = issue.get("state_reason")
            atomic_write_json(args.state, action_state)
            item["result"] = result

        for item in plan.get("pr_notifications") or []:
            pr_number = item["pr_number"]
            status = action_state["prs"].setdefault(str(pr_number), {})
            recorded_pr_cid = status.get("comment_id") if isinstance(status.get("comment_id"), int) else None
            pr_comments = fetch_issue_comments(args.repo, pr_number)
            existing_pr_comment = find_trusted_marker_comment(
                pr_comments,
                args.version,
                "pr",
                pr_number,
                trusted_authors=trusted,
                recorded_comment_id=recorded_pr_cid,
            )
            comment_needed = existing_pr_comment is None
            item["comment_needed"] = comment_needed
            pr_result: dict[str, Any] = {
                "comment": "created" if comment_needed else "already_present",
            }
            if comment_needed:
                comment = release_comment(
                    args.version,
                    plan["channel"],
                    plan["release"]["url"],
                    item["language"],
                    "implemented",
                    target="pr",
                    target_number=pr_number,
                )
                posted = post_comment_and_verify(
                    args.repo,
                    "pr",
                    pr_number,
                    args.version,
                    comment,
                    trusted,
                    recorded_pr_cid,
                )
                status["commented"] = True
                status["comment_id"] = posted["id"]
                status["comment_url"] = posted["url"]
                status["comment_author"] = posted["author"]
                status["commented_at"] = now_iso8601()
                pr_result["comment_id"] = posted["id"]
                pr_result["comment_url"] = posted["url"]
            else:
                assert existing_pr_comment is not None
                status["commented"] = True
                status["comment_already_present"] = True
                if existing_pr_comment.get("id") is not None:
                    status["comment_id"] = existing_pr_comment["id"]
                if existing_pr_comment.get("url"):
                    status["comment_url"] = existing_pr_comment["url"]
                pr_result["comment_id"] = status.get("comment_id")
                pr_result["comment_url"] = status.get("comment_url")
            item["result"] = pr_result
            atomic_write_json(args.state, action_state)

        for item in plan["items"]:
            if item["resolution"] != "resolved":
                continue
            issue_number = item["issue_number"]
            status = action_state["issues"][str(issue_number)]
            recorded_cid = status.get("comment_id")
            if not isinstance(recorded_cid, int) or isinstance(recorded_cid, bool) or recorded_cid <= 0:
                raise ReleaseIssueError(
                    f"issue #{issue_number} lacks verified comment_id after execution"
                )
            refreshed = fetch_issue(args.repo, issue_number)
            if refreshed is None:
                raise ReleaseIssueError(f"issue #{issue_number} unavailable during final refresh")
            verified_comment = find_trusted_marker_comment(
                refreshed.get("comments") or [],
                args.version,
                "issue",
                issue_number,
                trusted_authors=trusted,
                recorded_comment_id=recorded_cid,
            )
            if verified_comment is None or verified_comment.get("id") != recorded_cid:
                raise ReleaseIssueError(
                    f"issue #{issue_number} release marker comment #{recorded_cid} missing or untrusted on final verification"
                )
            refreshed_state = str(refreshed.get("state") or "").lower()
            refreshed_reason = refreshed.get("state_reason")
            status["final_state"] = refreshed.get("state")
            status["state_reason"] = refreshed_reason
            item["result"]["final_state"] = refreshed.get("state")
            item["result"]["state_reason"] = refreshed_reason
            if item.get("close_needed") and (
                refreshed_state != "closed" or str(refreshed_reason or "").lower() != "completed"
            ):
                raise ReleaseIssueError(
                    f"issue #{issue_number} did not remain closed/completed on final verification"
                )

        for item in plan.get("pr_notifications") or []:
            pr_number = item["pr_number"]
            pr_status = action_state["prs"][str(pr_number)]
            recorded_pr_cid = pr_status.get("comment_id")
            if not isinstance(recorded_pr_cid, int) or isinstance(recorded_pr_cid, bool) or recorded_pr_cid <= 0:
                raise ReleaseIssueError(
                    f"PR #{pr_number} lacks verified comment_id after execution"
                )
            refreshed_pr_comments = fetch_issue_comments(args.repo, pr_number)
            verified_pr_comment = find_trusted_marker_comment(
                refreshed_pr_comments,
                args.version,
                "pr",
                pr_number,
                trusted_authors=trusted,
                recorded_comment_id=recorded_pr_cid,
            )
            if verified_pr_comment is None or verified_pr_comment.get("id") != recorded_pr_cid:
                raise ReleaseIssueError(
                    f"PR #{pr_number} release marker comment #{recorded_pr_cid} missing or untrusted on final verification"
                )

        atomic_write_json(args.state, action_state)
        plan["executed"] = True
        plan["executed_at"] = now_iso8601()
        plan["plan_sha256"] = stable_hash(plan)
        write_plan_outputs(args.plan, args.summary, plan)
        print(
            json.dumps(
                {
                    "plan": str(args.plan),
                    "summary": str(args.summary),
                    "state": str(args.state),
                    "channel": plan["channel"],
                    "counts": plan_counts(plan),
                    "execute": True,
                },
                ensure_ascii=False,
                indent=2,
            )
        )


def add_plan_arguments(parser: argparse.ArgumentParser) -> None:
    parser.add_argument("--repo", required=True)
    parser.add_argument("--version", required=True)
    parser.add_argument("--channel", choices=("beta", "stable"))
    parser.add_argument("--candidates", type=Path, required=True)
    parser.add_argument("--decisions", type=Path, required=True)
    parser.add_argument("--plan", type=Path, required=True)
    parser.add_argument("--summary", type=Path, required=True)
    parser.add_argument("--release-json", type=Path)
    parser.add_argument("--published-evidence", type=Path)
    parser.add_argument("--notes-sync-state", type=Path)
    parser.add_argument("--appcast-file", type=Path)
    parser.add_argument("--promotion-transition", type=Path)
    parser.add_argument("--trusted-author", action="append", default=[])


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    subparsers = parser.add_subparsers(dest="command", required=True)

    collect = subparsers.add_parser("collect", help="collect issue candidates")
    collect.add_argument("--repo", required=True)
    collect.add_argument("--version", required=True)
    collect.add_argument("--content", type=Path, required=True)
    collect.add_argument("--output", type=Path, required=True)
    collect.add_argument("--git-dir", type=Path)
    collect.add_argument("--release-ref")
    collect.set_defaults(handler=collect_command)

    validate = subparsers.add_parser("validate", help="validate issue decisions")
    validate.add_argument("--candidates", type=Path, required=True)
    validate.add_argument("--decisions", type=Path, required=True)
    validate.set_defaults(handler=validate_command)

    plan = subparsers.add_parser("plan", help="render a read-only action plan")
    add_plan_arguments(plan)
    plan.set_defaults(handler=plan_command)

    apply = subparsers.add_parser("apply", help="refresh and execute issue actions")
    add_plan_arguments(apply)
    apply.add_argument("--state", type=Path, required=True)
    apply.add_argument("--execute", action="store_true")
    apply.set_defaults(handler=apply_command)
    return parser


def main() -> int:
    parser = build_parser()
    args = parser.parse_args()
    try:
        args.handler(args)
    except (ReleaseIssueError, ReleaseLockError, OSError, subprocess.SubprocessError) as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
