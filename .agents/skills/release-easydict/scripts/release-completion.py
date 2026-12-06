#!/usr/bin/env python3
"""Finish a verified ASC publication and retain its enriched receipt after cleanup."""

from __future__ import annotations

import argparse
from functools import partial
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from typing import Any

SCRIPTS = Path(__file__).resolve().parent
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

from release_common import (  # noqa: E402
    now_iso8601,
    optional_json_object,
    read_env_file,
)

from release_issues import (  # noqa: E402
    ReleaseIssueError,
    atomic_write_json,
    plan_counts,
    read_json,
    render_summary,
    stable_hash,
)
from release_lock import (  # noqa: E402
    ReleaseLockError,
    acquire_python_version_writer,
)
from release_manifest import (  # noqa: E402
    ManifestError,
    manifest_path_for,
    read_attempt_id,
    recover_launch_manifest,
    verify_manifest_identity,
)


def source_root() -> Path:
    default_root = SCRIPTS.parents[3]
    return Path(os.environ.get("RELEASE_SOURCE_ROOT", default_root)).resolve()


def read_env_dict(path: Path) -> dict[str, str]:
    return read_env_file(path, ignore_invalid_lines=True)


def optional_json(path: Path) -> dict[str, Any] | None:
    if not path.is_file():
        return None
    try:
        return read_json(path)
    except ReleaseIssueError:
        return None


def run_locked(
    root: Path, lock_ctx: dict[str, Any], script: str, *args: object
) -> None:
    env = os.environ.copy()
    env.update(lock_ctx["child_env"])
    subprocess.run(
        [sys.executable, str(SCRIPTS / script), *(str(a) for a in args)],
        cwd=root,
        env=env,
        check=True,
        pass_fds=lock_ctx["pass_fds"],
    )


def verified_run(release_root: Path, run_id: str) -> dict[str, Any] | None:
    runs_dir = release_root / "asc" / "runs"
    path = runs_dir / f"{run_id}.json"
    try:
        record = read_json(path)
    except ReleaseIssueError as error:
        if isinstance(error.__cause__, FileNotFoundError):
            return None
        raise
    if record.get("status") != "ok" or record.get("dry_run"):
        return None
    if record.get("run_id") != run_id or record.get("workflow") != run_id.split("-", 1)[0]:
        raise ReleaseIssueError("ASC run identity does not match")
    passed = {
        step["name"]
        for step in (record.get("steps") or {}).values()
        if isinstance(step, dict) and step.get("status") == "ok"
    }
    if not {"verify_remote_release", "cleanup_release_worktree"} <= passed:
        raise ReleaseIssueError(
            "ASC run lacks final remote verification or worktree cleanup"
        )
    return record


def verify_body_provenance(
    version: str, state_root: Path, body_sha256: str | None
) -> None:
    if not body_sha256:
        return
    accepted: set[str] = set()
    notes_meta = optional_json(state_root / "release-notes.json")
    if notes_meta and notes_meta.get("version") == version:
        sha = notes_meta.get("markdown_sha256")
        if isinstance(sha, str) and sha:
            accepted.add(sha)
    pub_meta = optional_json(state_root / "published-release.json")
    if pub_meta and pub_meta.get("version") == version:
        for k in ("body_sha256", "release_notes_sha256"):
            sha = pub_meta.get(k)
            if isinstance(sha, str) and sha:
                accepted.add(sha)
    sync_meta = optional_json(state_root / "notes-sync.json")
    if (
        sync_meta
        and sync_meta.get("version") == version
        and sync_meta.get("status") == "completed"
    ):
        sha = sync_meta.get("after_body_sha256")
        if isinstance(sha, str) and sha:
            accepted.add(sha)
    if accepted and body_sha256 not in accepted:
        raise ReleaseIssueError(
            "captured GitHub Release body digest differs from frozen release notes"
        )


def resolve_release_ref(root: Path, version: str, state_root: Path) -> tuple[str | None, str | None]:
    release_env = read_env_dict(state_root / "release.env")
    version_commit = release_env.get("RELEASE_VERSION_COMMIT") or None
    candidate_ref = version_commit or f"refs/tags/{version}"
    probe = subprocess.run(
        ["git", "-C", str(root), "rev-parse", "--verify", "--quiet", f"{candidate_ref}^{{commit}}"],
        capture_output=True,
        text=True,
        check=False,
    )
    if probe.returncode == 0:
        return candidate_ref, version_commit
    return None, version_commit


