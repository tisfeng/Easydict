"""Preflight, GitHub Draft/Publish/Verify, in-process workflow runner with resume, and safe cleanup."""
from __future__ import annotations
import argparse
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta, timezone
import json
import os
from pathlib import Path
import plistlib
import re
import secrets
import shutil
import subprocess
import tempfile
import time
from typing import Any, Callable
import xml.etree.ElementTree as ET
from . import build, git_appcast, issues, notes
from .core import (
    CHANGELOG_DIR,
    VERSION_RE, ReleaseContext, ReleaseError,
    atomic_write_json, check_active_publication, clear_active_publication,
    configure_release_auth_env, configure_sparkle_signing_env, file_sha256,
    file_lock, is_lock_busy, now_iso8601, optional_json_object, read_json_object,
    require_idle_publication, resolve_lock_root, resolve_openssl_bin, set_active_publication, version_is_greater,
)
RELEASE_SNAPSHOT_FIELDS = "databaseId,tagName,name,isDraft,isPrerelease,body,assets,url"
EXPECTED_ASSETS = (("Easydict.zip", "application/zip"), ("Easydict.dmg", "application/x-apple-diskimage"), ("SHA256SUMS.txt", "text/plain; charset=utf-8"))
USAGE = """Usage:
  release-easydict.sh draft <version> [--channel beta|stable] [--dry-run]
  release-easydict.sh replace-draft <version> [--channel beta|stable] [--dry-run]
  release-easydict.sh <prepare|publish|release> <version> [--channel beta|stable] [--build-number N] [--force-clean] [--dry-run]
  release-easydict.sh promote <version> [--dry-run]
  release-easydict.sh resume <run-id> [--dry-run]
  release-easydict.sh issue-followup <plan|apply|resume> <version> [--input-json PATH] [--decisions-json PATH] [--dry-run]
  release-easydict.sh sync-notes <version> [--repo OWNER/REPO] [--notes-file PATH] [--execute]
  release-easydict.sh cleanup <version> [--execute]
"""

# MARK: - HTTP Header & Asset Verification
def parse_http_headers(content: str, label: str = "HTTP response") -> tuple[str, dict[str, str]]:
    blocks = [b for b in re.split(r"\r?\n\r?\n", content) if b.strip()]
    if not blocks:
        raise ReleaseError(f"HTTP response did not include headers: {label}")
    lines = blocks[-1].splitlines()
    return (lines[0] if lines else ""), {k.strip().lower(): v.strip() for ln in lines[1:] if ":" in ln for k, v in [ln.split(":", 1)]}

def validate_http_headers(
    content: str, *, status_code: str = "200", length: str, content_type: str | tuple[str, ...], label: str = "public response", range_total: str | None = None
) -> None:
    status, headers = parse_http_headers(content, label)
    if not re.search(rf"\s{re.escape(status_code)}(?:\s|$)", status):
        raise ReleaseError(f"expected HTTP {status_code}, got {status or 'empty status'}")
    for hdr, expected in (("content-length", length), ("content-type", content_type)):
        allowed = (expected,) if isinstance(expected, str) else expected
        if headers.get(hdr, "") not in allowed:
            raise ReleaseError(f"{label} {hdr} mismatch: expected={expected}, actual={headers.get(hdr, '')}")
    if range_total is not None:
        exp_range = f"bytes 0-0/{range_total}"
        if headers.get("content-range", "") != exp_range:
            raise ReleaseError(f"Range Content-Range mismatch: expected={exp_range}, actual={headers.get('content-range', '')}")

def _missing_assets(payload: dict[str, Any], artifact_dir: Path) -> list[str]:
    assets = payload.get("assets")
    if not isinstance(assets, list):
        raise ReleaseError("GitHub release response has no assets array")
    by_name: dict[str, list[dict[str, Any]]] = {}
    for a in assets:
        if not isinstance(a, dict) or not isinstance(a.get("name"), str):
            raise ReleaseError("malformed GitHub release asset")
        by_name.setdefault(a["name"], []).append(a)
    if set(by_name) - {name for name, _ in EXPECTED_ASSETS}:
        raise ReleaseError("unexpected GitHub release asset")
    missing = []
    for name, ctype in EXPECTED_ASSETS:
        matches = by_name.get(name, [])
        if not matches:
            missing.append(name)
            continue
        if len(matches) != 1:
            raise ReleaseError(f"GitHub release must contain exactly one asset: {name}")
        asset = matches[0]
        lp = artifact_dir / name
        if asset.get("state") != "uploaded" or asset.get("size") != lp.stat().st_size or asset.get("contentType") != ctype:
            raise ReleaseError(f"GitHub asset metadata mismatch for {name}")
        exp_dig = f"sha256:{file_sha256(lp)}"
        if asset.get("digest", "") != exp_dig:
            raise ReleaseError(f"GitHub asset digest mismatch for {name}: expected={exp_dig}, actual={asset.get('digest', '')}")
    return missing

def validate_release_assets(payload: dict[str, Any], artifact_dir: Path) -> None:
    missing = _missing_assets(payload, artifact_dir)
    if missing:
        raise ReleaseError(f"missing GitHub release assets: {missing}")

def fetch_release_snapshot(ctx: ReleaseContext, version: str | None = None, *, optional: bool = False) -> dict[str, Any] | None:
    target = version or ctx.version
    res = ctx.run(["gh", "release", "view", target, "--repo", ctx.repository, "--json", RELEASE_SNAPSHOT_FIELDS], check=False)
    if res.returncode != 0:
        detail = f"{res.stderr or ''}\n{res.stdout or ''}".lower()
        if optional and any(tok in detail for tok in ("release not found", "not found", "http 404")):
            return None
        raise ReleaseError(f"failed to query GitHub Release {target}: {detail.strip()}")
    payload = json.loads(res.stdout)
    if not isinstance(payload, dict):
        raise ReleaseError("GitHub release snapshot is not a JSON object")
    return payload

def _validate_metadata(ctx: ReleaseContext, payload: dict[str, Any], *, expected_draft: bool) -> int:
    db_id = payload.get("databaseId")
    if not isinstance(db_id, int) or db_id <= 0 or payload.get("tagName") != ctx.version or payload.get("name") != ctx.version:
        raise ReleaseError(f"GitHub release identity/title mismatch for {ctx.version}")
    if payload.get("isDraft") is not expected_draft or payload.get("isPrerelease") is not (ctx.channel == "beta"):
        raise ReleaseError("GitHub release draft or prerelease state does not match channel")
    ctx.verify_notes_snapshot()
    notes.verify_release(ctx.notes_file, ctx.version, payload)
    if ctx.state.data.get("preview_id", db_id) != db_id:
        raise ReleaseError("GitHub Draft ID changed since preview")
    return db_id

def _validate_snapshot_and_notes(ctx: ReleaseContext, payload: dict[str, Any], *, expected_draft: bool) -> int:
    db_id = _validate_metadata(ctx, payload, expected_draft=expected_draft)
    validate_release_assets(payload, ctx.artifact_dir)
    return db_id

