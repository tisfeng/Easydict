#!/usr/bin/env python3
"""Scoped build-cache fingerprinting, DerivedData LRU pruning, and CAS metrics parsing."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import sys
from typing import Any

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))
from release_common import atomic_write_json, now_iso8601  # noqa: E402


FINGERPRINT_SCHEMA = 2
FINGERPRINT_NAME_PATTERN = re.compile(r"^[0-9a-f]{64}$")
MARKETING_VERSION_PATTERN = re.compile(r"(MARKETING_VERSION\s*=\s*)[0-9.]+;")
PROJECT_VERSION_PATTERN = re.compile(r"(CURRENT_PROJECT_VERSION\s*=\s*)[0-9]+;")
XCCONFIG_INCLUDE_PATTERN = re.compile(
    r'^\s*#include\??\s+"([^"]+)"',
    re.MULTILINE,
)
CAS_METRICS_NOTE_PATTERN = re.compile(
    r"^\s*note:\s*([0-9]+)\s+hits\s*/\s*([0-9]+)\s+cacheable tasks(?:\s*\(([^)]+)\))?\s*$"
)
DISALLOWED_BUILD_ENV_VARS = ("XCODE_XCCONFIG_FILE", "TOOLCHAINS")
DEFAULT_KEEP_COUNT = 3


class BuildCacheError(RuntimeError):
    """Raised when build cache inputs, paths, or pruning limits are invalid."""


def reject_external_build_overrides() -> None:
    """Fail closed if ambient environment overrides Release xcconfig or toolchain."""
    for name in DISALLOWED_BUILD_ENV_VARS:
        if os.environ.get(name, "").strip():
            raise BuildCacheError(
                f"disallowed Release build override environment variable is set: {name}"
            )


def _normalize_project_pbxproj(text: str) -> bytes:
    normalized = MARKETING_VERSION_PATTERN.sub(r"\1<version>;", text)
    normalized = PROJECT_VERSION_PATTERN.sub(r"\1<build>;", normalized)
    return normalized.encode("utf-8")


def _hash_entry(digest: Any, label: str, payload: bytes) -> None:
    digest.update(label.encode("utf-8"))
    digest.update(b"\x00")
    digest.update(str(len(payload)).encode("ascii"))
    digest.update(b":")
    digest.update(payload)
    digest.update(b"\x00")


def _safe_worktree_file_bytes(
    worktree_root: Path, candidate: Path, *, required: bool = False
) -> bytes | None:
    if not candidate.exists() and not candidate.is_symlink():
        if required:
            raise BuildCacheError(f"required build input missing: {candidate}")
        return None
    if candidate.is_symlink():
        raise BuildCacheError(f"refusing symlinked build input: {candidate}")
    resolved = candidate.resolve()
    try:
        resolved.relative_to(worktree_root)
    except ValueError as error:
        raise BuildCacheError(
            f"build input resolves outside worktree: {candidate} -> {resolved}"
        ) from error
    if not resolved.is_file():
        if required:
            raise BuildCacheError(f"required build input is not a file: {candidate}")
        return None
    return resolved.read_bytes()


def _collect_xcconfig_with_includes(
    worktree_root: Path, entry_path: Path, seen: set[Path]
) -> list[tuple[str, bytes]]:
    raw = _safe_worktree_file_bytes(worktree_root, entry_path, required=False)
    rel_label = entry_path.relative_to(worktree_root).as_posix()
    if raw is None:
        return [(rel_label, b"<absent>")]
    canonical = entry_path.resolve()
    if canonical in seen:
        return []
    seen.add(canonical)
    collected: list[tuple[str, bytes]] = [(rel_label, raw)]
    text = raw.decode("utf-8", errors="replace")
    for match in XCCONFIG_INCLUDE_PATTERN.finditer(text):
        include_rel = match.group(1).strip()
        if not include_rel:
            continue
        include_path = (entry_path.parent / include_rel).resolve()
        try:
            include_path.relative_to(worktree_root)
        except ValueError as error:
            raise BuildCacheError(
                f"xcconfig include escapes build worktree: {include_rel}"
            ) from error
        collected.extend(
            _collect_xcconfig_with_includes(worktree_root, include_path, seen)
        )
    return collected


def compute_build_fingerprint(
    *,
    build_worktree: Path,
    xcode_version: str,
    sdk_version: str,
    sdk_build_version: str,
    scheme: str,
    configuration: str,
    destination: str,
    team: str,
    identity: str,
    enable_cas: str,
    flags: list[str],
) -> str:
    """Compute schema=2 SHA-256 build cache fingerprint from effective Archive inputs."""
    reject_external_build_overrides()
    if not xcode_version.strip():
        raise BuildCacheError("xcode_version must not be empty")
    if not sdk_version.strip():
        raise BuildCacheError("sdk_version must not be empty")
    if not sdk_build_version.strip():
        raise BuildCacheError("sdk_build_version must not be empty")
    if enable_cas not in {"0", "1"}:
        raise BuildCacheError(f"enable_cas must be 0 or 1, got {enable_cas!r}")
    if not build_worktree.is_dir():
        raise BuildCacheError(f"build worktree missing: {build_worktree}")

    worktree_root = build_worktree.resolve()
    digest = hashlib.sha256()
    _hash_entry(digest, "schema", str(FINGERPRINT_SCHEMA).encode("ascii"))
    _hash_entry(digest, "xcode", xcode_version.strip().encode("utf-8"))
    _hash_entry(digest, "sdk", sdk_version.strip().encode("utf-8"))
    _hash_entry(digest, "sdk-build", sdk_build_version.strip().encode("utf-8"))
    _hash_entry(digest, "scheme", scheme.encode("utf-8"))
    _hash_entry(digest, "configuration", configuration.encode("utf-8"))
    _hash_entry(digest, "destination", destination.encode("utf-8"))
    _hash_entry(digest, "team", team.encode("utf-8"))
    _hash_entry(digest, "identity", identity.encode("utf-8"))
    _hash_entry(digest, "enable-cas", enable_cas.encode("ascii"))
    _hash_entry(digest, "flags-count", str(len(flags)).encode("ascii"))
    for idx, flag in enumerate(flags):
        _hash_entry(digest, f"flag[{idx}]", flag.encode("utf-8"))

    pbxproj_path = worktree_root / "Easydict.xcodeproj/project.pbxproj"
    pbxproj_raw = _safe_worktree_file_bytes(worktree_root, pbxproj_path, required=True)
    assert pbxproj_raw is not None
    _hash_entry(
        digest,
        "Easydict.xcodeproj/project.pbxproj",
        _normalize_project_pbxproj(pbxproj_raw.decode("utf-8")),
    )

    package_resolved_path = (
        worktree_root / "Easydict.xcworkspace/xcshareddata/swiftpm/Package.resolved"
    )
    package_resolved_raw = _safe_worktree_file_bytes(
        worktree_root, package_resolved_path, required=True
    )
    assert package_resolved_raw is not None
    _hash_entry(
        digest,
        "Easydict.xcworkspace/xcshareddata/swiftpm/Package.resolved",
        package_resolved_raw,
    )

    workspace_data = worktree_root / "Easydict.xcworkspace/contents.xcworkspacedata"
    ws_bytes = _safe_worktree_file_bytes(worktree_root, workspace_data, required=False)
    _hash_entry(
        digest,
        "Easydict.xcworkspace/contents.xcworkspacedata",
        b"<absent>" if ws_bytes is None else ws_bytes,
    )

    scheme_files: list[Path] = []
    for scheme_dir in (
        worktree_root / "Easydict.xcodeproj/xcshareddata/xcschemes",
        worktree_root / "Easydict.xcworkspace/xcshareddata/xcschemes",
    ):
        if scheme_dir.is_dir() and not scheme_dir.is_symlink():
            scheme_files.extend(sorted(scheme_dir.glob("*.xcscheme")))
    if not scheme_files:
        _hash_entry(digest, "schemes", b"<none>")
    else:
        for scheme_path in sorted(
            scheme_files, key=lambda p: p.relative_to(worktree_root).as_posix()
        ):
            rel = scheme_path.relative_to(worktree_root).as_posix()
            raw = _safe_worktree_file_bytes(worktree_root, scheme_path, required=True)
            assert raw is not None
            _hash_entry(digest, rel, raw)

    podfile_lock_path = worktree_root / "Podfile.lock"
    manifest_lock_path = worktree_root / "Pods/Manifest.lock"
    pods_dir = worktree_root / "Pods"
    pods_in_use = (
        podfile_lock_path.exists()
        or podfile_lock_path.is_symlink()
        or pods_dir.exists()
        or pods_dir.is_symlink()
    )
    if pods_in_use:
        podfile_lock_bytes = _safe_worktree_file_bytes(
            worktree_root, podfile_lock_path, required=True
        )
        manifest_lock_bytes = _safe_worktree_file_bytes(
            worktree_root, manifest_lock_path, required=True
        )
        assert podfile_lock_bytes is not None and manifest_lock_bytes is not None
        if podfile_lock_bytes != manifest_lock_bytes:
            raise BuildCacheError(
                "Podfile.lock differs from Pods/Manifest.lock in build worktree"
            )
    else:
        podfile_lock_bytes = None
        manifest_lock_bytes = None
    _hash_entry(
        digest,
        "Podfile.lock",
        b"<absent>" if podfile_lock_bytes is None else podfile_lock_bytes,
    )
    _hash_entry(
        digest,
        "Pods/Manifest.lock",
        b"<absent>" if manifest_lock_bytes is None else manifest_lock_bytes,
    )

    seen_xcconfigs: set[Path] = set()
    xcconfig_entries: list[str] = ["Easydict.xcconfig"]
    pods_support_dir = pods_dir / "Target Support Files"
    if pods_support_dir.is_symlink():
        raise BuildCacheError(f"refusing symlinked Pods support dir: {pods_support_dir}")
    discovered_pods_xcconfigs: list[Path] = []
    discovered_pods_scripts: list[Path] = []
    if pods_support_dir.is_dir():
        for entry in sorted(pods_support_dir.rglob("*")):
            if entry.is_symlink():
                raise BuildCacheError(f"refusing symlinked Pods support file: {entry}")
            if not entry.is_file():
                continue
            rel = entry.relative_to(worktree_root).as_posix()
            if rel.endswith(".release.xcconfig"):
                discovered_pods_xcconfigs.append(entry)
            elif rel.endswith(".sh") or "-Release-" in entry.name and rel.endswith(".xcfilelist"):
                discovered_pods_scripts.append(entry)
    for cfg_path in [worktree_root / "Easydict.xcconfig", *discovered_pods_xcconfigs]:
        for label, payload in _collect_xcconfig_with_includes(
            worktree_root, cfg_path, seen_xcconfigs
        ):
            _hash_entry(digest, f"xcconfig:{label}", payload)

    pods_pbx_raw = _safe_worktree_file_bytes(
        worktree_root,
        worktree_root / "Pods/Pods.xcodeproj/project.pbxproj",
        required=False,
    )
    _hash_entry(
        digest,
        "Pods/Pods.xcodeproj/project.pbxproj",
        b"<absent>" if pods_pbx_raw is None else pods_pbx_raw,
    )
    if not discovered_pods_scripts:
        _hash_entry(digest, "pods-support-files", b"<none>")
    else:
        for script_path in discovered_pods_scripts:
            rel = script_path.relative_to(worktree_root).as_posix()
            raw = _safe_worktree_file_bytes(worktree_root, script_path, required=True)
            assert raw is not None
            _hash_entry(digest, rel, raw)

    return digest.hexdigest()


def validate_derived_data_root(source_root: Path, derived_data_root: Path) -> Path:
    """Validate cache root and derived-data directory without following symlinks."""
    if source_root.is_symlink():
        raise BuildCacheError(f"refusing symlinked source root: {source_root}")
    base = source_root.resolve()
    for path in [
        base / ".tmp",
        base / ".tmp/release",
        base / ".tmp/release/cache",
        base / ".tmp/release/cache/derived-data",
        base / ".tmp/release/cache/worktree",
        base / ".tmp/release/cache/CompilationCache.noindex",
    ]:
        if path.is_symlink():
            raise BuildCacheError(f"refusing symlink in release cache path: {path}")
    if derived_data_root.is_symlink():
        raise BuildCacheError(
            f"refusing symlinked derived-data root: {derived_data_root}"
        )
    expected_root = (base / ".tmp/release/cache/derived-data").resolve()
    if derived_data_root.exists():
        if derived_data_root.resolve() != expected_root:
            raise BuildCacheError(
                f"derived-data root resolves outside release cache: {derived_data_root}"
            )
    else:
        if derived_data_root.parent.resolve() != expected_root.parent or (
            derived_data_root.name != expected_root.name
        ):
            raise BuildCacheError(
                f"derived-data root must match {expected_root}: {derived_data_root}"
            )
    return expected_root


def touch_usage(
    source_root: Path, derived_data_root: Path, target_dir: Path
) -> Path:
    """Atomically record `.last-used` usage metadata for an active DerivedData entry."""
    expected_root = validate_derived_data_root(source_root, derived_data_root)
    if target_dir.is_symlink():
        raise BuildCacheError(f"refusing symlinked DerivedData dir: {target_dir}")
    if target_dir.parent.resolve() != expected_root:
        raise BuildCacheError(
            f"DerivedData dir is outside cache root: {target_dir}"
        )
    if not FINGERPRINT_NAME_PATTERN.fullmatch(target_dir.name):
        raise BuildCacheError(
            f"DerivedData dir name is not a 64-hex fingerprint: {target_dir.name}"
        )
    if not target_dir.is_dir():
        raise BuildCacheError(f"DerivedData dir does not exist: {target_dir}")
    marker = target_dir / ".last-used"
    if marker.is_symlink():
        raise BuildCacheError(f"refusing symlinked usage marker: {marker}")
    atomic_write_json(
        marker,
        {
            "schema_version": 1,
            "fingerprint": target_dir.name,
            "touched_at": now_iso8601(),
        },
    )
    return marker


def parse_keep_count(raw: str | int) -> int:
    """Parse and validate LRU keep count (>= 1)."""
    text = str(raw).strip()
    if not re.fullmatch(r"[0-9]+", text):
        raise BuildCacheError(
            f"EASYDICT_RELEASE_DERIVED_DATA_KEEP_COUNT must be an integer >= 1, got {raw!r}"
        )
    value = int(text)
    if value < 1:
        raise BuildCacheError(
            f"EASYDICT_RELEASE_DERIVED_DATA_KEEP_COUNT must be >= 1, got {value}"
        )
    return value


def prune_derived_data(
    *,
    source_root: Path,
    derived_data_root: Path,
    active_fingerprint: str,
    keep_count: int,
) -> dict[str, Any]:
    """Prune stale 64-hex DerivedData directories while protecting active & symlinks."""
    validate_derived_data_root(source_root, derived_data_root)
    if not FINGERPRINT_NAME_PATTERN.fullmatch(active_fingerprint):
        raise BuildCacheError(
            f"active fingerprint must be 64-hex: {active_fingerprint!r}"
        )
    if keep_count < 1:
        raise BuildCacheError(f"keep_count must be >= 1, got {keep_count}")
    if not derived_data_root.exists():
        return {"kept": [], "pruned": [], "pruned_count": 0}

    candidates: list[tuple[tuple[int, int, str], Path]] = []
    for entry in sorted(derived_data_root.iterdir(), key=lambda p: p.name):
        try:
            entry_stat = os.lstat(entry)
        except FileNotFoundError:
            continue
        if stat.S_ISLNK(entry_stat.st_mode) or not stat.S_ISDIR(entry_stat.st_mode):
            continue
        if not FINGERPRINT_NAME_PATTERN.fullmatch(entry.name):
            continue
        if entry.name == active_fingerprint:
            continue

        marker = entry / ".last-used"
        marker_mtime_ns = 0
        try:
            marker_stat = os.lstat(marker)
            if not stat.S_ISLNK(marker_stat.st_mode) and stat.S_ISREG(
                marker_stat.st_mode
            ):
                marker_mtime_ns = marker_stat.st_mtime_ns
        except FileNotFoundError:
            marker_mtime_ns = 0

        sort_key = (marker_mtime_ns, entry_stat.st_mtime_ns, entry.name)
        candidates.append((sort_key, entry))

    candidates.sort(key=lambda item: item[0], reverse=True)
    inactive_keep = keep_count - 1
    kept_inactive = candidates[:inactive_keep]
    to_prune = candidates[inactive_keep:]

    pruned_names: list[str] = []
    for _, entry in to_prune:
        if entry.is_symlink():
            continue
        shutil.rmtree(entry)
        pruned_names.append(entry.name)

    kept_names = [active_fingerprint] if (derived_data_root / active_fingerprint).is_dir() else []
    kept_names.extend(entry.name for _, entry in kept_inactive)
    return {
        "kept": kept_names,
        "pruned": pruned_names,
        "pruned_count": len(pruned_names),
    }


def parse_cas_metrics(log_path: Path, *, cas_enabled: bool) -> dict[str, Any]:
    """Parse `CompilationCacheMetrics` from an Xcode archive log without hiding failure."""
    if not cas_enabled:
        return {
            "cas_enabled": False,
            "metrics_status": "disabled",
            "cas_hits": None,
            "cas_cacheable_tasks": None,
            "cas_hit_percent": None,
            "reported_percent_text": None,
            "block_count": 0,
        }
    if not log_path.is_file():
        return {
            "cas_enabled": True,
            "metrics_status": "missing",
            "cas_hits": None,
            "cas_cacheable_tasks": None,
            "cas_hit_percent": None,
            "reported_percent_text": None,
            "block_count": 0,
        }

    lines = log_path.read_text(encoding="utf-8", errors="replace").splitlines()
    block_count = 0
    last_parsed: tuple[int, int, str | None] | None = None
    index = 0
    total_lines = len(lines)
    while index < total_lines:
        if lines[index].strip() == "CompilationCacheMetrics":
            block_count += 1
            matched_block: tuple[int, int, str | None] | None = None
            lookahead = index + 1
            checked_nonempty = 0
            while lookahead < total_lines and checked_nonempty < 5:
                candidate = lines[lookahead].strip()
                if candidate:
                    checked_nonempty += 1
                    match = CAS_METRICS_NOTE_PATTERN.match(candidate)
                    if match:
                        hits_val = int(match.group(1))
                        total_val = int(match.group(2))
                        if hits_val <= total_val:
                            matched_block = (hits_val, total_val, match.group(3))
                        break
                    if candidate.startswith("note:"):
                        break
                lookahead += 1
            last_parsed = matched_block
        index += 1

    if block_count == 0:
        return {
            "cas_enabled": True,
            "metrics_status": "missing",
            "cas_hits": None,
            "cas_cacheable_tasks": None,
            "cas_hit_percent": None,
            "reported_percent_text": None,
            "block_count": 0,
        }
    if last_parsed is None:
        return {
            "cas_enabled": True,
            "metrics_status": "unparseable",
            "cas_hits": None,
            "cas_cacheable_tasks": None,
            "cas_hit_percent": None,
            "reported_percent_text": None,
            "block_count": block_count,
        }

    hits, cacheable_tasks, reported_pct = last_parsed
    if cacheable_tasks <= 0:
        return {
            "cas_enabled": True,
            "metrics_status": "zero_tasks",
            "cas_hits": hits,
            "cas_cacheable_tasks": cacheable_tasks,
            "cas_hit_percent": None,
            "reported_percent_text": reported_pct,
            "block_count": block_count,
        }
    return {
        "cas_enabled": True,
        "metrics_status": "parsed",
        "cas_hits": hits,
        "cas_cacheable_tasks": cacheable_tasks,
        "cas_hit_percent": round(hits * 100.0 / cacheable_tasks, 2),
        "reported_percent_text": reported_pct,
        "block_count": block_count,
    }


def write_cas_metrics_state(
    *,
    state_path: Path,
    version: str,
    attempt_id: str,
    archive_invocation_id: str,
    version_commit: str,
    build_fingerprint: str,
    archive_mode: str,
    cas_enabled: bool,
    archive_exit_status: int,
    log_path: Path,
    pruned_count: int,
    keep_count: int,
) -> dict[str, Any]:
    """Parse log metrics and atomically persist attempt-bound CAS telemetry."""
    parsed = parse_cas_metrics(log_path, cas_enabled=cas_enabled)
    payload: dict[str, Any] = {
        "schema_version": 1,
        "version": version,
        "attempt_id": attempt_id,
        "archive_invocation_id": archive_invocation_id,
        "version_commit": version_commit,
        "build_fingerprint": build_fingerprint,
        "archive_mode": archive_mode,
        "archive_exit_status": archive_exit_status,
        "log_path": str(log_path),
        "derived_data_keep_count": keep_count,
        "derived_data_pruned_count": pruned_count,
        "recorded_at": now_iso8601(),
        **parsed,
    }
    atomic_write_json(state_path, payload)
    return payload


def _cmd_fingerprint(args: argparse.Namespace) -> int:
    print(
        compute_build_fingerprint(
            build_worktree=Path(args.build_worktree),
            xcode_version=args.xcode_version,
            sdk_version=args.sdk_version,
            sdk_build_version=args.sdk_build_version,
            scheme=args.scheme,
            configuration=args.configuration,
            destination=args.destination,
            team=args.team,
            identity=args.identity,
            enable_cas=args.enable_cas,
            flags=args.flag or [],
        )
    )
    return 0


def _cmd_validate_root(args: argparse.Namespace) -> int:
    print(
        validate_derived_data_root(
            Path(args.source_root), Path(args.derived_data_root)
        )
    )
    return 0


def _cmd_validate_keep_count(args: argparse.Namespace) -> int:
    print(parse_keep_count(args.value))
    return 0


def _cmd_touch_usage(args: argparse.Namespace) -> int:
    marker = touch_usage(
        Path(args.source_root),
        Path(args.derived_data_root),
        Path(args.target_dir),
    )
    print(marker)
    return 0


def _cmd_prune(args: argparse.Namespace) -> int:
    keep_count = parse_keep_count(args.keep_count)
    summary = prune_derived_data(
        source_root=Path(args.source_root),
        derived_data_root=Path(args.derived_data_root),
        active_fingerprint=args.active_fingerprint,
        keep_count=keep_count,
    )
    print(json.dumps(summary, ensure_ascii=False))
    return 0


def _cmd_record_cas_metrics(args: argparse.Namespace) -> int:
    keep_count = parse_keep_count(args.keep_count)
    payload = write_cas_metrics_state(
        state_path=Path(args.state_path),
        version=args.version,
        attempt_id=args.attempt_id,
        archive_invocation_id=args.archive_invocation_id,
        version_commit=args.version_commit,
        build_fingerprint=args.build_fingerprint,
        archive_mode=args.archive_mode,
        cas_enabled=(args.enable_cas == "1"),
        archive_exit_status=args.archive_exit_status,
        log_path=Path(args.log_path),
        pruned_count=args.pruned_count,
        keep_count=keep_count,
    )
    print(json.dumps(payload, ensure_ascii=False))
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)

    fp = sub.add_parser("fingerprint")
    fp.add_argument("--build-worktree", required=True)
    fp.add_argument("--xcode-version", required=True)
    fp.add_argument("--sdk-version", required=True)
    fp.add_argument("--sdk-build-version", required=True)
    fp.add_argument("--scheme", required=True)
    fp.add_argument("--configuration", required=True)
    fp.add_argument("--destination", required=True)
    fp.add_argument("--team", required=True)
    fp.add_argument("--identity", required=True)
    fp.add_argument("--enable-cas", required=True)
    fp.add_argument("--flag", action="append", default=[])
    fp.set_defaults(func=_cmd_fingerprint)

    vr = sub.add_parser("validate-root")
    vr.add_argument("--source-root", required=True)
    vr.add_argument("--derived-data-root", required=True)
    vr.set_defaults(func=_cmd_validate_root)

    vkc = sub.add_parser("validate-keep-count")
    vkc.add_argument("--value", required=True)
    vkc.set_defaults(func=_cmd_validate_keep_count)

    tu = sub.add_parser("touch-usage")
    tu.add_argument("--source-root", required=True)
    tu.add_argument("--derived-data-root", required=True)
    tu.add_argument("--target-dir", required=True)
    tu.set_defaults(func=_cmd_touch_usage)

    pr = sub.add_parser("prune")
    pr.add_argument("--source-root", required=True)
    pr.add_argument("--derived-data-root", required=True)
    pr.add_argument("--active-fingerprint", required=True)
    pr.add_argument("--keep-count", default=str(DEFAULT_KEEP_COUNT))
    pr.set_defaults(func=_cmd_prune)

    rcm = sub.add_parser("record-cas-metrics")
    rcm.add_argument("--state-path", required=True)
    rcm.add_argument("--version", required=True)
    rcm.add_argument("--attempt-id", default="")
    rcm.add_argument("--archive-invocation-id", default="")
    rcm.add_argument("--version-commit", required=True)
    rcm.add_argument("--build-fingerprint", required=True)
    rcm.add_argument("--archive-mode", required=True)
    rcm.add_argument("--enable-cas", required=True, choices=["0", "1"])
    rcm.add_argument("--archive-exit-status", required=True, type=int)
    rcm.add_argument("--log-path", required=True)
    rcm.add_argument("--pruned-count", required=True, type=int)
    rcm.add_argument("--keep-count", default=str(DEFAULT_KEEP_COUNT))
    rcm.set_defaults(func=_cmd_record_cas_metrics)
    return parser


def main() -> int:
    parser = build_parser()
    args = parser.parse_args()
    try:
        return args.func(args)
    except BuildCacheError as error:
        print(f"build-cache error: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
