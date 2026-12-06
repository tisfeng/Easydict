#!/usr/bin/env python3
"""Remove one completed release's local artifacts after Issue follow-up."""

from __future__ import annotations

import argparse
from datetime import datetime, timezone
import errno
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
from typing import Any

SCRIPT_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPT_DIR))
from release_lock import (  # noqa: E402
    ENV_STAGE_FD,
    ReleaseLockError,
    acquire_python_version_writer,
    is_exclusively_locked,
    lock_files,
    resolve_lock_root,
)
from release_manifest import (  # noqa: E402
    ManifestError,
    manifest_path_for,
    read_attempt_id,
    recover_launch_manifest,
    verify_manifest_identity,
)


VERSION_PATTERN = re.compile(r"[0-9]+\.[0-9]+\.[0-9]+\Z")
GENERATED_ENTRIES = {
    ".DS_Store",
    "attempt.env",
    "Easydict-notarization.zip",
    "Easydict.xcarchive",
    "appcast",
    "artifacts",
    "derived-data",
    "dev-sync",
    "export",
    "logs",
    "publish-integration",
    "publish-main-integration",
    "replacement",
    "stale",
    "state",
    "tools",
    "verify",
    "worktree",
}
REQUIRED_STEPS = {"verify_remote_release", "cleanup_release_worktree"}
FINAL_STATUSES = {"ok", "error", "failed", "cancelled", "terminal"}


class CleanupError(Exception):
    """A safety gate prevented local cleanup."""


def run_git(root: Path, *args: str) -> str:
    result = subprocess.run(
        ["git", "-C", str(root), *args],
        capture_output=True,
        text=True,
        check=False,
    )
    if result.returncode:
        raise CleanupError(result.stderr.strip() or f"git {' '.join(args)} failed")
    return result.stdout


def read_json(path: Path) -> dict[str, Any]:
    try:
        payload = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        raise CleanupError(f"cannot read {path}: {error}") from error
    if not isinstance(payload, dict):
        raise CleanupError(f"expected JSON object: {path}")
    return payload


def read_env(path: Path) -> dict[str, str]:
    values: dict[str, str] = {}
    if not path.is_file():
        return values
    try:
        lines = path.read_text(encoding="utf-8").splitlines()
    except OSError as error:
        raise CleanupError(f"cannot read {path}: {error}") from error
    for line in lines:
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, raw = line.split("=", 1)
        try:
            parsed = shlex.split(raw)
        except ValueError:
            continue
        values[key] = parsed[0] if parsed else ""
    return values


def atomic_write_json(path: Path, payload: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent, text=True)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(payload, handle, ensure_ascii=False, indent=2, sort_keys=True)
            handle.write("\n")
        os.replace(tmp_name, path)
    except Exception:
        try:
            os.unlink(tmp_name)
        except FileNotFoundError:
            pass
        raise


def check_layout(root: Path, release_root: Path, version_dir: Path, marker: Path) -> None:
    if Path(run_git(root, "rev-parse", "--show-toplevel").strip()).resolve() != root:
        raise CleanupError("RELEASE_SOURCE_ROOT must be the Git repository root")
    for path in (
        root / ".tmp",
        release_root,
        release_root / "asc",
        release_root / "asc" / "runs",
        release_root / "asc" / "manifests",
        release_root / "asc" / "cleanup",
        marker,
        version_dir,
    ):
        if path.is_symlink():
            raise CleanupError(f"refusing symlink in release path: {path}")


def matching_runs(runs_dir: Path, version: str) -> list[tuple[Path, dict[str, Any]]]:
    matches: list[tuple[Path, dict[str, Any]]] = []
    if not runs_dir.exists():
        return matches
    for path in runs_dir.glob("*.json"):
        if path.is_symlink():
            raise CleanupError(f"refusing symlinked run record: {path}")
        run = read_json(path)
        params = run.get("params", {})
        if isinstance(params, dict) and params.get("VERSION") == version:
            matches.append((path, run))
    return matches


