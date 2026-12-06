"""Release preflight checks, lifecycle orchestration, post-publish completion, and safe local cleanup."""

from __future__ import annotations

import argparse
from contextlib import nullcontext
from datetime import datetime, timezone
import errno
from functools import partial
import json
import os
from pathlib import Path
import plistlib
import re
import secrets
import shutil
import subprocess
import sys
import tempfile
import time
from typing import Any
import xml.etree.ElementTree as ET

from .core import (
    DEFAULT_REPOSITORY,
    SPARKLE_NS,
    VERSION_RE,
    ReleaseContext,
    ReleaseError,
    atomic_write_json,
    now_iso8601,
    optional_json_object,
    read_env_file,
    read_json_object,
    validate_release_credential,
    version_is_greater,
)
from .github_verify import fetch_release_snapshot, step_verify_local_release, verify_github_release_ready
from .locks import (
    ENV_STAGE_FD,
    ReleaseLockError,
    acquire_coordinator_locks,
    acquire_python_version_writer,
    check_active_publication,
    is_exclusively_locked,
    lock_files,
    resolve_lock_root,
    run_isolated,
)
from .manifest import (
    ManifestError,
    bind_launch_run_id,
    ensure_attempt_id,
    extract_run_id,
    manifest_path_for,
    prepare_launch_spec,
    read_attempt_id,
    verify_generation_ownership,
    verify_resume,
)

GENERATED_ENTRIES = {
    ".DS_Store", "attempt.env", "Easydict-notarization.zip", "Easydict.xcarchive",
    "appcast", "artifacts", "derived-data", "dev-sync", "export", "logs", "notary",
    "publish-integration", "publish-main-integration", "replacement", "stale",
    "state", "tools", "verify", "worktree",
}
REQUIRED_COMPLETION_STEPS = {"verify_remote_release", "cleanup_release_worktree"}
FINAL_RUN_STATUSES = {"ok", "error", "failed", "cancelled", "terminal"}


class CleanupError(ReleaseError):
    """Raised when a safety gate prevents local release cleanup."""


# MARK: - Workflow Preflight Steps


def step_preflight_environment(ctx: ReleaseContext) -> None:
    with ctx.timed_step("preflight_environment"):
        for tool in ("git", "python3", "jq", "gh", "shasum", "security", "xcrun", "xcodebuild", "asc", "openssl"):
            if not shutil.which(tool, path=ctx.env.get("PATH")):
                raise ReleaseError(f"required release tool not found on PATH: {tool}")
        top = Path(ctx.git("rev-parse", "--show-toplevel").stdout.strip()).resolve()
        if top != ctx.source_root:
            raise ReleaseError(f"RELEASE_SOURCE_ROOT must be the Git repository root: {ctx.source_root}")
        ctx.validate_remote_urls()
        ctx.run(["gh", "auth", "status"])
        cfg = ctx.env.get("ASC_CONFIG_PATH") or ctx.env.get("EASYDICT_RELEASE_ASC_CONFIG") or str(Path.home() / ".config/easydict/release/asc-config.json")
        if Path(cfg).is_file():
            validate_release_credential(Path(cfg), ctx.env.get("ASC_PROFILE") or "Easydict Release")
        else:
            ctx.run(["asc", "auth", "status"])
        ctx.log("release environment preflight passed")


def _remote_latest_version(ctx: ReleaseContext) -> str:
    spec = f"refs/remotes/{ctx.remote}/{ctx.main_branch}:appcast.xml"
    if ctx.git("cat-file", "-e", spec, check=False).returncode != 0:
        return ""
    xml_text = ctx.git("cat-file", "-p", spec).stdout
    versions = [
        (item.findtext(f"{{{SPARKLE_NS}}}shortVersionString") or "").strip()
        for item in ET.fromstring(xml_text).findall("./channel/item")
    ]
    valid = [v for v in versions if VERSION_RE.fullmatch(v)]
    return max(valid, key=lambda v: tuple(int(p) for p in v.split("."))) if valid else ""


def step_preflight_release(ctx: ReleaseContext) -> None:
    ctx.require_version()
    with ctx.timed_step("preflight_release"):
        if ctx.channel not in ("beta", "stable"):
            raise ReleaseError(f"CHANNEL must be beta or stable (got {ctx.channel!r})")
        check_active_publication(ctx.source_root, ctx.version, env_map=ctx.env)
        ctx.load_source_metadata()
        ctx.verify_notes_snapshot()

        latest = _remote_latest_version(ctx)
        if latest and not version_is_greater(ctx.version, latest):
            raise ReleaseError(f"release version {ctx.version} must be greater than latest published version {latest}")

        if ctx.is_replacement:
            ctx.load_replacement_metadata()
        else:
            obj_oid, _ = ctx.remote_tag_oids()
            if obj_oid:
                raise ReleaseError(f"remote Tag {ctx.version} already exists ({obj_oid}); use --replace-draft to replace an unpublished Draft")
            if fetch_release_snapshot(ctx) is not None:
                raise ReleaseError(f"GitHub Release or Draft {ctx.version} already exists; use --replace-draft for an unpublished Draft")
        ctx.log(f"release preflight passed for {ctx.version} ({ctx.channel})")


def verify_reusable_draft(ctx: ReleaseContext) -> None:
    ctx.require_version()
    check_active_publication(ctx.source_root, ctx.version, env_map=ctx.env)
    ctx.load_release_metadata()
    ctx.verify_notes_snapshot()
    ctx.load_draft_refs_metadata()
    if ctx.is_replacement or ctx.replacement_dir.exists():
        raise ReleaseError("incomplete Draft replacement state detected; complete or rerun `draft --replace-draft` first")
    step_verify_local_release(ctx)
    verify_github_release_ready(ctx)


