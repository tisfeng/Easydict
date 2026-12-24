"""Promote immutable release assets without building, signing or moving a tag."""
from __future__ import annotations

import hashlib
import json
import plistlib
from pathlib import Path
import secrets
import shutil
import tempfile
import time
import zipfile

from . import git_appcast as feed, github, notes
from .core import (CHANGELOG_DIR, VERSION_RE, ReleaseContext, ReleaseError, atomic_write_json, file_lock, now_iso8601,
                   read_json_object, require_idle_publication, resolve_lock_root, version_is_greater)


def stable_feed(path: Path, version: str) -> str:
    items = feed.items_by_key(feed.parse_appcast(path))
    matches = [build for v, build in items if v == version]
    if len(matches) != 1 or next(iter(items))[0] != version or any(VERSION_RE.fullmatch(v) and version_is_greater(v, version) for v, _ in items):
        raise ReleaseError("only the newest unique appcast release can be promoted")
    build = matches[0]
    if items[version, build].find(feed.sparkle_tag("channel")) is not None:
        feed.promote_previous_beta(path, version, build, version)
    return build


def _identity(ctx: ReleaseContext, snap: dict) -> dict:
    if (not snap.get("databaseId") or snap.get("tagName") != ctx.version or snap.get("name") != ctx.version
            or snap.get("isDraft") is not False or not isinstance(snap.get("isPrerelease"), bool)
            or snap.get("url") != ctx.notes_url):
        raise ReleaseError("expected an existing public release")
    return {k: snap[k] for k in ("databaseId", "tagName", "url")} | {
        "body_sha256": hashlib.sha256(snap["body"].encode()).hexdigest(),
        "assets": sorted([a["id"], a["name"], a["size"], a["digest"], a["state"], a["contentType"]] for a in snap["assets"])
    }


def mark_stable(ctx: ReleaseContext, snap: dict) -> None:
    """Only mutate channel flags on the same release, then verify its identity."""
    frozen = _identity(ctx, snap)
    current = github.fetch_release_snapshot(ctx)
    if _identity(ctx, current) != frozen:
        raise ReleaseError("release changed before promotion")
    api = f"repos/{ctx.repository}/releases"
    if current["isPrerelease"] or not is_latest(ctx, current):
        ctx.run(["gh", "api", "--method", "PATCH", f"{api}/{current['databaseId']}",
                 "-F", "prerelease=false", "-f", "make_latest=true"])
    post = github.fetch_release_snapshot(ctx)
    if _identity(ctx, post) != frozen or post["isPrerelease"] or not is_latest(ctx, post):
        raise ReleaseError("GitHub stable release verification failed")


def is_latest(ctx: ReleaseContext, snap: dict) -> bool:
    latest = json.loads(ctx.run(["gh", "api", f"repos/{ctx.repository}/releases/latest"]).stdout)
    return latest["id"] == snap["databaseId"]


def _refs(ctx: ReleaseContext) -> dict:
    tag = f"refs/tags/{ctx.version}"
    names = [f"refs/heads/{ctx.main_branch}", f"refs/heads/{ctx.dev_branch}", tag, tag + "^{}"]
    refs = ctx.remote_refs(*names)
    if not all(refs.get(n) for n in names):
        raise ReleaseError("missing branch or annotated release tag")
    return refs


def _latest_only(ctx: ReleaseContext, *, stable_only: bool = False) -> None:
    releases = json.loads(ctx.run(["gh", "api", "--paginate", "--slurp",
                                   f"repos/{ctx.repository}/releases?per_page=100"]).stdout)
    for page in releases:
        for rel in page:
            if rel["draft"] or (stable_only and rel["prerelease"]):
                continue
            if VERSION_RE.fullmatch(rel["tag_name"]) and version_is_greater(rel["tag_name"], ctx.version):
                raise ReleaseError(f"newer release exists: {rel['tag_name']}")


def _verify_public(ctx: ReleaseContext, expected: bytes, *, wait: bool) -> None:
    deadline = time.monotonic() + (360 if wait else 0)
    while True:
        result = ctx.run(["curl", "-fsSL", "--max-time", "30", ctx.appcast_url], check=False)
        if not result.returncode and result.stdout.encode() == expected:
            return
        if time.monotonic() >= deadline:
            raise ReleaseError("public Sparkle feed has not converged; retry after cache refresh")
        time.sleep(10)


