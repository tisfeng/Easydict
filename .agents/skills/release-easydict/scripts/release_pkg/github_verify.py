"""GitHub Release lifecycle, Draft replacement, and parallelized local/public/remote verification."""

from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import re
import shutil
import sys
import tempfile
import time
from typing import Any
import xml.etree.ElementTree as ET

from .appcast import validate_appcast
from .core import ReleaseContext, ReleaseError, atomic_write_env, atomic_write_json, file_sha256, now_iso8601, read_json_object
from .locks import check_active_publication, clear_active_publication, set_active_publication

RELEASE_SNAPSHOT_FIELDS = "databaseId,tagName,name,isDraft,isPrerelease,body,assets,url"
EXPECTED_ASSETS = (("Easydict.zip", "application/zip"), ("Easydict.dmg", "application/x-apple-diskimage"), ("SHA256SUMS.txt", "text/plain; charset=utf-8"))


def parse_http_headers(content: str, label: str = "HTTP response") -> tuple[str, dict[str, str]]:
    blocks = [b for b in re.split(r"\r?\n\r?\n", content) if b.strip()]
    if not blocks:
        raise ReleaseError(f"HTTP response did not include headers: {label}")
    lines = blocks[-1].splitlines()
    status = lines[0] if lines else ""
    values = {k.strip().lower(): v.strip() for ln in lines[1:] if ":" in ln for k, v in [ln.split(":", 1)]}
    return status, values


def validate_http_headers(
    content: str, *, status_code: str = "200", length: str, content_type: str, label: str = "public response", range_total: str | None = None
) -> None:
    status, headers = parse_http_headers(content, label)
    if not re.search(rf"\s{re.escape(status_code)}(?:\s|$)", status):
        raise ReleaseError(f"expected HTTP {status_code}, got {status or 'empty status'}")
    for hdr, expected in (("content-length", length), ("content-type", content_type)):
        actual = headers.get(hdr, "")
        if actual != expected:
            raise ReleaseError(f"{label} mismatch: expected={expected}, actual={actual}")
    if range_total is not None:
        if headers.get("content-length", "") != "1":
            raise ReleaseError(f"Range Content-Length mismatch: expected=1, actual={headers.get('content-length', '')}")
        exp_range = f"bytes 0-0/{range_total}"
        if headers.get("content-range", "") != exp_range:
            raise ReleaseError(f"Range Content-Range mismatch: expected={exp_range}, actual={headers.get('content-range', '')}")


def validate_release_assets(payload: dict[str, Any], artifact_dir: Path) -> None:
    assets = payload.get("assets")
    if not isinstance(assets, list):
        raise ReleaseError("GitHub release response has no assets array")
    by_name: dict[str, list[dict[str, Any]]] = {}
    for asset in assets:
        if isinstance(asset, dict) and isinstance(asset.get("name"), str):
            by_name.setdefault(asset["name"], []).append(asset)
    for name, ctype in EXPECTED_ASSETS:
        matches = by_name.get(name, [])
        if len(matches) != 1:
            raise ReleaseError(f"GitHub release must contain exactly one uploaded asset: {name}")
        asset = matches[0]
        if asset.get("state") != "uploaded":
            raise ReleaseError(f"GitHub asset is not uploaded: {name}")
        lp = artifact_dir / name
        lsize = lp.stat().st_size
        if asset.get("size") != lsize:
            raise ReleaseError(f"GitHub asset size mismatch for {name}: expected={lsize}, actual={asset.get('size', '')}")
        if asset.get("contentType") != ctype:
            raise ReleaseError(f"GitHub asset Content-Type mismatch for {name}: expected={ctype}, actual={asset.get('contentType', '')}")
        exp_dig = f"sha256:{file_sha256(lp, chunk_size=1024 * 1024)}"
        if asset.get("digest", "") != exp_dig:
            raise ReleaseError(f"GitHub asset digest mismatch for {name}: expected={exp_dig}, actual={asset.get('digest', '')}")


def _local_name(tag: str) -> str:
    return tag.rsplit("}", 1)[-1]


def _norm_el(el: ET.Element) -> tuple[Any, ...]:
    txt = (el.text or "") if _local_name(el.tag) == "description" else (el.text or "").strip()
    return (el.tag, txt, tuple(sorted(el.attrib.items())), tuple(_norm_el(c) for c in el))


def target_appcast_item(path: Path, version: str, build: str) -> tuple[Any, ...]:
    try:
        root = ET.parse(path).getroot()
    except (ET.ParseError, OSError) as error:
        raise ReleaseError(f"failed to parse appcast {path}: {error}") from error
    matches = [
        _norm_el(item)
        for item in root.findall("./channel/item")
        if {_local_name(c.tag): (c.text or "").strip() for c in item}.get("shortVersionString") == version
        and {_local_name(c.tag): (c.text or "").strip() for c in item}.get("version") == build
        and item.find("enclosure") is not None
    ]
    if len(matches) != 1:
        raise ReleaseError(f"appcast must contain exactly one complete release item for {version} ({build}): found {len(matches)} in {path}")
    return matches[0]


def compare_appcast(expected: Path, actual: Path, version: str, build: str) -> None:
    exp_i, act_i = target_appcast_item(expected, version, build), target_appcast_item(actual, version, build)
    if act_i != exp_i:
        raise ReleaseError(f"public appcast entry mismatch: expected={exp_i}, actual={act_i}")


def _gh_json(ctx: ReleaseContext, args: list[str], *, check: bool = True) -> Any:
    res = ctx.run(["gh", *args], check=check)
    if res.returncode != 0:
        return None
    try:
        return json.loads(res.stdout)
    except json.JSONDecodeError as error:
        raise ReleaseError(f"gh returned invalid JSON: {error}") from error


