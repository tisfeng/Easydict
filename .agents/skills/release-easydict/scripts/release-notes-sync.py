#!/usr/bin/env python3
"""Preview or synchronize one canonical release-notes Markdown file."""

from __future__ import annotations

import argparse
import base64
from contextlib import nullcontext
import copy
from datetime import datetime, timezone
import difflib
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from typing import Any
from urllib.parse import urlsplit
import xml.etree.ElementTree as ET

SCRIPT_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPT_DIR))
from release_lock import (  # noqa: E402
    ReleaseLockError,
    acquire_python_version_writer,
    read_active_publication,
    resolve_lock_root,
)
from release_notes import (  # noqa: E402
    VERSION_PATTERN,
    normalize_body,
    notes_sha256,
    read_notes,
    render_markdown,
)


SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
SPARKLE_VERSION = f"{{{SPARKLE_NS}}}version"
SPARKLE_SHORT_VERSION = f"{{{SPARKLE_NS}}}shortVersionString"
ET.register_namespace("sparkle", SPARKLE_NS)

REMOTE_NAME = "origin"
MAIN_BRANCH = "main"
DEV_BRANCH = "dev"
SYNC_BRANCHES = (MAIN_BRANCH, DEV_BRANCH)
UNFINISHED_STATUSES = {
    "prepared",
    "remote-git-updated",
    "local-git-updated",
    "release-updating",
    "failed",
}
KNOWN_STATUSES = {"preview", "completed"} | UNFINISHED_STATUSES


class NotesSyncError(RuntimeError):
    """Raised when release-notes synchronization cannot proceed safely."""


def sha256_text(value: str) -> str:
    return hashlib.sha256(value.encode("utf-8")).hexdigest()


def git_blob_sha1(content: bytes) -> str:
    header = f"blob {len(content)}\0".encode("ascii")
    return hashlib.sha1(header + content).hexdigest()


def now_utc() -> str:
    return datetime.now(timezone.utc).replace(microsecond=0).isoformat()


def run_command(
    command: list[str],
    input_text: str | None = None,
) -> subprocess.CompletedProcess[str]:
    result = subprocess.run(
        command,
        check=False,
        input=input_text,
        capture_output=True,
        text=True,
    )
    if result.returncode != 0:
        detail = result.stderr.strip() or result.stdout.strip()
        raise NotesSyncError(f"command failed: {' '.join(command)}\n{detail}")
    return result


def parse_json_output(result: subprocess.CompletedProcess[str]) -> dict[str, Any]:
    try:
        payload = json.loads(result.stdout)
    except json.JSONDecodeError as error:
        raise NotesSyncError("GitHub API response is not valid JSON") from error
    if not isinstance(payload, dict):
        raise NotesSyncError("GitHub API response is not a JSON object")
    return payload


def _validate_release_payload(release: dict[str, Any], version: str) -> dict[str, Any]:
    if release.get("tag_name") != version:
        raise NotesSyncError(f"GitHub Release tag does not match {version}")
    if release.get("draft") is True:
        raise NotesSyncError(
            f"GitHub Release {version} is still a Draft; use the Draft workflow"
        )
    if not isinstance(release.get("id"), int) or isinstance(release.get("id"), bool):
        raise NotesSyncError("GitHub Release database ID is missing")
    return release


def fetch_release(repo: str, version: str) -> tuple[dict[str, Any], str]:
    result = run_command(
        [
            "gh",
            "api",
            "-H",
            "Accept: application/vnd.github+json",
            f"repos/{repo}/releases/tags/{version}",
        ]
    )
    release = _validate_release_payload(parse_json_output(result), version)
    return release, ""


def fetch_release_by_id(repo: str, release_id: int) -> dict[str, Any]:
    result = run_command(
        [
            "gh",
            "api",
            "-H",
            "Accept: application/vnd.github+json",
            f"repos/{repo}/releases/{release_id}",
        ]
    )
    release = parse_json_output(result)
    if release.get("id") != release_id:
        raise NotesSyncError("GitHub Release database ID mismatch")
    return release


def fetch_appcast(repo: str, ref_sha: str) -> tuple[dict[str, Any], bytes]:
    result = run_command(
        [
            "gh",
            "api",
            "-H",
            "Accept: application/vnd.github+json",
            f"repos/{repo}/contents/appcast.xml?ref={ref_sha}",
        ]
    )
    payload = parse_json_output(result)
    if payload.get("encoding") != "base64" or not isinstance(payload.get("content"), str):
        raise NotesSyncError("remote appcast content is not base64 encoded")
    sha = payload.get("sha")
    if not isinstance(sha, str) or not sha:
        raise NotesSyncError("remote appcast blob SHA is missing")
    try:
        content = base64.b64decode(payload["content"], validate=False)
    except (ValueError, TypeError) as error:
        raise NotesSyncError("remote appcast content is not valid base64") from error
    if git_blob_sha1(content) != sha:
        raise NotesSyncError(
            f"remote appcast blob SHA mismatch for ref {ref_sha}"
        )
    return payload, content


def fetch_branch_head(repo: str, branch: str) -> str:
    payload = parse_json_output(
        run_command(
            [
                "gh",
                "api",
                "-H",
                "Accept: application/vnd.github+json",
                f"repos/{repo}/git/ref/heads/{branch}",
            ]
        )
    )
    object_payload = payload.get("object")
    if not isinstance(object_payload, dict) or not isinstance(
        object_payload.get("sha"), str
    ):
        raise NotesSyncError(f"remote {branch} branch head is missing")
    return object_payload["sha"]


