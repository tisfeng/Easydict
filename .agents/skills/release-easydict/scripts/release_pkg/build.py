"""Version bumping, compact DerivedData cache/LRU, Xcode archive/export, unified notarization, parallel packaging."""
from __future__ import annotations
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import secrets
import shutil
import time
from typing import Any, Callable
import xml.etree.ElementTree as ET
from .core import (
    HEX40_RE, NONNEG_INT_RE, SPARKLE_NS, ReleaseContext, ReleaseError,
    atomic_write_text, file_lock, file_sha256, now_iso8601, resolve_lock_root,
)
SYMBOLS_DWARF = Path("dSYMs/Easydict.app.dSYM/Contents/Resources/DWARF/Easydict")
PACKAGE_LOCK = "Easydict.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
MARKETING_VER_RE = re.compile(r"(MARKETING_VERSION\s*=\s*)[0-9.]+;")
PROJECT_VER_RE = re.compile(r"(CURRENT_PROJECT_VERSION\s*=\s*)[0-9]+;")
DEFAULT_POLL_SCHEDULE = (5.0, 10.0, 15.0, 15.0)
DEFAULT_TIMEOUT_SECONDS = 3600.0
DEFAULT_REQUEST_TIMEOUT = 120.0
DEFAULT_MAX_STATUS_ERRORS = 6
TERMINAL_ACCEPTED = "Accepted"
TERMINAL_FAILURES = {"Invalid", "Rejected"}
IN_PROGRESS = "In Progress"
VALID_STATUSES = {TERMINAL_ACCEPTED, IN_PROGRESS} | TERMINAL_FAILURES
HTTP_PERM_RE = re.compile(r"(?:\bhttp(?:/[0-9.]+)?(?:\s+status)?|\bstatus)(?:[:=\s]+)(?:401|403|404)\b")

class NotarizeError(ReleaseError):
    """Raised when notarization submission, polling, or state checks fail."""

# MARK: - Build Cache Fingerprint & DerivedData LRU
def compute_build_fingerprint(
    *,
    build_worktree: Path, xcode_version: str, sdk_version: str, sdk_build_version: str,
    scheme: str, configuration: str, destination: str, team: str, identity: str,
    enable_cas: str, flags: list[str], env: dict[str, str] | None = None,
) -> str:
    src_env = os.environ if env is None else env
    for var in ("XCODE_XCCONFIG_FILE", "TOOLCHAINS"):
        if src_env.get(var, "").strip():
            raise ReleaseError(f"disallowed Release build override env var: {var}")
    root = build_worktree.resolve()
    digest = hashlib.sha256()
    for k, v in (
        ("schema", "2"), ("xcode", xcode_version.strip()), ("sdk", sdk_version.strip()),
        ("sdk_build", sdk_build_version.strip()), ("scheme", scheme), ("config", configuration),
        ("dest", destination), ("team", team), ("identity", identity), ("cas", enable_cas),
        ("flags", "\x1f".join(flags)),
    ):
        digest.update(f"{k}={v}\x00".encode("utf-8"))
    pbx = (root / "Easydict.xcodeproj/project.pbxproj").read_text(encoding="utf-8")
    norm_pbx = PROJECT_VER_RE.sub(r"\1<build>;", MARKETING_VER_RE.sub(r"\1<version>;", pbx)).encode("utf-8")
    digest.update(b"pbxproj\x00" + norm_pbx + b"\x00")
    pkg_res = root / PACKAGE_LOCK
    if not pkg_res.is_file():
        raise ReleaseError(f"required build input missing: {pkg_res}")
    digest.update(b"pkg\x00" + pkg_res.read_bytes() + b"\x00")
    pod_lock, man_lock = root / "Podfile.lock", root / "Pods/Manifest.lock"
    # Ignored metadata can keep the directory alive after switching to a SwiftPM-only revision.
    if (root / "Podfile").exists() or pod_lock.exists() or man_lock.exists():
        if not pod_lock.is_file() or not man_lock.is_file() or pod_lock.read_bytes() != man_lock.read_bytes():
            raise ReleaseError("Podfile.lock and Pods/Manifest.lock are missing or out of sync")
        digest.update(b"pods\x00" + pod_lock.read_bytes() + b"\x00")
    xcconfig = root / "Easydict.xcconfig"
    if xcconfig.is_file():
        digest.update(b"xcconfig\x00" + xcconfig.read_bytes() + b"\x00")
    return digest.hexdigest()