def fetch_release_snapshot_optional(ctx: ReleaseContext, version: str | None = None) -> dict[str, Any] | None:
    target = version or ctx.version
    res = ctx.run(["gh", "release", "view", target, "--repo", ctx.repository, "--json", RELEASE_SNAPSHOT_FIELDS], check=False)
    if res.returncode != 0:
        detail = f"{res.stderr or ''}\n{res.stdout or ''}".lower()
        if any(tok in detail for tok in ("release not found", "not found", "http 404")):
            return None
        raise ReleaseError(f"failed to query GitHub Release {target}: {detail.strip()}")
    try:
        payload = json.loads(res.stdout)
    except json.JSONDecodeError as error:
        raise ReleaseError(f"gh returned invalid JSON: {error}") from error
    if not isinstance(payload, dict):
        raise ReleaseError("GitHub release snapshot is not a JSON object")
    return payload


def fetch_release_snapshot(ctx: ReleaseContext, version: str | None = None, *, check: bool = True) -> dict[str, Any] | None:
    payload = _gh_json(ctx, ["release", "view", version or ctx.version, "--repo", ctx.repository, "--json", RELEASE_SNAPSHOT_FIELDS], check=check)
    if payload is None:
        return None
    if not isinstance(payload, dict):
        raise ReleaseError("GitHub release snapshot is not a JSON object")
    return payload


def validate_snapshot_metadata(payload: dict[str, Any], *, version: str, expected_draft: bool, expected_prerelease: bool) -> int:
    db_id = payload.get("databaseId")
    if not isinstance(db_id, int) or isinstance(db_id, bool) or db_id <= 0:
        raise ReleaseError("GitHub release database ID is invalid")
    if payload.get("tagName") != version:
        raise ReleaseError(f"GitHub release tag does not match {version}")
    if payload.get("name") != version:
        raise ReleaseError(f"GitHub release title ({payload.get('name')!r}) must equal {version!r}")
    if payload.get("isDraft") is not expected_draft:
        raise ReleaseError("GitHub release draft state is unexpected")
    if payload.get("isPrerelease") is not expected_prerelease:
        raise ReleaseError("GitHub prerelease state does not match the channel")
    return db_id


def _verify_notes_against_snapshot(ctx: ReleaseContext, payload: dict[str, Any]) -> None:
    from . import notes_sync
    ctx.verify_notes_snapshot()
    try:
        notes_sync.verify_release(ctx.notes_file, ctx.version, payload)
    except notes_sync.ReleaseNotesError as error:
        raise ReleaseError(str(error)) from error


def verify_release_state(ctx: ReleaseContext, *, expected_draft: bool, snapshot: dict[str, Any] | None = None) -> tuple[int, dict[str, Any]]:
    payload = snapshot if snapshot is not None else fetch_release_snapshot(ctx)
    assert payload is not None
    db_id = validate_snapshot_metadata(
        payload, version=ctx.version, expected_draft=expected_draft, expected_prerelease=(ctx.channel == "beta")
    )
    _verify_notes_against_snapshot(ctx, payload)
    ctx.require_file(ctx.zip_path)
    ctx.require_file(ctx.dmg_path)
    ctx.require_file(ctx.checksum_path)
    validate_release_assets(payload, ctx.artifact_dir)
    return db_id, payload


def verify_frozen_publish_appcast(ctx: ReleaseContext) -> None:
    from .core import resolve_openssl_bin
    resolve_openssl_bin(ctx.env)
    ctx.require_worktree()
    meta = ctx.load_release_metadata()
    drefs = ctx.load_draft_refs_metadata()
    ctx.verify_notes_snapshot()
    for p in (ctx.zip_path, ctx.dmg_path, ctx.checksum_path, ctx.appcast_path, ctx.worktree / "appcast.xml", ctx.channel_transition_path):
        ctx.require_file(p)
    appcast_commit = drefs["DRAFT_APPCAST_COMMIT"]
    ctx.verify_appcast_file_mode(appcast_commit, "frozen Draft appcast commit")
    frozen_bytes = ctx.run(["git", "-C", str(ctx.source_root), "cat-file", "-p", f"{appcast_commit}:appcast.xml"]).stdout.encode("utf-8")
    if frozen_bytes != ctx.appcast_path.read_bytes():
        raise ReleaseError(f"frozen commit {appcast_commit} appcast.xml differs from staged candidate appcast")
    if (ctx.worktree / "appcast.xml").read_bytes() != ctx.appcast_path.read_bytes():
        raise ReleaseError("frozen worktree appcast.xml differs from staged candidate appcast")
    exp_pub = ctx.expected_sparkle_public_key()
    with tempfile.NamedTemporaryFile(prefix="easydict-frozen-appcast.", delete=False) as tmp:
        tmp.write(frozen_bytes)
        tmp_path = Path(tmp.name)
    try:
        validate_appcast(
            original=tmp_path, appcast=tmp_path, archive=ctx.zip_path, version=meta["RELEASE_SAVED_VERSION"], build=meta["RELEASE_SAVED_BUILD"],
            channel=meta["RELEASE_SAVED_CHANNEL"], release_notes_url=ctx.notes_url, notes_file=ctx.notes_file,
            download_url=f"{ctx.download_prefix}Easydict.zip", expected_public_key=exp_pub, script_dir=ctx.script_dir, env=ctx.env,
        )
    finally:
        tmp_path.unlink(missing_ok=True)


# MARK: - GitHub Draft, Publish & Promotion


def _record_replacement_draft(ctx: ReleaseContext, draft_id: int | None = None) -> None:
    if not ctx.is_replacement:
        return
    rm = ctx.load_replacement_metadata()
    if draft_id is None:
        raw = ctx.run(["gh", "release", "view", ctx.version, "--repo", ctx.repository, "--json", "databaseId", "--jq", ".databaseId"]).stdout.strip()
        if not raw.isdigit():
            raise ReleaseError("new GitHub Draft database ID is invalid")
        draft_id = int(raw)
    if str(draft_id) == rm["REPLACEMENT_DRAFT_ID"]:
        raise ReleaseError("GitHub returned the old Draft during replacement")
    atomic_write_env(ctx.replacement_new_draft_path, {"REPLACEMENT_NEW_DRAFT_VERSION": ctx.version, "REPLACEMENT_NEW_DRAFT_ID": str(draft_id)})
    ctx.mark_replacement_complete("new-draft-created")