def _assets(ctx: ReleaseContext, snap: dict, folder: Path) -> None:
    identity = _identity(ctx, snap)
    key = hashlib.sha256(json.dumps([identity["databaseId"], identity["assets"]]).encode()).hexdigest()
    cache = ctx.release_dir / "promotion-assets" / key
    names = [name for name, _ in github.EXPECTED_ASSETS]
    if cache.is_symlink() or cache.parent.is_symlink():
        raise ReleaseError("invalid promotion cache path")
    if cache.is_dir():
        try:
            for name in names:
                if (cache / name).is_symlink() or not (cache / name).is_file():
                    raise ReleaseError("invalid promotion cache")
                shutil.copyfile(cache / name, folder / name)
            github.validate_release_assets(snap, folder)
            return
        except (OSError, ReleaseError):
            for name in names:
                (folder / name).unlink(missing_ok=True)
    with tempfile.TemporaryDirectory(dir=folder) as tmp:
        ctx.run(["gh", "release", "download", ctx.version, "--repo", ctx.repository, "--dir", tmp])
        github.validate_release_assets(snap, Path(tmp))
        cache.mkdir(parents=True, exist_ok=True)
        for name in names:
            asset = Path(tmp) / name
            shutil.copyfile(asset, folder / name)
            asset.replace(cache / name)


def _prepare(ctx: ReleaseContext, refs: dict, snap: dict, folder: Path, *, previous: bool = False) -> tuple[bytes, bytes, str]:
    tag = f"refs/tags/{ctx.version}"
    heads = [oid for ref, oid in refs.items() if ref.startswith("refs/heads/")]
    for oid in heads + [refs[tag]]:
        if ctx.git("cat-file", "-e", oid, check=False).returncode:
            ctx.git("fetch", "--no-tags", "--no-write-fetch-head", ctx.remote, oid)
    local_tag = ctx.resolve_local_ref(tag)
    if (local_tag and local_tag != refs[tag]) or ctx.git("rev-parse", refs[tag] + "^{}").stdout.strip() != refs[tag + "^{}"]:
        raise ReleaseError("local and remote tags differ")
    changelog = folder / f"{ctx.version}.md"
    original, candidate = folder / "original.xml", folder / "candidate.xml"
    for oid in heads:
        ctx.verify_appcast_file_mode(oid)
        if not ctx.is_ancestor(refs[tag + "^{}"], oid):
            raise ReleaseError("release tag not in branch history")
        changelog.write_text(ctx.git("show", f"{oid}:{CHANGELOG_DIR}/{ctx.version}.md").stdout, encoding="utf-8")
        notes.verify_release(changelog, ctx.version, snap)
        raw = ctx.git("show", f"{oid}:appcast.xml").stdout.encode()
        if original.exists() and raw != original.read_bytes():
            raise ReleaseError("main/dev appcasts differ")
        original.write_bytes(raw)
    candidate.write_bytes(original.read_bytes())
    if previous:
        matches = [b for v, b in feed.items_by_key(feed.parse_appcast(candidate)) if v == ctx.version]
        if len(matches) != 1:
            raise ReleaseError("missing or ambiguous previous release in feed")
        build = matches[0]
    else:
        build = stable_feed(candidate, ctx.version)
    _assets(ctx, snap, folder)
    expected = {f"{hashlib.sha256((folder / name).read_bytes()).hexdigest()}  {name}"
                for name in ("Easydict.zip", "Easydict.dmg")}
    if set((folder / "SHA256SUMS.txt").read_text().splitlines()) != expected:
        raise ReleaseError("published checksums do not match downloads")
    archive = folder / "Easydict.zip"
    with zipfile.ZipFile(archive) as z:
        info = plistlib.loads(z.read("Easydict.app/Contents/Info.plist"))
    if (info["CFBundleShortVersionString"], info["CFBundleVersion"], info["SUFeedURL"]) != (ctx.version, build, ctx.appcast_url):
        raise ReleaseError("archive version, build or feed URL mismatch")
    key = plistlib.loads(ctx.git("show", f"{refs[tag]}:Easydict/App/Info.plist").stdout.encode())["SUPublicEDKey"]
    item = feed.items_by_key(feed.parse_appcast(candidate))[ctx.version, build]
    feed.validate_item(item, version=ctx.version, channel="stable", archive=archive,
                       release_notes_url=ctx.notes_url, notes_file=changelog,
                       download_url=ctx.download_prefix + archive.name, expected_public_key=key, env=ctx.env)
    return original.read_bytes(), candidate.read_bytes(), build