def fetch_branch_snapshot(repo: str, branch: str) -> dict[str, Any]:
    head = fetch_branch_head(repo, branch)
    payload, content = fetch_appcast(repo, head)
    return {
        "branch": branch,
        "head": head,
        "appcast_sha": payload["sha"],
        "appcast_content": content,
        "appcast_content_sha256": hashlib.sha256(content).hexdigest(),
    }


def parse_appcast(content: bytes) -> ET.ElementTree:
    try:
        return ET.ElementTree(ET.fromstring(content))
    except ET.ParseError as error:
        raise NotesSyncError(f"remote appcast is invalid XML: {error}") from error


def target_items(tree: ET.ElementTree, version: str) -> list[ET.Element]:
    return [
        item
        for item in tree.getroot().findall("./channel/item")
        if item.findtext(SPARKLE_SHORT_VERSION) == version
    ]


def target_item(tree: ET.ElementTree, version: str) -> ET.Element:
    items = target_items(tree, version)
    if len(items) != 1:
        raise NotesSyncError(
            f"appcast must contain exactly one {version} item; found {len(items)}"
        )
    return items[0]


def write_appcast(tree: ET.ElementTree) -> bytes:
    ET.indent(tree, space="    ")
    with tempfile.NamedTemporaryFile() as temporary:
        tree.write(
            temporary.name,
            encoding="UTF-8",
            xml_declaration=True,
            short_empty_elements=True,
        )
        temporary.seek(0)
        contents = temporary.read().decode("UTF-8")
    _, separator, body = contents.partition("\n")
    if not separator:
        body = contents
    declaration = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n'
    return (declaration + body).encode("UTF-8")


def canonical_item_without_description(item: ET.Element) -> bytes:
    clone = copy.deepcopy(item)
    for element in clone.iter():
        if element.text is not None and not element.text.strip():
            element.text = None
        if element.tail is not None and not element.tail.strip():
            element.tail = None
    description = clone.find("description")
    if description is not None:
        clone.remove(description)
    return ET.tostring(clone, encoding="UTF-8")


def build_appcast_candidate(
    original: bytes, version: str, description: str
) -> tuple[bytes, str]:
    original_tree = parse_appcast(original)
    original_target = target_item(original_tree, version)
    build = original_target.findtext(SPARKLE_VERSION)
    if not build:
        raise NotesSyncError(f"appcast {version} item has no Sparkle build number")
    candidate_tree = parse_appcast(original)
    candidate_target = target_item(candidate_tree, version)
    description_element = candidate_target.find("description")
    if description_element is None:
        description_element = ET.Element("description")
        children = list(candidate_target)
        publication_date = candidate_target.find("pubDate")
        insert_index = (
            children.index(publication_date) + 1
            if publication_date is not None
            else 0
        )
        candidate_target.insert(insert_index, description_element)
    description_element.text = description

    original_items = original_tree.getroot().findall("./channel/item")
    candidate_items = candidate_tree.getroot().findall("./channel/item")
    if len(original_items) != len(candidate_items):
        raise NotesSyncError("appcast item count changed while preparing candidate")
    for original_item, candidate_item in zip(original_items, candidate_items):
        original_without_description = canonical_item_without_description(original_item)
        candidate_without_description = canonical_item_without_description(candidate_item)
        if original_without_description != candidate_without_description:
            raise NotesSyncError("candidate changed appcast fields outside description")
    candidate = write_appcast(candidate_tree)
    return candidate, build


def git_root() -> Path:
    result = run_command(["git", "rev-parse", "--show-toplevel"])
    return Path(result.stdout.strip()).resolve()


def validate_notes_checkout(notes_file: Path, require_clean: bool) -> Path:
    root = git_root()
    notes_path = notes_file.resolve()
    try:
        relative = notes_path.relative_to(root)
    except ValueError as error:
        raise NotesSyncError("release notes must be inside the current Git worktree") from error
    run_command(["git", "ls-files", "--error-unmatch", "--", str(relative)])
    if require_clean:
        status = run_command(["git", "status", "--porcelain", "--untracked-files=all"])
        if status.stdout.strip():
            raise NotesSyncError("sync-notes --execute requires a clean Git worktree")
    return root


def atomic_write_json(path: Path, payload: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    descriptor, temporary_name = tempfile.mkstemp(
        prefix=f".{path.name}.", dir=path.parent, text=True
    )
    try:
        with os.fdopen(descriptor, "w", encoding="UTF-8") as handle:
            json.dump(payload, handle, ensure_ascii=False, indent=2, sort_keys=True)
            handle.write("\n")
        os.replace(temporary_name, path)
    except Exception:
        try:
            os.unlink(temporary_name)
        except FileNotFoundError:
            pass
        raise


def read_existing_state(path: Path) -> dict[str, Any] | None:
    if not path.exists():
        return None
    try:
        payload = json.loads(path.read_text(encoding="UTF-8"))
    except (OSError, json.JSONDecodeError) as error:
        raise NotesSyncError(f"cannot read existing sync journal {path}: {error}") from error
    if not isinstance(payload, dict):
        raise NotesSyncError(f"existing sync journal is not a JSON object: {path}")
    status = payload.get("status")
    if status not in KNOWN_STATUSES:
        raise NotesSyncError(f"existing sync journal has unknown status {status!r}: {path}")
    return payload


def create_preview_file_exclusive(path: Path, payload: dict[str, Any]) -> bool:
    """Atomically publish preview state only if absent; return False if an executor raced first."""
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent, text=True)
    tmp_path = Path(tmp_name)
    try:
        with os.fdopen(fd, "w", encoding="UTF-8") as handle:
            json.dump(payload, handle, ensure_ascii=False, indent=2, sort_keys=True)
            handle.write("\n")
            handle.flush()
            os.fsync(handle.fileno())
        try:
            os.link(tmp_path, path)
            return True
        except FileExistsError:
            return False
    finally:
        tmp_path.unlink(missing_ok=True)