def prune_derived_data(derived_data_root: Path, active_fingerprint: str, keep_count: int) -> list[str]:
    if keep_count < 1:
        raise ReleaseError(f"keep_count must be >= 1, got {keep_count}")
    if not derived_data_root.is_dir():
        return []
    candidates = [
        (p.stat().st_mtime_ns, p)
        for p in derived_data_root.iterdir()
        if p.is_dir() and not p.is_symlink() and re.fullmatch(r"[0-9a-f]{64}", p.name) and p.name != active_fingerprint
    ]
    candidates.sort(key=lambda item: item[0], reverse=True)
    pruned: list[str] = []
    for _, entry in candidates[keep_count - 1 :]:
        shutil.rmtree(entry)
        pruned.append(entry.name)
    return pruned

# MARK: - Version Bump, Archive & Export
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

def published_appcast_version_and_build(ctx: ReleaseContext, commit_ref: str) -> tuple[str, str]:
    raw = ctx.git("cat-file", "-p", f"{commit_ref}:appcast.xml").stdout
    items = ET.fromstring(raw).findall("./channel/item")
    if not items:
        raise ReleaseError("remote main appcast.xml contains no release items")
    sv = (items[0].findtext(f"{{{SPARKLE_NS}}}shortVersionString") or "").strip()
    bv = (items[0].findtext(f"{{{SPARKLE_NS}}}version") or "").strip()
    if not sv or not NONNEG_INT_RE.fullmatch(bv) or int(bv) <= 0:
        raise ReleaseError(f"invalid latest published appcast version/build: {sv!r}/{bv!r}")
    return sv, bv

def _read_xcode_version(ctx: ReleaseContext, project_path: Path) -> tuple[str, str]:
    res = ctx.run(["asc", "xcode", "version", "view", "--project", str(project_path), "--target", "Easydict", "--configuration", "Release", "--output", "json"])
    payload = json.loads(res.stdout)
    return str(payload["version"]), str(payload["buildNumber"])

def step_update_version(ctx: ReleaseContext) -> None:
    ctx.ensure_layout()
    ctx.require_worktree()
    src_meta = ctx.state.section("source")
    _, latest_build = published_appcast_version_and_build(ctx, src_meta["remote_main"])
    proj = ctx.worktree / "Easydict.xcodeproj"
    cur_ver, cur_build = _read_xcode_version(ctx, proj)
    saved_rel = ctx.state.section("release")
    if ctx.is_replacement:
        rep = ctx.state.section("replacement")
        target_build = str(rep.get("new_build") or (max(int(rep["old_build"]), int(cur_build), int(latest_build)) + 1))
        rep["new_build"] = target_build
    elif saved_rel.get("build_number") and saved_rel.get("version") == ctx.version:
        target_build = str(saved_rel["build_number"])
    elif ctx.build_override:
        target_build = ctx.build_override
    elif cur_ver == ctx.version:
        target_build = cur_build
    else:
        target_build = str(int(cur_build) + 1)
    if int(target_build) <= int(latest_build):
        raise ReleaseError(f"build {target_build} must be greater than {latest_build}")
    if cur_ver != ctx.version or cur_build != target_build:
        ctx.log(f"updating version to {ctx.version} ({target_build})")
        ctx.run(["asc", "xcode", "version", "edit", "--project", str(proj), "--target", "Easydict", "--version", ctx.version, "--build-number", target_build, "--output", "table"])
        p_ver, p_build = _read_xcode_version(ctx, proj)
        if p_ver != ctx.version or p_build != target_build:
            raise ReleaseError(f"version update did not persist: got {p_ver} ({p_build})")
    ctx.git("diff", "--check", repo=ctx.worktree)
    ctx.git("add", "--", "Easydict.xcodeproj/project.pbxproj", repo=ctx.worktree)
    if ctx.git("diff", "--cached", "--quiet", repo=ctx.worktree, check=False).returncode != 0:
        ctx.git("commit", "-m", f"build(release): bump version metadata to {ctx.version}", repo=ctx.worktree)
    vc = ctx.git("rev-parse", "HEAD", repo=ctx.worktree).stdout.strip()
    saved_rel.update({"version": ctx.version, "build_number": target_build, "channel": ctx.channel, "version_commit": vc})
    ctx.state.save()
    ctx.log(f"version commit: {vc}")

def checkout_build_source(ctx: ReleaseContext, vc: str) -> None:
    """Use the shared checkout only while holding the build-cache lock."""
    if not ctx.build_worktree.exists():
        ctx.git("worktree", "add", "--detach", str(ctx.build_worktree), vc)
    else:
        if not ctx.worktree_is_registered(ctx.build_worktree) or not ctx.git_clean(ctx.build_worktree):
            raise ReleaseError(f"persistent build worktree invalid or dirty: {ctx.build_worktree}")
        ctx.git("checkout", "--detach", vc, repo=ctx.build_worktree)