# MARK: - Preflight & Local Verification (Parallel)
def step_preflight_environment(ctx: ReleaseContext) -> None:
    for tool in ("asc", "codesign", "create-dmg", "curl", "ditto", "gh", "git", "hdiutil", "python3", "security", "shasum", "spctl", "xcodebuild", "xcrun", "openssl"):
        if not shutil.which(tool, path=ctx.env.get("PATH")):
            raise ReleaseError(f"required release tool not found on PATH: {tool}")
    if Path(ctx.git("rev-parse", "--show-toplevel").stdout.strip()).resolve() != ctx.source_root:
        raise ReleaseError(f"RELEASE_SOURCE_ROOT must be the Git repository root: {ctx.source_root}")
    for req in (ctx.export_options_path, ctx.source_root / "appcast.xml"):
        ctx.require_file(req)
    ctx.require_dir(ctx.source_root / "Easydict.xcodeproj")
    ctx.require_file(ctx.source_root / build.PACKAGE_LOCK)
    with ctx.export_options_path.open("rb") as pf:
        if str(plistlib.load(pf).get("teamID") or "") != ctx.team_id:
            raise ReleaseError("export team ID differs from RELEASE_TEAM_ID")
    ctx.validate_remote_urls()
    for git_key in ("user.name", "user.email"):
        if not ctx.git("config", git_key, check=False).stdout.strip():
            raise ReleaseError(f"git {git_key} is not configured")
    if ctx.git("status", "--porcelain", "--untracked-files=all", "--", ".agents/skills/release-easydict").stdout.strip():
        raise ReleaseError("release tooling has uncommitted changes")
    if not ctx.sign_identity.startswith("Developer ID Application:"):
        raise ReleaseError("release identity must be a Developer ID Application")
    configure_sparkle_signing_env(ctx.env)
    configure_release_auth_env(ctx.env)
    def check_dmg_cli() -> None:
        r = ctx.run(["create-dmg", "--help"], check=False)
        txt = (r.stdout or "") + (r.stderr or "")
        if r.returncode != 0 or any(tok not in txt for tok in ("create-dmg <app> [destination]", "--identity=<value>", "--no-version-in-filename")):
            raise ReleaseError("unsupported create-dmg implementation")
    def check_identity() -> None:
        out = ctx.run(["security", "find-identity", "-v", "-p", "codesigning"]).stdout
        if not any(f'"{ctx.sign_identity}"' in ln and "CSSMERR_TP_CERT_REVOKED" not in ln for ln in out.splitlines()):
            raise ReleaseError(f"signing identity not found: {ctx.sign_identity}")
    with ThreadPoolExecutor(max_workers=5) as pool:
        futs = [
            pool.submit(resolve_openssl_bin, ctx.env),
            pool.submit(check_dmg_cli),
            pool.submit(check_identity),
            pool.submit(lambda: ctx.run(["asc", "auth", "status", "--validate"])),
            pool.submit(lambda: ctx.run(["gh", "auth", "status"])),
        ]
        for fut in futs:
            fut.result()
    if ctx.version:
        ctx.ensure_layout()
    ctx.log("release environment preflight passed")

def _remote_latest_version(ctx: ReleaseContext) -> str:
    spec = f"refs/remotes/{ctx.remote}/{ctx.main_branch}:appcast.xml"
    if ctx.git("cat-file", "-e", spec, check=False).returncode != 0:
        return ""
    versions = [(it.findtext(git_appcast.sparkle_tag("shortVersionString")) or "").strip() for it in ET.fromstring(ctx.git("cat-file", "-p", spec).stdout).findall("./channel/item")]
    valid = [v for v in versions if VERSION_RE.fullmatch(v)]
    return max(valid, key=lambda v: tuple(int(p) for p in v.split("."))) if valid else ""

def step_snapshot_draft_replacement(ctx: ReleaseContext) -> None:
    ctx.require_version()
    if not ctx.is_replacement:
        return
    rep = ctx.state.section("replacement")
    if rep.get("draft_id") and ctx.run_mode == "resume":
        return
    releases = json.loads(ctx.run(["gh", "api", f"repos/{ctx.repository}/releases?per_page=1"]).stdout)
    if not isinstance(releases, list) or not releases:
        raise ReleaseError("no GitHub releases found to replace")
    top = releases[0]
    draft_id = top.get("id")
    if not isinstance(draft_id, int) or top.get("tag_name") != ctx.version or top.get("draft") is not True or top.get("prerelease") is not (ctx.channel == "beta"):
        raise ReleaseError(f"{ctx.version} is not the latest matching GitHub Draft")
    raw_appcast = ctx.run(["gh", "api", "-H", "Accept: application/vnd.github.raw+json", f"repos/{ctx.repository}/contents/appcast.xml?ref={ctx.main_branch}"]).stdout
    if any((el.text or "").strip() == ctx.version for el in ET.fromstring(raw_appcast).iter() if el.tag.endswith("shortVersionString")):
        raise ReleaseError(f"{ctx.version} is already present in the public appcast")
    r_oid, r_peel = ctx.remote_tag_oids()
    r_com = r_peel or r_oid
    if not r_oid or ctx.resolve_local_ref(f"refs/tags/{ctx.version}") != r_oid:
        raise ReleaseError(f"local and remote tag {ctx.version} are missing or do not match")
    rem_branch = ctx.remote_refs(f"refs/heads/{ctx.release_branch}").get(f"refs/heads/{ctx.release_branch}", "") or "missing"
    old_build = str(ctx.state.section("release").get("build_number") or "0")
    rep.update({
        "draft_id": draft_id, "updated_at": top.get("updated_at"), "old_build": old_build,
        "old_tag_oid": r_oid, "old_tag_commit": r_com, "old_release_branch_oid": rem_branch,
    })
    ctx.state.save()
    ctx.log(f"frozen replacement Draft {ctx.version} (ID {draft_id})")

def _validate_new_notes(ctx: ReleaseContext, body: str) -> None:
    highlights = notes.validate_layout(body, ctx.version, ctx.repository)
    if highlights:
        releases = json.loads(ctx.run(["gh", "release", "list", "--repo", ctx.repository,
                                       "--exclude-drafts", "--limit", "5", "--json", "tagName,publishedAt"]).stdout)
        cutoff = datetime.now(timezone.utc) - timedelta(days=90)
        eligible = {item["tagName"] for item in releases
                    if datetime.fromisoformat(item["publishedAt"].replace("Z", "+00:00")) >= cutoff}
        if not set(highlights) <= eligible:
            raise ReleaseError("highlights must reference recent published releases")


def step_preflight_release(ctx: ReleaseContext) -> None:
    ctx.require_version()
    check_active_publication(ctx.source_root, ctx.version, env_map=ctx.env)
    ctx.require_worktree()
    ctx.require_file(ctx.worktree / "appcast.xml")
    ctx.require_file(ctx.notes_file)
    src_commit = ctx.state.section("source")["commit"]
    for rel_path in (".agents/skills/release-easydict", CHANGELOG_DIR):
        if ctx.git("rev-parse", f"{src_commit}:{rel_path}").stdout.strip() != ctx.git("rev-parse", f"HEAD:{rel_path}", repo=ctx.worktree).stdout.strip():
            raise ReleaseError(f"{rel_path} differs between synced source and release worktree")
    ctx.verify_notes_snapshot()
    notes.validate_pr_policy(ctx.notes_file, ctx.version, ctx.repository, git_dir=ctx.worktree, release_ref="HEAD", require_bilingual=True)
    _validate_new_notes(ctx, notes.read_notes(ctx.notes_file, ctx.version))
    latest = _remote_latest_version(ctx)
    if latest and not version_is_greater(ctx.version, latest):
        raise ReleaseError(f"release version {ctx.version} must be greater than {latest}")
    snap = fetch_release_snapshot(ctx, optional=True)
    if ctx.is_replacement:
        if not ctx.state.section("replacement").get("draft_id") or snap is None or snap.get("isDraft") is not True:
            raise ReleaseError("frozen GitHub Draft disappeared before release preparation")
    else:
        obj_oid, _ = ctx.remote_tag_oids()
        review = ctx.state.data.get("review")
        if review:
            if obj_oid or not snap or ctx.resolve_local_ref_or_raise(f"{src_commit}^{{tree}}") != review["source"]["tree"]:
                raise ReleaseError("release tree or tag changed since Draft review")
            _check_review(ctx, snap, review)
            _validate_metadata(ctx, snap, expected_draft=True)
        elif obj_oid or snap is not None:
            raise ReleaseError(f"Release or Tag {ctx.version} already exists; use replace-draft for an unpublished Draft")
    ctx.log(f"release preflight passed for {ctx.version} ({ctx.channel})")

