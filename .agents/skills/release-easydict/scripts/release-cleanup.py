#!/usr/bin/env python3
"""Remove one completed release's local artifacts after Issue follow-up."""

from __future__ import annotations

import argparse
from contextlib import nullcontext
from datetime import datetime, timezone
import errno
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time
from typing import Any

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))
from release_common import (  # noqa: E402
    atomic_write_json,
    read_json_object,
)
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
    verify_generation_ownership,
)

VERSION_PATTERN = re.compile(r"[0-9]+\.[0-9]+\.[0-9]+\Z")
GENERATED_ENTRIES = {
    ".DS_Store", "attempt.env", "Easydict-notarization.zip", "Easydict.xcarchive",
    "appcast", "artifacts", "derived-data", "dev-sync", "export", "logs", "notary",
    "publish-integration", "publish-main-integration", "replacement", "stale",
    "state", "tools", "verify", "worktree",
}
REQUIRED_STEPS = {"verify_remote_release", "cleanup_release_worktree"}
FINAL_STATUSES = {"ok", "error", "failed", "cancelled", "terminal"}


class CleanupError(Exception):
    """A safety gate prevented local cleanup."""


def run_git(root: Path, *args: str) -> str:
    result = subprocess.run(["git", "-C", str(root), *args], capture_output=True, text=True, check=False)
    if result.returncode:
        raise CleanupError(result.stderr.strip() or f"git {' '.join(args)} failed")
    return result.stdout


def read_json(path: Path) -> dict[str, Any]:
    return read_json_object(path, error_type=CleanupError, catch_value_error=True)