def passed_steps(run: dict[str, Any]) -> set[str]:
    steps = run.get("steps", {})
    if not isinstance(steps, dict):
        return set()
    return {
        step.get("name")
        for step in steps.values()
        if isinstance(step, dict) and step.get("status") == "ok" and isinstance(step.get("name"), str)
    }


def is_qualifying_publish_run(run: dict[str, Any]) -> bool:
    return (
        run.get("workflow") in {"publish", "release"}
        and run.get("status") == "ok"
        and run.get("dry_run") is not True
        and REQUIRED_STEPS <= passed_steps(run)
    )


def completed_run(
    matches: list[tuple[Path, dict[str, Any]]],
    requested_run_id: str | None = None,
) -> tuple[Path, dict[str, Any]]:
    for path, run in matches:
        status = run.get("status")
        if status not in FINAL_STATUSES:
            raise CleanupError(f"release run still active or has unknown status: {path}")
    if not matches:
        raise CleanupError("no ASC run records for this version")

    if requested_run_id:
        for path, run in matches:
            if run.get("run_id") == requested_run_id:
                if not is_qualifying_publish_run(run):
                    raise CleanupError(
                        f"ASC run {requested_run_id} is not a completed publish/release run with remote verification and worktree cleanup"
                    )
                return path, run
        raise CleanupError(f"requested ASC run record not found for this version: {requested_run_id}")

    qualifying = [item for item in matches if is_qualifying_publish_run(item[1])]
    if not qualifying:
        raise CleanupError(
            "no successful publish/release run with remote verification and worktree cleanup"
        )
    return max(qualifying, key=lambda item: item[1].get("updated_at", ""))