def step_create_github_draft(ctx: ReleaseContext) -> None:
    ctx.require_version()
    with ctx.timed_step("create_github_draft"):
        ctx.load_release_metadata()
        ctx.verify_notes_snapshot()
        rm: dict[str, str] = {}
        if ctx.is_replacement:
            rm = ctx.load_replacement_metadata()
            if not ctx.replacement_is_complete("draft-deleted"):
                raise ReleaseError("old GitHub Draft must be deleted before creating its replacement")
        for p in (ctx.zip_path, ctx.dmg_path, ctx.checksum_path):
            ctx.require_file(p)
        snap = fetch_release_snapshot(ctx, check=False)
        if snap is not None:
            db_id = validate_snapshot_metadata(snap, version=ctx.version, expected_draft=True, expected_prerelease=(ctx.channel == "beta"))
            if ctx.is_replacement and str(db_id) == rm["REPLACEMENT_DRAFT_ID"]:
                raise ReleaseError(f"old GitHub Draft still occupies {ctx.version}")
            _verify_notes_against_snapshot(ctx, snap)
            by_name: dict[str, list[dict[str, Any]]] = {}
            for a in snap.get("assets") or []:
                if isinstance(a, dict) and isinstance(a.get("name"), str):
                    by_name.setdefault(a["name"], []).append(a)
            for asset_path in (ctx.zip_path, ctx.dmg_path, ctx.checksum_path):
                matches = by_name.get(asset_path.name, [])
                if len(matches) > 1:
                    raise ReleaseError(f"duplicate remote asset for {asset_path.name}")
                if not matches:
                    ctx.log(f"uploading missing release asset: {asset_path.name}")
                    ctx.run(["gh", "release", "upload", ctx.version, str(asset_path), "--repo", ctx.repository])
                elif matches[0].get("size") != asset_path.stat().st_size:
                    raise ReleaseError(f"{asset_path.name} exists with a different size")
            _record_replacement_draft(ctx, db_id)
            return

        cmd = [
            "gh", "release", "create", ctx.version, str(ctx.zip_path), str(ctx.dmg_path), str(ctx.checksum_path),
            "--repo", ctx.repository, "--title", ctx.version, "--draft", "--verify-tag",
            *(["--prerelease"] if ctx.channel == "beta" else []), "--notes-file", str(ctx.notes_file),
        ]
        ctx.log("creating GitHub draft release")
        ctx.run(cmd)
        _record_replacement_draft(ctx)


def step_verify_github_draft(ctx: ReleaseContext) -> None:
    ctx.require_version()
    with ctx.timed_step("verify_github_draft"):
        ctx.load_release_metadata()
        verify_release_state(ctx, expected_draft=True)


def _fetch_prev_flags(ctx: ReleaseContext, version: str) -> tuple[str, bool, bool]:
    res = ctx.run(["gh", "release", "view", version, "--repo", ctx.repository, "--json", "tagName,isDraft,isPrerelease"], check=False)
    if res.returncode != 0:
        raise ReleaseError(f"previous beta release not found: {version}")
    p = json.loads(res.stdout)
    return str(p.get("tagName", "")), bool(p.get("isDraft")), bool(p.get("isPrerelease"))


def verify_previous_release_ready(ctx: ReleaseContext) -> None:
    prev = ctx.load_channel_transition().get("RELEASE_PREVIOUS_BETA_VERSION", "")
    if not prev:
        return
    tag, is_draft, _ = _fetch_prev_flags(ctx, prev)
    if tag != prev:
        raise ReleaseError("previous beta release tag is unexpected")
    if is_draft:
        raise ReleaseError("previous beta release is still a draft")


def verify_previous_release_promoted(ctx: ReleaseContext) -> None:
    prev = ctx.load_channel_transition().get("RELEASE_PREVIOUS_BETA_VERSION", "")
    if not prev:
        return
    tag, is_draft, is_pre = _fetch_prev_flags(ctx, prev)
    if tag != prev:
        raise ReleaseError("previous beta release tag is unexpected")
    if is_draft:
        raise ReleaseError("previous beta release is still a draft")
    if is_pre:
        raise ReleaseError("previous beta release is still marked as a prerelease")


def verify_github_release_ready(ctx: ReleaseContext) -> None:
    snap = fetch_release_snapshot(ctx)
    assert snap is not None
    is_draft = snap.get("isDraft")
    if not isinstance(is_draft, bool):
        raise ReleaseError("GitHub release draft state is invalid")
    verify_release_state(ctx, expected_draft=is_draft, snapshot=snap)


def _write_published_evidence(
    ctx: ReleaseContext, status: str, snap: dict[str, Any], notes_sha: str, initial_channel: str, tag_oid: str, build: str, vc: str
) -> None:
    db_id = snap.get("databaseId") if "databaseId" in snap else snap.get("id")
    is_pre = snap.get("isPrerelease") if "isPrerelease" in snap else snap.get("prerelease")
    atomic_write_json(ctx.published_release_path, {
        "schema_version": 1, "status": status, "repository": ctx.repository, "version": ctx.version,
        "build": build, "release_id": db_id, "tag_name": snap.get("tagName") or snap.get("tag_name") or ctx.version,
        "name": snap.get("name"), "url": snap.get("url") or snap.get("html_url"),
        "initial_channel": initial_channel, "observed_prerelease": is_pre,
        "body_sha256": notes_sha, "release_notes_sha256": notes_sha,
        "version_commit": vc, "tag_oid": tag_oid, "recorded_at": now_iso8601(),
    })