def step_preflight_publish(ctx: ReleaseContext) -> None:
    ctx.require_version()
    with ctx.timed_step("preflight_publish", global_publish=True):
        verify_reusable_draft(ctx)
        ctx.log(f"publish preflight passed for {ctx.version} ({ctx.channel})")


# MARK: - Completion Receipt & Issue Follow-Up


def _optional_json(path: Path) -> dict[str, Any] | None:
    if not path.is_file():
        return None
    try:
        return read_json_object(path, error_type=ReleaseError)
    except ReleaseError:
        return None


def _run_issue_module(root: Path, lock_ctx: dict[str, Any], script: str, *args: object) -> None:
    scripts_dir = root / ".agents/skills/release-easydict/scripts"
    env = os.environ.copy()
    env.update(lock_ctx["child_env"])
    subprocess.run(
        [sys.executable, str(scripts_dir / script), *(str(a) for a in args)],
        cwd=root, env=env, check=True, pass_fds=lock_ctx["pass_fds"],
    )


def _verified_run(release_root: Path, run_id: str) -> dict[str, Any] | None:
    path = release_root / "asc/runs" / f"{run_id}.json"
    if not path.is_file():
        return None
    record = read_json_object(path, error_type=ReleaseError)
    if record.get("status") != "ok" or record.get("dry_run"):
        return None
    if record.get("run_id") != run_id or record.get("workflow") != run_id.split("-", 1)[0]:
        raise ReleaseError("ASC run identity does not match")
    passed = {
        s["name"]
        for s in (record.get("steps") or {}).values()
        if isinstance(s, dict) and s.get("status") == "ok"
    }
    if not REQUIRED_COMPLETION_STEPS <= passed:
        raise ReleaseError("ASC run lacks final remote verification or worktree cleanup")
    return record


def _verify_body_provenance(version: str, state_root: Path, body_sha256: str | None) -> None:
    if not body_sha256:
        return
    accepted: set[str] = set()
    notes_meta = _optional_json(state_root / "release-notes.json")
    if notes_meta and notes_meta.get("version") == version and isinstance(notes_meta.get("markdown_sha256"), str):
        accepted.add(notes_meta["markdown_sha256"])
    pub_meta = _optional_json(state_root / "published-release.json")
    if pub_meta and pub_meta.get("version") == version:
        for k in ("body_sha256", "release_notes_sha256"):
            if isinstance(pub_meta.get(k), str) and pub_meta[k]:
                accepted.add(pub_meta[k])
    sync_meta = _optional_json(state_root / "notes-sync.json")
    if sync_meta and sync_meta.get("version") == version and sync_meta.get("status") == "completed":
        if isinstance(sync_meta.get("after_body_sha256"), str) and sync_meta["after_body_sha256"]:
            accepted.add(sync_meta["after_body_sha256"])
    if accepted and body_sha256 not in accepted:
        raise ReleaseError("captured GitHub Release body digest differs from frozen release notes")


def finish_followup(root: Path, release_root: Path, version: str, channel: str, repo: str, lock_ctx: dict[str, Any]) -> dict[str, Any]:
    scripts_dir = root / ".agents/skills/release-easydict/scripts"
    if str(scripts_dir) not in sys.path:
        sys.path.insert(0, str(scripts_dir))
    import release_issues

    state_root = release_root / version / "state"
    state = state_root / "issue-followup"
    state.mkdir(parents=True, exist_ok=True)
    content, candidates, decisions, plan = (
        state / "release-content.json", state / "candidates.json", state / "decisions.json", state / "plan.json"
    )
    published_evidence, notes_sync_state = state_root / "published-release.json", state_root / "notes-sync.json"

    vc = read_env_file(state_root / "release.env").get("RELEASE_VERSION_COMMIT") or None
    cand_ref = vc or f"refs/tags/{version}"
    probe = subprocess.run(["git", "-C", str(root), "rev-parse", "--verify", "--quiet", f"{cand_ref}^{{commit}}"], capture_output=True, text=True, check=False)
    release_ref = cand_ref if probe.returncode == 0 else None

    if not candidates.exists():
        if not content.exists():
            cap_args: list[object] = ["capture", "--repo", repo, "--version", version, "--output", content]
            if vc:
                cap_args.extend(["--version-commit", vc])
            if release_ref:
                cap_args.extend(["--git-dir", root, "--release-ref", release_ref])
            _run_issue_module(root, lock_ctx, "release_content.py", *cap_args)
        _verify_body_provenance(version, state_root, release_issues.read_json(content).get("body_sha256"))
        col_args: list[object] = ["collect", "--repo", repo, "--version", version, "--content", content, "--output", candidates]
        if release_ref:
            col_args.extend(["--git-dir", root, "--release-ref", release_ref])
        _run_issue_module(root, lock_ctx, "release_issues.py", *col_args)

    source = release_issues.read_json(candidates)
    if source.get("source_sha256") != release_issues.stable_hash(source):
        raise ReleaseError("follow-up candidate snapshot failed its integrity check")
    prov = source.get("provenance") or {}
    if isinstance(prov, dict):
        _verify_body_provenance(version, state_root, prov.get("body_sha256"))

    if not decisions.exists():
        if source["candidates"]:
            raise ReleaseError(f"Issue 跟进等待证据决策。请按 issue-followup-policy.md 审阅 {candidates} 并生成 {decisions}")
        atomic_write_json(decisions, {"schema_version": source["schema_version"], "source_sha256": source["source_sha256"], "decisions": []})

    if plan.exists():
        saved = release_issues.read_json(plan)
        saved_init = saved.get("initial_channel", saved.get("channel"))
        dec_hash = release_issues.stable_hash(release_issues.read_json(decisions))
        if (saved.get("repository"), saved.get("version"), saved.get("source_sha256"), saved.get("decision_sha256"), saved.get("plan_sha256")) != (
            repo, version, source["source_sha256"], dec_hash, release_issues.stable_hash(saved)
        ) or not (saved.get("channel") == channel or saved_init == channel):
            raise ReleaseError("frozen follow-up plan does not match its inputs")
        if saved.get("executed") is True:
            return saved

    apply_args: list[object] = [
        "--repo", repo, "--version", version, "--channel", channel,
        "--candidates", candidates, "--decisions", decisions,
        "--plan", plan, "--summary", state / "summary.md", "--state", state / "actions.json",
    ]
    if published_evidence.is_file():
        apply_args.extend(["--published-evidence", published_evidence])
    if notes_sync_state.is_file():
        apply_args.extend(["--notes-sync-state", notes_sync_state])
    if not plan.exists():
        _run_issue_module(root, lock_ctx, "release_issues.py", "apply", *apply_args)
    _run_issue_module(root, lock_ctx, "release_issues.py", "apply", *apply_args, "--execute")
    return release_issues.read_json(plan)


