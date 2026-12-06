"""Release build metadata, version bumping, schema=2 cache fingerprint, LRU pruning, and CAS metrics."""

from __future__ import annotations

from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import secrets
import shutil
import stat
import tempfile
from typing import Any

from .core import (
    HEX40_RE,
    HEX64_RE,
    NONNEG_INT_RE,
    ReleaseContext,
    ReleaseError,
    atomic_write_env,
    atomic_write_json,
    integer_is_greater,
    now_iso8601,
    read_env_file,
)
from .locks import acquire_build_cache_lock
from .manifest import read_attempt_id


FINGERPRINT_SCHEMA = 2
FINGERPRINT_RE = re.compile(r"^[0-9a-f]{64}$")
MARKETING_VER_RE = re.compile(r"(MARKETING_VERSION\s*=\s*)[0-9.]+;")
PROJECT_VER_RE = re.compile(r"(CURRENT_PROJECT_VERSION\s*=\s*)[0-9]+;")
XCCONFIG_INCLUDE_RE = re.compile(r'^\s*#include\??\s+"([^"]+)"', re.MULTILINE)
CAS_METRICS_NOTE_RE = re.compile(r"^\s*note:\s*([0-9]+)\s+hits\s*/\s*([0-9]+)\s+cacheable tasks(?:\s*\(([^)]+)\))?\s*$")
DISALLOWED_BUILD_ENV_VARS = ("XCODE_XCCONFIG_FILE", "TOOLCHAINS")
DEFAULT_KEEP_COUNT = 3
SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"


def parse_keep_count(raw: str | int) -> int:
    text = str(raw).strip()
    if not NONNEG_INT_RE.fullmatch(text) or int(text) < 1:
        raise ReleaseError(f"EASYDICT_RELEASE_DERIVED_DATA_KEEP_COUNT must be an integer >= 1, got {raw!r}")
    return int(text)


def reject_external_build_overrides(env: dict[str, str] | None = None) -> None:
    src = os.environ if env is None else env
    for name in DISALLOWED_BUILD_ENV_VARS:
        if src.get(name, "").strip():
            raise ReleaseError(f"disallowed Release build override environment variable is set: {name}")


def _hash_entry(digest: Any, label: str, payload: bytes) -> None:
    digest.update(label.encode("utf-8") + b"\x00" + str(len(payload)).encode("ascii") + b":" + payload + b"\x00")


def _safe_worktree_bytes(worktree_root: Path, candidate: Path, *, required: bool = False) -> bytes | None:
    if not candidate.exists() and not candidate.is_symlink():
        if required:
            raise ReleaseError(f"required build input missing: {candidate}")
        return None
    if candidate.is_symlink():
        raise ReleaseError(f"refusing symlinked build input: {candidate}")
    resolved = candidate.resolve()
    try:
        resolved.relative_to(worktree_root)
    except ValueError as error:
        raise ReleaseError(f"build input resolves outside worktree: {candidate} -> {resolved}") from error
    if not resolved.is_file():
        if required:
            raise ReleaseError(f"required build input is not a file: {candidate}")
        return None
    return resolved.read_bytes()


def _collect_xcconfig_with_includes(worktree_root: Path, entry_path: Path, seen: set[Path]) -> list[tuple[str, bytes]]:
    raw = _safe_worktree_bytes(worktree_root, entry_path, required=False)
    rel = entry_path.relative_to(worktree_root).as_posix()
    if raw is None:
        return [(rel, b"<absent>")]
    canonical = entry_path.resolve()
    if canonical in seen:
        return []
    seen.add(canonical)
    collected: list[tuple[str, bytes]] = [(rel, raw)]
    for m in XCCONFIG_INCLUDE_RE.finditer(raw.decode("utf-8", errors="replace")):
        inc = m.group(1).strip()
        if not inc:
            continue
        inc_path = (entry_path.parent / inc).resolve()
        try:
            inc_path.relative_to(worktree_root)
        except ValueError as error:
            raise ReleaseError(f"xcconfig include escapes build worktree: {inc}") from error
        collected.extend(_collect_xcconfig_with_includes(worktree_root, inc_path, seen))
    return collected


