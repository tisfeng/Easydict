#!/usr/bin/env python3
"""Validate canonical changelogs, bind PR/commit provenance, and update Draft titles."""

from __future__ import annotations

import argparse
from contextlib import nullcontext
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from typing import Any

SCRIPT_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPT_DIR))

from release_lock import ReleaseLockError, acquire_python_version_writer  # noqa: E402
from release_pr_policy import classify_release_pr  # noqa: E402
from release_notes import (  # noqa: E402
    ReleaseNotesError,
    normalize_body,
    read_notes,
)


ENTRY_PATTERN = re.compile(
    r"^(?P<bullet>\s*[*+-]\s+)"
    r"(?P<title>.+?)\s+by\s+"
    r"(?P<author>@\S+)\s+in\s+"
    r"(?P<reference>.+?)\s*$"
)
MARKDOWN_PR_REFERENCE_PATTERN = re.compile(
    r"^\[#(?P<label_number>\d+)\]"
    r"\((?P<url>https://github\.com/(?P<repo>[^/\s]+/[^/\s]+)/pull/(?P<url_number>\d+))\)$"
)
RAW_PR_REFERENCE_PATTERN = re.compile(
    r"^(?P<url>https://github\.com/(?P<repo>[^/\s]+/[^/\s]+)/pull/(?P<number>\d+))$"
)
MARKDOWN_COMMIT_REFERENCE_PATTERN = re.compile(
    r"^\[`?(?P<label>[0-9a-fA-F]{7,40})`?\]"
    r"\((?P<url>https://github\.com/(?P<repo>[^/\s]+/[^/\s]+)/commit/(?P<sha>[0-9a-fA-F]{7,40}))\)$"
)
RAW_COMMIT_REFERENCE_PATTERN = re.compile(
    r"^(?P<url>https://github\.com/(?P<repo>[^/\s]+/[^/\s]+)/commit/(?P<sha>[0-9a-fA-F]{7,40}))$"
)
PR_URL_PATTERN = re.compile(
    r"https://github\.com/(?P<repo>[^/\s]+/[^/\s]+)/pull/(?P<number>\d+)"
)
COMMIT_URL_PATTERN = re.compile(
    r"https://github\.com/(?P<repo>[^/\s]+/[^/\s]+)/commit/(?P<sha>[0-9a-fA-F]{7,40})"
)


class ReleaseContentError(RuntimeError):
    """Raised when release content or Draft metadata cannot be safely verified."""


def run_json(command: list[str]) -> dict[str, Any]:
    result = subprocess.run(
        command,
        check=False,
        capture_output=True,
        text=True,
    )
    if result.returncode != 0:
        detail = result.stderr.strip() or result.stdout.strip()
        raise ReleaseContentError(f"command failed: {' '.join(command)}\n{detail}")
    try:
        payload = json.loads(result.stdout)
    except json.JSONDecodeError as error:
        raise ReleaseContentError("command did not return valid JSON") from error
    if not isinstance(payload, dict):
        raise ReleaseContentError("expected a JSON object")
    return payload