def _collect_build_metrics(release_root: Path, version: str) -> dict[str, Any] | None:
    state_root = release_root / version / "state"
    metrics = optional_json_object(state_root / "cas-metrics.json")
    if metrics is None or metrics.get("version") != version or metrics.get("archive_exit_status") != 0:
        return None
    expected_commit = read_env_file(state_root / "release.env").get("RELEASE_VERSION_COMMIT", "")
    build_meta = read_env_file(state_root / "build.env")
    if not expected_commit or metrics.get("version_commit") != expected_commit or build_meta.get("RELEASE_BUILD_VERSION_COMMIT") != expected_commit:
        return None
    expected_arc = build_meta.get("RELEASE_BUILD_ARCHIVE_ID", "")
    if not expected_arc or str(metrics.get("archive_invocation_id") or "") != expected_arc:
        return None
    if str(metrics.get("attempt_id") or "") != read_attempt_id(release_root, version):
        return None
    return metrics


def complete(run_id: str, repo: str, *, source_root: Path | None = None) -> int:
    if not re.fullmatch(r"(publish|release)-[A-Za-z0-9_.-]+", run_id):
        raise ReleaseError("invalid publication run ID")
    root = (source_root or Path(os.environ.get("RELEASE_SOURCE_ROOT", Path(__file__).resolve().parents[4]))).resolve()
    release_root = root / ".tmp/release"
    receipts = release_root / "asc/completion"
    path = receipts / f"{run_id}.json"

    scripts_dir = root / ".agents/skills/release-easydict/scripts"
    if str(scripts_dir) not in sys.path:
        sys.path.insert(0, str(scripts_dir))
    import release_issues

    record: dict[str, Any] | None = None
    receipt = _optional_json(path)
    if receipt is None:
        record = _verified_run(release_root, run_id)
        if record is None:
            return 3
        version, channel = record["params"]["VERSION"], record["params"].get("CHANNEL", "beta")
    else:
        version, channel = receipt["version"], receipt["channel"]
        if receipt.get("run_id") != run_id or receipt.get("repository") != repo:
            raise ReleaseError("completion receipt identity does not match")
    if not VERSION_RE.fullmatch(version) or channel not in {"beta", "stable"}:
        raise ReleaseError("invalid version or channel in release state")

    def _lp(rec: dict[str, Any] | None, fb_ch: str) -> dict[str, str]:
        p = (rec or {}).get("params") or {}
        return {
            "channel": str(p.get("CHANNEL") or fb_ch),
            "draft_mode": str(p.get("DRAFT_MODE") or "normal"),
            "build_number": str(p.get("BUILD_NUMBER") or ""),
            "force_clean": str(p.get("FORCE_CLEAN") or "0"),
        }

    receipts.mkdir(parents=True, exist_ok=True)
    with acquire_python_version_writer(root, version, "completion") as lock_ctx:
        if path.exists():
            receipt = read_json_object(path, error_type=ReleaseError)
            if receipt.get("repository") != repo:
                raise ReleaseError("completion receipt repository does not match")
        if receipt is None:
            launch_params = _lp(record, channel)
            manifest_channel = launch_params["channel"]
        else:
            lp = receipt.get("launch_params")
            if isinstance(lp, dict) and lp.get("channel") in {"beta", "stable"}:
                launch_params = {k: str(lp.get(k) or ("normal" if k == "draft_mode" else "0" if k == "force_clean" else "")) for k in ("channel", "draft_mode", "build_number", "force_clean")}
            else:
                rf = release_root / "asc/runs" / f"{run_id}.json"
                launch_params = _lp(_optional_json(rf), receipt.get("initial_channel") or channel)
            manifest_channel = receipt.get("initial_channel") or launch_params["channel"]

        if receipt is None or not receipt.get("cleanup_completed"):
            marker = release_root / "asc/cleanup" / f"{version}.json"
            fb_att: str | None = None
            resuming_asc_delete = False
            if marker.is_file():
                md = read_json_object(marker, error_type=ReleaseError)
                if md.get("run_id") == run_id:
                    fb_att = md.get("attempt_id") if isinstance(md.get("attempt_id"), str) else None
                    resuming_asc_delete = bool(md.get("deleting_asc") is True and not (release_root / version).exists())
            asc_dir = (release_root / "asc").resolve()
            if not resuming_asc_delete and (
                (release_root / version).exists()
                or (asc_dir / "runs" / f"{run_id}.json").is_file()
                or manifest_path_for(asc_dir, run_id).is_file()
            ):
                verify_generation_ownership(
                    release_root, version, run_id,
                    expected_workflow=run_id.split("-", 1)[0], expected_channel=manifest_channel,
                    expected_draft_mode=launch_params["draft_mode"], expected_build_number=launch_params["build_number"],
                    expected_force_clean=launch_params["force_clean"], expected_repository=repo,
                    fallback_attempt_id=fb_att,
                )

        if receipt is None:
            plan = finish_followup(root, release_root, version, channel, repo, lock_ctx)
            state_root = release_root / version / "state"
            actions = _optional_json(state_root / "issue-followup/actions.json") or {}
            attempt_p = release_root / version / "attempt.env"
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
                "summary": release_issues.render_summary(plan),
                "cleanup_completed": False,
                "audit": {
                    "attempt": read_env_file(attempt_p if attempt_p.is_file() else state_root / "attempt.env"),
                    "notes_metadata": _optional_json(state_root / "release-notes.json"),
                    "published_release": _optional_json(state_root / "published-release.json"),
                    "git_refs": {
                        "draft_refs": read_env_file(state_root / "draft-refs.env"),
                        "publish_git": read_env_file(state_root / "publish-git.env"),
                    },
                    "issue_actions": {
                        "source_sha256": plan.get("source_sha256"),
                        "decision_sha256": plan.get("decision_sha256"),
                        "plan_sha256": plan.get("plan_sha256"),
                        "counts": release_issues.plan_counts(plan),
                        "issues": actions.get("issues", {}),
                        "prs": actions.get("prs", {}),
                    },
                    "timings": _optional_json(state_root / "timings.json"),
                },
            }
            bm = _collect_build_metrics(release_root, version)
            if bm is not None:
                receipt["build_metrics"] = bm
            atomic_write_json(path, receipt)

        if not receipt["cleanup_completed"]:
            cleanup(version, run_id=run_id, execute=False, source_root=root, lock_held=True)
            cleanup(version, run_id=run_id, execute=True, source_root=root, lock_held=True)
            receipt["cleanup_completed"] = True
            receipt["cleanup"] = {"run_id": run_id, "completed_at": now_iso8601(), "verified": True}
            atomic_write_json(path, receipt)

    print(f"Easydict {version} ({receipt['channel']}) 发布完成")
    print(f"{receipt['title']} · {receipt['url']}")
    print(receipt["summary"])
    print(f"更新日志：{receipt['notes']}")
    print(f"运行 ID：{run_id}")
    print(f"本地归档已清理。完成记录：{path}")
    return 0