def _hash_worktree_file(digest: Any, root: Path, rel: str, *, required: bool = False) -> bytes | None:
    raw = _safe_worktree_bytes(root, root / rel, required=required)
    _hash_entry(digest, rel, b"<absent>" if raw is None else raw)
    return raw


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
    env: dict[str, str] | None = None,
) -> str:
    reject_external_build_overrides(env)
    for name, val in (("xcode_version", xcode_version), ("sdk_version", sdk_version), ("sdk_build_version", sdk_build_version)):
        if not val.strip():
            raise ReleaseError(f"{name} must not be empty")
    if enable_cas not in {"0", "1"}:
        raise ReleaseError(f"enable_cas must be 0 or 1, got {enable_cas!r}")
    if not build_worktree.is_dir():
        raise ReleaseError(f"build worktree missing: {build_worktree}")

    root = build_worktree.resolve()
    digest = hashlib.sha256()
    for label, text in (
        ("schema", str(FINGERPRINT_SCHEMA)), ("xcode", xcode_version.strip()), ("sdk", sdk_version.strip()),
        ("sdk-build", sdk_build_version.strip()), ("scheme", scheme), ("configuration", configuration),
        ("destination", destination), ("team", team), ("identity", identity),
        ("enable-cas", enable_cas), ("flags-count", str(len(flags))),
    ):
        _hash_entry(digest, label, text.encode("utf-8"))
    for idx, flag in enumerate(flags):
        _hash_entry(digest, f"flag[{idx}]", flag.encode("utf-8"))

    pbx = _safe_worktree_bytes(root, root / "Easydict.xcodeproj/project.pbxproj", required=True)
    assert pbx is not None
    norm_pbx = PROJECT_VER_RE.sub(r"\1<build>;", MARKETING_VER_RE.sub(r"\1<version>;", pbx.decode("utf-8"))).encode("utf-8")
    _hash_entry(digest, "Easydict.xcodeproj/project.pbxproj", norm_pbx)
    _hash_worktree_file(digest, root, "Easydict.xcworkspace/xcshareddata/swiftpm/Package.resolved", required=True)
    _hash_worktree_file(digest, root, "Easydict.xcworkspace/contents.xcworkspacedata", required=False)

    scheme_files: list[Path] = []
    for sdir in (root / "Easydict.xcodeproj/xcshareddata/xcschemes", root / "Easydict.xcworkspace/xcshareddata/xcschemes"):
        if sdir.is_dir() and not sdir.is_symlink():
            scheme_files.extend(sorted(sdir.glob("*.xcscheme")))
    if not scheme_files:
        _hash_entry(digest, "schemes", b"<none>")
    else:
        for sp in sorted(scheme_files, key=lambda p: p.relative_to(root).as_posix()):
            _hash_worktree_file(digest, root, sp.relative_to(root).as_posix(), required=True)

    podfile_lock, pods_dir = root / "Podfile.lock", root / "Pods"
    pods_in_use = podfile_lock.exists() or podfile_lock.is_symlink() or pods_dir.exists() or pods_dir.is_symlink()
    pod_bytes = _hash_worktree_file(digest, root, "Podfile.lock", required=pods_in_use)
    man_bytes = _hash_worktree_file(digest, root, "Pods/Manifest.lock", required=pods_in_use)
    if pods_in_use and pod_bytes != man_bytes:
        raise ReleaseError("Podfile.lock differs from Pods/Manifest.lock in build worktree")

    pods_support = pods_dir / "Target Support Files"
    if pods_support.is_symlink():
        raise ReleaseError(f"refusing symlinked Pods support dir: {pods_support}")
    pods_xcconfigs, pods_scripts = [], []
    if pods_support.is_dir():
        for entry in sorted(pods_support.rglob("*")):
            if entry.is_symlink():
                raise ReleaseError(f"refusing symlinked Pods support file: {entry}")
            if not entry.is_file():
                continue
            rel = entry.relative_to(root).as_posix()
            if rel.endswith(".release.xcconfig"):
                pods_xcconfigs.append(entry)
            elif rel.endswith(".sh") or ("-Release-" in entry.name and rel.endswith(".xcfilelist")):
                pods_scripts.append(entry)

    seen_xc: set[Path] = set()
    for cfg in [root / "Easydict.xcconfig", *pods_xcconfigs]:
        for lbl, payload in _collect_xcconfig_with_includes(root, cfg, seen_xc):
            _hash_entry(digest, f"xcconfig:{lbl}", payload)
    _hash_worktree_file(digest, root, "Pods/Pods.xcodeproj/project.pbxproj", required=False)
    if not pods_scripts:
        _hash_entry(digest, "pods-support-files", b"<none>")
    else:
        for sp in pods_scripts:
            _hash_worktree_file(digest, root, sp.relative_to(root).as_posix(), required=True)
    return digest.hexdigest()