def step_publish_github_release(ctx: ReleaseContext, *, baseline_verifier: Any = None) -> None:
    ctx.require_version()
    with ctx.timed_step("publish_github_release", global_publish=True):
        meta = ctx.load_release_metadata()
        check_active_publication(ctx.source_root, ctx.version, env_map=ctx.env)
        verify_frozen_publish_appcast(ctx)
        drefs = ctx.load_draft_refs_metadata()
        tag_oid = drefs["DRAFT_TAG_OID"]
        notes_sha = str(read_json_object(ctx.notes_metadata_path, error_type=ReleaseError)["markdown_sha256"])

        snap = fetch_release_snapshot(ctx)
        assert snap is not None
        db_id = snap.get("databaseId")
        is_draft = snap.get("isDraft")
        if not isinstance(db_id, int) or isinstance(db_id, bool) or db_id <= 0 or not isinstance(is_draft, bool):
            raise ReleaseError("GitHub release database ID or draft state is invalid")

        check_active_publication(ctx.source_root, ctx.version, release_id=db_id, env_map=ctx.env)
        initial_channel = ctx.channel
        if ctx.published_release_path.is_file():
            prev_ev = read_json_object(ctx.published_release_path, error_type=ReleaseError)
            if prev_ev.get("repository") != ctx.repository or prev_ev.get("version") != ctx.version:
                raise ReleaseError(f"live GitHub Release ID ({db_id}) conflicts with recorded published-release evidence")
            saved_rid = prev_ev.get("release_id")
            if isinstance(saved_rid, int) and saved_rid > 0 and saved_rid != db_id:
                raise ReleaseError(f"live GitHub Release ID ({db_id}) conflicts with recorded published-release evidence")
            if prev_ev.get("initial_channel") in ("beta", "stable"):
                initial_channel = str(prev_ev["initial_channel"])

        build, vc = meta["RELEASE_SAVED_BUILD"], meta["RELEASE_VERSION_COMMIT"]
        if is_draft:
            if not ctx.publish_git_path.is_file():
                raise ReleaseError(f"publish Git preflight metadata missing ({ctx.publish_git_path}); run publish-prepare before publishing Release")
            if baseline_verifier is not None:
                baseline_verifier(ctx)
            else:
                from .git_flow import verify_publish_baseline
                verify_publish_baseline(ctx)

            fresh = fetch_release_snapshot(ctx)
            assert fresh is not None
            if fresh.get("databaseId") != db_id:
                raise ReleaseError(f"GitHub Release ID changed ({db_id} -> {fresh.get('databaseId')}) before publication")
            if fresh.get("isDraft") is True:
                verify_release_state(ctx, expected_draft=True, snapshot=fresh)
                verify_previous_release_ready(ctx)
                _write_published_evidence(ctx, "publishing", fresh, notes_sha, initial_channel, tag_oid, build, vc)
                set_active_publication(ctx.source_root, ctx.version, "publishing", release_id=db_id, env_map=ctx.env)
                ctx.log(f"publishing GitHub release {ctx.version} (ID {db_id})")
                ctx.run(["gh", "api", "--method", "PATCH", f"repos/{ctx.repository}/releases/{db_id}", "-F", "draft=false"])
                post = fetch_release_snapshot(ctx)
                assert post is not None
                if post.get("databaseId") != db_id:
                    raise ReleaseError(f"GitHub Release ID mismatch after PATCH (expected {db_id}, got {post.get('databaseId')})")
                if post.get("isDraft") is not False:
                    raise ReleaseError(f"GitHub Release {ctx.version} remained in Draft state after PATCH")
                snap = post
            else:
                snap = fresh
            verify_release_state(ctx, expected_draft=False, snapshot=snap)
            _write_published_evidence(ctx, "published", snap, notes_sha, initial_channel, tag_oid, build, vc)
            set_active_publication(ctx.source_root, ctx.version, "published-refs-pending", release_id=db_id, env_map=ctx.env)
        else:
            rec = fetch_release_snapshot(ctx)
            assert rec is not None
            if rec.get("databaseId") != db_id or rec.get("isDraft") is not False:
                raise ReleaseError("published GitHub release identity or state changed during recovery")
            verify_release_state(ctx, expected_draft=False, snapshot=rec)
            _write_published_evidence(ctx, "published", rec, notes_sha, initial_channel, tag_oid, build, vc)
            set_active_publication(ctx.source_root, ctx.version, "published-refs-pending", release_id=db_id, env_map=ctx.env)
            ctx.log(f"GitHub release {ctx.version} is already published")


def step_verify_github_release(ctx: ReleaseContext) -> None:
    ctx.require_version()
    with ctx.timed_step("verify_github_release", global_publish=True):
        ctx.load_release_metadata()
        verify_release_state(ctx, expected_draft=False)


def step_promote_previous_github_release(ctx: ReleaseContext) -> None:
    ctx.require_version()
    with ctx.timed_step("promote_previous_github_release", global_publish=True):
        ctx.load_release_metadata()
        check_active_publication(ctx.source_root, ctx.version, env_map=ctx.env)
        snap = fetch_release_snapshot(ctx)
        assert snap is not None
        _verify_notes_against_snapshot(ctx, snap)
        prev = ctx.load_channel_transition().get("RELEASE_PREVIOUS_BETA_VERSION", "")
        if not prev:
            ctx.log("no previous GitHub prerelease requires promotion")
            return
        tag, is_draft, is_pre = _fetch_prev_flags(ctx, prev)
        if tag != prev:
            raise ReleaseError("previous beta release tag is unexpected")
        if is_draft:
            raise ReleaseError("previous beta release is still a draft")
        if is_pre:
            ctx.log(f"promoting GitHub release {prev} to stable")
            ctx.run(["gh", "release", "edit", prev, "--repo", ctx.repository, "--prerelease=false"])
        else:
            ctx.log(f"GitHub release {prev} is already stable")
        verify_previous_release_promoted(ctx)