def _validate_candidate_appcast(ctx: ReleaseContext) -> None:
    rel_meta = ctx.state.section("release")
    prev_beta = ctx.state.section("channel_transition").get("previous_beta_version", "")
    vc = rel_meta.get("version_commit")
    orig_xml = ctx.run(["git", "-C", str(ctx.worktree), "cat-file", "-p", f"{vc}:appcast.xml"]).stdout if vc else (ctx.worktree / "appcast.xml").read_text(encoding="utf-8")
    with tempfile.NamedTemporaryFile("w", encoding="utf-8", suffix=".xml", delete=False) as tf:
        tf.write(orig_xml)
        orig_path = Path(tf.name)
    try:
        git_appcast.validate_appcast(
            original=orig_path, appcast=ctx.appcast_path, archive=ctx.zip_path,
            version=ctx.version, build=rel_meta["build_number"], channel=ctx.channel,
            release_notes_url=ctx.notes_url, notes_file=ctx.notes_file,
            download_url=f"{ctx.download_prefix}Easydict.zip", expected_public_key=ctx.expected_sparkle_public_key(),
            previous_beta_version=prev_beta, env=ctx.env,
        )
    finally:
        orig_path.unlink(missing_ok=True)

def step_verify_local_release(ctx: ReleaseContext) -> None:
    ctx.require_version()
    ctx.verify_notes_snapshot()
    ctx.require_worktree()
    ctx.require_dir(ctx.app_path)
    for p in (ctx.zip_path, ctx.dmg_path, ctx.checksum_path, ctx.appcast_path):
        ctx.require_file(p)
    def check_app() -> None:
        ctx.capture("verify-app-signature", ["codesign", "--verify", "--deep", "--strict", "--verbose=2", str(ctx.app_path)])
        ctx.capture("verify-app-staple", ["xcrun", "stapler", "validate", str(ctx.app_path)])
        ctx.capture("assess-app", ["spctl", "--assess", "--type", "execute", "--verbose=2", str(ctx.app_path)])
    def check_dmg() -> None:
        ctx.capture("verify-dmg-signature", ["codesign", "--verify", "--deep", "--strict", "--verbose=2", str(ctx.dmg_path)])
        ctx.capture("verify-dmg-staple", ["xcrun", "stapler", "validate", str(ctx.dmg_path)])
        ctx.capture("verify-dmg-container", ["hdiutil", "verify", str(ctx.dmg_path)])
    def check_zip() -> None:
        ctx.safe_reset_dir(ctx.verify_dir)
        ctx.run(["ditto", "-x", "-k", str(ctx.zip_path), str(ctx.verify_dir)])
        ext = ctx.require_dir(ctx.verify_dir / "Easydict.app")
        ctx.capture("verify-zip-signature", ["codesign", "--verify", "--deep", "--strict", "--verbose=2", str(ext)])
        ctx.capture("assess-zip-app", ["spctl", "--assess", "--type", "execute", "--verbose=2", str(ext)])
    with ThreadPoolExecutor(max_workers=5) as pool:
        futs = [
            pool.submit(check_app),
            pool.submit(check_dmg),
            pool.submit(lambda: ctx.run(["shasum", "-a", "256", "-c", ctx.checksum_path.name], cwd=ctx.artifact_dir)),
            pool.submit(check_zip),
            pool.submit(_validate_candidate_appcast, ctx),
        ]
        for fut in futs:
            fut.result()
    ctx.log("local release artifacts verified")

# MARK: - GitHub Draft, Publish & Remote Verification
def step_preview_draft(ctx: ReleaseContext) -> None:
    """Create only an unpublished release. The verified atomic ref push still happens later."""
    if ctx.is_replacement or ctx.state.section("draft_refs").get("appcast_commit"):
        return
    ctx.verify_notes_snapshot()
    # The run ID is persisted before the POST. Only this unique temporary title
    # permits recovery if GitHub accepted the request but the response was lost.
    ctx.state.data["preview_started"] = True
    ctx.state.save()
    temporary = f"{ctx.version} ({ctx.state.data['run']['run_id']})"
    snap = fetch_release_snapshot(ctx, optional=True)
    if not ctx.state.data.get("preview_id"):
        if snap is None:
            payload = json.dumps({"tag_name": ctx.version, "name": temporary, "draft": True,
                                  "prerelease": ctx.channel == "beta", "body": ctx.notes_file.read_text(encoding="utf-8"),
                                  "target_commitish": ctx.state.section("source")["remote_dev"]})
            created = json.loads(ctx.run(["gh", "api", "--method", "POST", f"repos/{ctx.repository}/releases",
                                          "--input", "-"], input_text=payload).stdout)
            if created.get("draft") is not True or not created.get("id"):
                raise ReleaseError("unexpected response creating Draft")
            ctx.state.data["preview_id"] = created["id"]
            ctx.state.save()
            snap = fetch_release_snapshot(ctx)
        elif snap.get("name") != temporary or ctx.run_mode != "resume":
            raise ReleaseError("unexpected existing draft; verify ownership before resuming")
    if snap is None or snap.get("assets"):
        raise ReleaseError("preview missing or already has assets")
    if snap.get("name") == temporary:
        did = _validate_metadata(ctx, dict(snap, name=ctx.version), expected_draft=True)
        ctx.state.data["preview_id"] = did
        ctx.state.save()
        # Without an existing Git tag, omitting tag_name here can reset it to untagged-…
        ctx.run(["gh", "api", "--method", "PATCH", f"repos/{ctx.repository}/releases/{did}",
                 "-f", f"name={ctx.version}", "-f", f"tag_name={ctx.version}", "-F", "draft=true",
                 "-F", f"prerelease={str(ctx.channel == 'beta').lower()}"])
        snap = fetch_release_snapshot(ctx)
    _validate_metadata(ctx, snap, expected_draft=True)
    ctx.log(f"GitHub Draft (artifacts pending): {snap['url']}")

def _upload_missing_assets(ctx: ReleaseContext) -> None:
    snap = fetch_release_snapshot(ctx)
    _validate_metadata(ctx, snap, expected_draft=True)
    missing = _missing_assets(snap, ctx.artifact_dir)
    if missing:
        with ctx.timed("github_upload"):
            ctx.run(["gh", "release", "upload", ctx.version, "--repo", ctx.repository,
                     *(str(ctx.artifact_dir / name) for name in missing)], env=build.upload_env(ctx.env, "GITHUB"))
        snap = fetch_release_snapshot(ctx)
    _validate_snapshot_and_notes(ctx, snap, expected_draft=True)
    ctx.log(f"GitHub Draft verified: {snap['url']}")

def step_create_github_draft(ctx: ReleaseContext) -> None:
    ctx.require_version()
    ctx.verify_notes_snapshot()
    for p in (ctx.zip_path, ctx.dmg_path, ctx.checksum_path):
        ctx.require_file(p)
    if ctx.state.data.get("preview_id"):
        git_appcast.verify_draft_tag(ctx)
        _upload_missing_assets(ctx)
        return
    if ctx.is_replacement:
        rep = ctx.state.section("replacement")
        did = int(rep["draft_id"])
        if not rep.get("draft_deleted"):
            cur = ctx.run(["gh", "api", f"repos/{ctx.repository}/releases/{did}"], check=False)
            if cur.returncode == 0:
                payload = json.loads(cur.stdout)
                if payload.get("draft") is not True or payload.get("tag_name") != ctx.version or payload.get("updated_at") != rep["updated_at"]:
                    raise ReleaseError("frozen GitHub Draft changed before replacement deletion")
                ctx.run(["gh", "api", "--method", "DELETE", f"repos/{ctx.repository}/releases/{did}"])
            elif not any(t in (cur.stderr or "").lower() for t in ("404", "not found")):
                raise ReleaseError(f"failed checking old GitHub Draft {did}: {cur.stderr.strip()}")
            check = ctx.run(["gh", "api", f"repos/{ctx.repository}/releases/{did}"], check=False)
            if check.returncode == 0:
                raise ReleaseError(f"old GitHub Draft {did} still exists after DELETE")
            if not any(t in (check.stderr or "").lower() for t in ("404", "not found")):
                raise ReleaseError(f"failed confirming deletion of Draft {did}: {check.stderr.strip()}")
            rep["draft_deleted"] = True
            ctx.state.save()
    snap = fetch_release_snapshot(ctx, optional=True)
    if snap is not None:
        _validate_snapshot_and_notes(ctx, snap, expected_draft=True)
        return
    ctx.log("creating GitHub draft release")
    ctx.run([
        "gh", "release", "create", ctx.version, str(ctx.zip_path), str(ctx.dmg_path), str(ctx.checksum_path),
        "--repo", ctx.repository, "--title", ctx.version, "--draft", "--verify-tag",
        *(["--prerelease"] if ctx.channel == "beta" else []), "--notes-file", str(ctx.notes_file),
    ])
    created = fetch_release_snapshot(ctx)
    assert created is not None
    _validate_snapshot_and_notes(ctx, created, expected_draft=True)