def sync_state_path(root: Path, version: str, requested: Path | None) -> Path:
    if requested is not None:
        return requested.resolve()
    return root / ".tmp" / "release" / version / "state" / "notes-sync.json"


def release_body_matches(current: str, notes: str) -> bool:
    return normalize_body(current) == normalize_body(notes)


def build_branch_preview(
    version: str,
    snapshot: dict[str, Any],
    rendered: str,
) -> dict[str, Any]:
    candidate, build = build_appcast_candidate(
        snapshot["appcast_content"], version, rendered
    )
    current_description = (
        target_item(parse_appcast(snapshot["appcast_content"]), version).findtext(
            "description"
        )
        or ""
    )
    return {
        "branch": snapshot["branch"],
        "head": snapshot["head"],
        "appcast_sha": snapshot["appcast_sha"],
        "appcast_build": build,
        "appcast_update_required": current_description != rendered,
        "appcast_before_sha256": snapshot["appcast_content_sha256"],
        "appcast_candidate_sha256": hashlib.sha256(candidate).hexdigest(),
    }


def build_preview(
    repo: str,
    version: str,
    release: dict[str, Any],
    snapshots: dict[str, dict[str, Any]],
    local_branches: dict[str, str],
    notes: str,
    rendered: str,
) -> dict[str, Any]:
    release_body = normalize_body(notes)
    current_body = release.get("body") or ""
    diff = list(
        difflib.unified_diff(
            current_body.splitlines(),
            release_body.splitlines(),
            fromfile="github-release",
            tofile=f"changelog/{version}.md",
            lineterm="",
        )
    )
    return {
        "repo": repo,
        "version": version,
        "release_id": release["id"],
        "release_url": release.get("html_url"),
        "release_draft": release.get("draft"),
        "release_prerelease": release.get("prerelease"),
        "release_body_sha256": sha256_text(normalize_body(current_body)),
        "release_notes_sha256": notes_sha256(notes),
        "release_update_required": not release_body_matches(current_body, notes),
        "release_diff": diff,
        "targets": {
            branch: build_branch_preview(version, snapshot, rendered)
            for branch, snapshot in snapshots.items()
        },
        "local": {
            "branches": local_branches,
            "dev_update_required": local_branches[DEV_BRANCH]
            != snapshots[DEV_BRANCH]["head"],
            "main_update_required": local_branches[MAIN_BRANCH]
            != snapshots[MAIN_BRANCH]["head"],
        },
        "state": "preview",
    }


def update_release_body(
    repo: str,
    release: dict[str, Any],
    expected_before_body_sha256: str,
    after_body: str,
) -> str:
    """Update Release body with immediate pre-write check and post-write verification.

    GitHub REST Release PATCH does not advertise conditional If-Match support, so
    we verify exact Release ID, publication state, and expected body digest right
    before PATCH and re-fetch immediately after PATCH.
    """
    release_id = release["id"]
    after_norm = normalize_body(after_body)
    after_sha = sha256_text(after_norm)

    live = fetch_release_by_id(repo, release_id)
    if (
        live.get("tag_name") != release.get("tag_name")
        or live.get("draft") is not False
        or live.get("prerelease") != release.get("prerelease")
    ):
        raise NotesSyncError("GitHub Release state or channel changed before PATCH")
    live_norm = normalize_body(live.get("body") or "")
    live_sha = sha256_text(live_norm)
    if live_sha == after_sha:
        return "already_applied"
    if live_sha != expected_before_body_sha256:
        raise NotesSyncError(
            "GitHub Release body drifted before PATCH; rerun sync-notes to review"
        )

    endpoint = f"repos/{repo}/releases/{release_id}"
    payload = json.dumps({"body": after_norm}, ensure_ascii=False)
    try:
        run_command(
            [
                "gh",
                "api",
                "--method",
                "PATCH",
                "-H",
                "Accept: application/vnd.github+json",
                "--input",
                "-",
                endpoint,
            ],
            payload,
        )
    except NotesSyncError as error:
        raise NotesSyncError(
            f"GitHub Release PATCH returned an ambiguous/failed response; rerun sync-notes to reconcile: {error}"
        ) from error

    verified = fetch_release_by_id(repo, release_id)
    if (
        verified.get("tag_name") != release.get("tag_name")
        or verified.get("draft") is not False
        or verified.get("prerelease") != release.get("prerelease")
    ):
        raise NotesSyncError("GitHub Release state drifted during PATCH")
    if sha256_text(normalize_body(verified.get("body") or "")) != after_sha:
        raise NotesSyncError("GitHub Release body did not match expected notes after PATCH")
    return "updated"


def git_command(root: Path, arguments: list[str]) -> subprocess.CompletedProcess[str]:
    return run_command(["git", "-C", str(root), *arguments])


def git_probe(root: Path, arguments: list[str]) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["git", "-C", str(root), *arguments],
        check=False,
        capture_output=True,
        text=True,
    )


def git_output(root: Path, arguments: list[str]) -> str:
    return git_command(root, arguments).stdout.strip()


def local_branch_heads(root: Path) -> dict[str, str]:
    return {
        branch: git_output(root, ["rev-parse", f"refs/heads/{branch}"])
        for branch in SYNC_BRANCHES
    }


def fetch_git_branches(root: Path) -> None:
    git_command(
        root,
        [
            "fetch",
            "--quiet",
            REMOTE_NAME,
            "+refs/heads/main:refs/remotes/origin/main",
            "+refs/heads/dev:refs/remotes/origin/dev",
        ],
    )