def step_archive_application(ctx: ReleaseContext) -> None:
    ctx.ensure_layout()
    ctx.require_worktree()
    rel_meta = ctx.state.section("release")
    vc = rel_meta["version_commit"]
    keep_count = int(ctx.derived_data_keep_count)
    dd_root = ctx.build_cache_dir / "derived-data"
    with file_lock(resolve_lock_root(ctx.source_root, ctx.env), "build-cache", {"version": ctx.version, "action": "archive"}):
        checkout_build_source(ctx, vc)
        with ThreadPoolExecutor(max_workers=3) as pool:
            f_xc = pool.submit(lambda: ctx.run(["xcodebuild", "-version"]).stdout)
            f_sdk = pool.submit(lambda: ctx.run(["xcrun", "--sdk", "macosx", "--show-sdk-version"]).stdout)
            f_bld = pool.submit(lambda: ctx.run(["xcrun", "--sdk", "macosx", "--show-sdk-build-version"]).stdout)
            xcode_ver, sdk_ver, sdk_build = f_xc.result(), f_sdk.result(), f_bld.result()
        flags = archive_effective_flags(ctx)
        fp = compute_build_fingerprint(
            build_worktree=ctx.build_worktree, xcode_version=xcode_ver, sdk_version=sdk_ver, sdk_build_version=sdk_build,
            scheme="Easydict", configuration="Release", destination="generic/platform=macOS",
            team=ctx.team_id, identity=ctx.sign_identity, enable_cas=ctx.enable_cas, flags=flags, env=ctx.env,
        )
        derived_data = dd_root / fp
        derived_data.mkdir(parents=True, exist_ok=True)
        os.utime(derived_data, None)
        def prewarm() -> None:
            script = ctx.build_worktree / ".agents/scripts/prewarm-source-packages.py"
            lockfile = ctx.build_worktree / PACKAGE_LOCK
            agent_root = Path.home() / "Library/Developer/Xcode/DerivedData/Easydict-Agent"
            if script.is_file():
                with ctx.timed("dependency_seed"):
                    res = ctx.run(["python3", str(script), str(derived_data), str(agent_root), str(lockfile), str(dd_root)], check=False)
                ctx.log(res.stdout.strip() or "No package seed output")
                if res.returncode != 0:
                    ctx.log("warning: dependency prewarm failed; Xcode will resolve dependencies")
        prewarm()
        cmd = [
            "asc", "xcode", "archive", "--project", str(ctx.build_worktree / "Easydict.xcodeproj"),
            "--scheme", "Easydict", "--configuration", "Release", "--archive-path", str(ctx.archive_path), "--overwrite",
            "--xcodebuild-flag=-onlyUsePackageVersionsFromResolvedFile",
            "--xcodebuild-flag=-destination", "--xcodebuild-flag=generic/platform=macOS",
            "--xcodebuild-flag=-derivedDataPath", f"--xcodebuild-flag={derived_data}",
            *[f"--xcodebuild-flag={f}" for f in flags],
        ]
        if ctx.enable_cas == "1":
            cmd += [f"--xcodebuild-flag=COMPILATION_CACHE_CAS_PATH={ctx.build_cache_dir / 'CompilationCache.noindex'}", "--xcodebuild-flag=COMPILATION_CACHE_LIMIT_SIZE=16G"]
        # Also suppress the Xcode upload phase when archiving older revisions.
        cmd += ["--xcodebuild-flag=EASYDICT_SKIP_SENTRY_UPLOAD=YES", "--output", "table"]
        if ctx.force_clean == "1":
            cmd.append("--clean")
        mode = "forced-clean" if ctx.force_clean == "1" else "incremental"
        ctx.log(f"archiving Easydict {ctx.version} ({rel_meta['build_number']}; {mode})")
        try:
            ctx.capture(f"archive-{mode}", cmd)
        except ReleaseError:
            if ctx.force_clean == "1":
                raise
            ctx.log("incremental Archive failed; clearing release cache and retrying clean")
            shutil.rmtree(derived_data, ignore_errors=True)
            derived_data.mkdir(parents=True, exist_ok=True)
            prewarm()
            shutil.rmtree(ctx.archive_path, ignore_errors=True)
            ctx.capture("archive-clean-fallback", [*cmd, "--clean"])
        ctx.require_dir(ctx.archive_path)
        os.utime(derived_data, None)
        prune_derived_data(dd_root, fp, keep_count)
    dwarf = ctx.archive_path / SYMBOLS_DWARF
    ctx.state.section("build").update({
        "derived_data": str(derived_data), "fingerprint": fp, "version_commit": vc,
        "symbols_sha256": file_sha256(dwarf) if dwarf.is_file() else None,
    })
    ctx.state.save()