def finish_followup(
    root: Path,
    release_root: Path,
    version: str,
    channel: str,
    repo: str,
    run: Any,
) -> dict[str, Any]:
    state_root = release_root / version / "state"
    state = state_root / "issue-followup"
    state.mkdir(parents=True, exist_ok=True)
    content = state / "release-content.json"
    candidates = state / "candidates.json"
    decisions = state / "decisions.json"
    plan = state / "plan.json"
    published_evidence = state_root / "published-release.json"
    notes_sync_state = state_root / "notes-sync.json"

    release_ref, version_commit = resolve_release_ref(root, version, state_root)

    if not candidates.exists():
        if not content.exists():
            capture_args: list[object] = [
                "capture",
                "--repo",
                repo,
                "--version",
                version,
                "--output",
                content,
            ]
            if version_commit:
                capture_args.extend(["--version-commit", version_commit])
            if release_ref:
                capture_args.extend(["--git-dir", root, "--release-ref", release_ref])
            run("release_content.py", *capture_args)
        captured_payload = read_json(content)
        verify_body_provenance(version, state_root, captured_payload.get("body_sha256"))

        collect_args: list[object] = [
            "collect",
            "--repo",
            repo,
            "--version",
            version,
            "--content",
            content,
            "--output",
            candidates,
        ]
        if release_ref:
            collect_args.extend(["--git-dir", root, "--release-ref", release_ref])
        run("release_issues.py", *collect_args)

    source = read_json(candidates)
    if source.get("source_sha256") != stable_hash(source):
        raise ReleaseIssueError("follow-up candidate snapshot failed its integrity check")
    provenance = source.get("provenance") or {}
    if isinstance(provenance, dict):
        verify_body_provenance(version, state_root, provenance.get("body_sha256"))

    if not decisions.exists():
        if source["candidates"]:
            raise ReleaseIssueError(
                f"Issue 跟进等待证据决策。请按 issue-followup-policy.md 审阅 "
                f"{candidates} 并生成 {decisions}"
            )
        atomic_write_json(
            decisions,
            {
                "schema_version": source["schema_version"],
                "source_sha256": source["source_sha256"],
                "decisions": [],
            },
        )

    if plan.exists():
        saved = read_json(plan)
        saved_initial = saved.get("initial_channel", saved.get("channel"))
        channel_ok = saved.get("channel") == channel or saved_initial == channel
        if (
            saved.get("repository"),
            saved.get("version"),
            saved.get("source_sha256"),
            saved.get("decision_sha256"),
            saved.get("plan_sha256"),
        ) != (
            repo,
            version,
            source["source_sha256"],
            stable_hash(read_json(decisions)),
            stable_hash(saved),
        ) or not channel_ok:
            raise ReleaseIssueError("frozen follow-up plan does not match its inputs")
        if saved.get("executed") is True:
            return saved

    args: list[object] = [
        "--repo",
        repo,
        "--version",
        version,
        "--channel",
        channel,
        "--candidates",
        candidates,
        "--decisions",
        decisions,
        "--plan",
        plan,
        "--summary",
        state / "summary.md",
        "--state",
        state / "actions.json",
    ]
    if published_evidence.is_file():
        args.extend(["--published-evidence", published_evidence])
    if notes_sync_state.is_file():
        args.extend(["--notes-sync-state", notes_sync_state])
    if not plan.exists():
        run("release_issues.py", "apply", *args)
    run("release_issues.py", "apply", *args, "--execute")
    return read_json(plan)


def read_attempt_env(release_root: Path, version: str) -> dict[str, str]:
    primary = release_root / version / "attempt.env"
    if primary.is_file():
        return read_env_dict(primary)
    legacy = release_root / version / "state" / "attempt.env"
    return read_env_dict(legacy)


def collect_audit_receipt_fields(
    release_root: Path, version: str, plan: dict[str, Any]
) -> dict[str, Any]:
    state_root = release_root / version / "state"
    actions = optional_json(state_root / "issue-followup" / "actions.json") or {}
    return {
        "attempt": read_attempt_env(release_root, version),
        "notes_metadata": optional_json(state_root / "release-notes.json"),
        "published_release": optional_json(state_root / "published-release.json"),
        "git_refs": {
            "draft_refs": read_env_dict(state_root / "draft-refs.env"),
            "publish_git": read_env_dict(state_root / "publish-git.env"),
        },
        "issue_actions": {
            "source_sha256": plan.get("source_sha256"),
            "decision_sha256": plan.get("decision_sha256"),
            "plan_sha256": plan.get("plan_sha256"),
            "counts": plan_counts(plan),
            "issues": actions.get("issues", {}),
            "prs": actions.get("prs", {}),
        },
        "timings": optional_json(state_root / "timings.json"),
    }