def _validate_github_remote_url(remote_url: str, repo: str, label: str) -> None:
    if "://" not in remote_url and remote_url.startswith("git@"):
        authority, separator, remote_path = remote_url.partition(":")
        remote_host = authority.rsplit("@", 1)[-1]
        if not separator:
            remote_path = ""
    else:
        parsed = urlsplit(remote_url)
        scheme = parsed.scheme.lower()
        if scheme not in ("https", "ssh"):
            raise NotesSyncError(
                f"{label} ({remote_url}) must use GitHub HTTPS or SSH transport"
            )
        if scheme == "ssh" and parsed.username and parsed.username != "git":
            raise NotesSyncError(
                f"{label} ({remote_url}) uses unsupported SSH user"
            )
        remote_host = parsed.hostname or ""
        remote_path = parsed.path
    if remote_host.lower() != "github.com":
        raise NotesSyncError(
            f"{label} is not a GitHub repository; cannot sync {repo} safely"
        )
    remote_repo = remote_path.strip("/").removesuffix(".git")
    if remote_repo.lower() != repo.lower():
        raise NotesSyncError(
            f"{label} {remote_repo} does not match requested repository {repo}"
        )


def validate_origin_repository(root: Path, repo: str) -> None:
    fetch_urls = [
        line.strip()
        for line in git_output(root, ["remote", "get-url", "--all", REMOTE_NAME]).splitlines()
        if line.strip()
    ]
    if not fetch_urls:
        raise NotesSyncError(f"{REMOTE_NAME} fetch remote is missing")
    for fetch_url in fetch_urls:
        _validate_github_remote_url(fetch_url, repo, f"{REMOTE_NAME} fetch remote")

    push_urls = [
        line.strip()
        for line in git_output(
            root, ["remote", "get-url", "--all", "--push", REMOTE_NAME]
        ).splitlines()
        if line.strip()
    ]
    if not push_urls:
        raise NotesSyncError(f"{REMOTE_NAME} push remote is missing")
    for push_url in push_urls:
        _validate_github_remote_url(push_url, repo, f"{REMOTE_NAME} push remote")


def ensure_local_branch_not_ahead_of_remote(
    root: Path, branch: str, local_head: str, remote_head: str
) -> None:
    unpushed = git_output(
        root, ["rev-list", "--oneline", f"{remote_head}..{local_head}"]
    )
    if unpushed:
        raise NotesSyncError(
            f"local {branch} has unpushed commits ahead of {REMOTE_NAME}/{branch}; "
            f"push or isolate them before sync-notes --execute:\n{unpushed}"
        )


def ensure_local_dev_not_ahead_of_remote(
    root: Path, local_dev_head: str, remote_dev_head: str
) -> None:
    ensure_local_branch_not_ahead_of_remote(
        root, DEV_BRANCH, local_dev_head, remote_dev_head
    )


def verify_fetched_heads(root: Path, snapshots: dict[str, dict[str, Any]]) -> None:
    for branch, snapshot in snapshots.items():
        fetched = git_output(root, ["rev-parse", f"refs/remotes/{REMOTE_NAME}/{branch}"])
        if fetched != snapshot["head"]:
            raise NotesSyncError(
                f"remote {branch} changed while preparing sync; rerun sync-notes"
            )


def branch_worktree(root: Path, branch: str) -> Path | None:
    output = git_output(root, ["worktree", "list", "--porcelain"])
    for block in output.split("\n\n"):
        lines = block.splitlines()
        if f"branch refs/heads/{branch}" in lines:
            for line in lines:
                if line.startswith("worktree "):
                    return Path(line.removeprefix("worktree "))
    return None


def ensure_clean_worktree(path: Path, label: str) -> None:
    status = run_command(
        ["git", "-C", str(path), "status", "--porcelain", "--untracked-files=all"]
    )
    if status.stdout.strip():
        raise NotesSyncError(f"local {label} worktree must be clean: {path}")
    for marker in (
        "MERGE_HEAD",
        "REBASE_HEAD",
        "CHERRY_PICK_HEAD",
        "REVERT_HEAD",
        "BISECT_LOG",
        "rebase-merge",
        "rebase-apply",
    ):
        raw = git_output(path, ["rev-parse", "--git-path", marker])
        marker_path = Path(raw) if Path(raw).is_absolute() else (path / raw)
        if marker_path.exists():
            raise NotesSyncError(
                f"local {label} worktree has in-progress Git operation ({marker}): {path}"
            )


def validate_local_update_ready(root: Path, branch: str, old_head: str) -> None:
    path = branch_worktree(root, branch)
    if path is None:
        return
    current = git_output(path, ["rev-parse", "HEAD"])
    if current != old_head:
        raise NotesSyncError(f"local {branch} changed while preparing sync")
    ensure_clean_worktree(path, branch)


def create_sync_worktree(root: Path, version: str, base: str) -> Path:
    parent = root / ".tmp" / "release" / version / "state"
    parent.mkdir(parents=True, exist_ok=True)
    path = Path(tempfile.mkdtemp(prefix="notes-sync-", dir=parent))
    path.rmdir()
    try:
        git_command(root, ["worktree", "add", "--detach", str(path), base])
    except Exception:
        if path.exists():
            path.rmdir()
        raise
    return path


def remove_sync_worktree(root: Path, path: Path) -> None:
    git_command(
        root,
        ["-c", "status.showUntrackedFiles=all", "worktree", "remove", "--force", str(path)],
    )