def validate_derived_data_root(source_root: Path, derived_data_root: Path) -> Path:
    if source_root.is_symlink():
        raise ReleaseError(f"refusing symlinked source root: {source_root}")
    base = source_root.resolve()
    for rel in (
        ".tmp", ".tmp/release", ".tmp/release/cache", ".tmp/release/cache/derived-data",
        ".tmp/release/cache/worktree", ".tmp/release/cache/CompilationCache.noindex",
    ):
        if (base / rel).is_symlink():
            raise ReleaseError(f"refusing symlink in release cache path: {base / rel}")
    if derived_data_root.is_symlink():
        raise ReleaseError(f"refusing symlinked derived-data root: {derived_data_root}")
    expected = (base / ".tmp/release/cache/derived-data").resolve()
    if derived_data_root.exists():
        if derived_data_root.resolve() != expected:
            raise ReleaseError(f"derived-data root resolves outside release cache: {derived_data_root}")
    elif derived_data_root.parent.resolve() != expected.parent or derived_data_root.name != expected.name:
        raise ReleaseError(f"derived-data root must match {expected}: {derived_data_root}")
    return expected


def touch_usage(source_root: Path, derived_data_root: Path, target_dir: Path) -> Path:
    expected_root = validate_derived_data_root(source_root, derived_data_root)
    if target_dir.is_symlink():
        raise ReleaseError(f"refusing symlinked DerivedData dir: {target_dir}")
    if target_dir.parent.resolve() != expected_root:
        raise ReleaseError(f"DerivedData dir is outside cache root: {target_dir}")
    if not FINGERPRINT_RE.fullmatch(target_dir.name):
        raise ReleaseError(f"DerivedData dir name is not a 64-hex fingerprint: {target_dir.name}")
    if not target_dir.is_dir():
        raise ReleaseError(f"DerivedData dir does not exist: {target_dir}")
    marker = target_dir / ".last-used"
    if marker.is_symlink():
        raise ReleaseError(f"refusing symlinked usage marker: {marker}")
    atomic_write_json(marker, {"schema_version": 1, "fingerprint": target_dir.name, "touched_at": now_iso8601()})
    return marker