def atomic_write_json(path: Path, payload: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    descriptor, temporary_name = tempfile.mkstemp(
        prefix=f".{path.name}.", dir=path.parent, text=True
    )
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
            json.dump(payload, handle, ensure_ascii=False, indent=2, sort_keys=True)
            handle.write("\n")
        os.replace(temporary_name, path)
    except Exception:
        try:
            os.unlink(temporary_name)
        except FileNotFoundError:
            pass
        raise


def sha256_text(text: str) -> str:
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def verify_git_ancestry(
    git_dir: Path,
    release_ref: str,
    commit_oid: str,
    label: str,
) -> str:
    ref_probe = subprocess.run(
        ["git", "-C", str(git_dir), "rev-parse", "--verify", "--quiet", f"{release_ref}^{{commit}}"],
        capture_output=True,
        text=True,
        check=False,
    )
    if ref_probe.returncode != 0:
        raise ReleaseContentError(
            f"release ref {release_ref!r} is unavailable in {git_dir}"
        )
    resolved_probe = subprocess.run(
        ["git", "-C", str(git_dir), "rev-parse", "--verify", "--quiet", f"{commit_oid}^{{commit}}"],
        capture_output=True,
        text=True,
        check=False,
    )
    if resolved_probe.returncode != 0:
        raise ReleaseContentError(
            f"commit {commit_oid} for {label} is missing from local Git history ({git_dir}); "
            "fetch full history (unshallow) before validating release content"
        )
    full_sha = resolved_probe.stdout.strip()
    ancestry = subprocess.run(
        ["git", "-C", str(git_dir), "merge-base", "--is-ancestor", full_sha, ref_probe.stdout.strip()],
        capture_output=True,
        text=True,
        check=False,
    )
    if ancestry.returncode != 0:
        raise ReleaseContentError(
            f"commit {full_sha} for {label} is not an ancestor of release ref {release_ref}"
        )
    return full_sha


def _check_repository(found: str, expected: str, kind: str) -> None:
    if found.casefold() != expected.casefold():
        raise ReleaseContentError(
            f"{kind} belongs to {found!r}, expected target repository {expected!r}"
        )


def parse_release_notes_entries(body: str, repository: str) -> dict[str, Any]:
    """Unified parser for PR entries, direct commit entries, and contributor PR links."""
    entries: list[dict[str, Any]] = []
    direct_commits: list[dict[str, Any]] = []
    seen_prs: set[int] = set()
    seen_commits: set[str] = set()

    for line_index, line in enumerate(body.splitlines()):
        match = ENTRY_PATTERN.match(line)
        if match is None:
            continue
        reference = match.group("reference")
        markdown_pr = MARKDOWN_PR_REFERENCE_PATTERN.fullmatch(reference)
        raw_pr = RAW_PR_REFERENCE_PATTERN.fullmatch(reference)
        markdown_commit = MARKDOWN_COMMIT_REFERENCE_PATTERN.fullmatch(reference)
        raw_commit = RAW_COMMIT_REFERENCE_PATTERN.fullmatch(reference)

        if markdown_pr is not None:
            _check_repository(markdown_pr.group("repo"), repository, "PR link")
            label_number = int(markdown_pr.group("label_number"))
            number = int(markdown_pr.group("url_number"))
            if label_number != number:
                raise ReleaseContentError(
                    f"PR link label does not match URL: #{label_number} vs #{number}"
                )
            url = markdown_pr.group("url")
            if number in seen_prs:
                raise ReleaseContentError(f"duplicate PR entry in release notes: #{number}")
            seen_prs.add(number)
            entries.append(
                {
                    "pr_number": number,
                    "source_title": match.group("title"),
                    "author": match.group("author"),
                    "pr_url": url,
                    "line_index": line_index,
                    "bullet": match.group("bullet"),
                }
            )
        elif raw_pr is not None:
            _check_repository(raw_pr.group("repo"), repository, "PR link")
            number = int(raw_pr.group("number"))
            url = raw_pr.group("url")
            if number in seen_prs:
                raise ReleaseContentError(f"duplicate PR entry in release notes: #{number}")
            seen_prs.add(number)
            entries.append(
                {
                    "pr_number": number,
                    "source_title": match.group("title"),
                    "author": match.group("author"),
                    "pr_url": url,
                    "line_index": line_index,
                    "bullet": match.group("bullet"),
                }
            )
        elif markdown_commit is not None:
            _check_repository(markdown_commit.group("repo"), repository, "commit link")
            label = markdown_commit.group("label").lower()
            sha = markdown_commit.group("sha").lower()
            if not sha.startswith(label):
                raise ReleaseContentError(
                    f"commit link label {label!r} does not match SHA {sha!r}"
                )
            if sha in seen_commits:
                raise ReleaseContentError(f"duplicate commit entry in release notes: {sha}")
            seen_commits.add(sha)
            direct_commits.append(
                {
                    "commit_sha": sha,
                    "source_title": match.group("title"),
                    "author": match.group("author"),
                    "commit_url": markdown_commit.group("url"),
                    "line_index": line_index,
                    "bullet": match.group("bullet"),
                }
            )
        elif raw_commit is not None:
            _check_repository(raw_commit.group("repo"), repository, "commit link")
            sha = raw_commit.group("sha").lower()
            if sha in seen_commits:
                raise ReleaseContentError(f"duplicate commit entry in release notes: {sha}")
            seen_commits.add(sha)
            direct_commits.append(
                {
                    "commit_sha": sha,
                    "source_title": match.group("title"),
                    "author": match.group("author"),
                    "commit_url": raw_commit.group("url"),
                    "line_index": line_index,
                    "bullet": match.group("bullet"),
                }
            )
        elif "github.com/" in reference and ("/pull/" in reference or "/commit/" in reference):
            raise ReleaseContentError(
                f"malformed or unsupported GitHub reference in release entry: {reference}"
            )

    extra_pr_numbers: set[int] = set()
    for match in PR_URL_PATTERN.finditer(body):
        _check_repository(match.group("repo"), repository, "PR link")
        extra_pr_numbers.add(int(match.group("number")))

    extra_commit_shas: set[str] = set()
    for match in COMMIT_URL_PATTERN.finditer(body):
        _check_repository(match.group("repo"), repository, "commit link")
        extra_commit_shas.add(match.group("sha").lower())

    if not entries and not direct_commits:
        raise ReleaseContentError(
            "release body contains no valid PR or direct commit entries"
        )

    return {
        "entries": entries,
        "direct_commits": direct_commits,
        "all_pr_numbers": sorted(seen_prs | extra_pr_numbers),
        "all_commit_shas": sorted(seen_commits | extra_commit_shas),
    }


def parse_change_entries(
    body: str,
    repository: str = "tisfeng/Easydict",
) -> list[dict[str, Any]]:
    return parse_release_notes_entries(body, repository)["entries"]


def capture_payload(
    repository: str,
    version: str,
    release: dict[str, Any],
    *,
    version_commit: str | None = None,
    git_dir: Path | None = None,
    release_ref: str | None = None,
) -> dict[str, Any]:
    if release.get("tagName") != version:
        raise ReleaseContentError("release tag does not match the requested version")
    body = release.get("body")
    if not isinstance(body, str):
        raise ReleaseContentError("release body is missing")
    parsed = parse_release_notes_entries(body, repository)

    if git_dir is not None and release_ref is not None:
        resolved_map: dict[str, str] = {}
        for sha in parsed["all_commit_shas"]:
            resolved_map[sha] = verify_git_ancestry(
                git_dir,
                release_ref,
                sha,
                f"commit {sha}",
            )
        for commit_entry in parsed["direct_commits"]:
            commit_entry["resolved_sha"] = resolved_map[commit_entry["commit_sha"]]

    db_id = release.get("databaseId")
    payload: dict[str, Any] = {
        "schema_version": 2,
        "repository": repository,
        "version": version,
        "body_sha256": sha256_text(normalize_body(body)),
        "version_commit": version_commit,
        "release": {
            "database_id": db_id if isinstance(db_id, int) and not isinstance(db_id, bool) else None,
            "name": release.get("name"),
            "tag_name": release.get("tagName"),
            "url": release.get("url"),
            "is_draft": release.get("isDraft"),
            "is_prerelease": release.get("isPrerelease"),
        },
        "source_body": body,
        "entries": parsed["entries"],
        "direct_commits": parsed["direct_commits"],
    }
    encoded = json.dumps(
        payload, ensure_ascii=False, sort_keys=True, separators=(",", ":")
    ).encode("utf-8")
    payload["source_sha256"] = hashlib.sha256(encoded).hexdigest()
    return payload


def capture_command(args: argparse.Namespace) -> None:
    release = run_json(
        [
            "gh",
            "release",
            "view",
            args.version,
            "--repo",
            args.repo,
            "--json",
            "databaseId,body,name,isDraft,isPrerelease,tagName,url",
        ]
    )
    payload = capture_payload(
        args.repo,
        args.version,
        release,
        version_commit=getattr(args, "version_commit", None),
        git_dir=getattr(args, "git_dir", None),
        release_ref=getattr(args, "release_ref", None),
    )
    atomic_write_json(args.output, payload)
    print(
        json.dumps(
            {
                "output": str(args.output),
                "entries": len(payload["entries"]),
                "direct_commits": len(payload["direct_commits"]),
            }
        )
    )


def validate_release_title(version: str, title: str) -> None:
    if title != version:
        raise ReleaseContentError(
            f"release title must equal version '{version}'"
        )


def validate_draft(
    release: dict[str, Any],
    version: str,
    notes: str,
) -> None:
    if release.get("tagName") != version or release.get("isDraft") is not True:
        raise ReleaseContentError("release must be the expected Draft")
    body = release.get("body")
    if not isinstance(body, str) or normalize_body(body) != normalize_body(notes):
        raise ReleaseContentError(
            "Draft body differs from canonical changelog; update the Markdown "
            "and rebuild the Draft instead of editing GitHub directly"
        )


def fetch_draft(repo: str, version: str) -> dict[str, Any]:
    return run_json(
        [
            "gh",
            "release",
            "view",
            version,
            "--repo",
            repo,
            "--json",
            "body,name,isDraft,tagName,url",
        ]
    )


def fetch_pr_policy(repo: str, number: int) -> dict[str, Any]:
    result = subprocess.run(
        [
            "gh",
            "pr",
            "view",
            str(number),
            "--repo",
            repo,
            "--json",
            "number,title,author,state,mergedAt,mergeCommit,url",
        ],
        check=False,
        capture_output=True,
        text=True,
    )
    if result.returncode != 0:
        detail = result.stderr.strip() or result.stdout.strip()
        raise ReleaseContentError(f"cannot inspect PR #{number}: {detail}")
    try:
        pr = json.loads(result.stdout)
    except json.JSONDecodeError as error:
        raise ReleaseContentError(f"PR #{number} metadata is not valid JSON") from error
    if not isinstance(pr, dict):
        raise ReleaseContentError(f"PR #{number} metadata is invalid")
    if "mergedAt" in pr and (not isinstance(pr.get("mergedAt"), str) or not pr["mergedAt"]):
        raise ReleaseContentError(f"release PR #{number} is not merged")
    pr_url = pr.get("url")
    if isinstance(pr_url, str) and f"github.com/{repo.lower()}/pull/{number}" not in pr_url.lower():
        raise ReleaseContentError(
            f"PR #{number} URL ({pr_url}) does not belong to {repo}"
        )
    classification = dict(classify_release_pr(pr))
    merge_commit = (pr.get("mergeCommit") or {}).get("oid") if isinstance(pr.get("mergeCommit"), dict) else None
    if isinstance(merge_commit, str) and merge_commit:
        classification["merge_commit"] = merge_commit
    return classification


def validate_pr_policy_command(args: argparse.Namespace) -> None:
    notes = read_notes(args.notes, args.version)
    parsed = parse_release_notes_entries(notes, args.repo)
    entries = parsed["entries"]
    direct_commits = parsed["direct_commits"]
    numbers = parsed["all_pr_numbers"]
    ignored: list[str] = []
    git_dir = getattr(args, "git_dir", None)
    release_ref = getattr(args, "release_ref", None)
    for number in numbers:
        decision = fetch_pr_policy(args.repo, number)
        if decision["decision"] == "ignored":
            ignored.append(f"#{number}: {decision['reason']}")
        elif git_dir is not None and release_ref is not None:
            merge_commit = decision.get("merge_commit")
            if not merge_commit:
                raise ReleaseContentError(
                    f"PR #{number} has no mergeCommit OID to verify release ancestry"
                )
            verify_git_ancestry(git_dir, release_ref, merge_commit, f"PR #{number}")
    if ignored:
        raise ReleaseContentError(
            "release notes contain ignored bot PRs; remove them:\n"
            + "\n".join(ignored)
        )
    if git_dir is not None and release_ref is not None:
        for sha in parsed["all_commit_shas"]:
            verify_git_ancestry(
                git_dir,
                release_ref,
                sha,
                f"commit {sha}",
            )
    print(
        json.dumps(
            {
                "valid": True,
                "entries": len(entries),
                "direct_commits": len(direct_commits),
            }
        )
    )


def apply_command(args: argparse.Namespace) -> None:
    validate_release_title(args.version, args.title)
    notes = read_notes(args.notes, args.version)
    lock_ctx = (
        acquire_python_version_writer(Path.cwd(), args.version, "content-apply")
        if args.execute
        else nullcontext()
    )
    with lock_ctx:
        release = fetch_draft(args.repo, args.version)
        validate_draft(release, args.version, notes)

        plan = {
            "version": args.version,
            "release_title": args.title,
            "notes": str(args.notes),
            "execute": args.execute,
            "url": release.get("url"),
        }
        if not args.execute:
            print(json.dumps(plan, ensure_ascii=False, indent=2))
            return

        subprocess.run(
            [
                "gh",
                "release",
                "edit",
                args.version,
                "--repo",
                args.repo,
                "--title",
                args.title,
            ],
            check=True,
        )
        updated = fetch_draft(args.repo, args.version)
        validate_draft(updated, args.version, notes)
        if updated.get("name") != args.title:
            raise ReleaseContentError("updated Draft title failed remote verification")
        print(json.dumps(plan, ensure_ascii=False, indent=2))


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    subparsers = parser.add_subparsers(dest="command", required=True)

    capture = subparsers.add_parser(
        "capture", help="capture verified release content for issue auditing"
    )
    capture.add_argument("--repo", required=True)
    capture.add_argument("--version", required=True)
    capture.add_argument("--output", type=Path, required=True)
    capture.add_argument("--version-commit")
    capture.add_argument("--git-dir", type=Path)
    capture.add_argument("--release-ref")
    capture.set_defaults(handler=capture_command)

    apply = subparsers.add_parser("apply", help="validate notes and update title")
    apply.add_argument("--repo", required=True)
    apply.add_argument("--version", required=True)
    apply.add_argument("--notes", type=Path, required=True)
    apply.add_argument("--title", required=True)
    apply.add_argument("--execute", action="store_true")
    apply.set_defaults(handler=apply_command)

    policy = subparsers.add_parser(
        "validate-pr-policy", help="reject ignored bot PRs and verify release ancestry"
    )
    policy.add_argument("--repo", required=True)
    policy.add_argument("--version", required=True)
    policy.add_argument("--notes", type=Path, required=True)
    policy.add_argument("--git-dir", type=Path)
    policy.add_argument("--release-ref")
    policy.set_defaults(handler=validate_pr_policy_command)
    return parser


def main() -> int:
    parser = build_parser()
    args = parser.parse_args()
    try:
        args.handler(args)
    except (
        ReleaseContentError,
        ReleaseNotesError,
        ReleaseLockError,
        OSError,
        subprocess.SubprocessError,
    ) as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