def step_upload_symbols(ctx: ReleaseContext) -> None:
    """Only a verified public release may send symbols and source context."""
    state = ctx.state.data
    if (state.get("run", {}).get("workflow") not in ("publish", "release")
            or "verify_remote_release" not in state.get("completed_steps", [])):
        raise ReleaseError("Sentry requires a verified public release")
    build = ctx.state.section("build")
    if ctx.env.get("EASYDICT_SKIP_SENTRY_UPLOAD") == "YES":
        ctx.log("Sentry upload explicitly disabled")
        return
    if "symbols_sha256" not in build or build.get("symbols_status") in ("uploaded", "retained"):
        ctx.log("Skipping legacy or already processed Sentry symbols")
        return
    vc = ctx.state.section("release").get("version_commit", "")
    if not HEX40_RE.fullmatch(vc) or vc != build.get("version_commit"):
        ctx.log("warning: Sentry archive commit mismatch; upload skipped")
        return
    dwarf = ctx.archive_path / SYMBOLS_DWARF
    if not dwarf.is_file() or not build["symbols_sha256"] or file_sha256(dwarf) != build["symbols_sha256"]:
        ctx.log("warning: missing or mismatched Sentry symbols; upload skipped")
        return
    try:
        if build.get("symbols_status") == "started":
            raise ReleaseError("previous Sentry upload outcome unknown; verify before retrying")
        if not shutil.which("sentry-cli", path=ctx.env.get("PATH")):
            raise ReleaseError("sentry-cli unavailable")
        with file_lock(resolve_lock_root(ctx.source_root, ctx.env), "build-cache", {"version": ctx.version, "action": "symbols"}):
            checkout_build_source(ctx, vc)
            if ctx.resolve_local_ref("HEAD", ctx.build_worktree) != vc or not ctx.git_clean(ctx.build_worktree):
                raise ReleaseError("Sentry source checkout no longer matches the archive")
            env = upload_env(ctx.env, "SENTRY", "sentry.io,.sentry.io")
            env.update(SENTRY_ORG="izual", SENTRY_PROJECT="easydict")
            build["symbols_status"] = "started"
            ctx.state.save()
            for attempt in range(3):
                res = ctx.run(["sentry-cli", "debug-files", "upload", "--include-sources", str(dwarf)],
                              cwd=ctx.build_worktree, env=env, check=False, timeout=600)
                if not res.returncode:
                    build["symbols_status"] = "uploaded"
                    ctx.state.save()
                    ctx.log("Uploaded Sentry debug symbols")
                    return
                if res.returncode < 0 or res.returncode == 124:
                    raise ReleaseError("Sentry upload interrupted or timed out; verify before retrying")
                if attempt < 2:
                    time.sleep(2)
            raise ReleaseError("Sentry upload failed after 3 attempts")
    except (ReleaseError, OSError) as exc:
        ctx.log(f"warning: {exc}")
        retry = ctx.release_root / "sentry-retry" / ctx.version / vc
        retry.mkdir(parents=True, exist_ok=True)
        dsym = ctx.archive_path / "dSYMs/Easydict.app.dSYM"
        shutil.copytree(dsym, retry / dsym.name, dirs_exist_ok=True)
        build["symbols_status"] = "retained"
        ctx.state.save()
        ctx.log(f"retry symbols retained at {retry}")

def step_export_application(ctx: ReleaseContext) -> None:
    ctx.ensure_layout()
    rel_meta = ctx.state.section("release")
    ctx.require_dir(ctx.archive_path)
    ctx.safe_reset_dir(ctx.export_dir)
    ctx.log("exporting Developer ID application")
    ctx.capture("export-archive", ["xcodebuild", "-exportArchive", "-archivePath", str(ctx.archive_path), "-exportPath", str(ctx.export_dir), "-exportOptionsPlist", str(ctx.export_options_path)])
    ctx.require_dir(ctx.app_path)
    plist = plistlib.loads((ctx.app_path / "Contents/Info.plist").read_bytes())
    if str(plist.get("CFBundleShortVersionString", "")) != ctx.version or str(plist.get("CFBundleVersion", "")) != rel_meta["build_number"]:
        raise ReleaseError("exported app version/build mismatch")