def check_layout(root: Path, release_root: Path, version_dir: Path, marker: Path) -> None:
    if Path(run_git(root, "rev-parse", "--show-toplevel").strip()).resolve() != root:
        raise CleanupError("RELEASE_SOURCE_ROOT must be the Git repository root")
    for path in (
        root / ".tmp", release_root, release_root / "asc", release_root / "asc" / "runs",
        release_root / "asc" / "manifests", release_root / "asc" / "cleanup", marker, version_dir,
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


def is_qualifying_publish_run(run: dict[str, Any]) -> bool:
    steps = run.get("steps", {})
    passed = {
        step.get("name")
        for step in (steps.values() if isinstance(steps, dict) else ())
        if isinstance(step, dict) and step.get("status") == "ok" and isinstance(step.get("name"), str)
    }
    return run.get("workflow") in {"publish", "release"} and run.get("status") == "ok" and run.get("dry_run") is not True and REQUIRED_STEPS <= passed


def completed_run(
    matches: list[tuple[Path, dict[str, Any]]], requested_run_id: str | None = None
) -> tuple[Path, dict[str, Any]]:
    for path, run in matches:
        if run.get("status") not in FINAL_STATUSES:
            raise CleanupError(f"release run still active or has unknown status: {path}")
    if not matches:
        raise CleanupError("no ASC run records for this version")
    if requested_run_id:
        for path, run in matches:
            if run.get("run_id") == requested_run_id:
                if not is_qualifying_publish_run(run):
                    raise CleanupError(f"ASC run {requested_run_id} is not a completed publish/release run with remote verification and worktree cleanup")
                return path, run
        raise CleanupError(f"requested ASC run record not found for this version: {requested_run_id}")
    qualifying = [item for item in matches if is_qualifying_publish_run(item[1])]
    if not qualifying:
        raise CleanupError("no successful publish/release run with remote verification and worktree cleanup")
    return max(qualifying, key=lambda item: item[1].get("updated_at", ""))


def _check_generation(release_root: Path, version: str, run_id: str, **kwargs: Any) -> None:
    try:
        verify_generation_ownership(release_root, version, run_id, **kwargs)
    except ManifestError as error:
        raise CleanupError(str(error)) from error


def verified_plan_repository(
    release_root: Path, version_dir: Path, run_id: str, *, plan: dict[str, Any] | None = None
) -> str | None:
    candidates: list[tuple[str, str]] = []
    if plan is not None:
        repo = plan.get("repository")
        if not isinstance(repo, str) or not repo.strip():
            raise CleanupError("Issue follow-up plan is missing repository identity")
        candidates.append(("plan", repo.strip()))
    for label, path in (
        ("published-release", version_dir / "state" / "published-release.json"),
        ("completion-receipt", release_root / "asc" / "completion" / f"{run_id}.json"),
    ):
        if path.is_file():
            val = read_json(path).get("repository")
            if isinstance(val, str) and val.strip():
                candidates.append((label, val.strip()))
    if len({repo for _, repo in candidates}) > 1:
        raise CleanupError(f"conflicting repository identities across release artifacts: {candidates}")
    return candidates[0][1] if candidates else None


def registered_worktrees(root: Path, version_dir: Path) -> list[Path]:
    paths: list[Path] = []
    for line in run_git(root, "worktree", "list", "--porcelain").splitlines():
        if line.startswith("worktree "):
            path = Path(line.removeprefix("worktree ")).resolve()
            if path == version_dir or version_dir in path.parents:
                paths.append(path)
    return sorted(paths, key=lambda path: len(path.parts), reverse=True)


def validate_targets(version_dir: Path, worktrees: list[Path]) -> None:
    if not version_dir.is_dir():
        raise CleanupError(f"release directory missing: {version_dir}")
    unknown = {path.name for path in version_dir.iterdir()} - GENERATED_ENTRIES
    if unknown:
        raise CleanupError(f"unknown release entries; inspect manually: {', '.join(sorted(unknown))}")
    for entry in version_dir.iterdir():
        if entry.is_symlink():
            raise CleanupError(f"refusing symlinked release entry: {entry}")
    registered = set(worktrees)
    candidates = [
        version_dir / rel for rel in ("worktree", "dev-sync", "publish-integration", "publish-main-integration", "replacement/backup/worktree")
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


def collect_deletion_inventory(
    release_root: Path, version: str, matches: list[tuple[Path, dict[str, Any]]]
) -> dict[str, list[str]]:
    asc_dir = (release_root / "asc").resolve()
    manifests_dir = asc_dir / "manifests"
    runs_list: list[str] = []
    manifests_list: list[str] = []
    workflows_list: list[str] = []
    launches_list: list[str] = []

    def add_unique(dst: list[str], value: str) -> None:
        if value not in dst:
            dst.append(value)

    def add_wf(raw: Any) -> None:
        if isinstance(raw, str) and raw:
            wf_path = Path(raw).resolve()
            if wf_path.parent == asc_dir and wf_path.name.startswith(f"asc-workflow-{version}-"):
                add_unique(workflows_list, str(wf_path))

    for path, run in matches:
        add_unique(runs_list, str(path.resolve()))
        add_wf(run.get("workflow_file", ""))
        rid = run.get("run_id")
        if isinstance(rid, str) and rid:
            mp = manifests_dir / f"{rid}.json"
            if mp.is_symlink():
                raise CleanupError(f"refusing symlinked manifest: {mp}")
            if mp.exists():
                add_unique(manifests_list, str(mp.resolve()))
                add_wf(read_json(mp).get("workflow_file", ""))

    if asc_dir.is_dir():
        for extra in sorted(asc_dir.glob(f"asc-workflow-{version}-*.json")):
            if not extra.is_symlink() and extra.is_file():
                add_unique(workflows_list, str(extra.resolve()))
        launches_dir = asc_dir / "launches"
        if launches_dir.is_dir():
            for extra in sorted(launches_dir.glob(f"{version}-*.json")):
                if not extra.is_symlink() and extra.is_file():
                    add_unique(launches_list, str(extra.resolve()))

    return {"manifests": manifests_list, "launches": launches_list, "workflows": workflows_list, "runs": runs_list}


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
    release_root: Path, version: str, marker_run_id: str, inventory: dict[str, list[str]]
) -> dict[str, list[Path]]:
    asc_dir = (release_root / "asc").resolve()
    allowed_run_ids: set[str] = {marker_run_id} if marker_run_id else set()

    def _validate_category(kind: str, expected_dir: Path, check_fn: Any) -> list[Path]:
        validated: list[Path] = []
        for raw in inventory.get(kind) or []:
            if not isinstance(raw, str):
                raise CleanupError(f"invalid {kind[:-1]} path in cleanup inventory: {raw!r}")
            path = _safe_asc_target_path(asc_dir, expected_dir, raw)
            if path.suffix != ".json":
                raise CleanupError(f"invalid {kind[:-1]} filename in cleanup inventory: {path}")
            check_fn(path)
            validated.append(path)
        return validated

    def _check_run(path: Path) -> None:
        if path.is_file():
            run_ver = (read_json(path).get("params") or {}).get("VERSION")
            if run_ver != version:
                raise CleanupError(f"cleanup inventory run {path.name} belongs to version {run_ver!r}, not {version!r}")
        allowed_run_ids.add(path.stem)

    def _check_manifest(path: Path) -> None:
        if path.stem not in allowed_run_ids:
            raise CleanupError(f"cleanup inventory manifest {path.name} is not owned by {version} runs")
        if path.is_file() and read_json(path).get("version") != version:
            raise CleanupError(f"cleanup inventory manifest {path.name} belongs to version {read_json(path).get('version')!r}, not {version!r}")

    def _check_launch(path: Path) -> None:
        if not path.name.startswith(f"{version}-"):
            raise CleanupError(f"cleanup inventory launch {path.name} does not belong to {version}")
        if path.is_file() and read_json(path).get("version") != version:
            raise CleanupError(f"cleanup inventory launch {path.name} belongs to version {read_json(path).get('version')!r}, not {version!r}")

    def _check_workflow(path: Path) -> None:
        if not path.name.startswith(f"asc-workflow-{version}-"):
            raise CleanupError(f"cleanup inventory workflow {path.name} does not belong to {version}")

    validated_runs = _validate_category("runs", asc_dir / "runs", _check_run)
    return {
        "manifests": _validate_category("manifests", asc_dir / "manifests", _check_manifest),
        "launches": _validate_category("launches", asc_dir / "launches", _check_launch),
        "workflows": _validate_category("workflows", asc_dir, _check_workflow),
        "runs": validated_runs,
    }


def remove_run_manifests_and_workflows(
    release_root: Path, version: str, marker_run_id: str,
    matches: list[tuple[Path, dict[str, Any]]], inventory: dict[str, list[str]] | None = None,
) -> list[Path]:
    current_inv = collect_deletion_inventory(release_root, version, matches)
    combined = {
        key: list(dict.fromkeys([*(inventory or {}).get(key, []), *current_inv.get(key, [])]))
        for key in ("manifests", "launches", "workflows", "runs")
    }
    validated = validate_deletion_inventory(release_root, version, marker_run_id, combined)
    tracked_paths: list[Path] = []
    # Delete manifests before workflows/runs so surviving manifests never lose their workflow file.
    for category in ("manifests", "launches", "workflows", "runs"):
        for path in validated[category]:
            path.unlink(missing_ok=True)
            tracked_paths.append(path)
    return tracked_paths


def _verify_idle_cache_and_worktrees(
    root: Path, release_root: Path, version_dir: Path, version: str
) -> tuple[list[tuple[Path, dict[str, Any]]], list[Path]]:
    cache = release_root / "cache"
    if cache.is_symlink():
        raise CleanupError(f"refusing symlinked release cache: {cache}")
    if (cache / "build.lock").exists():
        raise CleanupError("legacy release build lock exists")
    matches = matching_runs(release_root / "asc" / "runs", version)
    if any(run.get("status") not in FINAL_STATUSES for _, run in matches):
        raise CleanupError("another release run for this version is active")
    worktrees = registered_worktrees(root, version_dir) if version_dir.exists() else []
    if version_dir.exists():
        validate_targets(version_dir, worktrees)
    return matches, worktrees


def execute_cleanup(
    root: Path, release_root: Path, version_dir: Path, marker: Path,
    version: str, run_id: str, identity: dict[str, str] | None = None,
) -> None:
    matches, worktrees = _verify_idle_cache_and_worktrees(root, release_root, version_dir, version)
    if marker.exists():
        marker_payload = read_json(marker)
        started = parse_time(marker_payload.get("started_at"))
        if any(parse_time(run["created_at"]) > started for _, run in matches if run.get("created_at")):
            raise CleanupError("a newer release run started after local cleanup began")
        if "deletion_inventory" not in marker_payload:
            marker_payload["deletion_inventory"] = collect_deletion_inventory(release_root, version, matches)
            atomic_write_json(marker, marker_payload)
        validate_deletion_inventory(release_root, version, run_id, marker_payload["deletion_inventory"])
    else:
        fresh_inventory = collect_deletion_inventory(release_root, version, matches)
        validate_deletion_inventory(release_root, version, run_id, fresh_inventory)
        marker_payload = {
            "version": version, "run_id": run_id, "started_at": datetime.now(timezone.utc).isoformat(),
            "deleting_asc": False, "deletion_inventory": fresh_inventory,
        }
        attempt_id = read_attempt_id(release_root, version)
        if attempt_id:
            marker_payload["attempt_id"] = attempt_id
        if identity:
            marker_payload.update(identity)
        atomic_write_json(marker, marker_payload)

    for path in worktrees:
        run_git(root, "-c", "status.showUntrackedFiles=all", "worktree", "remove", str(path))
    if version_dir.exists():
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

    for refname in [l.strip() for l in run_git(root, "for-each-ref", "--format=%(refname)", f"refs/easydict-release/{version}").splitlines() if l.strip()]:
        run_git(root, "update-ref", "-d", refname)
    tracked_paths = remove_run_manifests_and_workflows(
        release_root, version, run_id, matches, inventory=marker_payload.get("deletion_inventory")
    )
    if version_dir.exists() or matching_runs(release_root / "asc" / "runs", version) or any(p.exists() for p in tracked_paths):
        raise CleanupError("cleanup verification failed: residual release files remain")
    marker.unlink(missing_ok=True)


def main() -> None:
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

    lock_ctx = acquire_python_version_writer(root, args.version, "cleanup") if args.execute else nullcontext()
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
                raise CleanupError(f"cleanup marker belongs to {run_id}, not requested {args.run_id}")
            expected_repo = verified_plan_repository(release_root, version_dir, run_id)
            marker_repo = receipt.get("repository")
            if expected_repo and isinstance(marker_repo, str) and marker_repo != expected_repo:
                raise CleanupError(f"cleanup marker repository ({marker_repo}) conflicts with release artifacts ({expected_repo})")
            asc_dir = (release_root / "asc").resolve()
            resuming_asc_delete = bool(receipt.get("deleting_asc") is True and not version_dir.exists())
            if not resuming_asc_delete and (
                version_dir.exists() or (asc_dir / "runs" / f"{run_id}.json").is_file() or manifest_path_for(asc_dir, run_id).is_file()
            ):
                _check_generation(
                    release_root, args.version, run_id,
                    expected_workflow=receipt.get("workflow") or run_id.split("-", 1)[0],
                    expected_channel=receipt.get("channel"), expected_draft_mode=receipt.get("draft_mode"),
                    expected_build_number=receipt.get("build_number"), expected_force_clean=receipt.get("force_clean"),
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
            _check_generation(
                release_root, args.version, run_id,
                expected_workflow=expected_wf, expected_channel=expected_ch or None,
                expected_draft_mode=expected_dm, expected_build_number=expected_bn,
                expected_force_clean=expected_fc, expected_repository=expected_repo,
            )
            cleanup_identity = {
                "workflow": expected_wf, "channel": expected_ch, "draft_mode": expected_dm,
                "build_number": expected_bn, "force_clean": expected_fc, "repository": expected_repo or "",
            }
            pub_evidence = version_dir / "state" / "published-release.json"
            if pub_evidence.is_file():
                pub = read_json(pub_evidence)
                plan_rid = (plan.get("release") or {}).get("database_id")
                if isinstance(plan_rid, int) and isinstance(pub.get("release_id"), int) and plan_rid != pub["release_id"]:
                    raise CleanupError("Issue follow-up plan Release ID differs from published evidence")

        matches, worktrees = _verify_idle_cache_and_worktrees(root, release_root, version_dir, args.version)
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