def _fetch_prev_flags(ctx: ReleaseContext, prev_ver: str) -> tuple[bool, bool]:
    res = ctx.run(["gh", "release", "view", prev_ver, "--repo", ctx.repository, "--json", "tagName,isDraft,isPrerelease"], check=False)
    if res.returncode != 0:
        raise ReleaseError(f"previous beta release not found: {prev_ver}")
    p = json.loads(res.stdout)
    if p.get("tagName") != prev_ver:
        raise ReleaseError("previous beta release tag mismatch")
    return bool(p.get("isDraft")), bool(p.get("isPrerelease"))

def step_preflight_publish(ctx: ReleaseContext) -> None:
    ctx.require_version()
    ctx.validate_remote_urls()
    check_active_publication(ctx.source_root, ctx.version, env_map=ctx.env)
    resolve_openssl_bin(ctx.env)
    ctx.require_worktree()
    drefs = ctx.state.section("draft_refs")
    ctx.verify_notes_snapshot()
    frozen_bytes = ctx.run(["git", "-C", str(ctx.source_root), "cat-file", "-p", f"{drefs['appcast_commit']}:appcast.xml"]).stdout.encode("utf-8")
    if frozen_bytes != ctx.appcast_path.read_bytes():
        raise ReleaseError("frozen Draft appcast commit differs from staged candidate appcast")
    prev_beta = ctx.state.section("channel_transition").get("previous_beta_version", "")
    _validate_candidate_appcast(ctx)
    snap = fetch_release_snapshot(ctx)
    assert snap is not None
    _validate_snapshot_and_notes(ctx, snap, expected_draft=bool(snap.get("isDraft")))
    if prev_beta:
        is_draft, _ = _fetch_prev_flags(ctx, prev_beta)
        if is_draft:
            raise ReleaseError("previous beta release is still a draft")
    ctx.log(f"publish preflight passed for {ctx.version} ({ctx.channel})")

def _verify_public_asset_url(ctx: ReleaseContext, asset_name: str, expected_size: int) -> None:
    url = f"{ctx.download_prefix}{asset_name}"
    ctx.verify_dir.mkdir(parents=True, exist_ok=True)
    hdr_p, body_p = ctx.verify_dir / f"public-{asset_name}.hdr", ctx.verify_dir / f"public-{asset_name}"
    is_bin = asset_name in ("Easydict.zip", "Easydict.dmg")
    cmd = ["curl", "--fail", "--silent", "--show-error", "--location", "--max-time", str(ctx.public_verify_timeout)]
    if is_bin:
        cmd.extend(["-H", "Range: bytes=0-0"])
    cmd.extend(["-D", str(hdr_p), "-o", "/dev/null" if is_bin else str(body_p), url])
    reason = "no attempts"
    for attempt in range(1, ctx.public_verify_attempts + 1):
        res = ctx.run(cmd, check=False)
        try:
            if res.returncode:
                raise ReleaseError(f"curl exit {res.returncode}")
            headers = hdr_p.read_text(encoding="utf-8")
            if is_bin:
                validate_http_headers(headers, status_code="206", length="1", content_type="application/octet-stream",
                                      range_total=str(expected_size), label=f"public {asset_name}")
            else:
                # GitHub can serve the text attachment as binary after redirect.
                validate_http_headers(headers, length=str(expected_size), label=f"public {asset_name}",
                                      content_type=("text/plain; charset=utf-8", "text/plain", "application/octet-stream"))
                if body_p.read_bytes() != ctx.checksum_path.read_bytes():
                    raise ReleaseError("checksum file bytes differ from local artifact")
            return
        except ReleaseError as exc:
            reason = str(exc)
        if attempt < ctx.public_verify_attempts and ctx.public_verify_interval > 0:
            time.sleep(ctx.public_verify_interval)
    raise ReleaseError(f"public asset verification failed: {url} ({reason})")

def step_publish_github_release(ctx: ReleaseContext) -> None:
    ctx.require_version()
    snap = fetch_release_snapshot(ctx)
    assert snap is not None
    db_id = _validate_snapshot_and_notes(ctx, snap, expected_draft=bool(snap.get("isDraft")))
    check_active_publication(ctx.source_root, ctx.version, release_id=db_id, env_map=ctx.env)
    git_appcast.verify_draft_tag(ctx)
    if snap.get("isDraft") is True:
        pub = ctx.state.section("publish")
        r_map = ctx.remote_refs(f"refs/heads/{ctx.dev_branch}", f"refs/heads/{ctx.main_branch}", f"refs/heads/{ctx.release_branch}")
        if r_map.get(f"refs/heads/{ctx.main_branch}") != pub["remote_main_base"] or r_map.get(f"refs/heads/{ctx.dev_branch}") != pub["remote_dev_base"] or r_map.get(f"refs/heads/{ctx.release_branch}") != pub["remote_release_base"]:
            raise ReleaseError("remote dev/main/release branch moved after publish preflight; aborting before making Release public")
        set_active_publication(ctx.source_root, ctx.version, "publishing", release_id=db_id, env_map=ctx.env)
        ctx.log(f"publishing GitHub release {ctx.version} (ID {db_id})")
        ctx.run(["gh", "api", "--method", "PATCH", f"repos/{ctx.repository}/releases/{db_id}", "-F", "draft=false"])
        post = fetch_release_snapshot(ctx)
        assert post is not None
        _validate_snapshot_and_notes(ctx, post, expected_draft=False)
    set_active_publication(ctx.source_root, ctx.version, "published-refs-pending", release_id=db_id, env_map=ctx.env)
    with ThreadPoolExecutor(max_workers=3) as pool:
        futs = [pool.submit(_verify_public_asset_url, ctx, p.name, p.stat().st_size) for p in (ctx.zip_path, ctx.dmg_path, ctx.checksum_path)]
        for fut in futs:
            fut.result()
    ctx.log("public GitHub Release assets verified")