def make_branch_appcast_commit(
    worktree: Path, base: str, candidate: bytes, version: str, branch: str
) -> tuple[str, bool]:
    appcast_path = worktree / "appcast.xml"
    if not appcast_path.is_file():
        raise NotesSyncError(f"{branch} branch does not contain appcast.xml")
    if appcast_path.read_bytes() == candidate:
        return base, False
    appcast_path.write_bytes(candidate)
    git_command(worktree, ["add", "--", "appcast.xml"])
    git_command(worktree, ["commit", "-m", f"chore(release): sync {version} release notes"])
    return git_output(worktree, ["rev-parse", "HEAD"]), True


def merge_commit(worktree: Path, commit: str, label: str) -> str:
    current = git_output(worktree, ["rev-parse", "HEAD"])
    if git_probe(worktree, ["merge-base", "--is-ancestor", commit, current]).returncode == 0:
        return current
    if git_probe(worktree, ["merge-base", "--is-ancestor", current, commit]).returncode == 0:
        git_command(worktree, ["merge", "--ff-only", commit])
        return commit
    try:
        git_command(worktree, ["merge", "--no-edit", "--no-ff", commit])
    except NotesSyncError as error:
        raise NotesSyncError(f"merge conflict while integrating {label}: {error}") from error
    return git_output(worktree, ["rev-parse", "HEAD"])


def push_branches(
    root: Path,
    old_heads: dict[str, str],
    new_heads: dict[str, str],
) -> None:
    changed = [branch for branch in SYNC_BRANCHES if old_heads[branch] != new_heads[branch]]
    if not changed:
        return
    arguments = ["-c", "push.followTags=false", "push", "--atomic"]
    for branch in changed:
        arguments.append(
            f"--force-with-lease=refs/heads/{branch}:{old_heads[branch]}"
        )
    arguments.append(REMOTE_NAME)
    for branch in changed:
        arguments.append(f"{new_heads[branch]}:refs/heads/{branch}")
    git_command(root, arguments)


def update_local_branch(root: Path, branch: str, old_head: str, new_head: str) -> str:
    current_ref_head = git_output(root, ["rev-parse", f"refs/heads/{branch}"])
    if current_ref_head == new_head:
        return "already_at_target"
    if current_ref_head != old_head:
        raise NotesSyncError(f"local {branch} moved after remote sync")
    if git_probe(root, ["merge-base", "--is-ancestor", old_head, new_head]).returncode != 0:
        raise NotesSyncError(f"local {branch} cannot fast-forward to synchronized commit")
    path = branch_worktree(root, branch)
    if path is not None:
        current_head = git_output(path, ["rev-parse", "HEAD"])
        if current_head != old_head:
            raise NotesSyncError(f"local {branch} worktree changed before fast-forward")
        ensure_clean_worktree(path, branch)
        git_command(path, ["merge", "--ff-only", new_head])
        return "worktree_fast_forward"
    git_command(root, ["update-ref", f"refs/heads/{branch}", new_head, old_head])
    return "update_ref"


def validate_local_fast_forward(
    root: Path, branch: str, old_head: str, new_head: str
) -> None:
    if old_head == new_head:
        return
    if git_probe(root, ["merge-base", "--is-ancestor", old_head, new_head]).returncode != 0:
        raise NotesSyncError(
            f"local {branch} cannot fast-forward to synchronized commit; resolve it before syncing"
        )


def verify_remote(
    repo: str,
    version: str,
    notes: str,
    rendered: str,
    expected_heads: dict[str, str],
    *,
    expected_release_id: int | None = None,
    expected_prerelease: bool | None = None,
) -> dict[str, Any]:
    if expected_release_id is not None:
        release = fetch_release_by_id(repo, expected_release_id)
        if release.get("tag_name") != version or release.get("draft") is not False:
            raise NotesSyncError("GitHub Release tag or publication state drifted after sync")
        if expected_prerelease is not None and release.get("prerelease") != expected_prerelease:
            raise NotesSyncError("GitHub Release prerelease channel drifted after sync")
    else:
        release, _ = fetch_release(repo, version)
    if not release_body_matches(release.get("body") or "", notes):
        raise NotesSyncError("GitHub Release body does not match canonical changelog")
    branches: dict[str, Any] = {}
    for branch in SYNC_BRANCHES:
        snapshot = fetch_branch_snapshot(repo, branch)
        if snapshot["head"] != expected_heads[branch]:
            raise NotesSyncError(f"remote {branch} did not reach synchronized commit")
        item = target_item(parse_appcast(snapshot["appcast_content"]), version)
        if (item.findtext("description") or "") != rendered:
            raise NotesSyncError(
                f"remote {branch} appcast description does not match rendered changelog"
            )
        branches[branch] = {
            "head": snapshot["head"],
            "appcast_sha": snapshot["appcast_sha"],
            "appcast_sha256": snapshot["appcast_content_sha256"],
        }
    return {
        "release_body_sha256": sha256_text(normalize_body(release.get("body") or "")),
        "branches": branches,
    }