def prune_derived_data(
    *, source_root: Path, derived_data_root: Path, active_fingerprint: str, keep_count: int
) -> dict[str, Any]:
    validate_derived_data_root(source_root, derived_data_root)
    if not FINGERPRINT_RE.fullmatch(active_fingerprint):
        raise ReleaseError(f"active fingerprint must be 64-hex: {active_fingerprint!r}")
    if keep_count < 1:
        raise ReleaseError(f"keep_count must be >= 1, got {keep_count}")
    if not derived_data_root.exists():
        return {"kept": [], "pruned": [], "pruned_count": 0}
    candidates: list[tuple[tuple[int, int, str], Path]] = []
    for entry in sorted(derived_data_root.iterdir(), key=lambda p: p.name):
        try:
            st = os.lstat(entry)
        except FileNotFoundError:
            continue
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISDIR(st.st_mode):
            continue
        if not FINGERPRINT_RE.fullmatch(entry.name) or entry.name == active_fingerprint:
            continue
        m_ns = 0
        try:
            mst = os.lstat(entry / ".last-used")
            if not stat.S_ISLNK(mst.st_mode) and stat.S_ISREG(mst.st_mode):
                m_ns = mst.st_mtime_ns
        except FileNotFoundError:
            pass
        candidates.append(((m_ns, st.st_mtime_ns, entry.name), entry))
    candidates.sort(key=lambda item: item[0], reverse=True)
    kept_inactive, to_prune = candidates[: keep_count - 1], candidates[keep_count - 1 :]
    pruned: list[str] = []
    for _, entry in to_prune:
        if not entry.is_symlink():
            shutil.rmtree(entry)
            pruned.append(entry.name)
    kept = [active_fingerprint] if (derived_data_root / active_fingerprint).is_dir() else []
    kept.extend(e.name for _, e in kept_inactive)
    return {"kept": kept, "pruned": pruned, "pruned_count": len(pruned)}


def parse_cas_metrics(log_path: Path, *, cas_enabled: bool) -> dict[str, Any]:
    def res(st: str, hits: int | None = None, total: int | None = None, pct: float | None = None, txt: str | None = None, bc: int = 0) -> dict[str, Any]:
        return {
            "cas_enabled": cas_enabled, "metrics_status": st, "cas_hits": hits,
            "cas_cacheable_tasks": total, "cas_hit_percent": pct, "reported_percent_text": txt, "block_count": bc,
        }
    if not cas_enabled:
        return res("disabled")
    if not log_path.is_file():
        return res("missing")
    lines = log_path.read_text(encoding="utf-8", errors="replace").splitlines()
    block_count = 0
    last_parsed: tuple[int, int, str | None] | None = None
    for idx, line in enumerate(lines):
        if line.strip() != "CompilationCacheMetrics":
            continue
        block_count += 1
        matched: tuple[int, int, str | None] | None = None
        checked = 0
        for cand_raw in lines[idx + 1 :]:
            if checked >= 5:
                break
            cand = cand_raw.strip()
            if not cand:
                continue
            checked += 1
            m = CAS_METRICS_NOTE_RE.match(cand)
            if m:
                h, t = int(m.group(1)), int(m.group(2))
                if h <= t:
                    matched = (h, t, m.group(3))
                break
            if cand.startswith("note:"):
                break
        last_parsed = matched
    if block_count == 0:
        return res("missing")
    if last_parsed is None:
        return res("unparseable", bc=block_count)
    hits, total, pct_txt = last_parsed
    if total <= 0:
        return res("zero_tasks", hits, total, None, pct_txt, block_count)
    return res("parsed", hits, total, round(hits * 100.0 / total, 2), pct_txt, block_count)


# MARK: - Build Steps


def archive_effective_flags(ctx: ReleaseContext) -> list[str]:
    return [
        f"DEVELOPMENT_TEAM={ctx.team_id}",
        "CODE_SIGN_STYLE=Manual",
        f"CODE_SIGN_IDENTITY={ctx.sign_identity}",
        "OTHER_CODE_SIGN_FLAGS=--timestamp",
        "DEPLOYMENT_POSTPROCESSING=YES",
        "ENABLE_DEBUG_DYLIB=NO",
        "EASYDICT_RELEASE_PACKAGING=YES",
        "COMPILER_INDEX_STORE_ENABLE=NO",
        "INDEX_ENABLE_DATA_STORE=NO",
        f"COMPILATION_CACHE_ENABLE_CACHING={'YES' if ctx.enable_cas == '1' else 'NO'}",
    ]