# MARK: - Safe Local Cleanup


def _git_out(root: Path, *args: str) -> str:
    res = subprocess.run(["git", "-C", str(root), *args], capture_output=True, text=True, check=False)
    if res.returncode:
        raise CleanupError(res.stderr.strip() or f"git {' '.join(args)} failed")
    return res.stdout


def _check_cleanup_layout(root: Path, release_root: Path, version_dir: Path, marker: Path) -> None:
    if Path(_git_out(root, "rev-parse", "--show-toplevel").strip()).resolve() != root:
        raise CleanupError("RELEASE_SOURCE_ROOT must be the Git repository root")
    for p in (root / ".tmp", release_root, release_root / "asc", release_root / "asc/runs", release_root / "asc/manifests", release_root / "asc/cleanup", marker, version_dir):
        if p.is_symlink():
            raise CleanupError(f"refusing symlink in release path: {p}")


def _matching_runs(runs_dir: Path, version: str) -> list[tuple[Path, dict[str, Any]]]:
    if not runs_dir.exists():
        return []
    matches: list[tuple[Path, dict[str, Any]]] = []
    for p in runs_dir.glob("*.json"):
        if p.is_symlink():
            raise CleanupError(f"refusing symlinked run record: {p}")
        run = read_json_object(p, error_type=CleanupError)
        if isinstance(run.get("params"), dict) and run["params"].get("VERSION") == version:
            matches.append((p, run))
    return matches


def _is_qualifying_run(run: dict[str, Any]) -> bool:
    steps = run.get("steps", {})
    passed = {
        s.get("name")
        for s in (steps.values() if isinstance(steps, dict) else ())
        if isinstance(s, dict) and s.get("status") == "ok" and isinstance(s.get("name"), str)
    }
    return run.get("workflow") in {"publish", "release"} and run.get("status") == "ok" and run.get("dry_run") is not True and REQUIRED_COMPLETION_STEPS <= passed


def _registered_worktrees(root: Path, version_dir: Path) -> list[Path]:
    paths: list[Path] = []
    for line in _git_out(root, "worktree", "list", "--porcelain").splitlines():
        if line.startswith("worktree "):
            p = Path(line.removeprefix("worktree ")).resolve()
            if p == version_dir or version_dir in p.parents:
                paths.append(p)
    return sorted(paths, key=lambda p: len(p.parts), reverse=True)


def _validate_cleanup_targets(version_dir: Path, worktrees: list[Path]) -> None:
    if not version_dir.is_dir():
        raise CleanupError(f"release directory missing: {version_dir}")
    unknown = {p.name for p in version_dir.iterdir()} - GENERATED_ENTRIES
    if unknown:
        raise CleanupError(f"unknown release entries; inspect manually: {', '.join(sorted(unknown))}")
    for entry in version_dir.iterdir():
        if entry.is_symlink():
            raise CleanupError(f"refusing symlinked release entry: {entry}")
    registered = set(worktrees)
    cands = [version_dir / rel for rel in ("worktree", "dev-sync", "publish-integration", "publish-main-integration", "replacement/backup/worktree")]
    stale = version_dir / "stale"
    if stale.exists():
        cands.extend(att / "worktree" for att in stale.iterdir() if att.is_dir())
    for p in cands:
        if p.exists() and (p / ".git").exists() and p.resolve() not in registered:
            raise CleanupError(f"unregistered Git worktree: {p}")
    for p in worktrees:
        if not p.is_dir():
            raise CleanupError(f"registered worktree missing: {p}")
        if _git_out(p, "status", "--porcelain", "--untracked-files=all").strip():
            raise CleanupError(f"worktree has local changes: {p}")


def _remove_path(path: Path) -> None:
    if path.is_symlink():
        raise CleanupError(f"refusing symlink: {path}")
    if path.is_dir():
        for att in range(5):
            try:
                shutil.rmtree(path)
                return
            except OSError as err:
                if err.errno != errno.ENOTEMPTY or att == 4 or not path.exists():
                    if not path.exists():
                        return
                    raise
                time.sleep(0.1)
    elif path.exists():
        path.unlink()