# MARK: - Signing Verification & Unified Crash-Safe Notarization
def verify_bundle_signature_with_cdhash(ctx: ReleaseContext, label: str, target_path: Path, *, deep: bool) -> str:
    ctx.capture(label, ["codesign", "--verify", *(["--deep"] if deep else []), "--strict", "--verbose=2", str(target_path)])
    res = ctx.run(["codesign", "-dv", "--verbose=4", str(target_path)])
    out = (res.stdout or "") + (res.stderr or "")
    authority = next((ln[10:] for ln in out.splitlines() if ln.startswith("Authority=")), "")
    team_id = next((ln[15:] for ln in out.splitlines() if ln.startswith("TeamIdentifier=")), "")
    cdhash = next((ln[7:] for ln in out.splitlines() if ln.startswith("CDHash=")), "")
    if authority != ctx.sign_identity or team_id != ctx.team_id or not cdhash or "Timestamp=" not in out:
        raise ReleaseError(f"{target_path} failed signature metadata check (authority={authority!r}, team={team_id!r})")
    return cdhash

def upload_env(base: dict[str, str], service: str, default_direct: str = "") -> dict[str, str]:
    """Limit proxy overrides to this service's child process."""
    key = "EASYDICT_NOTARY_DIRECT_HOST" if service == "NOTARY" else f"EASYDICT_{service}_DIRECT_HOSTS"
    direct = base.get(key, default_direct).strip()
    env = base.copy()
    if direct:
        for k in ("NO_PROXY", "no_proxy"):
            if k in base or not ("NO_PROXY" in base or "no_proxy" in base):
                existing = base.get(k, "")
                env[k] = "*" if existing == "*" else ",".join(filter(None, (existing, direct)))
    if service == "NOTARY":
        env["ASC_UPLOAD_TIMEOUT"] = env.get("ASC_UPLOAD_TIMEOUT") or "15m"
    return env

def _extract_asc_submission(payload: Any, *, expected_id: str | None = None) -> tuple[str, str]:
    data = payload.get("data") if isinstance(payload, dict) else None
    attrs = data.get("attributes") if isinstance(data, dict) else None
    sid = data.get("id").strip() if isinstance(data, dict) and isinstance(data.get("id"), str) else ""
    status = attrs.get("status") if isinstance(attrs, dict) else None
    if not sid or (expected_id and sid != expected_id) or status not in VALID_STATUSES:
        raise NotarizeError(f"unexpected asc notarization response: id={sid!r}, status={status!r}")
    return sid, status

def _recover_from_list(ctx: ReleaseContext, artifact_name: str, started_at: str, env: dict[str, str], req_timeout: float) -> tuple[str, str] | None:
    res = ctx.run(["asc", "notarization", "list", "--limit", "50", "--output", "json"], env=env, timeout=req_timeout, check=False)
    if res.returncode != 0:
        raise NotarizeError(f"asc notarization list failed: {res.stderr.strip() or res.stdout.strip()}")
    payload = json.loads(res.stdout)
    items = payload.get("data", payload.get("items")) if isinstance(payload, dict) else payload
    if not isinstance(items, list):
        raise NotarizeError("asc notarization list returned unexpected JSON")
    cutoff = datetime.fromisoformat(started_at.replace("Z", "+00:00")) - timedelta(seconds=120)
    matches = []
    for entry in items:
        attrs = entry.get("attributes") if isinstance(entry, dict) and isinstance(entry.get("attributes"), dict) else entry
        if not isinstance(attrs, dict) or attrs.get("name") != artifact_name:
            continue
        created_raw = attrs.get("createdDate")
        if isinstance(created_raw, str):
            created = datetime.fromisoformat(created_raw.strip().replace("Z", "+00:00"))
            if created < cutoff:
                continue
        if isinstance(entry.get("id"), str) and attrs.get("status") in VALID_STATUSES:
            matches.append((entry["id"].strip(), attrs["status"]))
    if len(matches) == 1:
        return matches[0]
    if len(matches) > 1:
        raise NotarizeError(f"found {len(matches)} matching submissions for {artifact_name}; refusing duplicate upload")
    return None

def _fetch_failure_log(ctx: ReleaseContext, sid: str, kind: str, env: dict[str, str], req_timeout: float) -> str | None:
    lp = ctx.log_dir / f"notarization-{kind}-{sid}.log.json"
    res = ctx.run(["asc", "notarization", "log", "--id", sid, "--fetch", "--path", str(lp), "--overwrite", "--output", "json"], env=env, timeout=req_timeout, check=False)
    return str(lp) if res.returncode == 0 else None