def collect_build_metrics(
    release_root: Path, version: str
) -> dict[str, Any] | None:
    state_root = release_root / version / "state"
    metrics = optional_json_object(state_root / "cas-metrics.json")
    if metrics is None:
        return None
    if metrics.get("version") != version or metrics.get("archive_exit_status") != 0:
        return None
    release_meta = read_env_dict(state_root / "release.env")
    expected_commit = release_meta.get("RELEASE_VERSION_COMMIT", "")
    if not expected_commit or metrics.get("version_commit") != expected_commit:
        return None
    build_meta = read_env_dict(state_root / "build.env")
    if not build_meta or build_meta.get("RELEASE_BUILD_VERSION_COMMIT") != expected_commit:
        return None
    expected_archive_id = build_meta.get("RELEASE_BUILD_ARCHIVE_ID", "")
    recorded_archive_id = str(metrics.get("archive_invocation_id") or "")
    if not expected_archive_id or recorded_archive_id != expected_archive_id:
        return None
    attempt_id = read_attempt_id(release_root, version)
    recorded_attempt = str(metrics.get("attempt_id") or "")
    if attempt_id:
        if recorded_attempt != attempt_id:
            return None
    elif recorded_attempt:
        return None
    return metrics


def verify_run_attempt_ownership(
    release_root: Path,
    version: str,
    run_id: str,
    *,
    expected_workflow: str | None = None,
    expected_channel: str | None = None,
    expected_draft_mode: str | None = None,
    expected_build_number: str | None = None,
    expected_force_clean: str | None = None,
    expected_repository: str | None = None,
    fallback_attempt_id: str | None = None,
) -> None:
    root = release_root.parents[1]
    asc_dir = (release_root / "asc").resolve()
    state_attempt = read_attempt_id(release_root, version) or (fallback_attempt_id or "")
    manifest_file = manifest_path_for(asc_dir, run_id)
    if not manifest_file.is_file():
        recover_launch_manifest(root, run_id)
    if manifest_file.is_file():
        try:
            verify_manifest_identity(
                root,
                run_id,
                expected_version=version,
                expected_workflow=expected_workflow,
                expected_channel=expected_channel,
                expected_draft_mode=expected_draft_mode,
                expected_build_number=expected_build_number,
                expected_force_clean=expected_force_clean,
                expected_repository=expected_repository,
                fallback_attempt_id=fallback_attempt_id,
            )
        except ManifestError as error:
            raise ReleaseIssueError(str(error)) from error
    elif state_attempt:
        raise ReleaseIssueError(
            f"ASC run {run_id} lacks manifest for active artifact attempt {state_attempt}"
        )


def _extract_launch_params(record: dict[str, Any] | None, fallback_channel: str) -> dict[str, str]:
    params = (record or {}).get("params") or {}
    return {
        "channel": str(params.get("CHANNEL") or fallback_channel),
        "draft_mode": str(params.get("DRAFT_MODE") or "normal"),
        "build_number": str(params.get("BUILD_NUMBER") or ""),
        "force_clean": str(params.get("FORCE_CLEAN") or "0"),
    }