def read_xcode_version_and_build(ctx: ReleaseContext, project_path: Path) -> tuple[str, str]:
    res = ctx.run(["asc", "xcode", "version", "view", "--project", str(project_path), "--target", "Easydict", "--configuration", "Release", "--output", "json"])
    payload = json.loads(res.stdout)
    return str(payload["version"]), str(payload["buildNumber"])


def published_appcast_version_and_build(ctx: ReleaseContext, commit_ref: str) -> tuple[str, str]:
    import xml.etree.ElementTree as ET
    if not commit_ref:
        raise ReleaseError("synced remote main commit is required to read published appcast")
    raw = ctx.git("cat-file", "-p", f"{commit_ref}:appcast.xml").stdout
    try:
        root = ET.fromstring(raw)
    except ET.ParseError as error:
        raise ReleaseError(f"remote main appcast.xml is invalid XML: {error}") from error
    items = root.findall("./channel/item")
    if not items:
        raise ReleaseError("remote main appcast.xml contains no release items")
    first = items[0]
    sv = (first.findtext(f"{{{SPARKLE_NS}}}shortVersionString") or "").strip()
    bv = (first.findtext(f"{{{SPARKLE_NS}}}version") or "").strip()
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", sv):
        raise ReleaseError(f"invalid latest published appcast version: {sv!r}")
    if not NONNEG_INT_RE.fullmatch(bv) or int(bv) <= 0:
        raise ReleaseError(f"invalid latest published appcast build: {bv!r}")
    return sv, bv


def step_update_version(ctx: ReleaseContext) -> None:
    ctx.ensure_layout()
    with ctx.timed_step("update_version"):
        ctx.require_worktree()
        src_meta = ctx.load_source_metadata()
        _, latest_build = published_appcast_version_and_build(ctx, src_meta["RELEASE_SYNCED_REMOTE_MAIN_COMMIT"])
        cur_ver, cur_build = read_xcode_version_and_build(ctx, ctx.worktree / "Easydict.xcodeproj")

        if ctx.is_replacement:
            if ctx.replacement_build_path.is_file():
                rb = read_env_file(ctx.replacement_build_path, error_type=ReleaseError)
                if rb.get("REPLACEMENT_BUILD_VERSION") != ctx.version or not NONNEG_INT_RE.fullmatch(rb.get("REPLACEMENT_BUILD_NUMBER", "")):
                    raise ReleaseError("invalid replacement build metadata")
                target_build = rb["REPLACEMENT_BUILD_NUMBER"]
            else:
                rm = ctx.load_replacement_metadata()
                target_build = str(max(int(rm["REPLACEMENT_OLD_BUILD"]), int(cur_build), int(latest_build)) + 1)
                atomic_write_env(ctx.replacement_build_path, {"REPLACEMENT_BUILD_VERSION": ctx.version, "REPLACEMENT_BUILD_NUMBER": target_build})
        elif ctx.release_metadata_path.is_file():
            target_build = ctx.load_release_metadata()["RELEASE_SAVED_BUILD"]
        elif ctx.build_override:
            target_build = ctx.build_override
        elif cur_ver == ctx.version:
            target_build = cur_build
        else:
            if not NONNEG_INT_RE.fullmatch(cur_build):
                raise ReleaseError(f"invalid current build number: {cur_build!r}")
            target_build = str(int(cur_build) + 1)

        if not integer_is_greater(target_build, latest_build):
            raise ReleaseError(f"build {target_build} must be greater than {latest_build}")
        if cur_ver != ctx.version or cur_build != target_build:
            ctx.log(f"updating version to {ctx.version} ({target_build})")
            ctx.run([
                "asc", "xcode", "version", "edit", "--project", str(ctx.worktree / "Easydict.xcodeproj"),
                "--target", "Easydict", "--version", ctx.version, "--build-number", target_build, "--output", "table",
            ])
        persisted_ver, persisted_build = read_xcode_version_and_build(ctx, ctx.worktree / "Easydict.xcodeproj")
        if persisted_ver != ctx.version:
            raise ReleaseError("marketing version update did not persist")
        if persisted_build != target_build:
            raise ReleaseError("build number update did not persist")
        ctx.git("diff", "--check", repo=ctx.worktree)
        ctx.git("add", "--", "Easydict.xcodeproj/project.pbxproj", repo=ctx.worktree)
        if ctx.git("diff", "--cached", "--quiet", repo=ctx.worktree, check=False).returncode != 0:
            ctx.git("commit", "-m", f"build(release): bump version metadata to {ctx.version}", repo=ctx.worktree)
        vc = ctx.git("rev-parse", "HEAD", repo=ctx.worktree).stdout.strip()
        ctx.write_release_metadata(target_build, vc)
        ctx.log(f"version commit: {vc}")