def notarize_artifact(
    ctx: ReleaseContext, kind: str, ext: str, source_identity: str, builder_fn: Callable[[Path], None]
) -> dict[str, Any]:
    """Unified crash-safe Apple notarization submit/recover/poll state machine stored in state.json."""
    ctx.notary_dir.mkdir(parents=True, exist_ok=True)
    ctx.log_dir.mkdir(parents=True, exist_ok=True)
    notary_map = ctx.state.section("notarization")
    rec = notary_map.get(kind) if isinstance(notary_map.get(kind), dict) else None
    vc = ctx.state.section("release").get("version_commit", "")
    if rec and (rec.get("version_commit"), rec.get("source_identity")) != (vc, source_identity):
        rec = None
    env = upload_env(ctx.env, "NOTARY")
    poll_override = float(ctx.env["EASYDICT_NOTARY_POLL_INTERVAL"]) if ctx.env.get("EASYDICT_NOTARY_POLL_INTERVAL", "").strip() else None
    timeout_s = float(ctx.env.get("EASYDICT_NOTARY_TIMEOUT_SECONDS") or DEFAULT_TIMEOUT_SECONDS)
    req_timeout = float(ctx.env.get("EASYDICT_NOTARY_REQUEST_TIMEOUT_SECONDS") or DEFAULT_REQUEST_TIMEOUT)
    max_errs = int(ctx.env.get("EASYDICT_NOTARY_STATUS_MAX_CONSECUTIVE_ERRORS") or DEFAULT_MAX_STATUS_ERRORS)
    sid = ""
    status = ""
    if rec is not None:
        status, sid = str(rec.get("status") or ""), str(rec.get("submission_id") or "")
        if status == TERMINAL_ACCEPTED and sid:
            return rec
        if status in TERMINAL_FAILURES:
            lp = rec.get("log_path") or (_fetch_failure_log(ctx, sid, kind, env, req_timeout) if sid else None)
            raise NotarizeError(f"{kind} notarization {sid} previously failed ({status}; log: {lp})")
        up = Path(str(rec.get("upload_path") or ""))
        ctx.require_file(up)
        if file_sha256(up) != rec.get("upload_sha256"):
            raise NotarizeError(f"{kind} upload artifact SHA-256 changed before resume")
        if status == "submitting":
            recovered = _recover_from_list(ctx, up.name, str(rec["started_at"]), env, req_timeout)
            if recovered is None:
                raise NotarizeError(f"prior submitting state for {up.name} has no confirmed entry in asc notarization list; refusing duplicate submit")
            sid, status = recovered
            rec.update({"submission_id": sid, "status": status})
            ctx.state.save()
        elif status not in {IN_PROGRESS, "timed_out"} or not sid:
            raise NotarizeError(f"unsupported persisted notarization state: {status!r}")
        else:
            status = IN_PROGRESS
    else:
        upload_path = ctx.notary_dir / f"Easydict-{ctx.version}-{source_identity[:8]}-{secrets.token_hex(4)}-{kind}.{ext}"
        builder_fn(upload_path)
        started_at = now_iso8601()
        rec = {
            "version_commit": vc, "source_identity": source_identity,
            "upload_path": str(upload_path), "upload_sha256": file_sha256(upload_path),
            "submission_id": None, "status": "submitting", "stapled": False, "started_at": started_at, "poll_attempts": 0,
        }
        notary_map[kind] = rec
        ctx.state.save()
        ctx.log(f"submitting {kind} for notarization: {upload_path.name}")
        with ctx.timed(f"{kind}_submit"):
            res = ctx.run(["asc", "notarization", "submit", "--file", str(upload_path), "--output", "json"], env=env, check=False)
        if res.returncode == 0:
            sid, status = _extract_asc_submission(json.loads(res.stdout))
        else:
            recovered = _recover_from_list(ctx, upload_path.name, started_at, env, req_timeout)
            if recovered is None:
                rec["last_error"] = res.stderr.strip() or res.stdout.strip()
                ctx.state.save()
                raise NotarizeError(f"notarization submit ended ambiguously ({rec['last_error']}); preserving submitting state")
            sid, status = recovered
        rec.update({"submission_id": sid, "status": status})
        ctx.state.save()
    with ctx.timed(f"{kind}_apple_wait"):
        deadline = time.monotonic() + timeout_s
        consecutive_errors = 0
        while True:
            if status == TERMINAL_ACCEPTED:
                rec.update({"submission_id": sid, "status": TERMINAL_ACCEPTED})
                ctx.state.save()
                return rec
            if status in TERMINAL_FAILURES:
                lp = _fetch_failure_log(ctx, sid, kind, env, req_timeout)
                rec.update({"submission_id": sid, "status": status, "log_path": lp})
                ctx.state.save()
                raise NotarizeError(f"notarization {sid} finished with status {status} (log: {lp})")
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                rec["status"] = "timed_out"
                ctx.state.save()
                raise NotarizeError(f"notarization {sid} timed out after {timeout_s}s")
            attempt = int(rec.get("poll_attempts", 0))
            delay = poll_override if poll_override is not None else DEFAULT_POLL_SCHEDULE[min(attempt, len(DEFAULT_POLL_SCHEDULE) - 1)]
            if delay > 0:
                time.sleep(min(delay, remaining))
            res = ctx.run(["asc", "notarization", "status", "--id", sid, "--output", "json"], env=env, timeout=min(req_timeout, max(1.0, deadline - time.monotonic())), check=False)
            if res.returncode == 0:
                consecutive_errors = 0
                _, status = _extract_asc_submission(json.loads(res.stdout), expected_id=sid)
                rec.update({"poll_attempts": attempt + 1, "status": status})
                ctx.state.save()
                continue
            detail = res.stderr.strip() or res.stdout.strip() or f"exit {res.returncode}"
            low = detail.lower()
            if HTTP_PERM_RE.search(low) or "not_found" in low or any(m in low for m in ("unauthorized", "forbidden", "invalid submission")):
                raise NotarizeError(f"notarization status failed permanently for {sid}: {detail}")
            consecutive_errors += 1
            if consecutive_errors >= max_errs:
                raise NotarizeError(f"notarization status polling failed {consecutive_errors} times: {detail}")