def complete(run_id: str, repo: str) -> int:
    root = source_root()
    release_root = root / ".tmp" / "release"
    receipts = release_root / "asc" / "completion"
    path = receipts / f"{run_id}.json"

    record: dict[str, Any] | None = None
    receipt = read_json(path) if path.exists() else None
    if receipt is None:
        record = verified_run(release_root, run_id)
        if record is None:
            # Another process may have removed the ASC record during cleanup.
            if not path.exists():
                return 3  # The ASC workflow still needs to run or resume.
            receipt = read_json(path)
        else:
            version = record["params"]["VERSION"]
            channel = record["params"].get("CHANNEL", "beta")
    if receipt is not None:
        version = receipt["version"]
        channel = receipt["channel"]
        if receipt["run_id"] != run_id or receipt["repository"] != repo:
            raise ReleaseIssueError("completion receipt identity does not match")

    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version) or channel not in {"beta", "stable"}:
        raise ReleaseIssueError("invalid version or channel in release state")

    receipts.mkdir(parents=True, exist_ok=True)
    with acquire_python_version_writer(root, version, "completion") as lock_ctx:
        run = partial(run_locked, root, lock_ctx)
        if path.exists():
            receipt = read_json(path)
            if receipt["repository"] != repo:
                raise ReleaseIssueError("completion receipt repository does not match")
        if receipt is None:
            launch_params = _extract_launch_params(record, channel)
            manifest_channel = launch_params["channel"]
        else:
            lp = receipt.get("launch_params")
            if isinstance(lp, dict) and lp.get("channel") in {"beta", "stable"}:
                launch_params = {
                    "channel": str(lp["channel"]),
                    "draft_mode": str(lp.get("draft_mode") or "normal"),
                    "build_number": str(lp.get("build_number") or ""),
                    "force_clean": str(lp.get("force_clean") or "0"),
                }
            else:
                run_file = release_root / "asc" / "runs" / f"{run_id}.json"
                saved_record = read_json(run_file) if run_file.is_file() else None
                fallback_ch = receipt.get("initial_channel") or channel
                launch_params = _extract_launch_params(saved_record, fallback_ch)
            manifest_channel = receipt.get("initial_channel") or launch_params["channel"]
        if receipt is None or not receipt.get("cleanup_completed"):
            cleanup_marker = release_root / "asc" / "cleanup" / f"{version}.json"
            fallback_attempt: str | None = None
            resuming_asc_delete = False
            if cleanup_marker.is_file():
                marker_data = read_json(cleanup_marker)
                if marker_data.get("run_id") == run_id:
                    if isinstance(marker_data.get("attempt_id"), str):
                        fallback_attempt = marker_data["attempt_id"]
                    if marker_data.get("deleting_asc") is True and not (release_root / version).exists():
                        resuming_asc_delete = True
            asc_dir = (release_root / "asc").resolve()
            if not resuming_asc_delete and (
                (release_root / version).exists()
                or (asc_dir / "runs" / f"{run_id}.json").is_file()
                or manifest_path_for(asc_dir, run_id).is_file()
            ):
                verify_run_attempt_ownership(
                    release_root,
                    version,
                    run_id,
                    expected_workflow=run_id.split("-", 1)[0],
                    expected_channel=manifest_channel,
                    expected_draft_mode=launch_params["draft_mode"],
                    expected_build_number=launch_params["build_number"],
                    expected_force_clean=launch_params["force_clean"],
                    expected_repository=repo,
                    fallback_attempt_id=fallback_attempt,
                )
        if receipt is None:
            plan = finish_followup(root, release_root, version, channel, repo, run)
            audit = collect_audit_receipt_fields(release_root, version, plan)
            build_metrics = collect_build_metrics(release_root, version)
            receipt = {
                "schema_version": 2,
                "run_id": run_id,
                "version": version,
                "initial_channel": plan.get("initial_channel", channel),
                "channel": plan["channel"],
                "launch_params": launch_params,
                "repository": repo,
                "url": plan["release"]["url"],
                "title": plan["release"]["name"] or version,
                "notes": f"changelog/{version}.md",
                "summary": render_summary(plan),
                "cleanup_completed": False,
                "audit": audit,
            }
            if build_metrics is not None:
                receipt["build_metrics"] = build_metrics
            atomic_write_json(path, receipt)

        if not receipt["cleanup_completed"]:
            run("release-cleanup.py", version, "--run-id", run_id)
            run("release-cleanup.py", version, "--run-id", run_id, "--execute")
            receipt["cleanup_completed"] = True
            receipt["cleanup"] = {
                "run_id": run_id,
                "completed_at": now_iso8601(),
                "verified": True,
            }
            atomic_write_json(path, receipt)

    print(f"Easydict {version} ({receipt['channel']}) 发布完成")
    print(f"{receipt['title']} · {receipt['url']}")
    print(receipt["summary"])
    print(f"更新日志：{receipt['notes']}")
    print(f"运行 ID：{run_id}")
    print(f"本地归档已清理。完成记录：{path}")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("run_id")
    parser.add_argument("--repo", required=True)
    args = parser.parse_args()
    if not re.fullmatch(r"(publish|release)-[A-Za-z0-9_.-]+", args.run_id):
        parser.error("invalid publication run ID")
    try:
        return complete(args.run_id, args.repo)
    except (
        ReleaseIssueError,
        ReleaseLockError,
        OSError,
        ValueError,
        KeyError,
        subprocess.CalledProcessError,
    ) as error:
        print(f"发布收尾尚未完成：{error}", file=sys.stderr)
        print(f"恢复命令：release-easydict.sh resume {args.run_id}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