def _prewarm_packages(ctx: ReleaseContext, derived_data: Path) -> None:
    agent_root = Path.home() / "Library/Developer/Xcode/DerivedData/Easydict-Agent"
    lockfile = ctx.build_worktree / "Easydict.xcworkspace/xcshareddata/swiftpm/Package.resolved"
    script = ctx.build_worktree / ".agents/scripts/prewarm-source-packages.py"
    try:
        ctx.run(["python3", str(script), str(derived_data), str(agent_root), str(lockfile), str(ctx.build_cache_dir / "derived-data")])
    except ReleaseError:
        ctx.log("warning: dependency prewarm failed; Xcode will resolve dependencies")


def _stage_sparkle_tools(ctx: ReleaseContext, derived_data: Path, version_commit: str) -> None:
    src_bin = derived_data / "SourcePackages/artifacts/sparkle/Sparkle/bin"
    if (src_bin / "generate_appcast").is_file() and os.access(src_bin / "generate_appcast", os.X_OK):
        ctx.tools_sparkle_dir.parent.mkdir(parents=True, exist_ok=True)
        tmp_dir = Path(tempfile.mkdtemp(prefix="sparkle.", dir=ctx.tools_sparkle_dir.parent))
        shutil.copytree(src_bin, tmp_dir, dirs_exist_ok=True)
        (tmp_dir / ".staged-commit").write_text(f"{version_commit}\n", encoding="utf-8")
        if ctx.tools_sparkle_dir.exists():
            shutil.rmtree(ctx.tools_sparkle_dir)
        tmp_dir.rename(ctx.tools_sparkle_dir)
        return
    if ctx.tools_sparkle_dir.exists():
        shutil.rmtree(ctx.tools_sparkle_dir)
    gen = ctx.env.get("GENERATE_APPCAST", "")
    sdir = ctx.env.get("SPARKLE_BIN_DIR", "")
    if (gen and os.access(gen, os.X_OK)) or (sdir and os.access(Path(sdir) / "generate_appcast", os.X_OK)):
        return
    raise ReleaseError(f"Sparkle generate_appcast missing after build at {src_bin}")