def _collect_deletion_inventory(release_root: Path, version: str, matches: list[tuple[Path, dict[str, Any]]]) -> dict[str, list[str]]:
    asc_dir = (release_root / "asc").resolve()
    manifests_dir = asc_dir / "manifests"
    inv: dict[str, list[str]] = {"manifests": [], "launches": [], "workflows": [], "runs": []}

    def add(kind: str, val: str) -> None:
        if val not in inv[kind]:
            inv[kind].append(val)

    def add_wf(raw: Any) -> None:
        if isinstance(raw, str) and raw:
            wp = Path(raw).resolve()
            if wp.parent == asc_dir and wp.name.startswith(f"asc-workflow-{version}-"):
                add("workflows", str(wp))

    for p, run in matches:
        add("runs", str(p.resolve()))
        add_wf(run.get("workflow_file", ""))
        rid = run.get("run_id")
        if isinstance(rid, str) and rid:
            mp = manifests_dir / f"{rid}.json"
            if mp.is_symlink():
                raise CleanupError(f"refusing symlinked manifest: {mp}")
            if mp.exists():
                add("manifests", str(mp.resolve()))
                add_wf(read_json_object(mp, error_type=CleanupError).get("workflow_file", ""))

    if asc_dir.is_dir():
        for extra in sorted(asc_dir.glob(f"asc-workflow-{version}-*.json")):
            if not extra.is_symlink() and extra.is_file():
                add("workflows", str(extra.resolve()))
        launches_dir = asc_dir / "launches"
        if launches_dir.is_dir():
            for extra in sorted(launches_dir.glob(f"{version}-*.json")):
                if not extra.is_symlink() and extra.is_file():
                    add("launches", str(extra.resolve()))
    return inv


def _validate_deletion_inventory(release_root: Path, version: str, marker_run_id: str, inv: dict[str, list[str]]) -> dict[str, list[Path]]:
    asc_dir = (release_root / "asc").resolve()
    allowed_rids: set[str] = {marker_run_id} if marker_run_id else set()
    validated: dict[str, list[Path]] = {}
    dir_map = {"runs": asc_dir / "runs", "manifests": asc_dir / "manifests", "launches": asc_dir / "launches", "workflows": asc_dir}
    for kind in ("runs", "manifests", "launches", "workflows"):
        exp_dir = dir_map[kind].resolve()
        out: list[Path] = []
        for raw in inv.get(kind) or []:
            if not isinstance(raw, str):
                raise CleanupError(f"invalid {kind[:-1]} path in cleanup inventory: {raw!r}")
            t = Path(raw)
            if t.is_symlink():
                raise CleanupError(f"refusing symlinked ASC cleanup target: {t}")
            res = t.resolve()
            try:
                res.relative_to(asc_dir)
            except ValueError as err:
                raise CleanupError(f"ASC cleanup target outside {asc_dir}: {raw}") from err
            if res.parent != exp_dir or res.suffix != ".json":
                raise CleanupError(f"invalid {kind[:-1]} cleanup target: {res}")
            if kind == "runs":
                if res.is_file() and (read_json_object(res, error_type=CleanupError).get("params") or {}).get("VERSION") != version:
                    raise CleanupError(f"cleanup inventory run {res.name} does not belong to {version!r}")
                allowed_rids.add(res.stem)
            elif kind == "manifests":
                if res.stem not in allowed_rids or (res.is_file() and read_json_object(res, error_type=CleanupError).get("version") != version):
                    raise CleanupError(f"cleanup inventory manifest {res.name} is not owned by {version}")
            elif kind == "launches":
                if not res.name.startswith(f"{version}-") or (res.is_file() and read_json_object(res, error_type=CleanupError).get("version") != version):
                    raise CleanupError(f"cleanup inventory launch {res.name} does not belong to {version}")
            elif not res.name.startswith(f"asc-workflow-{version}-"):
                raise CleanupError(f"cleanup inventory workflow {res.name} does not belong to {version}")
            out.append(res)
        validated[kind] = out
    return validated


def _verified_plan_repo(release_root: Path, version_dir: Path, run_id: str, plan: dict[str, Any] | None = None) -> str | None:
    cands: list[tuple[str, str]] = []
    if plan is not None:
        r = plan.get("repository")
        if not isinstance(r, str) or not r.strip():
            raise CleanupError("Issue follow-up plan is missing repository identity")
        cands.append(("plan", r.strip()))
    for lbl, p in (("published-release", version_dir / "state/published-release.json"), ("completion-receipt", release_root / "asc/completion" / f"{run_id}.json")):
        if p.is_file():
            val = read_json_object(p, error_type=CleanupError).get("repository")
            if isinstance(val, str) and val.strip():
                cands.append((lbl, val.strip()))
    if len({r for _, r in cands}) > 1:
        raise CleanupError(f"conflicting repository identities across release artifacts: {cands}")
    return cands[0][1] if cands else None