def promote_previous(ctx: ReleaseContext, expected_feed: bytes, run_id: str) -> dict:
    """The new Beta already published the feed. Validate the older stable entry before PATCH."""
    ctx.require_version()
    ctx.validate_remote_urls()
    started = time.monotonic()
    refs = _refs(ctx)
    snap = github.fetch_release_snapshot(ctx)
    _identity(ctx, snap)
    ctx.release_dir.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=ctx.release_dir) as td:
        _, stable, _ = _prepare(ctx, refs, snap, Path(td), previous=True)
    if stable != expected_feed:
        raise ReleaseError("published feed drift before automatic promotion")
    _verify_public(ctx, stable, wait=True)
    _latest_only(ctx, stable_only=True)
    if _refs(ctx) != refs:
        raise ReleaseError("previous release refs changed")
    mark_stable(ctx, snap)
    counts = github._followup(ctx, run_id, promotion_ref=refs[f"refs/tags/{ctx.version}^{{}}"], dry_run=False)
    ctx.log(f"promoted {ctx.version} to Latest; assets and feed verified in {time.monotonic() - started:.2f}s including follow-up")
    return counts


def promote(ctx: ReleaseContext, *, dry_run: bool, run_id: str | None = None) -> None:
    ctx.require_version()
    ctx.validate_remote_urls()
    started = time.monotonic()
    version = ctx.version
    locks = resolve_lock_root(ctx.source_root, ctx.env)
    rid = run_id or f"promote-{version}-{secrets.token_hex(6)}"
    record = ctx.release_root / "runs" / f"{rid}.json"
    with file_lock(locks, version), file_lock(locks, "publish-global"):
        require_idle_publication(locks)
        _latest_only(ctx)
        refs = _refs(ctx)
        snap = github.fetch_release_snapshot(ctx)
        identity = _identity(ctx, snap)
        ctx.release_dir.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=ctx.release_dir) as td:
            old, stable, build = _prepare(ctx, refs, snap, Path(td))
        latest = is_latest(ctx, snap)
        job = {"workflow": "promote", "run_id": rid, "version": version, "repository": ctx.repository,
               "identity": identity, "before": refs, "after": refs.copy()}
        if run_id:
            saved = read_json_object(record)
            if (any(job[k] != saved[k] for k in ("workflow", "run_id", "version", "repository", "identity"))
                    or refs not in (saved["before"], saved["after"])):
                raise ReleaseError("promotion checkpoint drift")
        if not dry_run:
            ctx.log(f"resume {rid}")
            if old != stable:
                for ref, oid in refs.items():
                    if ref.startswith("refs/heads/"):
                        job["after"][ref] = notes._commit_appcast_plumbing(
                            ctx.source_root, oid, stable, f"build(release): promote {version} to stable in appcast")
            atomic_write_json(record, job)
            _latest_only(ctx)
            if _refs(ctx) != refs or _identity(ctx, github.fetch_release_snapshot(ctx)) != identity:
                raise ReleaseError("remote changed during promotion")
            if old != stable:
                branches = [r for r in refs if r.startswith("refs/heads/")]
                result = ctx.git("-c", "push.followTags=false", "push", "--atomic",
                                 *(f"--force-with-lease={r}:{refs[r]}" for r in branches), ctx.remote,
                                 *(f"{job['after'][r]}:{r}" for r in branches))
                ctx.log(result.stderr.strip())
                if _refs(ctx) != job["after"]:
                    raise ReleaseError("promotion ref verification failed")
            mark_stable(ctx, snap)
        _verify_public(ctx, old if dry_run else stable, wait=not dry_run)
        if _refs(ctx) != job["after"] or _identity(ctx, github.fetch_release_snapshot(ctx)) != identity:
            raise ReleaseError("promotion changed during public verification")
        print(json.dumps({"version": version, "build": build, "dry_run": dry_run,
                          "changes": {"appcast": old != stable, "prerelease": snap["isPrerelease"], "latest": not latest},
                          "assets_verified": True, "public_feed_verified": True}, indent=2), flush=True)
        if not dry_run and not is_latest(ctx, snap):
            raise ReleaseError("Latest changed during propagation")
        counts = github._followup(ctx, rid, promotion_ref=refs[f"refs/tags/{version}^{{}}"], dry_run=dry_run)
        receipt = {"run_id": rid, "version": version, "completed_at": now_iso8601(),
                   "seconds": round(time.monotonic() - started, 2), "notifications": counts}
        print(json.dumps(receipt, ensure_ascii=False))
        if not dry_run:
            atomic_write_json(ctx.release_root / "completion" / f"{rid}.json", receipt)
            record.unlink()