def step_archive_application(ctx: ReleaseContext) -> None:
    ctx.ensure_layout()
    with ctx.timed_step("archive_application"):
        ctx.require_worktree()
        meta = ctx.load_release_metadata()
        if ctx.enable_cas not in {"0", "1"}:
            raise ReleaseError("EASYDICT_RELEASE_ENABLE_CAS must be 0 or 1")
        keep_count = parse_keep_count(ctx.derived_data_keep_count)
        vc = meta["RELEASE_VERSION_COMMIT"]
        if ctx.git("rev-parse", "HEAD", repo=ctx.worktree).stdout.strip() != vc:
            raise ReleaseError("release worktree moved beyond the version commit")

        with acquire_build_cache_lock(ctx.source_root, ctx.version, ctx.env):
            dd_root = ctx.build_cache_dir / "derived-data"
            validate_derived_data_root(ctx.source_root, dd_root)
            dd_root.mkdir(parents=True, exist_ok=True)
            if not ctx.build_worktree.exists():
                ctx.git("worktree", "add", "--detach", str(ctx.build_worktree), vc)
            else:
                if not ctx.worktree_is_registered(ctx.build_worktree):
                    raise ReleaseError("persistent release build worktree is not registered")
                if not ctx.git_clean(ctx.build_worktree):
                    raise ReleaseError("persistent release build worktree is dirty or unreadable")
                ctx.git("checkout", "--detach", vc, repo=ctx.build_worktree)
            if ctx.git("rev-parse", "HEAD", repo=ctx.build_worktree).stdout.strip() != vc:
                raise ReleaseError("persistent release build worktree is at an unexpected commit")

            xcode_ver = ctx.run(["xcodebuild", "-version"]).stdout
            sdk_ver = ctx.run(["xcrun", "--sdk", "macosx", "--show-sdk-version"]).stdout
            sdk_build = ctx.run(["xcrun", "--sdk", "macosx", "--show-sdk-build-version"]).stdout
            flags = archive_effective_flags(ctx)
            fp = compute_build_fingerprint(
                build_worktree=ctx.build_worktree, xcode_version=xcode_ver, sdk_version=sdk_ver,
                sdk_build_version=sdk_build, scheme="Easydict", configuration="Release",
                destination="generic/platform=macOS", team=ctx.team_id, identity=ctx.sign_identity,
                enable_cas=ctx.enable_cas, flags=flags, env=ctx.env,
            )
            derived_data = dd_root / fp
            derived_data.mkdir(parents=True, exist_ok=True)
            touch_usage(ctx.source_root, dd_root, derived_data)
            _prewarm_packages(ctx, derived_data)

            arc_id = f"arc-{datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%SZ')}-{secrets.token_hex(4)}"
            ctx.cas_metrics_path.unlink(missing_ok=True)
            cmd = [
                "asc", "xcode", "archive",
                "--workspace", str(ctx.build_worktree / "Easydict.xcworkspace"),
                "--scheme", "Easydict", "--configuration", "Release",
                "--archive-path", str(ctx.archive_path), "--overwrite",
                "--xcodebuild-flag=-destination", "--xcodebuild-flag=generic/platform=macOS",
                "--xcodebuild-flag=-derivedDataPath", f"--xcodebuild-flag={derived_data}",
                *[f"--xcodebuild-flag={f}" for f in flags],
            ]
            if ctx.enable_cas == "1":
                cmd += [
                    f"--xcodebuild-flag=COMPILATION_CACHE_CAS_PATH={ctx.build_cache_dir / 'CompilationCache.noindex'}",
                    "--xcodebuild-flag=COMPILATION_CACHE_LIMIT_SIZE=16G",
                ]
            cmd += ["--output", "table"]
            mode = "forced-clean" if ctx.force_clean == "1" else "incremental"
            if ctx.force_clean == "1":
                cmd.append("--clean")

            def write_build_env(m: str) -> None:
                atomic_write_env(ctx.build_metadata_path, {
                    "RELEASE_BUILD_VERSION": ctx.version, "RELEASE_BUILD_VERSION_COMMIT": vc,
                    "RELEASE_BUILD_FINGERPRINT": fp, "RELEASE_BUILD_WORKTREE": str(ctx.build_worktree),
                    "RELEASE_BUILD_DERIVED_DATA": str(derived_data), "RELEASE_BUILD_MODE": m,
                    "RELEASE_BUILD_ARCHIVE_ID": arc_id,
                })

            def record_cas(m: str, rc: int, lp: Path, pruned_cnt: int) -> None:
                att_id = read_attempt_id(ctx.release_root, ctx.version)
                atomic_write_json(ctx.cas_metrics_path, {
                    "schema_version": 1, "version": ctx.version, "attempt_id": att_id,
                    "archive_invocation_id": arc_id, "version_commit": vc, "build_fingerprint": fp,
                    "archive_mode": m, "archive_exit_status": rc, "log_path": str(lp),
                    "derived_data_keep_count": keep_count, "derived_data_pruned_count": pruned_cnt,
                    "recorded_at": now_iso8601(),
                    **parse_cas_metrics(lp, cas_enabled=(ctx.enable_cas == "1")),
                })

            def on_success(m: str, lp: Path) -> None:
                ctx.require_dir(ctx.archive_path)
                _stage_sparkle_tools(ctx, derived_data, vc)
                try:
                    touch_usage(ctx.source_root, dd_root, derived_data)
                except ReleaseError:
                    ctx.log("warning: failed to update DerivedData usage timestamp")
                pruned_cnt = 0
                try:
                    summary = prune_derived_data(source_root=ctx.source_root, derived_data_root=dd_root, active_fingerprint=fp, keep_count=keep_count)
                    pruned_cnt = int(summary["pruned_count"])
                    if pruned_cnt > 0:
                        ctx.log(f"pruned {pruned_cnt} stale DerivedData cache directories")
                except (ReleaseError, OSError):
                    ctx.log("warning: failed to prune stale DerivedData directories")
                try:
                    record_cas(m, 0, lp, pruned_cnt)
                except (ReleaseError, OSError):
                    ctx.log("warning: failed to persist CAS metrics after archive")

            write_build_env(mode)
            ctx.log(f"archiving Easydict {ctx.version} ({meta['RELEASE_SAVED_BUILD']}; {mode})")
            log_path = ctx.log_dir / f"{ctx.step}.archive-{mode}-{arc_id}.log"
            try:
                log_path = ctx.capture(f"archive-{mode}-{arc_id}", cmd)
                on_success(mode, log_path)
                return
            except ReleaseError:
                if ctx.force_clean == "1":
                    try:
                        record_cas(mode, 1, log_path, 0)
                    except OSError:
                        pass
                    raise
                ctx.log("incremental Archive failed; clearing only the release cache and retrying clean")

            if derived_data.exists():
                shutil.rmtree(derived_data)
            derived_data.mkdir(parents=True, exist_ok=True)
            try:
                touch_usage(ctx.source_root, dd_root, derived_data)
            except ReleaseError:
                pass
            _prewarm_packages(ctx, derived_data)
            if ctx.archive_path.exists():
                shutil.rmtree(ctx.archive_path)
            write_build_env("clean-fallback")
            cmd.append("--clean")
            fb_log = ctx.log_dir / f"{ctx.step}.archive-clean-fallback-{arc_id}.log"
            try:
                fb_log = ctx.capture(f"archive-clean-fallback-{arc_id}", cmd)
                on_success("clean-fallback", fb_log)
            except ReleaseError:
                try:
                    record_cas("clean-fallback", 1, fb_log, 0)
                except OSError:
                    pass
                raise


def step_export_application(ctx: ReleaseContext) -> None:
    ctx.ensure_layout()
    with ctx.timed_step("export_application"):
        meta = ctx.load_release_metadata()
        ctx.require_dir(ctx.archive_path)
        ctx.safe_reset_dir(ctx.export_dir)
        ctx.log("exporting Developer ID application")
        ctx.capture("export-archive", [
            "xcodebuild", "-exportArchive", "-archivePath", str(ctx.archive_path),
            "-exportPath", str(ctx.export_dir), "-exportOptionsPlist", str(ctx.export_options_path),
        ])
        ctx.require_dir(ctx.app_path)
        plist = plistlib.loads((ctx.app_path / "Contents/Info.plist").read_bytes())
        exp_ver = str(plist.get("CFBundleShortVersionString", ""))
        exp_build = str(plist.get("CFBundleVersion", ""))
        if exp_ver != ctx.version:
            raise ReleaseError(f"exported app has version {exp_ver}")
        if exp_build != meta["RELEASE_SAVED_BUILD"]:
            raise ReleaseError(f"exported app has build {exp_build}")