def cleanup(version: str, *, run_id: str | None = None, execute: bool = False, source_root: Path | None = None, lock_held: bool = False) -> int:
    if not VERSION_RE.fullmatch(version):
        raise CleanupError("version must use x.y.z format")
    root = (source_root or Path(os.environ.get("RELEASE_SOURCE_ROOT", Path(__file__).resolve().parents[4]))).resolve()
    release_root = root / ".tmp/release"
    version_dir = release_root / version
    marker = release_root / "asc/cleanup" / f"{version}.json"
    _check_cleanup_layout(root, release_root, version_dir, marker)

    ctx_mgr = acquire_python_version_writer(root, version, "cleanup") if (execute and not lock_held) else nullcontext()
    with ctx_mgr:
        if not execute and not lock_held and not os.environ.get(ENV_STAGE_FD, "").strip():
            lock_root = resolve_lock_root(root)
            vl, _ = lock_files(lock_root, version)
            sl, _ = lock_files(lock_root, f"{version}.stage")
            if is_exclusively_locked(vl) or is_exclusively_locked(sl):
                raise CleanupError(f"release {version} is locked by another active process")

        if not version_dir.exists() and not marker.exists():
            if _matching_runs(release_root / "asc/runs", version):
                raise CleanupError("release directory missing while ASC records still exist")
            print(f"{version}: already cleaned")
            return 0

        cleanup_identity: dict[str, str] = {}
        if marker.exists():
            rec = read_json_object(marker, error_type=CleanupError)
            if rec.get("version") != version or not isinstance(rec.get("run_id"), str):
                raise CleanupError(f"invalid cleanup receipt: {marker}")
            rid = rec["run_id"]
            if run_id and run_id != rid:
                raise CleanupError(f"cleanup marker belongs to {rid}, not requested {run_id}")
            exp_repo = _verified_plan_repo(release_root, version_dir, rid)
            m_repo = rec.get("repository")
            if exp_repo and isinstance(m_repo, str) and m_repo != exp_repo:
                raise CleanupError(f"cleanup marker repository ({m_repo}) conflicts with release artifacts ({exp_repo})")
            asc_dir = (release_root / "asc").resolve()
            if not (rec.get("deleting_asc") is True and not version_dir.exists()) and (
                version_dir.exists() or (asc_dir / "runs" / f"{rid}.json").is_file() or manifest_path_for(asc_dir, rid).is_file()
            ):
                verify_generation_ownership(
                    release_root, version, rid,
                    expected_workflow=rec.get("workflow") or rid.split("-", 1)[0],
                    expected_channel=rec.get("channel"), expected_draft_mode=rec.get("draft_mode"),
                    expected_build_number=rec.get("build_number"), expected_force_clean=rec.get("force_clean"),
                    expected_repository=m_repo if isinstance(m_repo, str) and m_repo else exp_repo,
                    fallback_attempt_id=rec.get("attempt_id"),
                )
        else:
            matches = _matching_runs(release_root / "asc/runs", version)
            for p, run in matches:
                if run.get("status") not in FINAL_RUN_STATUSES:
                    raise CleanupError(f"release run still active or has unknown status: {p}")
            if not matches:
                raise CleanupError("no ASC run records for this version")
            if run_id:
                hit = next(((p, r) for p, r in matches if r.get("run_id") == run_id), None)
                if hit is None:
                    raise CleanupError(f"requested ASC run record not found for this version: {run_id}")
                if not _is_qualifying_run(hit[1]):
                    raise CleanupError(f"ASC run {run_id} is not a completed publish/release run with remote verification and worktree cleanup")
                run = hit[1]
            else:
                qual = [(p, r) for p, r in matches if _is_qualifying_run(r)]
                if not qual:
                    raise CleanupError("no successful publish/release run with remote verification and worktree cleanup")
                _, run = max(qual, key=lambda item: item[1].get("updated_at", ""))
            plan = read_json_object(version_dir / "state/issue-followup/plan.json", error_type=CleanupError)
            if plan.get("version") != version or plan.get("executed") is not True:
                raise CleanupError("Issue follow-up plan has not completed for this version")
            rid = str(run.get("run_id") or "")
            if not rid:
                raise CleanupError("successful run has no run ID")
            exp_repo = _verified_plan_repo(release_root, version_dir, rid, plan=plan)
            params = run.get("params") or {}
            wf = str(run.get("workflow") or rid.split("-", 1)[0])
            ch = str(params.get("CHANNEL") or plan.get("initial_channel") or "")
            dm, bn, fc = str(params.get("DRAFT_MODE") or "normal"), str(params.get("BUILD_NUMBER") or ""), str(params.get("FORCE_CLEAN") or "0")
            verify_generation_ownership(
                release_root, version, rid,
                expected_workflow=wf, expected_channel=ch or None, expected_draft_mode=dm,
                expected_build_number=bn, expected_force_clean=fc, expected_repository=exp_repo,
            )
            cleanup_identity = {"workflow": wf, "channel": ch, "draft_mode": dm, "build_number": bn, "force_clean": fc, "repository": exp_repo or ""}
            pub_ev = version_dir / "state/published-release.json"
            if pub_ev.is_file():
                pub = read_json_object(pub_ev, error_type=CleanupError)
                prid = (plan.get("release") or {}).get("database_id")
                if isinstance(prid, int) and isinstance(pub.get("release_id"), int) and prid != pub["release_id"]:
                    raise CleanupError("Issue follow-up plan Release ID differs from published evidence")

        cache = release_root / "cache"
        if cache.is_symlink():
            raise CleanupError(f"refusing symlinked release cache: {cache}")
        if (cache / "build.lock").exists():
            raise CleanupError("legacy release build lock exists")
        matches = _matching_runs(release_root / "asc/runs", version)
        if any(r.get("status") not in FINAL_RUN_STATUSES for _, r in matches):
            raise CleanupError("another release run for this version is active")
        worktrees = _registered_worktrees(root, version_dir) if version_dir.exists() else []
        if version_dir.exists():
            _validate_cleanup_targets(version_dir, worktrees)

        kib = 0
        if version_dir.exists():
            du = subprocess.run(["du", "-sk", str(version_dir)], capture_output=True, text=True, check=False)
            kib = int(du.stdout.split()[0]) if du.returncode == 0 else 0
        print(f"version: {version}; completed publish run: {rid}")
        print(f"version directory: {version_dir}")
        print(f"estimated version data: {kib / (1024 * 1024):.2f} GiB")
        print(f"registered worktrees: {len(worktrees)}; matching ASC records: {len(matches)}")
        print("cross-version cache: retained")
        if not execute:
            print("preview only; pass --execute after saving the release report")
            return 0

        # Execute verified two-phase cleanup
        if marker.exists():
            mp = read_json_object(marker, error_type=CleanupError)
            started = datetime.fromisoformat(mp["started_at"].replace("Z", "+00:00"))
            if any(datetime.fromisoformat(r["created_at"].replace("Z", "+00:00")) > started for _, r in matches if r.get("created_at")):
                raise CleanupError("a newer release run started after local cleanup began")
            if "deletion_inventory" not in mp:
                mp["deletion_inventory"] = _collect_deletion_inventory(release_root, version, matches)
                atomic_write_json(marker, mp)
            _validate_deletion_inventory(release_root, version, rid, mp["deletion_inventory"])
        else:
            fresh = _collect_deletion_inventory(release_root, version, matches)
            _validate_deletion_inventory(release_root, version, rid, fresh)
            mp = {"version": version, "run_id": rid, "started_at": datetime.now(timezone.utc).isoformat(), "deleting_asc": False, "deletion_inventory": fresh}
            att = read_attempt_id(release_root, version)
            if att:
                mp["attempt_id"] = att
            mp.update(cleanup_identity)
            atomic_write_json(marker, mp)

        for wt in worktrees:
            _git_out(root, "-c", "status.showUntrackedFiles=all", "worktree", "remove", str(wt))
        if version_dir.exists():
            for e in version_dir.iterdir():
                if e.name not in {"attempt.env", "state", "logs"}:
                    _remove_path(e)
            for name in ("logs", "state", "attempt.env"):
                _remove_path(version_dir / name)
            _remove_path(version_dir)
        if not mp.get("deleting_asc"):
            mp["deleting_asc"] = True
            atomic_write_json(marker, mp)
        for refname in [ln.strip() for ln in _git_out(root, "for-each-ref", "--format=%(refname)", f"refs/easydict-release/{version}").splitlines() if ln.strip()]:
            _git_out(root, "update-ref", "-d", refname)
        cur_inv = _collect_deletion_inventory(release_root, version, matches)
        comb = {k: list(dict.fromkeys([*(mp.get("deletion_inventory") or {}).get(k, []), *cur_inv.get(k, [])])) for k in ("manifests", "launches", "workflows", "runs")}
        val = _validate_deletion_inventory(release_root, version, rid, comb)
        deleted_paths: list[Path] = []
        for cat in ("manifests", "launches", "workflows", "runs"):
            for p in val[cat]:
                p.unlink(missing_ok=True)
                deleted_paths.append(p)
        if version_dir.exists() or _matching_runs(release_root / "asc/runs", version) or any(p.exists() for p in deleted_paths):
            raise CleanupError("cleanup verification failed: residual release files remain")
        marker.unlink(missing_ok=True)
        print(f"{version}: local release cleanup completed")
        return 0