def prepare_git_sync(
    root: Path,
    version: str,
    snapshots: dict[str, dict[str, Any]],
    local_branches: dict[str, str],
    rendered: str,
) -> dict[str, Any]:
    """Build synchronized commits strictly from frozen remote main/dev heads."""
    fetch_git_branches(root)
    verify_fetched_heads(root, snapshots)
    for branch in SYNC_BRANCHES:
        ensure_local_branch_not_ahead_of_remote(
            root, branch, local_branches[branch], snapshots[branch]["head"]
        )
        validate_local_update_ready(root, branch, local_branches[branch])

    temporary_worktrees: list[Path] = []
    try:
        main_worktree = create_sync_worktree(
            root, version, f"refs/remotes/{REMOTE_NAME}/{MAIN_BRANCH}"
        )
        temporary_worktrees.append(main_worktree)
        if (main_worktree / "appcast.xml").read_bytes() != snapshots[MAIN_BRANCH]["appcast_content"]:
            raise NotesSyncError(
                "Git main appcast differs from GitHub Contents; rerun sync-notes"
            )
        main_candidate, _ = build_appcast_candidate(
            snapshots[MAIN_BRANCH]["appcast_content"], version, rendered
        )
        main_commit, _ = make_branch_appcast_commit(
            main_worktree,
            snapshots[MAIN_BRANCH]["head"],
            main_candidate,
            version,
            MAIN_BRANCH,
        )

        # Always seed dev worktree from frozen remote dev, never mutable local dev.
        dev_worktree = create_sync_worktree(
            root, version, f"refs/remotes/{REMOTE_NAME}/{DEV_BRANCH}"
        )
        temporary_worktrees.append(dev_worktree)
        if (dev_worktree / "appcast.xml").read_bytes() != snapshots[DEV_BRANCH]["appcast_content"]:
            raise NotesSyncError(
                "Git dev appcast differs from GitHub Contents; rerun sync-notes"
            )

        main_was_ancestor_of_dev = (
            git_probe(
                root,
                [
                    "merge-base",
                    "--is-ancestor",
                    snapshots[MAIN_BRANCH]["head"],
                    snapshots[DEV_BRANCH]["head"],
                ],
            ).returncode
            == 0
        )
        if main_was_ancestor_of_dev and main_commit != snapshots[MAIN_BRANCH]["head"]:
            merge_commit(dev_worktree, main_commit, f"{MAIN_BRANCH} appcast")
            merged_appcast = (dev_worktree / "appcast.xml").read_bytes()
            dev_candidate, _ = build_appcast_candidate(merged_appcast, version, rendered)
            if dev_candidate != main_candidate:
                raise NotesSyncError(
                    "integrated dev appcast differs from main candidate; reconcile the feeds before syncing"
                )
            if merged_appcast != dev_candidate:
                (dev_worktree / "appcast.xml").write_bytes(dev_candidate)
                git_command(dev_worktree, ["add", "--", "appcast.xml"])
                git_command(
                    dev_worktree,
                    ["commit", "-m", f"chore(release): sync {version} release notes"],
                )
            dev_commit = git_output(dev_worktree, ["rev-parse", "HEAD"])
        else:
            # Either main had no appcast change or remote main/dev diverged;
            # compute dev's description-only candidate independently without
            # dragging unrelated main commits into dev.
            dev_candidate, _ = build_appcast_candidate(
                snapshots[DEV_BRANCH]["appcast_content"], version, rendered
            )
            dev_commit, _ = make_branch_appcast_commit(
                dev_worktree,
                snapshots[DEV_BRANCH]["head"],
                dev_candidate,
                version,
                DEV_BRANCH,
            )

        return {
            "temporary_worktrees": temporary_worktrees,
            "new_heads": {MAIN_BRANCH: main_commit, DEV_BRANCH: dev_commit},
            "remote_main_updated": main_commit != snapshots[MAIN_BRANCH]["head"],
            "remote_dev_updated": dev_commit != snapshots[DEV_BRANCH]["head"],
            "local_main_updated": main_commit != local_branches[MAIN_BRANCH],
            "local_dev_updated": dev_commit != local_branches[DEV_BRANCH],
            "seed_source": "remote",
        }
    except Exception:
        for worktree in reversed(temporary_worktrees):
            if worktree.exists():
                try:
                    remove_sync_worktree(root, worktree)
                except NotesSyncError:
                    pass
        raise


def classify_resume_journal(
    existing: dict[str, Any] | None,
    *,
    repo: str,
    version: str,
    notes_digest: str,
    html_digest: str,
    release: dict[str, Any],
    snapshots: dict[str, dict[str, Any]],
) -> dict[str, str] | None:
    """Classify remote targets when resuming an interrupted sync-notes journal."""
    if not existing or existing.get("status") not in UNFINISHED_STATUSES:
        return None
    if (
        existing.get("repo") != repo
        or existing.get("version") != version
        or existing.get("notes_sha256") != notes_digest
        or existing.get("html_sha256") != html_digest
        or existing.get("release_id") != release["id"]
    ):
        raise NotesSyncError(
            "existing unfinished sync journal belongs to different notes, repo, or Release; inspect or resolve it before starting a new sync"
        )

    remote_heads = existing.get("remote_heads") or existing.get("prepared_heads")
    if not isinstance(remote_heads, dict):
        if existing.get("failed_stage") == "git-preparation":
            return None
        raise NotesSyncError(
            "existing unfinished sync journal is missing remote head checkpoints"
        )

    old_heads = existing.get("old_heads") or {}
    classification: dict[str, str] = {}
    for branch in SYNC_BRANCHES:
        live_head = snapshots[branch]["head"]
        if live_head == remote_heads.get(branch):
            classification[branch] = "applied"
        elif live_head == old_heads.get(branch):
            classification[branch] = "before"
        else:
            raise NotesSyncError(
                f"remote {branch} drifted since previous sync attempt ({live_head})"
            )

    current_body_sha = sha256_text(normalize_body(release.get("body") or ""))
    expected_before_sha = existing.get("before_body_sha256")
    expected_after_sha = existing.get("after_body_sha256")
    if current_body_sha == expected_after_sha:
        classification["github_release"] = "applied"
    elif current_body_sha == expected_before_sha:
        classification["github_release"] = "before"
    else:
        raise NotesSyncError(
            "GitHub Release body drifted since previous sync attempt"
        )
    return classification