# MARK: - App Notarization & Parallel ZIP/Appcast + DMG Packaging
def step_notarize_application(ctx: ReleaseContext) -> None:
    ctx.ensure_layout()
    ctx.require_dir(ctx.app_path)
    cdhash = verify_bundle_signature_with_cdhash(ctx, "verify-app-signature", ctx.app_path, deep=True)
    src_id = hashlib.sha256(f"app|{cdhash}|{file_sha256(ctx.app_path / 'Contents/Info.plist')}|{file_sha256(ctx.app_path / 'Contents/MacOS/Easydict')}".encode()).hexdigest()
    def build_app_zip(upload_path: Path) -> None:
        tmp = ctx.notary_dir / f".app-{os.getpid()}.zip"
        tmp.unlink(missing_ok=True)
        ctx.run(["ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", str(ctx.app_path), str(tmp)])
        tmp.replace(upload_path)
    rec = notarize_artifact(ctx, "app", "zip", src_id, build_app_zip)
    if not rec.get("stapled"):
        with ctx.timed("app_staple"):
            ctx.capture("staple-app", ["xcrun", "stapler", "staple", str(ctx.app_path)])
        rec["stapled"] = True
        ctx.state.save()
    ctx.capture("validate-app-staple", ["xcrun", "stapler", "validate", str(ctx.app_path)])
    ctx.capture("assess-app", ["spctl", "--assess", "--type", "execute", "--verbose=4", str(ctx.app_path)])

def _resolve_generate_appcast(ctx: ReleaseContext) -> Path:
    for cand_raw in (ctx.env.get("GENERATE_APPCAST", ""), str(Path(ctx.env["SPARKLE_BIN_DIR"]) / "generate_appcast") if ctx.env.get("SPARKLE_BIN_DIR") else ""):
        if cand_raw and Path(cand_raw).is_file() and os.access(cand_raw, os.X_OK):
            return Path(cand_raw)
    if which_gen := shutil.which("generate_appcast"):
        return Path(which_gen)
    dd = Path(ctx.state.section("build").get("derived_data") or (ctx.release_dir / "derived-data"))
    cand = dd / "SourcePackages/artifacts/sparkle/Sparkle/bin/generate_appcast"
    if not cand.is_file() or not os.access(cand, os.X_OK):
        raise ReleaseError(f"Sparkle generate_appcast not found: {cand}")
    return cand

def _build_zip_and_appcast(ctx: ReleaseContext, build_num: str, key_path: Path, env_copy: dict[str, str]) -> str:
    from . import git_appcast
    ctx.log("creating Sparkle archive and candidate appcast")
    ctx.artifact_dir.mkdir(parents=True, exist_ok=True)
    ctx.run(["ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", str(ctx.app_path), str(ctx.zip_path)], env=env_copy)
    ctx.require_file(ctx.zip_path)
    gen = _resolve_generate_appcast(ctx)
    ctx.safe_reset_dir(ctx.appcast_dir)
    shutil.copy2(ctx.worktree / "appcast.xml", ctx.appcast_path)
    zip_copy = ctx.appcast_dir / "Easydict.zip"
    try:
        os.link(ctx.zip_path, zip_copy)
    except OSError:
        shutil.copy2(ctx.zip_path, zip_copy)
    cmd = [
        str(gen), "--ed-key-file", str(key_path), "--download-url-prefix", ctx.download_prefix,
        "--versions", build_num, "--maximum-versions", "0",
        *(["--channel", "beta"] if ctx.channel == "beta" else []),
        str(ctx.appcast_dir),
    ]
    ctx.run(cmd, env=env_copy)
    ctx.require_file(ctx.appcast_path)
    git_appcast.set_release_notes_link(ctx.appcast_path, ctx.version, build_num, ctx.notes_url, ctx.notes_file)
    prev_beta = git_appcast.find_previous_beta(ctx.appcast_path, ctx.version, build_num, ctx.channel)
    if prev_beta:
        git_appcast.promote_previous_beta(ctx.appcast_path, ctx.version, build_num, prev_beta)
    git_appcast.validate_appcast(
        original=ctx.worktree / "appcast.xml", appcast=ctx.appcast_path, archive=ctx.zip_path,
        version=ctx.version, build=build_num, channel=ctx.channel, release_notes_url=ctx.notes_url,
        notes_file=ctx.notes_file, download_url=f"{ctx.download_prefix}Easydict.zip",
        expected_public_key=ctx.expected_sparkle_public_key(), previous_beta_version=prev_beta, env=env_copy,
    )
    return prev_beta