# MARK: - Top-Level Entrypoint Orchestration


USAGE = """Usage:
  release-easydict.sh <prepare|draft|publish|release> <version> [--channel beta|stable] [--build-number N] [--replace-draft] [--dry-run]
  release-easydict.sh resume <run-id> [--dry-run]
  release-easydict.sh sync-notes <version> [options...]
  release-easydict.sh cleanup <version> [--run-id RUN_ID] [--execute]
"""


def _asc_version_string() -> str:
    res = subprocess.run(["asc", "--version"], capture_output=True, text=True, check=False)
    out = (res.stdout or res.stderr or "").strip().splitlines()
    return out[0].strip() if res.returncode == 0 and out else "unknown"


def _resolve_workflow_run(
    root: Path,
    script_dir: Path,
    action: str,
    version: str,
    channel: str,
    draft_mode: str,
    build_number: str,
    force_clean: str,
    dry_run: bool,
) -> tuple[str, dict[str, Any]]:
    release_root = root / ".tmp/release"
    asc_dir = release_root / "asc"
    asc_dir.mkdir(parents=True, exist_ok=True)
    wf_copy = asc_dir / f"asc-workflow-{version}-{secrets.token_hex(4)}.json"
    wf_copy.write_bytes((script_dir / "asc-workflow.json").read_bytes())

    attempt_id = ensure_attempt_id(release_root / version, mode=("reuse" if action == "publish" else "fresh"))
    repo = os.environ.get("RELEASE_REPOSITORY", DEFAULT_REPOSITORY)
    remote = os.environ.get("RELEASE_REMOTE", "origin")
    dev_br = os.environ.get("RELEASE_DEV_BRANCH", "dev")
    main_br = os.environ.get("RELEASE_MAIN_BRANCH", "main")
    asc_ver = _asc_version_string()

    spec_path = asc_dir / "launches" / f"{version}-{wf_copy.stem}-spec.json"
    spec_path.parent.mkdir(parents=True, exist_ok=True)
    prepare_launch_spec(
        output=spec_path, source_root=root, script_dir=script_dir,
        version=version, workflow=action, channel=channel, draft_mode=draft_mode,
        build_number=build_number, force_clean=force_clean, attempt_id=attempt_id,
        workflow_file=wf_copy, asc_version=asc_ver, repository=repo,
        remote=remote, dev_branch=dev_br, main_branch=main_br,
    )

    cmd = [
        "asc", "workflow", "run",
        "--file", str(wf_copy), "--workflow", action,
        *(["--dry-run"] if dry_run else []),
        "--param", f"VERSION:{version}",
        "--param", f"CHANNEL:{channel}",
        "--param", f"DRAFT_MODE:{draft_mode}",
        "--param", f"BUILD_NUMBER:{build_number}",
        "--param", f"FORCE_CLEAN:{force_clean}",
    ]
    return _execute_asc_command(root, cmd, spec_path=spec_path, repository=repo, dry_run=dry_run, is_pub=(action in ("publish", "release")))