def step_verify_remote_release(ctx: ReleaseContext) -> None:
    ctx.require_version()
    git_appcast.verify_draft_tag(ctx)
    prev_beta = ctx.state.section("channel_transition").get("previous_beta_version", "")
    rel_meta = ctx.state.section("release")
    expected_appcast = ctx.published_appcast_path if ctx.published_appcast_path.is_file() else ctx.appcast_path
    exp_size = str(expected_appcast.stat().st_size)
    remote_xml = ctx.verify_dir / "remote-appcast.xml"
    url = f"{ctx.appcast_url}?release={ctx.version}"
    attempts = max(ctx.public_verify_attempts, 1 + 330 // max(1, ctx.public_verify_interval)) if prev_beta else ctx.public_verify_attempts
    for attempt in range(1, attempts + 1):
        res_g = ctx.run(["curl", "--fail", "--silent", "--show-error", "--location", "--max-time", str(ctx.public_verify_timeout),
                         "-D", str(ctx.verify_dir / "appcast.hdr"), "-o", str(remote_xml), f"{url}&attempt={attempt}"], check=False)
        if res_g.returncode == 0:
            try:
                validate_http_headers((ctx.verify_dir / "appcast.hdr").read_text(encoding="utf-8"), length=exp_size, content_type="text/plain; charset=utf-8", label="public appcast")
                git_appcast.compare_appcast_items(expected_appcast, remote_xml, ctx.version, rel_meta["build_number"])
                break
            except ReleaseError:
                pass
        if attempt == attempts:
            raise ReleaseError("published appcast did not converge")
        if ctx.public_verify_interval > 0:
            time.sleep(ctx.public_verify_interval)
    git_appcast.verify_draft_tag(ctx)
    git_appcast.cleanup_release_worktrees_and_remote_branch(ctx)
    clear_active_publication(ctx.source_root, ctx.version, env_map=ctx.env)
    ctx.log("published release, refs, assets, and remote appcast verified")

# MARK: - In-Process Follow-Up, Cleanup & Workflow Runner
def _collect_followup_candidates(ctx: ReleaseContext, cands_p: Path, content_p: Path, input_json: Path | None = None, *, promotion_ref: str = "") -> dict[str, Any]:
    if not cands_p.exists() or input_json is not None:
        rel_snap = issues.read_json(input_json) if input_json is not None else fetch_release_snapshot(ctx)
        assert rel_snap is not None
        vc = promotion_ref or ctx.state.section("release").get("version_commit")
        content_obj = notes.capture_payload(ctx.repository, ctx.version, rel_snap, version_commit=vc, git_dir=ctx.source_root, release_ref=promotion_ref or f"refs/tags/{ctx.version}")
        provenance = issues.candidate_provenance(content_obj, ctx.repository, ctx.version)
        atomic_write_json(content_p, content_obj)
        pr_nums = [e["pr_number"] for e in content_obj["entries"]]
        if pr_nums:
            with ThreadPoolExecutor(max_workers=min(8, len(pr_nums))) as pool:
                prs = list(pool.map(lambda n: issues.fetch_pr(ctx.repository, n), pr_nums))
        else:
            prs = []
        labeled = issues.fetch_open_labeled_issue_numbers(ctx.repository) if input_json is None and not promotion_ref else ()
        historical = issues.beta_issues(ctx.repository, ctx.version) if promotion_ref else ()
        cands_obj = issues.build_candidates(ctx.repository, ctx.version, prs, provenance=provenance, git_dir=ctx.source_root, release_ref=promotion_ref or f"refs/tags/{ctx.version}", labeled_issue_numbers=labeled, historical_issues=historical)
        atomic_write_json(cands_p, cands_obj)
        return cands_obj
    if promotion_ref and issues.read_json(content_p).get("version_commit") != promotion_ref:
        raise ReleaseError("cached promotion refers to another tag commit; review and refresh the snapshot")
    cands = issues.read_json(cands_p)
    if cands.get("source_sha256") != issues.stable_hash(cands):
        raise ReleaseError(f"corrupted or modified candidates snapshot: {cands_p}")
    return cands

def _followup(ctx: ReleaseContext, run_id: str, *, promotion_ref: str = "", dry_run: bool = False) -> dict:
    state_dir = ctx.state_dir / ("stable-followup" if promotion_ref else "issue-followup")
    state_dir.mkdir(parents=True, exist_ok=True)
    content_p, cands_p, decs_p, plan_p, sum_p, act_p = (
        state_dir / "release-content.json", state_dir / "candidates.json", state_dir / "decisions.json",
        state_dir / "plan.json", state_dir / "summary.md", state_dir / "actions.json",
    )
    cands = _collect_followup_candidates(ctx, cands_p, content_p, promotion_ref=promotion_ref)
    if not decs_p.exists():
        if cands["candidates"]:
            retry = f"promote {ctx.version} --dry-run" if dry_run else f"resume {run_id}"
            raise ReleaseError(f"Issue follow-up awaiting decisions; write {decs_p} per issue-followup-policy.md then run: release-easydict.sh {retry}")
        atomic_write_json(decs_p, {"schema_version": issues.SCHEMA_VERSION, "source_sha256": cands["source_sha256"], "decisions": []})
    decs = issues.read_json(decs_p)
    dec_map = issues.validate_decisions(cands, decs)
    rel_info = issues.load_published_release(ctx.repository, ctx.version)
    issues.validate_source(cands, ctx.repository, ctx.version, rel_info)
    if promotion_ref and rel_info["channel"] != "stable":
        if not dry_run:
            raise ReleaseError("cannot notify before promotion")
        rel_info["channel"] = "stable"
    plan = issues.build_plan(cands, decs, rel_info, initial_channel=ctx.channel)
    if dry_run:
        atomic_write_json(state_dir / "preview.json", plan)
        print(issues.render_summary(plan))
        return issues.plan_counts(plan)
    issues.execute_plan(ctx.repository, ctx.version, plan, dec_map, cands, decs, act_p, plan_p, sum_p)
    print(sum_p.read_text(encoding="utf-8"))
    return issues.plan_counts(plan)

def finish_followup_and_cleanup(ctx: ReleaseContext, run_id: str) -> None:
    previous = ctx.state.section("channel_transition").get("previous_beta_version")
    previous_counts = {}
    if previous:
        from .promote import promote_previous
        expected = ctx.published_appcast_path if ctx.published_appcast_path.is_file() else ctx.appcast_path
        with file_lock(resolve_lock_root(ctx.source_root, ctx.env), previous):
            prior = ReleaseContext(source_root=ctx.source_root, version=previous, channel="stable")
            previous_counts = promote_previous(prior, expected.read_bytes(), run_id)
    counts = _followup(ctx, run_id)
    comp_dir = ctx.release_root / "completion"
    comp_dir.mkdir(parents=True, exist_ok=True)
    atomic_write_json(comp_dir / f"{run_id}.json", {
        "run_id": run_id, "version": ctx.version, "channel": ctx.channel, "repository": ctx.repository,
        "run": ctx.state.data["run"], "completed_at": now_iso8601(), "issue_counts": counts, "previous_stable": previous, "previous_counts": previous_counts,
    })
    cleanup(ctx.version, execute=True, source_root=ctx.source_root, lock_held=True)

def cleanup(version: str, *, execute: bool = False, source_root: Path | None = None, lock_held: bool = False) -> int:
    if not VERSION_RE.fullmatch(version):
        raise ReleaseError(f"invalid version: {version}")
    root = (source_root or Path.cwd()).resolve()
    release_root = root / ".tmp/release"
    vdir = release_root / version
    lock_root = resolve_lock_root(root)
    if not lock_held and (is_lock_busy(lock_root, version) or is_lock_busy(lock_root, "publish-global")):
        raise ReleaseError(f"release {version} is currently locked")
    with file_lock(lock_root, version, {"version": version, "action": "cleanup"}):
        if not vdir.exists():
            print(f"{version}: nothing to clean")
            return 0
        if vdir.is_symlink() or release_root.is_symlink() or (root / ".tmp").is_symlink():
            raise ReleaseError("refusing symlinked release directory")
        if execute:
            state = optional_json_object(vdir / "state.json") or {}
            run = state.get("run") or {}
            rid = run.get("run_id", "")
            if (not re.fullmatch(r"[A-Za-z0-9_.-]+", rid) or run.get("version") != version
                    or run.get("workflow") not in ("publish", "release")
                    or optional_json_object(release_root / "runs" / f"{rid}.json") != run
                    or (optional_json_object(release_root / "completion" / f"{rid}.json") or {}).get("run") != run):
                raise ReleaseError("refusing cleanup without a matching completed publication")
        for wt in (vdir / "worktree", vdir / "dev-sync", vdir / "publish-integration", vdir / "publish-main-integration"):
            if wt.exists():
                res = subprocess.run(["git", "-C", str(wt), "status", "--porcelain", "--untracked-files=all"], capture_output=True, text=True, check=False)
                if res.returncode != 0 or res.stdout.strip():
                    raise ReleaseError(f"refusing cleanup with dirty worktree: {wt}")
        summary = {"version": version, "execute": execute, "release_dir": str(vdir), "cache_preserved": str(release_root / "cache")}
        if not execute:
            print(json.dumps(summary, ensure_ascii=False, indent=2))
            return 0
        for wt in (vdir / "worktree", vdir / "dev-sync", vdir / "publish-integration", vdir / "publish-main-integration"):
            if wt.exists():
                removed = subprocess.run(["git", "-C", str(root), "worktree", "remove", str(wt)], capture_output=True)
                if removed.returncode or wt.exists():
                    raise ReleaseError(f"worktree removal failed; preserved release state: {wt}")
        refs = subprocess.run(["git", "-C", str(root), "for-each-ref", "--format=%(refname)", f"refs/easydict-release/{version}"],
                              capture_output=True, text=True, check=True)
        for ref in refs.stdout.splitlines():
            subprocess.run(["git", "-C", str(root), "update-ref", "-d", ref], check=True, capture_output=True)
        shutil.rmtree(vdir)
        for rf in (release_root / "runs").glob("*.json") if (release_root / "runs").is_dir() else ():
            if (optional_json_object(rf) or {}).get("version") == version:
                rf.unlink(missing_ok=True)
        print(json.dumps(summary, ensure_ascii=False, indent=2))
        return 0
_SOURCE_STEPS: list[tuple[str, Callable[[ReleaseContext], None]]] = [
    ("preflight_environment", step_preflight_environment),
    ("snapshot_draft_replacement", step_snapshot_draft_replacement),
    ("sync_local_dev", git_appcast.step_sync_local_dev),
    ("prepare_release_worktree", git_appcast.step_prepare_release_worktree),
    ("preflight_release", step_preflight_release),
    ("update_version", build.step_update_version),
]
_BUILD_STEPS = [
    ("archive_application", build.step_archive_application),
    ("export_application", build.step_export_application),
    ("notarize_application", build.step_notarize_application),
    ("package_and_appcast", build.step_package_and_appcast),
    ("verify_local_release", step_verify_local_release),
]
_PREPARE_STEPS = _SOURCE_STEPS + _BUILD_STEPS
_DRAFT_STEPS = [
    *_SOURCE_STEPS,
    ("preview_draft", step_preview_draft),
    *_BUILD_STEPS,
    ("install_appcast", git_appcast.step_install_appcast),
    ("push_draft_refs", git_appcast.step_push_draft_refs),
    ("create_github_draft", step_create_github_draft),
]
_PUBLISH_STEPS: list[tuple[str, Callable[[ReleaseContext], None]]] = [
    ("preflight_environment", step_preflight_environment),
    ("preflight_publish", step_preflight_publish),
    ("prepare_publish_git", git_appcast.step_prepare_publish_git),
    ("publish_github_release", step_publish_github_release),
    ("push_published_refs", git_appcast.step_push_published_refs),
    ("verify_remote_release", step_verify_remote_release),
    ("sentry_upload", build.step_upload_symbols),
]
def _review_path(ctx: ReleaseContext) -> Path:
    return resolve_lock_root(ctx.source_root, ctx.env) / f"review-{ctx.version}.json"


def _review_source(ctx: ReleaseContext, ref: str) -> dict[str, str]:
    ctx.validate_remote_urls()
    dev, main = (f"refs/heads/{branch}" for branch in (ctx.dev_branch, ctx.main_branch))
    refs = ctx.remote_refs(dev, main, f"refs/tags/{ctx.version}", f"refs/heads/{ctx.release_branch}")
    if set(refs) != {dev, main} or not ctx.is_ancestor(refs[dev], ref):
        raise ReleaseError("expected unpublished version and source containing remote dev")
    return dict(repository=ctx.repository, channel=ctx.channel, version=ctx.version,
                tree=ctx.resolve_local_ref_or_raise(f"{ref}^{{tree}}"), dev=refs[dev], main=refs[main])


def _check_review(ctx: ReleaseContext, snap: dict[str, Any], record: dict[str, Any]) -> str:
    if (snap.get("isDraft") is not True or snap.get("assets") != []
            or snap.get("isPrerelease") is not (ctx.channel == "beta")
            or snap.get("tagName") != ctx.version or snap.get("name") != record["name"]
            or not snap.get("databaseId") or snap["databaseId"] != record["id"]
            or not isinstance(snap.get("body"), str) or not snap.get("url")):
        raise ReleaseError("review Draft identity, channel or assets changed")
    digest = notes.notes_sha256(snap["body"])
    if digest not in (record["digest"], record.get("pending")):
        raise ReleaseError("GitHub Draft was edited independently; reconcile before updating")
    return digest


def review_draft(ctx: ReleaseContext) -> None:
    """Review only. Never enter the build state machine or invalidate its recovery data."""
    root = resolve_lock_root(ctx.source_root, ctx.env)
    with file_lock(root, ctx.version, {"version": ctx.version, "action": "draft"}):
        require_idle_publication(root)
        if is_lock_busy(root, "publish-global"):
            raise ReleaseError("publication in progress")
        # A failed export or notarization still needs the exact approved body on resume.
        for state_path in {ctx.state_path, root.parent / ctx.version / "state.json"}:
            if not state_path.exists():
                continue
            state = read_json_object(state_path)
            if state.get("draft_refs") or {"archive_application", "create_github_draft"}.intersection(state.get("completed_steps", [])):
                run = state.get("run", {}).get("run_id", "")
                raise ReleaseError(f"existing Draft already archived; preserve it for publish or resume {run}")
        source = _review_source(ctx, "HEAD")
        path = ctx.source_root / CHANGELOG_DIR / f"{ctx.version}.md"
        body = notes.read_notes(path, ctx.version)
        if ctx.git("show", f"HEAD:{CHANGELOG_DIR}/{path.name}").stdout != body:
            raise ReleaseError("commit the reviewed notes before creating the Draft")
        _validate_new_notes(ctx, body)
        notes.validate_pr_policy(path, ctx.version, ctx.repository, git_dir=ctx.source_root,
                                 release_ref="HEAD", require_bilingual=True)
        latest = _remote_latest_version(ctx)
        if latest and not version_is_greater(ctx.version, latest):
            raise ReleaseError(f"version must be newer than {latest}")
        digest = notes.notes_sha256(body)
        receipt = _review_path(ctx)
        record = read_json_object(receipt) if receipt.exists() else None
        snap = fetch_release_snapshot(ctx, optional=True)
        api = f"repos/{ctx.repository}/releases"
        payload = dict(tag_name=ctx.version, name=ctx.version, draft=True, body=body,
                       prerelease=ctx.channel == "beta", target_commitish=source["dev"])
        if not record:
            if snap is None:
                # A temporary title identifies an accepted POST even after a lost response.
                record = dict(source=source, name=f"{ctx.version} ({secrets.token_hex(12)})",
                              id=None, digest=digest)
                atomic_write_json(receipt, record)
            else:
                # Import only our own interrupted, pre-attachment legacy draft.
                state = optional_json_object(root.parent / ctx.version / "state.json") or {}
                run = state.get("run", {})
                if (run.get("workflow") != "draft" or run.get("repository") != ctx.repository
                        or run.get("version") != ctx.version or run.get("channel") != ctx.channel
                        or state.get("draft_refs") or not state.get("preview_id")):
                    raise ReleaseError("existing Draft has no matching review receipt")
                record = dict(source=source, name=ctx.version, id=state["preview_id"],
                              digest=state["notes"]["markdown_sha256"])
        if record["source"]["repository"] != ctx.repository or record["source"]["channel"] != ctx.channel:
            raise ReleaseError("review repository or channel changed")
        if not record["id"]:
            if snap is None:
                if record["digest"] != digest:
                    raise ReleaseError("restore the original pending Draft before editing")
                response = ctx.run(["gh", "api", "--method", "POST", api, "--input", "-"],
                                   input_text=json.dumps(dict(payload, name=record["name"])))
                record["id"] = json.loads(response.stdout)["id"]
                snap = fetch_release_snapshot(ctx)
            else:
                record["id"] = snap["databaseId"]
        if not snap:
            raise ReleaseError("review Draft disappeared")
        if record.get("pending") and snap.get("name") == ctx.version:
            record["name"] = ctx.version
        current = _check_review(ctx, snap, record)
        if notes.read_notes(path, ctx.version) != body or ctx.resolve_local_ref_or_raise("HEAD^{tree}") != source["tree"]:
            raise ReleaseError("source changed during review")
        # Rewriting an untagged release can rotate its temporary GitHub URL.
        # Local-only source changes need a new receipt, not another remote edit.
        if current != digest or record["name"] != ctx.version or record["source"]["dev"] != source["dev"]:
            record.update(digest=current, pending=digest)
            atomic_write_json(receipt, record)
            ctx.run(["gh", "api", "--method", "PATCH", f"{api}/{record['id']}", "--input", "-"],
                    input_text=json.dumps(payload))
            snap = fetch_release_snapshot(ctx)
        record = dict(source=source, id=record["id"], name=ctx.version, digest=digest)
        _check_review(ctx, snap, record)
        atomic_write_json(receipt, record)
        ctx.log(f"GitHub Draft ready for review: {snap['url']}")


def _confirmed_review(ctx: ReleaseContext, record: dict[str, Any]) -> None:
    if record.get("pending") or record["source"] != _review_source(ctx, f"refs/heads/{ctx.dev_branch}"):
        raise ReleaseError("source changed since review; run draft again and confirm")
    _check_review(ctx, fetch_release_snapshot(ctx), record)


WORKFLOW_STEPS = {
    "prepare": _PREPARE_STEPS,
    "replace-draft": _DRAFT_STEPS,
    "draft": [("review_draft", review_draft)],
    "publish": _PUBLISH_STEPS,
    "release": _DRAFT_STEPS + [s for s in _PUBLISH_STEPS if s[0] != "preflight_environment"],
}

def run_workflow(ctx: ReleaseContext, action: str, *, run_id: str | None = None, dry_run: bool = False) -> str:
    ctx.require_version()
    if action == "draft":
        if ctx.run_mode == "resume":
            raise ReleaseError("rerun draft for review")
        if ctx.is_replacement or ctx.build_override or ctx.force_clean == "1":
            raise ReleaseError("draft is review-only and takes no build options")
        if not dry_run:
            review_draft(ctx)
            return ""
    if action == "publish" and ctx.run_mode != "resume" and _review_path(ctx).exists():
        action = "release"
    steps = WORKFLOW_STEPS[action]
    rid = run_id or f"{action}-{datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%SZ')}-{secrets.token_hex(4)}"
    if dry_run:
        print(json.dumps({"dry_run": True, "workflow": action, "version": ctx.version, "channel": ctx.channel, "steps": [n for n, _ in steps]}, ensure_ascii=False, indent=2))
        return rid
    run_file = ctx.release_root / "runs" / f"{rid}.json"
    identity = {
        "run_id": rid, "workflow": action, "version": ctx.version, "channel": ctx.channel,
        "draft_mode": ctx.draft_mode, "build_number": ctx.build_override, "force_clean": ctx.force_clean,
        "repository": ctx.repository, "remote": ctx.remote, "main": ctx.main_branch, "dev": ctx.dev_branch,
    }
    lock_root = resolve_lock_root(ctx.source_root, ctx.env)
    is_pub = action in ("publish", "release")
    ctx.log(f"run_id={rid}")
    with file_lock(lock_root, ctx.version, {"version": ctx.version, "action": action, "run_id": rid}):
        with (file_lock(lock_root, "publish-global", {"version": ctx.version, "action": action, "run_id": rid}) if is_pub else _nullctx()):
            # A previous draft lookup can predate lock acquisition.
            ctx._state = None
            if ctx.run_mode == "resume":
                if optional_json_object(run_file) != identity or ctx.state.data.get("run") != identity:
                    raise ReleaseError("resume identity mismatch: stale run or changed release parameters")
                saved = ctx.state.data.get("review")
                if saved and read_json_object(_review_path(ctx)) != saved:
                    raise ReleaseError("review changed; do not resume the previous publication")
                completed: list[str] = list(ctx.state.data.get("completed_steps") or [])
            else:
                previous = ctx.state.data.get("run") or {}
                receipt = _review_path(ctx)
                review = read_json_object(receipt) if action == "release" and receipt.exists() else None
                if action == "replace-draft" and receipt.exists():
                    raise ReleaseError("review-only Draft must be edited with draft")
                if review:
                    _confirmed_review(ctx, review)
                prior = ctx.state.data.get("review")
                restart = (review and ctx.state.data.get("preview_id") == review["id"]
                           and not ctx.state.data.get("draft_refs")
                           and (previous.get("workflow") == "draft" or
                                (prior and prior != review and "archive_application" not in ctx.state.data["completed_steps"])))
                if "publish_github_release" in ctx.state.data.get("completed_steps", []):
                    raise ReleaseError(f"publication awaiting completion; resume {previous.get('run_id', 'original run')}")
                if (not restart and previous.get("workflow") in ("draft", "release") and (ctx.state.data.get("preview_started") or ctx.state.data.get("preview_id"))
                        and "create_github_draft" not in ctx.state.data.get("completed_steps", [])):
                    raise ReleaseError(f"Draft artifacts pending; resume {previous['run_id']}")
                if (action != "publish" and not (action == "replace-draft" and ctx.is_replacement)
                        and ("create_github_draft" in ctx.state.data.get("completed_steps", [])
                             or ctx.state.data.get("draft_refs", {}).get("appcast_commit"))):
                    raise ReleaseError("existing Draft protected; use publish, resume or replace-draft")
                if previous.get("workflow") in ("publish", "release"):
                    require_idle_publication(lock_root)
                ctx.ensure_layout()
                atomic_write_json(run_file, identity)
                ctx.state.data["run"] = identity
                completed = []
                if action in ("prepare", "replace-draft", "release"):
                    ctx.state.data.pop("review", None)
                    if restart:
                        old = (ctx.state.data.get("release", {}).get("version_commit")
                               or ctx.state.data.get("interrupted_head")
                               or ctx.state.data.get("source", {}).get("commit"))
                        ctx.state.data["interrupted_head"] = old
                    prev_build = str(ctx.state.section("release").get("build_number") or "0")
                    for sec in ("preview_started", "preview_id", "notes", "release", "build", "notarization", "channel_transition", "draft_refs", "publish", "replacement"):
                        ctx.state.data.pop(sec, None)
                    if review:
                        ctx.state.data.update(review=review, preview_id=review["id"])
                    if ctx.is_replacement and prev_build != "0":
                        ctx.state.section("release")["build_number"] = prev_build
                elif action == "publish":
                    ctx.state.data.pop("publish", None)
                ctx.state.data["completed_steps"] = []
                ctx.state.save()
            with ctx.timed(action):
                for name, fn in steps:
                    if ctx.run_mode == "resume" and name in completed and name != "preflight_environment":
                        continue
                    ctx.step = name
                    if name == "update_version" and ctx.state.data.get("review"):
                        git_appcast.verify_review_tree(ctx)
                    if name == "archive_application" and ctx.state.data.get("review"):
                        git_appcast.verify_review_tree(ctx, versioned=True)
                        _confirmed_review(ctx, ctx.state.data["review"])
                        ctx.verify_notes_snapshot()
                    if name == "push_draft_refs" and ctx.state.data.get("preview_id"):
                        preview = fetch_release_snapshot(ctx)
                        _validate_metadata(ctx, preview, expected_draft=True)
                        if preview.get("assets") and not ctx.state.section("draft_refs").get("appcast_commit"):
                            raise ReleaseError("unexpected assets on preview before ref push")
                    with ctx.timed(name):
                        fn(ctx)
                    if name not in completed:
                        completed.append(name)
                        ctx.state.data["completed_steps"] = completed
                        ctx.state.save()
                if is_pub:
                    ctx.step = "issue_followup"
                    with ctx.timed(ctx.step):
                        finish_followup_and_cleanup(ctx, rid)
    ctx.log(f"workflow {action} completed (run_id={rid})")
    return rid
from contextlib import nullcontext as _nullctx

def cli_main(argv: list[str], script_dir: Path) -> int:
    if not argv or argv[0] in ("-h", "--help"):
        print(USAGE.strip())
        return 0 if argv else 2
    action, rest = argv[0], argv[1:]
    root = Path(os.environ.get("RELEASE_SOURCE_ROOT") or script_dir.parents[3]).resolve()
    prev_cwd = Path.cwd() if Path.cwd().exists() else root
    os.chdir(root)
    try:
        if action == "promote":
            from .promote import promote
            p = argparse.ArgumentParser(prog="release-easydict.sh promote")
            p.add_argument("version")
            p.add_argument("--dry-run", action="store_true")
            a = p.parse_args(rest)
            promote(ReleaseContext(source_root=root, version=a.version, channel="stable"), dry_run=a.dry_run)
            return 0
        if action == "sync-notes":
            return notes.sync_notes_cli(rest)
        if action == "cleanup":
            p = argparse.ArgumentParser(prog="release-easydict.sh cleanup")
            p.add_argument("version")
            p.add_argument("--execute", action="store_true")
            a = p.parse_args(rest)
            return cleanup(a.version, execute=a.execute, source_root=root)
        if action == "resume":
            p = argparse.ArgumentParser(prog="release-easydict.sh resume")
            p.add_argument("run_id")
            p.add_argument("--dry-run", action="store_true")
            a = p.parse_args(rest)
            if not re.fullmatch(r"[A-Za-z0-9_.-]+", a.run_id):
                raise ReleaseError(f"invalid run_id: {a.run_id!r}")
            comp_file = root / ".tmp/release/completion" / f"{a.run_id}.json"
            run_file = root / ".tmp/release/runs" / f"{a.run_id}.json"
            if not run_file.exists() and comp_file.exists():
                print(comp_file.read_text(encoding="utf-8"))
                return 0
            run_rec = read_json_object(run_file)
            if run_rec["workflow"] == "draft":
                raise ReleaseError("legacy draft stopped at review; rerun draft for review or publish after confirmation")
            if run_rec["workflow"] == "promote":
                from .promote import promote
                promote(ReleaseContext(source_root=root, version=run_rec["version"], channel="stable"),
                        dry_run=a.dry_run, run_id=a.run_id)
                return 0
            env = {
                **os.environ, "RELEASE_SOURCE_ROOT": str(root), "VERSION": run_rec["version"],
                "CHANNEL": run_rec["channel"], "DRAFT_MODE": run_rec.get("draft_mode", "normal"),
                "BUILD_NUMBER": run_rec.get("build_number", ""), "FORCE_CLEAN": run_rec.get("force_clean", "0"),
                "RELEASE_RUN_MODE": "resume",
            }
            if not a.dry_run:
                configure_release_auth_env(env)
            ctx = ReleaseContext.from_env(env)
            run_workflow(ctx, run_rec["workflow"], run_id=a.run_id, dry_run=a.dry_run)
            return 0
        if action == "issue-followup":
            p = argparse.ArgumentParser(prog="release-easydict.sh issue-followup")
            p.add_argument("subaction", choices=("plan", "apply", "resume"))
            p.add_argument("version")
            p.add_argument("--input-json", type=Path)
            p.add_argument("--decisions-json", type=Path)
            p.add_argument("--dry-run", action="store_true")
            a = p.parse_args(rest)
            if not VERSION_RE.fullmatch(a.version):
                raise ReleaseError(f"invalid version format: {a.version!r}")
            ctx = ReleaseContext.from_env({**os.environ, "RELEASE_SOURCE_ROOT": str(root), "VERSION": a.version})
            sdir = ctx.state_dir / "issue-followup"
            with file_lock(resolve_lock_root(root), a.version, {"version": a.version, "action": "issue-followup"}):
                sdir.mkdir(parents=True, exist_ok=True)
                cp, ca, dp, pp, sp, ap = sdir / "release-content.json", sdir / "candidates.json", sdir / "decisions.json", sdir / "plan.json", sdir / "summary.md", sdir / "actions.json"
                cands = _collect_followup_candidates(ctx, ca, cp, input_json=a.input_json)
                if a.subaction == "plan" and not (a.decisions_json or dp.exists()):
                    print(json.dumps({"version": a.version, "candidates": len(cands["candidates"]), "source_sha256": cands["source_sha256"], "candidates_path": str(ca)}, ensure_ascii=False, indent=2))
                    return 0
                decs = issues.read_json(a.decisions_json or dp)
                dec_map = issues.validate_decisions(cands, decs)
                rel_info = issues.load_published_release(ctx.repository, a.version, a.input_json if a.dry_run or a.subaction == "plan" else None)
                issues.validate_source(cands, ctx.repository, a.version, rel_info)
                plan = issues.build_plan(cands, decs, rel_info, initial_channel=rel_info["channel"])
                if a.subaction == "plan":
                    if pp.exists() and issues.read_json(pp).get("executed"):
                        raise ReleaseError("existing plan already executed")
                    atomic_write_json(pp, plan)
                    issues.atomic_write_text(sp, issues.render_summary(plan))
                    print(json.dumps({"plan": str(pp), "summary": str(sp), "counts": issues.plan_counts(plan)}))
                    return 0
                if a.decisions_json is not None and a.decisions_json.resolve() != dp.resolve():
                    atomic_write_json(dp, decs)
                if a.dry_run:
                    print(issues.render_summary(plan))
                    return 0
                issues.execute_plan(ctx.repository, a.version, plan, dec_map, cands, decs, ap, pp, sp)
            print(sp.read_text(encoding="utf-8"))
            return 0
        if action not in WORKFLOW_STEPS:
            raise ReleaseError(f"unknown release action: {action}")
        p = argparse.ArgumentParser(prog=f"release-easydict.sh {action}")
        p.add_argument("version")
        p.add_argument("--channel", default="beta", choices=("beta", "stable"))
        p.add_argument("--build-number", default="")
        for fl in ("--force-clean", "--dry-run"):
            p.add_argument(fl, action="store_true")
        a = p.parse_args(rest)
        if not VERSION_RE.fullmatch(a.version):
            raise ReleaseError(f"invalid version format: {a.version!r}")
        if a.build_number and (action not in ("prepare", "release") or not a.build_number.isdigit() or int(a.build_number) <= 0):
            raise ReleaseError(f"invalid --build-number for {action}: {a.build_number!r}")
        env = {
            **os.environ, "RELEASE_SOURCE_ROOT": str(root), "VERSION": a.version, "CHANNEL": a.channel,
            "DRAFT_MODE": "replace" if action == "replace-draft" else "normal",
            "BUILD_NUMBER": a.build_number, "FORCE_CLEAN": "1" if a.force_clean else os.environ.get("FORCE_CLEAN", "0"),
        }
        if action != "draft" and not a.dry_run:
            configure_release_auth_env(env)
        ctx = ReleaseContext.from_env(env)
        run_workflow(ctx, action, dry_run=a.dry_run)
        return 0
    finally:
        if prev_cwd.exists():
            os.chdir(prev_cwd)