# MARK: - Draft Replacement


def _validate_frozen_draft_json(payload: dict[str, Any], rm: dict[str, str], version: str, channel: str, *, compare_updated: bool = True) -> None:
    exp_pre = (channel == "beta")
    if str(payload.get("id", "")) != rm["REPLACEMENT_DRAFT_ID"]:
        raise ReleaseError("GitHub Draft database ID changed during replacement")
    if payload.get("tag_name") != version:
        raise ReleaseError("GitHub Draft tag changed during replacement")
    if payload.get("draft") is not True:
        raise ReleaseError(f"{version} is no longer a Draft")
    if payload.get("prerelease") is not exp_pre:
        raise ReleaseError("GitHub Draft prerelease state changed")
    if payload.get("created_at") != rm["REPLACEMENT_DRAFT_CREATED_AT"]:
        raise ReleaseError("GitHub Draft creation identity changed")
    if compare_updated and payload.get("updated_at") != rm["REPLACEMENT_DRAFT_UPDATED_AT"]:
        raise ReleaseError("GitHub Draft changed after replacement started")


def step_snapshot_draft_replacement(ctx: ReleaseContext) -> None:
    ctx.require_version()
    with ctx.timed_step("snapshot_draft_replacement"):
        if not ctx.is_replacement:
            ctx.log("ordinary Draft; no replacement snapshot required")
            return
        if ctx.replacement_dir.exists():
            if ctx.run_mode == "new":
                raise ReleaseError("unfinished Draft replacement exists; resume its asc run instead of starting another replacement")
            if ctx.replacement_metadata_path.is_file():
                ctx.load_replacement_metadata()
                ctx.log("reusing frozen Draft replacement identity")
                return
        ctx.replacement_dir.mkdir(parents=True, exist_ok=True)
        try:
            meta = ctx.load_release_metadata()
            releases = _gh_json(ctx, ["api", f"repos/{ctx.repository}/releases?per_page=1"])
            if not isinstance(releases, list) or not releases or not isinstance(releases[0], dict):
                raise ReleaseError("latest GitHub release has no valid database ID")
            top = releases[0]
            draft_id = top.get("id")
            if not isinstance(draft_id, int) or isinstance(draft_id, bool):
                raise ReleaseError("latest GitHub release has no valid database ID")
            if top.get("tag_name") != ctx.version:
                raise ReleaseError(f"{ctx.version} is not the latest GitHub Release entry")
            if top.get("draft") is not True:
                raise ReleaseError(f"{ctx.version} is not a GitHub Draft")
            if top.get("prerelease") is not (ctx.channel == "beta"):
                raise ReleaseError("GitHub Draft prerelease state does not match the channel")
            node_id, created_at, updated_at = top.get("node_id"), top.get("created_at"), top.get("updated_at")
            if not (node_id and created_at and updated_at):
                raise ReleaseError("GitHub Draft identity is incomplete")
            atomic_write_json(ctx.replacement_draft_snapshot_path, top, sort_keys=False)

            raw_appcast = ctx.run(["gh", "api", "-H", "Accept: application/vnd.github.raw+json", f"repos/{ctx.repository}/contents/appcast.xml?ref={ctx.main_branch}"]).stdout
            root = ET.fromstring(raw_appcast)
            if any((el.text or "").strip() == ctx.version for el in root.iter() if _local_name(el.tag) == "shortVersionString"):
                raise ReleaseError(f"{ctx.version} is already present in the public appcast")

            l_oid = ctx.resolve_local_ref(f"refs/tags/{ctx.version}")
            if l_oid is None:
                raise ReleaseError(f"local tag {ctx.version} was not found")
            l_com = ctx.git("rev-parse", f"refs/tags/{ctx.version}^{{commit}}").stdout.strip()
            r_oid, r_peeled = ctx.remote_tag_oids()
            r_com = r_peeled or r_oid
            if not (r_oid and r_com) or len(r_oid) != 40 or len(r_com) != 40:
                raise ReleaseError(f"remote tag {ctx.version} is missing or invalid")
            if l_oid != r_oid or l_com != r_com:
                raise ReleaseError(f"local and remote {ctx.version} tags do not match")
            if meta["RELEASE_VERSION_COMMIT"] != r_com:
                raise ReleaseError("saved release commit does not match the existing Tag")
            rem_branch = ctx.remote_ref_oid(f"refs/heads/{ctx.release_branch}") or "missing"
            atomic_write_env(ctx.replacement_metadata_path, {
                "REPLACEMENT_VERSION": ctx.version, "REPLACEMENT_CHANNEL": ctx.channel,
                "REPLACEMENT_DRAFT_ID": str(draft_id), "REPLACEMENT_DRAFT_NODE_ID": str(node_id),
                "REPLACEMENT_DRAFT_CREATED_AT": str(created_at), "REPLACEMENT_DRAFT_UPDATED_AT": str(updated_at),
                "REPLACEMENT_OLD_BUILD": meta["RELEASE_SAVED_BUILD"], "REPLACEMENT_OLD_VERSION_COMMIT": meta["RELEASE_VERSION_COMMIT"],
                "REPLACEMENT_OLD_TAG_OID": r_oid, "REPLACEMENT_OLD_TAG_COMMIT": r_com,
                "REPLACEMENT_OLD_RELEASE_BRANCH_OID": rem_branch,
            })
            ctx.log(f"frozen latest GitHub Draft {ctx.version} (database ID {draft_id})")
        except Exception:
            if ctx.run_mode == "new" and not ctx.replacement_metadata_path.is_file() and ctx.replacement_dir.exists():
                shutil.rmtree(ctx.replacement_dir, ignore_errors=True)
            raise