def _build_and_notarize_dmg(ctx: ReleaseContext, app_cdhash: str) -> None:
    src_id = hashlib.sha256(f"dmg|{app_cdhash}|{file_sha256(ctx.app_path / 'Contents/Info.plist')}".encode()).hexdigest()
    def build_raw_dmg(upload_path: Path) -> None:
        raw_dmg = ctx.notary_dir / "Easydict.dmg"
        raw_dmg.unlink(missing_ok=True)
        ctx.log("creating signed disk image")
        ctx.run(["create-dmg", "--overwrite", "--no-version-in-filename", f"--identity={ctx.sign_identity}", str(ctx.app_path), str(ctx.notary_dir)])
        ctx.require_file(raw_dmg)
        verify_bundle_signature_with_cdhash(ctx, "verify-dmg-signature", raw_dmg, deep=False)
        raw_dmg.replace(upload_path)
    rec = notarize_artifact(ctx, "dmg", "dmg", src_id, build_raw_dmg)
    need_staple = not (rec.get("stapled") and rec.get("final_sha256") and ctx.dmg_path.is_file() and file_sha256(ctx.dmg_path) == rec["final_sha256"])
    if need_staple:
        up_path = ctx.require_file(Path(rec["upload_path"]))
        if file_sha256(up_path) != rec["upload_sha256"]:
            raise ReleaseError("unstaped DMG SHA-256 changed before stapling")
        staging = ctx.artifact_dir / f".Easydict.staging.{os.getpid()}.dmg"
        staging.unlink(missing_ok=True)
        shutil.copy2(up_path, staging)
        try:
            with ctx.timed("dmg_staple"):
                ctx.capture("staple-dmg", ["xcrun", "stapler", "staple", str(staging)])
            ctx.capture("validate-dmg-staple", ["xcrun", "stapler", "validate", str(staging)])
            verify_bundle_signature_with_cdhash(ctx, "verify-dmg-signature", staging, deep=False)
            staging.replace(ctx.dmg_path)
        except Exception:
            staging.unlink(missing_ok=True)
            raise
        rec.update({"stapled": True, "final_sha256": file_sha256(ctx.dmg_path)})

def step_package_and_appcast(ctx: ReleaseContext) -> None:
    """Option 4A: build Sparkle ZIP + appcast concurrently with DMG packaging & notarization."""
    from .core import configure_sparkle_signing_env
    ctx.ensure_layout()
    ctx.require_worktree()
    ctx.verify_notes_snapshot()
    build_num = ctx.state.section("release")["build_number"]
    app_cdhash = verify_bundle_signature_with_cdhash(ctx, "verify-app-signature", ctx.app_path, deep=True)
    key_path = configure_sparkle_signing_env(ctx.env)
    zip_env = dict(ctx.env)
    with ThreadPoolExecutor(max_workers=2) as pool:
        f_zip = pool.submit(_build_zip_and_appcast, ctx, build_num, key_path, zip_env)
        f_dmg = pool.submit(_build_and_notarize_dmg, ctx, app_cdhash)
        prev_beta = f_zip.result()
        f_dmg.result()
    ctx.state.section("channel_transition").update({"previous_beta_version": prev_beta})
    ctx.state.save()
    checksum_text = f"{file_sha256(ctx.zip_path)}  {ctx.zip_path.name}\n{file_sha256(ctx.dmg_path)}  {ctx.dmg_path.name}\n"
    atomic_write_text(ctx.checksum_path, checksum_text)
    ctx.log("packaged Sparkle ZIP, candidate appcast, and notarized DMG cleanly")