def verify_generation_ownership(
    release_root: Path,
    version_dir: Path,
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
    manifest_path = manifest_path_for(asc_dir, run_id)
    if not manifest_path.is_file():
        recover_launch_manifest(root, run_id)
    if manifest_path.is_file():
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
            raise CleanupError(str(error)) from error
    elif state_attempt:
        raise CleanupError(
            f"ASC run {run_id} lacks manifest for Phase 2 artifact attempt {state_attempt}"
        )


def verified_plan_repository(
    release_root: Path,
    version_dir: Path,
    run_id: str,
    *,
    plan: dict[str, Any] | None = None,
) -> str | None:
    candidates: list[tuple[str, str]] = []
    if plan is not None:
        repo = plan.get("repository")
        if not isinstance(repo, str) or not repo.strip():
            raise CleanupError("Issue follow-up plan is missing repository identity")
        candidates.append(("plan", repo.strip()))
    pub_evidence = version_dir / "state" / "published-release.json"
    if pub_evidence.is_file():
        pub = read_json(pub_evidence)
        pub_repo = pub.get("repository")
        if isinstance(pub_repo, str) and pub_repo.strip():
            candidates.append(("published-release", pub_repo.strip()))
    comp_receipt = release_root / "asc" / "completion" / f"{run_id}.json"
    if comp_receipt.is_file():
        comp = read_json(comp_receipt)
        comp_repo = comp.get("repository")
        if isinstance(comp_repo, str) and comp_repo.strip():
            candidates.append(("completion-receipt", comp_repo.strip()))
    repos = {repo for _, repo in candidates}
    if len(repos) > 1:
        raise CleanupError(f"conflicting repository identities across release artifacts: {candidates}")
    return candidates[0][1] if candidates else None


def registered_worktrees(root: Path, version_dir: Path) -> list[Path]:
    paths: list[Path] = []
    for line in run_git(root, "worktree", "list", "--porcelain").splitlines():
        if not line.startswith("worktree "):
            continue
        path = Path(line.removeprefix("worktree ")).resolve()
        if path == version_dir or version_dir in path.parents:
            paths.append(path)
    return sorted(paths, key=lambda path: len(path.parts), reverse=True)


def validate_targets(version_dir: Path, worktrees: list[Path]) -> None:
    if not version_dir.is_dir():
        raise CleanupError(f"release directory missing: {version_dir}")
    unknown = {path.name for path in version_dir.iterdir()} - GENERATED_ENTRIES
    if unknown:
        names = ", ".join(sorted(unknown))
        raise CleanupError(f"unknown release entries; inspect manually: {names}")
    for entry in version_dir.iterdir():
        if entry.is_symlink():
            raise CleanupError(f"refusing symlinked release entry: {entry}")
    registered = set(worktrees)
    candidates = [
        version_dir / "worktree",
        version_dir / "dev-sync",
        version_dir / "publish-integration",
        version_dir / "publish-main-integration",
        version_dir / "replacement" / "backup" / "worktree",
    ]
    stale = version_dir / "stale"
    if stale.exists():
        candidates.extend(attempt / "worktree" for attempt in stale.iterdir() if attempt.is_dir())
    for path in candidates:
        if path.exists() and (path / ".git").exists() and path.resolve() not in registered:
            raise CleanupError(f"unregistered Git worktree: {path}")
    for path in worktrees:
        if not path.is_dir():
            raise CleanupError(f"registered worktree missing: {path}")
        if run_git(path, "status", "--porcelain", "--untracked-files=all").strip():
            raise CleanupError(f"worktree has local changes: {path}")


def remove_path(path: Path) -> None:
    if path.is_symlink():
        raise CleanupError(f"refusing symlink: {path}")
    if path.is_dir():
        for attempt in range(5):
            try:
                shutil.rmtree(path)
                break
            except OSError as error:
                if error.errno != errno.ENOTEMPTY or attempt == 4:
                    raise
                if not path.exists():
                    break
                time.sleep(0.1)
    elif path.exists():
        path.unlink()


def estimated_size_kib(path: Path) -> int:
    if not path.exists():
        return 0
    result = subprocess.run(["du", "-sk", str(path)], capture_output=True, text=True, check=False)
    if result.returncode:
        raise CleanupError(result.stderr.strip() or f"cannot measure {path}")
    return int(result.stdout.split()[0])


def parse_time(value: Any) -> datetime:
    try:
        return datetime.fromisoformat(value.replace("Z", "+00:00"))
    except (AttributeError, ValueError) as error:
        raise CleanupError(f"invalid cleanup/run timestamp: {value}") from error


def remove_version_anchor_refs(root: Path, version: str) -> None:
    prefix = f"refs/easydict-release/{version}"
    output = run_git(root, "for-each-ref", "--format=%(refname)", prefix)
    for refname in [line.strip() for line in output.splitlines() if line.strip()]:
        run_git(root, "update-ref", "-d", refname)


def collect_deletion_inventory(
    release_root: Path, version: str, matches: list[tuple[Path, dict[str, Any]]]
) -> dict[str, list[str]]:
    asc_dir = (release_root / "asc").resolve()
    manifests_dir = asc_dir / "manifests"
    runs_list: list[str] = []
    manifests_list: list[str] = []
    workflows_list: list[str] = []
    launches_list: list[str] = []

    def add_wf(raw: Any) -> None:
        if not isinstance(raw, str) or not raw:
            return
        wf_path = Path(raw).resolve()
        if wf_path.parent == asc_dir and wf_path.name.startswith(f"asc-workflow-{version}-"):
            s = str(wf_path)
            if s not in workflows_list:
                workflows_list.append(s)

    for path, run in matches:
        r_str = str(path.resolve())
        if r_str not in runs_list:
            runs_list.append(r_str)
        add_wf(run.get("workflow_file", ""))
        rid = run.get("run_id")
        if isinstance(rid, str) and rid:
            manifest_path = manifests_dir / f"{rid}.json"
            if manifest_path.is_symlink():
                raise CleanupError(f"refusing symlinked manifest: {manifest_path}")
            if manifest_path.exists():
                m_str = str(manifest_path.resolve())
                if m_str not in manifests_list:
                    manifests_list.append(m_str)
                manifest = read_json(manifest_path)
                add_wf(manifest.get("workflow_file", ""))

    if asc_dir.is_dir():
        for extra in sorted(asc_dir.glob(f"asc-workflow-{version}-*.json")):
            if not extra.is_symlink() and extra.is_file():
                s = str(extra.resolve())
                if s not in workflows_list:
                    workflows_list.append(s)
        launches_dir = asc_dir / "launches"
        if launches_dir.is_dir():
            for extra in sorted(launches_dir.glob(f"{version}-*.json")):
                if not extra.is_symlink() and extra.is_file():
                    s = str(extra.resolve())
                    if s not in launches_list:
                        launches_list.append(s)

    return {
        "manifests": manifests_list,
        "launches": launches_list,
        "workflows": workflows_list,
        "runs": runs_list,
    }


def _safe_asc_target_path(asc_dir: Path, expected_parent: Path, raw_path: str) -> Path:
    target = Path(raw_path)
    if target.is_symlink():
        raise CleanupError(f"refusing symlinked ASC cleanup target: {target}")
    resolved = target.resolve()
    try:
        resolved.relative_to(asc_dir)
    except ValueError as error:
        raise CleanupError(f"ASC cleanup target outside {asc_dir}: {raw_path}") from error
    if resolved.parent != expected_parent.resolve():
        raise CleanupError(f"ASC cleanup target in unexpected directory: {resolved}")
    return resolved


def validate_deletion_inventory(
    release_root: Path,
    version: str,
    marker_run_id: str,
    inventory: dict[str, list[str]],
) -> dict[str, list[Path]]:
    asc_dir = (release_root / "asc").resolve()
    runs_dir = asc_dir / "runs"
    manifests_dir = asc_dir / "manifests"
    launches_dir = asc_dir / "launches"

    validated_runs: list[Path] = []
    allowed_run_ids: set[str] = {marker_run_id} if marker_run_id else set()
    for raw in inventory.get("runs") or []:
        if not isinstance(raw, str):
            raise CleanupError(f"invalid run path in cleanup inventory: {raw!r}")
        path = _safe_asc_target_path(asc_dir, runs_dir, raw)
        if path.suffix != ".json":
            raise CleanupError(f"invalid ASC run filename in cleanup inventory: {path}")
        if path.is_file():
            payload = read_json(path)
            run_ver = (payload.get("params") or {}).get("VERSION")
            if run_ver != version:
                raise CleanupError(
                    f"cleanup inventory run {path.name} belongs to version {run_ver!r}, not {version!r}"
                )
        allowed_run_ids.add(path.stem)
        validated_runs.append(path)

    validated_manifests: list[Path] = []
    for raw in inventory.get("manifests") or []:
        if not isinstance(raw, str):
            raise CleanupError(f"invalid manifest path in cleanup inventory: {raw!r}")
        path = _safe_asc_target_path(asc_dir, manifests_dir, raw)
        if path.suffix != ".json" or path.stem not in allowed_run_ids:
            raise CleanupError(f"cleanup inventory manifest {path.name} is not owned by {version} runs")
        if path.is_file():
            payload = read_json(path)
            if payload.get("version") != version:
                raise CleanupError(
                    f"cleanup inventory manifest {path.name} belongs to version {payload.get('version')!r}, not {version!r}"
                )
        validated_manifests.append(path)

    validated_launches: list[Path] = []
    for raw in inventory.get("launches") or []:
        if not isinstance(raw, str):
            raise CleanupError(f"invalid launch path in cleanup inventory: {raw!r}")
        path = _safe_asc_target_path(asc_dir, launches_dir, raw)
        if path.suffix != ".json" or not path.name.startswith(f"{version}-"):
            raise CleanupError(f"cleanup inventory launch {path.name} does not belong to {version}")
        if path.is_file():
            payload = read_json(path)
            if payload.get("version") != version:
                raise CleanupError(
                    f"cleanup inventory launch {path.name} belongs to version {payload.get('version')!r}, not {version!r}"
                )
        validated_launches.append(path)

    validated_workflows: list[Path] = []
    for raw in inventory.get("workflows") or []:
        if not isinstance(raw, str):
            raise CleanupError(f"invalid workflow path in cleanup inventory: {raw!r}")
        path = _safe_asc_target_path(asc_dir, asc_dir, raw)
        if path.suffix != ".json" or not path.name.startswith(f"asc-workflow-{version}-"):
            raise CleanupError(f"cleanup inventory workflow {path.name} does not belong to {version}")
        validated_workflows.append(path)

    return {
        "manifests": validated_manifests,
        "launches": validated_launches,
        "workflows": validated_workflows,
        "runs": validated_runs,
    }


def remove_run_manifests_and_workflows(
    release_root: Path,
    version: str,
    marker_run_id: str,
    matches: list[tuple[Path, dict[str, Any]]],
    inventory: dict[str, list[str]] | None = None,
) -> list[Path]:
    current_inv = collect_deletion_inventory(release_root, version, matches)
    combined: dict[str, list[str]] = {
        key: list(dict.fromkeys([*(inventory or {}).get(key, []), *current_inv.get(key, [])]))
        for key in ("manifests", "launches", "workflows", "runs")
    }
    validated = validate_deletion_inventory(release_root, version, marker_run_id, combined)
    tracked_paths: list[Path] = []
    # Delete manifests before workflow files and runs so a surviving manifest can never lose its workflow file.
    for category in ("manifests", "launches", "workflows", "runs"):
        for path in validated[category]:
            path.unlink(missing_ok=True)
            tracked_paths.append(path)
    return tracked_paths


def execute_cleanup(
    root: Path,
    release_root: Path,
    version_dir: Path,
    marker: Path,
    version: str,
    run_id: str,
    identity: dict[str, str] | None = None,
) -> None:
    cache = release_root / "cache"
    if cache.is_symlink():
        raise CleanupError(f"refusing symlinked release cache: {cache}")
    if (cache / "build.lock").exists():
        raise CleanupError(f"legacy release build lock exists: {cache / 'build.lock'}")

    matches = matching_runs(release_root / "asc" / "runs", version)
    if any(run.get("status") not in FINAL_STATUSES for _, run in matches):
        raise CleanupError("another release run for this version is active")
    if marker.exists():
        marker_payload = read_json(marker)
        started = parse_time(marker_payload.get("started_at"))
        if any(
            parse_time(run["created_at"]) > started
            for _, run in matches
            if run.get("created_at")
        ):
            raise CleanupError("a newer release run started after local cleanup began")
        if "deletion_inventory" not in marker_payload:
            marker_payload["deletion_inventory"] = collect_deletion_inventory(release_root, version, matches)
            atomic_write_json(marker, marker_payload)
        validate_deletion_inventory(release_root, version, run_id, marker_payload["deletion_inventory"])
    else:
        fresh_inventory = collect_deletion_inventory(release_root, version, matches)
        validate_deletion_inventory(release_root, version, run_id, fresh_inventory)
        marker_payload = {
            "version": version,
            "run_id": run_id,
            "started_at": datetime.now(timezone.utc).isoformat(),
            "deleting_asc": False,
            "deletion_inventory": fresh_inventory,
        }
        attempt_id = read_attempt_id(release_root, version)
        if attempt_id:
            marker_payload["attempt_id"] = attempt_id
        if identity:
            marker_payload.update(identity)
        atomic_write_json(marker, marker_payload)

    worktrees = registered_worktrees(root, version_dir) if version_dir.exists() else []
    if version_dir.exists():
        validate_targets(version_dir, worktrees)

    for path in worktrees:
        run_git(root, "-c", "status.showUntrackedFiles=all", "worktree", "remove", str(path))
    if version_dir.exists():
        # Preserve Issue completion gate and attempt identity until artifacts are gone.
        deferred = {"attempt.env", "state", "logs"}
        for entry in version_dir.iterdir():
            if entry.name not in deferred:
                remove_path(entry)
        for name in ("logs", "state", "attempt.env"):
            remove_path(version_dir / name)
        remove_path(version_dir)

    if not marker_payload.get("deleting_asc"):
        marker_payload["deleting_asc"] = True
        atomic_write_json(marker, marker_payload)

    remove_version_anchor_refs(root, version)
    tracked_paths = remove_run_manifests_and_workflows(
        release_root,
        version,
        run_id,
        matches,
        inventory=marker_payload.get("deletion_inventory"),
    )

    residual = [p for p in tracked_paths if p.exists()]
    if version_dir.exists() or matching_runs(release_root / "asc" / "runs", version) or residual:
        raise CleanupError("cleanup verification failed: residual release files remain")
    marker.unlink(missing_ok=True)


def main() -> None:
    from contextlib import nullcontext

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("version")
    parser.add_argument("--run-id")
    parser.add_argument("--execute", action="store_true", help="remove completed release artifacts")
    args = parser.parse_args()
    if not VERSION_PATTERN.fullmatch(args.version):
        raise CleanupError("version must use x.y.z format")

    default_root = Path(__file__).resolve().parents[4]
    root = Path(os.environ.get("RELEASE_SOURCE_ROOT", default_root)).resolve()
    release_root = root / ".tmp" / "release"
    version_dir = release_root / args.version
    marker = release_root / "asc" / "cleanup" / f"{args.version}.json"
    check_layout(root, release_root, version_dir, marker)

    lock_ctx = (
        acquire_python_version_writer(root, args.version, "cleanup")
        if args.execute
        else nullcontext()
    )
    with lock_ctx:
        if not args.execute and not os.environ.get(ENV_STAGE_FD, "").strip():
            lock_root = resolve_lock_root(root)
            v_lock, _ = lock_files(lock_root, args.version)
            s_lock, _ = lock_files(lock_root, f"{args.version}.stage")
            if is_exclusively_locked(v_lock) or is_exclusively_locked(s_lock):
                raise CleanupError(f"release {args.version} is locked by another active process")

        if not version_dir.exists() and not marker.exists():
            if matching_runs(release_root / "asc" / "runs", args.version):
                raise CleanupError("release directory missing while ASC records still exist")
            print(f"{args.version}: already cleaned")
            return

        cleanup_identity: dict[str, str] = {}
        if marker.exists():
            receipt = read_json(marker)
            if receipt.get("version") != args.version or not isinstance(receipt.get("run_id"), str):
                raise CleanupError(f"invalid cleanup receipt: {marker}")
            run_id = receipt["run_id"]
            if args.run_id and args.run_id != run_id:
                raise CleanupError(
                    f"cleanup marker belongs to {run_id}, not requested {args.run_id}"
                )
            expected_repo = verified_plan_repository(release_root, version_dir, run_id)
            marker_repo = receipt.get("repository")
            if expected_repo and isinstance(marker_repo, str) and marker_repo != expected_repo:
                raise CleanupError(f"cleanup marker repository ({marker_repo}) conflicts with release artifacts ({expected_repo})")
            asc_dir = (release_root / "asc").resolve()
            resuming_asc_delete = bool(receipt.get("deleting_asc") is True and not version_dir.exists())
            if not resuming_asc_delete and (
                version_dir.exists()
                or (asc_dir / "runs" / f"{run_id}.json").is_file()
                or manifest_path_for(asc_dir, run_id).is_file()
            ):
                verify_generation_ownership(
                    release_root,
                    version_dir,
                    args.version,
                    run_id,
                    expected_workflow=receipt.get("workflow") or run_id.split("-", 1)[0],
                    expected_channel=receipt.get("channel"),
                    expected_draft_mode=receipt.get("draft_mode"),
                    expected_build_number=receipt.get("build_number"),
                    expected_force_clean=receipt.get("force_clean"),
                    expected_repository=marker_repo if isinstance(marker_repo, str) and marker_repo else expected_repo,
                    fallback_attempt_id=receipt.get("attempt_id"),
                )
        else:
            matches = matching_runs(release_root / "asc" / "runs", args.version)
            _, run = completed_run(matches, requested_run_id=args.run_id)
            plan = read_json(version_dir / "state" / "issue-followup" / "plan.json")
            if plan.get("version") != args.version or plan.get("executed") is not True:
                raise CleanupError("Issue follow-up plan has not completed for this version")
            run_id = run.get("run_id")
            if not isinstance(run_id, str) or not run_id:
                raise CleanupError("successful run has no run ID")
            expected_repo = verified_plan_repository(release_root, version_dir, run_id, plan=plan)
            params = run.get("params") or {}
            expected_wf = str(run.get("workflow") or run_id.split("-", 1)[0])
            expected_ch = str(params.get("CHANNEL") or plan.get("initial_channel") or "")
            expected_dm = str(params.get("DRAFT_MODE") or "normal")
            expected_bn = str(params.get("BUILD_NUMBER") or "")
            expected_fc = str(params.get("FORCE_CLEAN") or "0")
            verify_generation_ownership(
                release_root,
                version_dir,
                args.version,
                run_id,
                expected_workflow=expected_wf,
                expected_channel=expected_ch or None,
                expected_draft_mode=expected_dm,
                expected_build_number=expected_bn,
                expected_force_clean=expected_fc,
                expected_repository=expected_repo,
            )
            cleanup_identity = {
                "workflow": expected_wf,
                "channel": expected_ch,
                "draft_mode": expected_dm,
                "build_number": expected_bn,
                "force_clean": expected_fc,
                "repository": expected_repo or "",
            }
            pub_evidence = version_dir / "state" / "published-release.json"
            if pub_evidence.is_file():
                pub = read_json(pub_evidence)
                plan_rid = (plan.get("release") or {}).get("database_id")
                if isinstance(plan_rid, int) and isinstance(pub.get("release_id"), int) and plan_rid != pub["release_id"]:
                    raise CleanupError("Issue follow-up plan Release ID differs from published evidence")

        if (release_root / "cache" / "build.lock").exists():
            raise CleanupError("legacy release build lock exists")
        matches = matching_runs(release_root / "asc" / "runs", args.version)
        if any(run.get("status") not in FINAL_STATUSES for _, run in matches):
            raise CleanupError("another release run for this version is active")
        worktrees = registered_worktrees(root, version_dir) if version_dir.exists() else []
        if version_dir.exists():
            validate_targets(version_dir, worktrees)
        print(f"version: {args.version}; completed publish run: {run_id}")
        print(f"version directory: {version_dir}")
        print(f"estimated version data: {estimated_size_kib(version_dir) / (1024 * 1024):.2f} GiB")
        print(f"registered worktrees: {len(worktrees)}; matching ASC records: {len(matches)}")
        print("cross-version cache: retained")
        if not args.execute:
            print("preview only; pass --execute after saving the release report")
            return

        execute_cleanup(root, release_root, version_dir, marker, args.version, run_id, cleanup_identity)
        print(f"{args.version}: local release cleanup completed")


if __name__ == "__main__":
    try:
        main()
    except (CleanupError, ReleaseLockError, OSError) as error:
        print(f"cleanup blocked: {error}", file=sys.stderr)
        sys.exit(1)