def _execute_asc_command(
    root: Path,
    cmd: list[str],
    *,
    spec_path: Path | None,
    repository: str,
    dry_run: bool,
    is_pub: bool,
) -> tuple[str, dict[str, Any]]:
    with tempfile.TemporaryDirectory(prefix="easydict-asc-") as td:
        res_file = Path(td) / "result.json"
        prog_file = Path(td) / "progress.jsonl"
        with res_file.open("w+", encoding="utf-8") as out_h:
            rc = run_isolated(cmd, launch_spec=spec_path, progress_file=prog_file, result_file=res_file, stdout_handle=out_h, stderr_handle=None, env=os.environ.copy())
        stdout_text = res_file.read_text(encoding="utf-8") if res_file.is_file() else ""
        if stdout_text:
            sys.stdout.write(stdout_text)
            sys.stdout.flush()
        rid = extract_run_id(res_file, prog_file)
        if spec_path and rid:
            bind_launch_run_id(spec_path, rid)
        if rc != 0:
            raise ReleaseError(f"asc workflow exited with status {rc}" + (f" (run ID: {rid})" if rid else ""))
        if is_pub and not dry_run and rid:
            rc_comp = complete(rid, repository, source_root=root)
            if rc_comp != 0:
                raise ReleaseError(f"release completion exited with status {rc_comp}")
        return rid, {}


def cli_main(argv: list[str], script_dir: Path) -> int:
    if not argv or argv[0] in ("-h", "--help"):
        print(USAGE.strip())
        return 0 if argv else 2

    action = argv[0]
    rest = argv[1:]
    if action == "sync-notes":
        if (script_dir / "release_pkg/notes_sync.py").is_file():
            from . import notes_sync  # type: ignore[attr-defined]
            return notes_sync.sync_notes_cli(rest)
        if str(script_dir) not in sys.path:
            sys.path.insert(0, str(script_dir))
        res = subprocess.run([sys.executable, str(script_dir / "release-notes-sync.py"), *rest], check=False)
        return res.returncode

    if action == "cleanup":
        p = argparse.ArgumentParser(prog="release-easydict.sh cleanup")
        p.add_argument("version")
        p.add_argument("--run-id")
        p.add_argument("--execute", action="store_true")
        a = p.parse_args(rest)
        return cleanup(a.version, run_id=a.run_id, execute=a.execute)

    if action == "complete":
        p = argparse.ArgumentParser(prog="release-easydict.sh complete")
        p.add_argument("run_id")
        p.add_argument("--repo", default=os.environ.get("RELEASE_REPOSITORY", DEFAULT_REPOSITORY))
        a = p.parse_args(rest)
        return complete(a.run_id, a.repo)

    root = Path(os.environ.get("RELEASE_SOURCE_ROOT", "")).resolve() if os.environ.get("RELEASE_SOURCE_ROOT") else None
    if root is None:
        probe = subprocess.run(["git", "rev-parse", "--show-toplevel"], capture_output=True, text=True, check=False)
        root = Path(probe.stdout.strip()).resolve() if probe.returncode == 0 and probe.stdout.strip() else script_dir.parents[3].resolve()

    if action == "resume":
        p = argparse.ArgumentParser(prog="release-easydict.sh resume")
        p.add_argument("run_id")
        p.add_argument("--dry-run", action="store_true")
        a = p.parse_args(rest)
        repo = os.environ.get("RELEASE_REPOSITORY", DEFAULT_REPOSITORY)
        info = verify_resume(
            source_root=root, script_dir=script_dir, run_id=a.run_id,
            repository=repo, remote=os.environ.get("RELEASE_REMOTE", "origin"),
            dev_branch=os.environ.get("RELEASE_DEV_BRANCH", "dev"),
            main_branch=os.environ.get("RELEASE_MAIN_BRANCH", "main"),
            asc_version=_asc_version_string(),
        )
        wf_name = str(info["workflow"])
        with acquire_coordinator_locks(root, str(info["version"]), f"resume-{wf_name}", global_publish=(wf_name in ("publish", "release"))):
            cmd = ["asc", "workflow", "resume", "--run-id", a.run_id, "--file", str(info["workflow_file"]), *(["--dry-run"] if a.dry_run else [])]
            _execute_asc_command(root, cmd, spec_path=None, repository=repo, dry_run=a.dry_run, is_pub=(wf_name in ("publish", "release")))
        return 0

    if action not in ("prepare", "draft", "publish", "release"):
        raise ReleaseError(f"unknown release action: {action}")

    p = argparse.ArgumentParser(prog=f"release-easydict.sh {action}")
    p.add_argument("version")
    p.add_argument("--channel", default="beta", choices=("beta", "stable"))
    p.add_argument("--build-number", default="")
    p.add_argument("--replace-draft", action="store_true")
    p.add_argument("--force-clean", action="store_true")
    p.add_argument("--dry-run", action="store_true")
    a = p.parse_args(rest)

    if not VERSION_RE.fullmatch(a.version):
        raise ReleaseError(f"invalid version format: {a.version!r} (expected x.y.z)")
    if a.replace_draft and action != "draft":
        raise ReleaseError("--replace-draft is supported only with draft")
    if a.replace_draft and a.build_number:
        raise ReleaseError("draft replacement chooses the next build number automatically; omit --build-number")
    if a.build_number and action not in ("prepare", "draft", "release"):
        raise ReleaseError("--build-number is supported only with prepare, draft, or release")
    if a.build_number and not (a.build_number.isdigit() and int(a.build_number) > 0):
        raise ReleaseError(f"--build-number must be a positive integer (got {a.build_number!r})")

    draft_mode = "replace" if a.replace_draft else "normal"
    force_clean = "1" if a.force_clean else os.environ.get("FORCE_CLEAN", "0")
    with acquire_coordinator_locks(root, a.version, action, global_publish=(action in ("publish", "release"))):
        _resolve_workflow_run(
            root, script_dir, action, a.version, a.channel, draft_mode, a.build_number, force_clean, a.dry_run,
        )
    return 0