def step_revalidate_draft_replacement(ctx: ReleaseContext) -> None:
    ctx.require_version()
    with ctx.timed_step("revalidate_draft_replacement"):
        if not ctx.is_replacement:
            ctx.log("ordinary Draft; no replacement revalidation required")
            return
        ctx.verify_notes_snapshot()
        rm = ctx.load_replacement_metadata()
        if ctx.replacement_is_complete("refs-replaced"):
            ctx.log("replacement refs are already updated")
            return
        cur = _gh_json(ctx, ["api", f"repos/{ctx.repository}/releases/{rm['REPLACEMENT_DRAFT_ID']}"])
        top = _gh_json(ctx, ["api", f"repos/{ctx.repository}/releases?per_page=1"])
        _validate_frozen_draft_json(cur, rm, ctx.version, ctx.channel, compare_updated=True)
        if not isinstance(top, list) or not top or str(top[0].get("id", "")) != rm["REPLACEMENT_DRAFT_ID"]:
            raise ReleaseError("the Draft being replaced is no longer the latest Release entry")
        r_oid, _ = ctx.remote_tag_oids()
        if r_oid != rm["REPLACEMENT_OLD_TAG_OID"]:
            raise ReleaseError("remote Tag changed after replacement started")
        rem_branch = ctx.remote_ref_oid(f"refs/heads/{ctx.release_branch}") or "missing"
        if rem_branch != rm["REPLACEMENT_OLD_RELEASE_BRANCH_OID"]:
            raise ReleaseError("remote release branch changed after replacement started")
        ctx.log("Draft, release branch, and Tag replacement identity is still unchanged")


def _find_release_id_in_list(ctx: ReleaseContext, draft_id: int) -> bool:
    pages = _gh_json(ctx, ["api", "--paginate", "--slurp", f"repos/{ctx.repository}/releases?per_page=100"])
    if not isinstance(pages, list):
        return False
    for entry in pages:
        if isinstance(entry, list):
            if any(isinstance(item, dict) and item.get("id") == draft_id for item in entry):
                return True
        elif isinstance(entry, dict) and entry.get("id") == draft_id:
            return True
    return False


def step_delete_replaced_github_draft(ctx: ReleaseContext) -> None:
    ctx.require_version()
    with ctx.timed_step("delete_replaced_github_draft"):
        if not ctx.is_replacement:
            ctx.log("ordinary Draft; no old Draft deletion required")
            return
        ctx.verify_notes_snapshot()
        rm = ctx.load_replacement_metadata()
        if not ctx.replacement_is_complete("refs-replaced"):
            raise ReleaseError("refusing to delete the old Draft before refs are replaced")
        if ctx.replacement_is_complete("draft-deleted"):
            ctx.log("old GitHub Draft is already deleted")
            return
        did = int(rm["REPLACEMENT_DRAFT_ID"])
        cur = _gh_json(ctx, ["api", f"repos/{ctx.repository}/releases/{did}"], check=False)
        if isinstance(cur, dict) and cur.get("id") == did:
            _validate_frozen_draft_json(cur, rm, ctx.version, ctx.channel, compare_updated=True)
            top = _gh_json(ctx, ["api", f"repos/{ctx.repository}/releases?per_page=1"])
            if not isinstance(top, list) or not top or str(top[0].get("id", "")) != rm["REPLACEMENT_DRAFT_ID"]:
                raise ReleaseError("the Draft being replaced is no longer the latest Release entry")
            ctx.log(f"deleting replaced GitHub Draft database ID {did}")
            ctx.run(["gh", "api", "--method", "DELETE", f"repos/{ctx.repository}/releases/{did}"])
        else:
            if _find_release_id_in_list(ctx, did):
                raise ReleaseError("could not read the frozen GitHub Draft by database ID")
            if ctx.run(["gh", "release", "view", ctx.version, "--repo", ctx.repository], check=False).returncode == 0:
                raise ReleaseError(f"another GitHub Release now occupies {ctx.version}")
            ctx.log("old GitHub Draft was already deleted")
        if _find_release_id_in_list(ctx, did):
            raise ReleaseError("old GitHub Draft still exists after deletion")
        ctx.mark_replacement_complete("draft-deleted")


# MARK: - Local, Public, and Remote Verification (Bounded Parallel Read-Only Checks)


def verify_local_appcast(ctx: ReleaseContext, meta: dict[str, str]) -> None:
    exp_pub = ctx.expected_sparkle_public_key()
    prev_beta = ctx.load_channel_transition().get("RELEASE_PREVIOUS_BETA_VERSION", "") if ctx.channel_transition_path.is_file() else ""
    orig_bytes = ctx.run(["git", "-C", str(ctx.source_root), "cat-file", "-p", f"{meta['RELEASE_VERSION_COMMIT']}:appcast.xml"]).stdout.encode("utf-8")
    with tempfile.NamedTemporaryFile(prefix="easydict-orig-appcast.", delete=False) as tmp:
        tmp.write(orig_bytes)
        orig_path = Path(tmp.name)
    try:
        validate_appcast(
            original=orig_path, appcast=ctx.appcast_path, archive=ctx.zip_path,
            version=meta["RELEASE_SAVED_VERSION"], build=meta["RELEASE_SAVED_BUILD"],
            channel=meta["RELEASE_SAVED_CHANNEL"], release_notes_url=ctx.notes_url,
            notes_file=ctx.notes_file, download_url=f"{ctx.download_prefix}Easydict.zip",
            expected_public_key=exp_pub, previous_beta_version=prev_beta,
            script_dir=ctx.script_dir, env=ctx.env,
        )
    finally:
        orig_path.unlink(missing_ok=True)