def sync_notes(args: argparse.Namespace) -> None:
    if not VERSION_PATTERN.fullmatch(args.version):
        raise NotesSyncError("version must use x.y.z format")
    notes_file = args.notes_file.resolve()
    root = validate_notes_checkout(notes_file, args.execute)
    state_path = sync_state_path(root, args.version, args.state)

    if args.execute:
        lock_ctx = acquire_python_version_writer(
            root, args.version, "sync-notes", global_publish=True
        )
    else:
        lock_ctx = nullcontext()

    try:
        with lock_ctx:
            if args.execute:
                lock_root = resolve_lock_root(root)
                active = read_active_publication(lock_root)
                if active is not None:
                    raise NotesSyncError(
                        f"active release publication is unresolved for {active.get('version')} ({active.get('status')})"
                    )
            notes = read_notes(notes_file, args.version)
            rendered = render_markdown(notes)
            notes_digest = notes_sha256(notes)
            html_digest = sha256_text(rendered)
            release, _ = fetch_release(args.repo, args.version)
            snapshots = {
                branch: fetch_branch_snapshot(args.repo, branch)
                for branch in SYNC_BRANCHES
            }
            local_branches = local_branch_heads(root)
            preview = build_preview(
                args.repo,
                args.version,
                release,
                snapshots,
                local_branches,
                notes,
                rendered,
            )

            existing = read_existing_state(state_path)
            if not args.execute:
                if existing and existing.get("status") in (UNFINISHED_STATUSES | {"completed"}):
                    output = dict(preview)
                    output["existing_state"] = {
                        "status": existing.get("status"),
                        "failed_stage": existing.get("failed_stage"),
                        "updated_at": existing.get("updated_at"),
                    }
                    if existing.get("status") in UNFINISHED_STATUSES:
                        output["existing_unfinished_state"] = output["existing_state"]
                        print(
                            "warning: preserving existing unfinished sync journal on disk",
                            file=sys.stderr,
                        )
                    else:
                        print(
                            "warning: preserving existing completed sync journal on disk",
                            file=sys.stderr,
                        )
                    print(json.dumps(output, ensure_ascii=False, indent=2, sort_keys=True))
                    return
                state = {
                    "schema_version": 3,
                    "updated_at": now_utc(),
                    "repo": args.repo,
                    "version": args.version,
                    "release_id": release["id"],
                    "notes_file": str(notes_file.relative_to(root)),
                    "notes_sha256": notes_digest,
                    "html_sha256": html_digest,
                    "status": "preview",
                    "preview": preview,
                }
                if existing is None:
                    created = create_preview_file_exclusive(state_path, state)
                    if not created:
                        print(
                            "warning: preview skipped writing journal because a concurrent run created it",
                            file=sys.stderr,
                        )
                print(json.dumps(preview, ensure_ascii=False, indent=2, sort_keys=True))
                return

            body = normalize_body(notes)
            expected_before_sha = sha256_text(normalize_body(release.get("body") or ""))
            after_sha = sha256_text(body)
            classification = classify_resume_journal(
                existing,
                repo=args.repo,
                version=args.version,
                notes_digest=notes_digest,
                html_digest=html_digest,
                release=release,
                snapshots=snapshots,
            )

            if classification and classification.get("github_release") == "before" and existing:
                expected_before_sha = existing.get("before_body_sha256", expected_before_sha)

            old_heads = {branch: snapshots[branch]["head"] for branch in SYNC_BRANCHES}
            state: dict[str, Any] = {
                "schema_version": 3,
                "updated_at": now_utc(),
                "repo": args.repo,
                "version": args.version,
                "release_id": release["id"],
                "notes_file": str(notes_file.relative_to(root)),
                "notes_sha256": notes_digest,
                "html_sha256": html_digest,
                "before_body_sha256": expected_before_sha,
                "after_body_sha256": after_sha,
                "old_heads": old_heads,
                "preview": preview,
                "stages": {
                    "git_prepare": {"status": "pending", "seed_source": "remote"},
                    "remote_git": {"status": "pending", "atomic": True},
                    "local_git": {"status": "pending", "branches": {}},
                    "github_release": {
                        "status": "pending",
                        "atomic_with_git": False,
                        "conditional_write_supported": False,
                    },
                    "verification": {"status": "pending"},
                },
            }

            if classification and isinstance(existing, dict):
                prior_stages = existing.get("stages")
                if isinstance(prior_stages, dict):
                    for key in ("git_prepare", "remote_git", "local_git", "github_release", "verification"):
                        if key in prior_stages:
                            state["stages"][key] = prior_stages[key]
                for key in ("prepared_heads", "remote_heads"):
                    if key in existing:
                        state[key] = existing[key]
            prior_remote_done = isinstance(state["stages"].get("remote_git"), dict) and state["stages"]["remote_git"].get("status") == "completed"

            stage = "git-preparation"
            temporary_worktrees: list[Path] = []
            local_results: dict[str, Any] = {}
            release_action = "skipped"
            try:
                validate_origin_repository(root, args.repo)
                git_plan = prepare_git_sync(
                    root, args.version, snapshots, local_branches, rendered
                )
                temporary_worktrees = git_plan["temporary_worktrees"]
                new_heads = git_plan["new_heads"]
                remote_main_updated = git_plan["remote_main_updated"]
                remote_dev_updated = git_plan["remote_dev_updated"]
                local_main_updated = git_plan["local_main_updated"]
                local_dev_updated = git_plan["local_dev_updated"]

                state["stages"]["git_prepare"] = {
                    "status": "completed",
                    "seed_source": git_plan.get("seed_source", "remote"),
                }
                preserved_status = (
                    existing["status"]
                    if (classification and prior_remote_done and isinstance(existing, dict))
                    else "prepared"
                )
                state.update(
                    {
                        "updated_at": now_utc(),
                        "status": preserved_status,
                        "prepared_heads": new_heads,
                    }
                )
                atomic_write_json(state_path, state)

                for branch in SYNC_BRANCHES:
                    validate_local_fast_forward(
                        root,
                        branch,
                        local_branches[branch],
                        new_heads[branch],
                    )

                stage = "git-push"
                if remote_main_updated or remote_dev_updated:
                    fetch_git_branches(root)
                    verify_fetched_heads(root, snapshots)
                    push_branches(root, old_heads, new_heads)
                    remote_git_status = "updated"
                    state["stages"]["remote_git"] = {
                        "status": "completed",
                        "atomic": True,
                        "result": remote_git_status,
                        "old_heads": old_heads,
                        "new_heads": new_heads,
                    }
                    state.update(
                        {
                            "updated_at": now_utc(),
                            "status": "remote-git-updated",
                            "remote_heads": new_heads,
                        }
                    )
                    atomic_write_json(state_path, state)
                else:
                    remote_git_status = "already_synced"
                    if not prior_remote_done:
                        state["stages"]["remote_git"] = {
                            "status": "completed",
                            "atomic": True,
                            "result": remote_git_status,
                            "old_heads": old_heads,
                            "new_heads": new_heads,
                        }
                        state.update(
                            {
                                "updated_at": now_utc(),
                                "status": "remote-git-updated",
                                "remote_heads": new_heads,
                            }
                        )
                        atomic_write_json(state_path, state)

                stage = "local-update"
                for branch in SYNC_BRANCHES:
                    try:
                        branch_result = update_local_branch(
                            root, branch, local_branches[branch], new_heads[branch]
                        )
                        local_results[branch] = {"status": branch_result}
                    except NotesSyncError as local_error:
                        local_results[branch] = {
                            "status": "pending_manual_ff",
                            "error": str(local_error),
                        }
                local_partial = any(
                    entry["status"] == "pending_manual_ff"
                    for entry in local_results.values()
                )
                state["stages"]["local_git"] = {
                    "status": "partial" if local_partial else "completed",
                    "branches": local_results,
                }
                state.update(
                    {
                        "updated_at": now_utc(),
                        "status": "local-git-updated",
                    }
                )
                atomic_write_json(state_path, state)

                stage = "release"
                if preview["release_update_required"]:
                    for branch in SYNC_BRANCHES:
                        live_snap = fetch_branch_snapshot(args.repo, branch)
                        if live_snap["head"] != new_heads[branch]:
                            raise NotesSyncError(
                                f"remote {branch} drifted ({live_snap['head']}) before updating Release"
                            )
                    state.update({"updated_at": now_utc(), "status": "release-updating"})
                    atomic_write_json(state_path, state)
                    release_action = update_release_body(
                        args.repo, release, expected_before_sha, body
                    )
                state["stages"]["github_release"] = {
                    "status": "completed",
                    "atomic_with_git": False,
                    "conditional_write_supported": False,
                    "release_id": release["id"],
                    "result": release_action,
                }

                stage = "verification"
                verification = verify_remote(
                    args.repo,
                    args.version,
                    notes,
                    rendered,
                    new_heads,
                    expected_release_id=release["id"],
                    expected_prerelease=release.get("prerelease"),
                )
                state["stages"]["verification"] = {"status": "completed"}
            except NotesSyncError as error:
                state.update(
                    {
                        "updated_at": now_utc(),
                        "status": "failed",
                        "failed_stage": stage,
                        "error": str(error),
                    }
                )
                atomic_write_json(state_path, state)
                raise
            finally:
                for worktree in reversed(temporary_worktrees):
                    if worktree.exists():
                        try:
                            remove_sync_worktree(root, worktree)
                        except NotesSyncError as cleanup_error:
                            print(
                                f"warning: failed to remove temporary worktree {worktree}: {cleanup_error}",
                                file=sys.stderr,
                            )

            if any(entry["status"] == "pending_manual_ff" for entry in local_results.values()):
                local_main_updated = local_results[MAIN_BRANCH]["status"] not in {
                    "already_at_target",
                    "pending_manual_ff",
                }
                local_dev_updated = local_results[DEV_BRANCH]["status"] not in {
                    "already_at_target",
                    "pending_manual_ff",
                }
                print(
                    "warning: remote sync succeeded, but local branch fast-forward needs manual update; rerun or ff locally",
                    file=sys.stderr,
                )

            state.update(
                {
                    "updated_at": now_utc(),
                    "status": "completed",
                    "verification": verification,
                    "release_updated": preview["release_update_required"],
                    "remote_main_updated": remote_main_updated,
                    "remote_dev_updated": remote_dev_updated,
                    "local_main_updated": local_main_updated,
                    "local_dev_updated": local_dev_updated,
                    "remote_heads": new_heads,
                }
            )
            atomic_write_json(state_path, state)
            print(json.dumps(state, ensure_ascii=False, indent=2, sort_keys=True))
    except ReleaseLockError as error:
        raise NotesSyncError(str(error)) from error


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("version")
    parser.add_argument("--repo", default="tisfeng/Easydict")
    parser.add_argument("--notes-file", type=Path)
    parser.add_argument("--state", type=Path)
    parser.add_argument(
        "--execute",
        action="store_true",
        help="write the GitHub Release body, remote main/dev appcasts, and local branches",
    )
    return parser


def main() -> int:
    args = build_parser().parse_args()
    if args.notes_file is None:
        args.notes_file = Path("changelog") / f"{args.version}.md"
    try:
        sync_notes(args)
    except (NotesSyncError, OSError) as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