def verify_local_release(ctx: ReleaseContext) -> None:
    meta = ctx.load_release_metadata()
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

    def check_checksums() -> None:
        ctx.run(["shasum", "-a", "256", "-c", ctx.checksum_path.name], cwd=ctx.artifact_dir)

    def check_zip() -> None:
        ctx.safe_reset_dir(ctx.verify_dir)
        ctx.run(["ditto", "-x", "-k", str(ctx.zip_path), str(ctx.verify_dir)])
        extracted = ctx.verify_dir / "Easydict.app"
        ctx.require_dir(extracted)
        ctx.capture("verify-zip-signature", ["codesign", "--verify", "--deep", "--strict", "--verbose=2", str(extracted)])
        ctx.capture("assess-zip-app", ["spctl", "--assess", "--type", "execute", "--verbose=2", str(extracted)])

    with ThreadPoolExecutor(max_workers=4) as pool:
        futs = [pool.submit(fn) for fn in (check_app, check_dmg, check_checksums, check_zip)]
        for fut in futs:
            fut.result()
    verify_local_appcast(ctx, meta)
    ctx.log("local release artifacts verified")


def step_verify_local_release(ctx: ReleaseContext) -> None:
    ctx.require_version()
    with ctx.timed_step("verify_local_release"):
        verify_local_release(ctx)


def _verify_public_asset_url(ctx: ReleaseContext, asset_name: str, expected_size: int) -> None:
    public_url = f"{ctx.download_prefix}{asset_name}"
    headers_path = ctx.verify_dir / f"public-{asset_name}-headers"
    content_path = ctx.verify_dir / f"public-{asset_name}"
    is_binary = asset_name in ("Easydict.zip", "Easydict.dmg")

    for attempt in range(1, ctx.public_verify_attempts + 1):
        res_head = ctx.run(
            ["curl", "--fail", "--silent", "--show-error", "--location", "--head", "--max-time", str(ctx.public_verify_timeout), public_url],
            check=False,
        )
        ok = False
        if res_head.returncode == 0:
            headers_path.write_text(res_head.stdout, encoding="utf-8")
            try:
                validate_http_headers(res_head.stdout, length=str(expected_size), content_type="application/octet-stream", label=f"public {asset_name}")
                if not is_binary:
                    res_get = ctx.run(
                        ["curl", "--fail", "--silent", "--show-error", "--location", "--max-time", str(ctx.public_verify_timeout), public_url, "--output", str(content_path)],
                        check=False,
                    )
                    if res_get.returncode == 0 and content_path.read_bytes() == ctx.checksum_path.read_bytes():
                        ok = True
                else:
                    res_rng = ctx.run(
                        ["curl", "--fail", "--silent", "--show-error", "--location", "--max-time", str(ctx.public_verify_timeout),
                         "-H", "Range: bytes=0-0", "-D", str(headers_path), "-o", "/dev/null", public_url],
                        check=False,
                    )
                    if res_rng.returncode == 0:
                        validate_http_headers(
                            headers_path.read_text(encoding="utf-8"), status_code="206", length="1",
                            content_type="application/octet-stream", range_total=str(expected_size), label=f"public {asset_name} Range",
                        )
                        ok = True
            except ReleaseError:
                ok = False
        if ok:
            return
        if attempt < ctx.public_verify_attempts:
            ctx.log(f"public {asset_name} is not current yet; retrying")
            if ctx.public_verify_interval > 0:
                time.sleep(ctx.public_verify_interval)
    raise ReleaseError(f"public asset verification failed: {public_url}")


def step_verify_public_release_assets(ctx: ReleaseContext) -> None:
    ctx.require_version()
    with ctx.timed_step("verify_public_release_assets", global_publish=True):
        ctx.load_release_metadata()
        ctx.verify_notes_snapshot()
        ctx.require_worktree()
        for p in (ctx.zip_path, ctx.dmg_path, ctx.checksum_path):
            ctx.require_file(p)
        ctx.verify_dir.mkdir(parents=True, exist_ok=True)
        payload = _gh_json(ctx, ["release", "view", ctx.version, "--repo", ctx.repository, "--json", "assets"])
        atomic_write_json(ctx.verify_dir / "github-release.json", payload)
        validate_release_assets(payload, ctx.artifact_dir)
        with ThreadPoolExecutor(max_workers=3) as pool:
            futs = [pool.submit(_verify_public_asset_url, ctx, p.name, p.stat().st_size) for p in (ctx.zip_path, ctx.dmg_path, ctx.checksum_path)]
            for fut in futs:
                fut.result()
        ctx.log("public GitHub Release assets verified")


def verify_published_refs(ctx: ReleaseContext, meta: dict[str, str]) -> None:
    pg = ctx.load_publish_git_metadata()
    drefs = ctx.load_draft_refs_metadata()
    ctx.git(
        "fetch", ctx.remote,
        f"+refs/heads/{ctx.dev_branch}:refs/remotes/{ctx.remote}/{ctx.dev_branch}",
        f"+refs/heads/{ctx.main_branch}:refs/remotes/{ctx.remote}/{ctx.main_branch}",
        f"+refs/heads/{ctx.release_branch}:refs/remotes/{ctx.remote}/{ctx.release_branch}",
    )
    rel_head = ctx.resolve_local_ref_or_raise("HEAD", repo=ctx.worktree)
    local_dev = ctx.resolve_local_ref_or_raise(f"refs/heads/{ctx.dev_branch}")
    rem_dev = ctx.resolve_local_ref_or_raise(f"refs/remotes/{ctx.remote}/{ctx.dev_branch}")
    main_head = ctx.resolve_local_ref_or_raise(f"refs/remotes/{ctx.remote}/{ctx.main_branch}")
    temp_head = ctx.resolve_local_ref_or_raise(f"refs/remotes/{ctx.remote}/{ctx.release_branch}")
    l_tag_oid = ctx.resolve_local_ref_or_raise(f"refs/tags/{ctx.version}")
    l_tag_com = ctx.git("rev-list", "-n", "1", ctx.version).stdout.strip()
    r_tag_oid, r_tag_peeled = ctx.remote_tag_oids()
    r_tag_com = r_tag_peeled or r_tag_oid
    exp_main = pg.get("PUBLISH_MAIN_HEAD") or pg.get("PUBLISH_APPCAST_COMMIT", "")

    if rel_head != pg["PUBLISH_APPCAST_COMMIT"]:
        raise ReleaseError("release worktree does not match the saved appcast commit")
    if rem_dev != pg["PUBLISH_INTEGRATION_HEAD"]:
        raise ReleaseError("remote dev does not match publish integration")
    if pg.get("PUBLISH_LOCAL_DEV_UPDATE_MODE") == "pending_manual_ff":
        ctx.log(f"warning: remote refs published; local {ctx.dev_branch} still needs manual ff to {pg['PUBLISH_INTEGRATION_HEAD']}")
    elif local_dev != pg["PUBLISH_INTEGRATION_HEAD"]:
        raise ReleaseError("local dev does not match publish integration")
    if main_head != exp_main:
        raise ReleaseError(f"{ctx.main_branch} does not match expected published commit")
    if ctx.git("merge-base", "--is-ancestor", pg["PUBLISH_APPCAST_COMMIT"], main_head, check=False).returncode != 0:
        raise ReleaseError(f"{ctx.main_branch} does not contain the frozen appcast commit")
    if temp_head != pg["PUBLISH_APPCAST_COMMIT"]:
        raise ReleaseError(f"{ctx.release_branch} does not match the appcast commit")
    if not r_tag_oid:
        raise ReleaseError(f"remote release tag {ctx.version} is missing")
    if r_tag_oid != l_tag_oid:
        raise ReleaseError("remote release tag object differs from local tag")
    if drefs.get("DRAFT_TAG_OID") and r_tag_oid != drefs["DRAFT_TAG_OID"]:
        raise ReleaseError("remote release tag object differs from Draft tag")
    vc = meta["RELEASE_VERSION_COMMIT"]
    if l_tag_com != vc or r_tag_com != vc:
        raise ReleaseError("release tag does not point to the version commit")
    if ctx.git("merge-base", "--is-ancestor", pg["PUBLISH_APPCAST_COMMIT"], pg["PUBLISH_INTEGRATION_HEAD"], check=False).returncode != 0:
        raise ReleaseError("publish integration does not contain the appcast commit")
    if ctx.git("merge-base", "--is-ancestor", main_head, pg["PUBLISH_INTEGRATION_HEAD"], check=False).returncode != 0:
        raise ReleaseError("publish integration does not contain published main commit")


def verify_remote_appcast(ctx: ReleaseContext, meta: dict[str, str]) -> None:
    ctx.verify_dir.mkdir(parents=True, exist_ok=True)
    expected_appcast = ctx.published_appcast_path if ctx.published_appcast_path.is_file() else ctx.appcast_path
    exp_size = str(expected_appcast.stat().st_size)
    exp_pub = ctx.expected_sparkle_public_key()
    prev_beta = ctx.load_channel_transition().get("RELEASE_PREVIOUS_BETA_VERSION", "") if ctx.channel_transition_path.is_file() else ""
    remote_xml = ctx.verify_dir / "remote-appcast.xml"
    url = f"{ctx.appcast_url}?release={ctx.version}"

    for attempt in range(1, ctx.public_verify_attempts + 1):
        res_h = ctx.run(["curl", "--fail", "--silent", "--show-error", "--location", "--head", "--max-time", str(ctx.public_verify_timeout), f"{url}&attempt={attempt}"], check=False)
        res_g = None
        if res_h.returncode == 0:
            try:
                validate_http_headers(res_h.stdout, length=exp_size, content_type="text/plain; charset=utf-8", label="public appcast")
                res_g = ctx.run(["curl", "--fail", "--silent", "--show-error", "--location", "--max-time", str(ctx.public_verify_timeout), f"{url}&attempt={attempt}", "--output", str(remote_xml)], check=False)
            except ReleaseError:
                res_g = None
        if res_g is not None and res_g.returncode == 0:
            try:
                validate_appcast(
                    original=expected_appcast, appcast=remote_xml, archive=ctx.zip_path,
                    version=meta["RELEASE_SAVED_VERSION"], build=meta["RELEASE_SAVED_BUILD"],
                    channel=meta["RELEASE_SAVED_CHANNEL"], release_notes_url=ctx.notes_url,
                    notes_file=ctx.notes_file, download_url=f"{ctx.download_prefix}Easydict.zip",
                    expected_public_key=exp_pub, previous_beta_version=prev_beta,
                    script_dir=ctx.script_dir, env=ctx.env,
                )
                compare_appcast(expected_appcast, remote_xml, meta["RELEASE_SAVED_VERSION"], meta["RELEASE_SAVED_BUILD"])
                return
            except ReleaseError:
                pass
        if attempt < ctx.public_verify_attempts:
            ctx.log("remote appcast is not current yet; retrying")
            if ctx.public_verify_interval > 0:
                time.sleep(ctx.public_verify_interval)
    raise ReleaseError("published appcast did not converge")


def step_verify_remote_release(ctx: ReleaseContext) -> None:
    ctx.require_version()
    with ctx.timed_step("verify_remote_release", global_publish=True):
        meta = ctx.load_release_metadata()
        ctx.verify_notes_snapshot()
        ctx.require_worktree()
        verify_release_state(ctx, expected_draft=False)
        verify_previous_release_promoted(ctx)
        verify_published_refs(ctx, meta)
        verify_remote_appcast(ctx, meta)
        remote_sum = ctx.verify_dir / "remote-SHA256SUMS.txt"
        ctx.run(["gh", "release", "download", ctx.version, "--repo", ctx.repository, "--pattern", "SHA256SUMS.txt", "--output", str(remote_sum), "--clobber"])
        if remote_sum.read_bytes() != ctx.checksum_path.read_bytes():
            raise ReleaseError("published checksum file differs from the local file")
        clear_active_publication(ctx.source_root, ctx.version, env_map=ctx.env)
        ctx.log("published release, refs, assets, and appcast verified")
