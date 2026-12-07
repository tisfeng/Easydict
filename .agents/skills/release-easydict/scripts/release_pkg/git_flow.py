"""Git branch synchronization, isolated worktrees, draft/publish ref updates, and replacement cleanup."""

from __future__ import annotations

import os
from datetime import datetime, timezone
from pathlib import Path
import shutil
import tempfile
from typing import Any

from .appcast import validate_appcast
from .core import HEX40_RE, ReleaseContext, ReleaseError, atomic_write_env, atomic_write_json, read_env_file
from .locks import check_active_publication
from .manifest import read_attempt_id


def _remote_tracking_ref(ctx: ReleaseContext, branch: str) -> str:
    return f"refs/remotes/{ctx.remote}/{branch}"


def _fetch_refs(ctx: ReleaseContext, *branches: str, label: str = "refs") -> None:
    if not branches:
        return
    ctx.log(f"fetching {label} for {', '.join(branches)}")
    refspecs = [f"+refs/heads/{b}:{_remote_tracking_ref(ctx, b)}" for b in branches]
    ctx.git("fetch", "--no-tags", "--prune", ctx.remote, *refspecs)


def _checked_out_worktree_for_branch(ctx: ReleaseContext, branch: str) -> Path | None:
    target = f"refs/heads/{branch}"
    dirs = ctx._resolve_git_dirs(ctx.source_root)
    if dirs is not None:
        _, common = dirs
        try:
            if (common / "HEAD").read_text(encoding="utf-8").strip() == f"ref: {target}":
                return common.parent.resolve()
        except OSError:
            pass
        wt_root = common / "worktrees"
        if wt_root.is_dir():
            for entry in wt_root.iterdir():
                try:
                    if (entry / "HEAD").read_text(encoding="utf-8").strip() == f"ref: {target}":
                        p = Path((entry / "gitdir").read_text(encoding="utf-8").strip())
                        return (p.parent if p.name == ".git" else p).resolve()
                except OSError:
                    continue
        return None
    cur_path: str | None = None
    for line in ctx.git("worktree", "list", "--porcelain").stdout.splitlines():
        if line.startswith("worktree "):
            cur_path = line[9:]
        elif line == f"branch {target}" and cur_path:
            return Path(cur_path)
        elif not line.strip():
            cur_path = None
    return None


def _require_clean_registered(ctx: ReleaseContext, path: Path, label: str) -> None:
    if not ctx.worktree_is_registered(path):
        raise ReleaseError(f"{label} is not a registered Git worktree: {path}")
    if not ctx.git_no_in_progress_ops(path):
        raise ReleaseError(f"{label} has an in-progress Git operation: {path}")
    if not ctx.git_clean(path):
        raise ReleaseError(f"{label} has uncommitted changes: {path}")


def _merge_into_worktree(ctx: ReleaseContext, worktree: Path, target: str, label: str) -> None:
    head = ctx.resolve_local_ref_or_raise("HEAD", repo=worktree)
    target_oid = target if HEX40_RE.fullmatch(target) else ctx.resolve_local_ref_or_raise(f"{target}^{{commit}}", repo=worktree)
    if head == target_oid or ctx.is_ancestor(target_oid, head, repo=worktree):
        ctx.log(f"{label} is already contained in {worktree.name} ({worktree})")
        return
    if ctx.is_ancestor(head, target_oid, repo=worktree):
        ctx.git("merge", "--ff-only", target_oid, repo=worktree)
        ctx.log(f"{worktree.name} fast-forwarded to {label}")
        return
    res = ctx.git("merge", "--no-ff", "--no-edit", "-m", f"Merge {label} into Easydict release integration", target_oid, repo=worktree, check=False)
    if res.returncode != 0:
        raise ReleaseError(f"merge conflict integrating {label} in {worktree}: resolve the conflict and commit in {worktree}")


def _verify_dev_checkout_ready(ctx: ReleaseContext, expected_dev: str) -> None:
    checkout = _checked_out_worktree_for_branch(ctx, ctx.dev_branch)
    if checkout is None:
        return
    if ctx.resolve_local_ref_or_raise("HEAD", repo=checkout) != expected_dev:
        raise ReleaseError(f"checked-out local {ctx.dev_branch} does not match refs/heads/{ctx.dev_branch}")
    if not ctx.git_no_in_progress_ops(checkout):
        raise ReleaseError(f"local {ctx.dev_branch} checkout has an in-progress Git operation: {checkout}")
    if not ctx.git_clean(checkout):
        raise ReleaseError(f"local {ctx.dev_branch} checkout must be clean before Publish: {checkout}")


def _guarded_ff_local_dev(ctx: ReleaseContext, target_head: str, expected_base: str | None = None, *, warn_only: bool = True) -> str:
    local_ref = f"refs/heads/{ctx.dev_branch}"
    cur = ctx.resolve_local_ref_or_raise(local_ref)
    if cur == target_head:
        return "already-at-target"
    if expected_base and cur != expected_base:
        msg = f"local {ctx.dev_branch} moved after preflight; fast-forward local {ctx.dev_branch} manually to {target_head}"
        if warn_only:
            ctx.error(msg)
            return "pending_manual_ff"
        raise ReleaseError(msg)
    if not ctx.is_ancestor(cur, target_head):
        msg = f"local {ctx.dev_branch} cannot fast-forward to {target_head}; reconcile locally"
        if warn_only:
            ctx.error(msg)
            return "pending_manual_ff"
        raise ReleaseError(msg)
    checkout = _checked_out_worktree_for_branch(ctx, ctx.dev_branch)
    if checkout is None:
        ctx.git("update-ref", local_ref, target_head, cur)
        return "update-ref"
    if (
        ctx.resolve_local_ref_or_raise("HEAD", repo=checkout) != cur
        or not ctx.git_no_in_progress_ops(checkout)
        or not ctx.git_clean(checkout)
    ):
        msg = f"remote sync succeeded, but local branch fast-forward needs manual update; rerun or ff locally (merge --ff-only {target_head} in {checkout})"
        if warn_only:
            print(f"warning: {msg}", flush=True)
            return "pending_manual_ff"
        raise ReleaseError(msg)
    ctx.git("merge", "--ff-only", target_head, repo=checkout)
    return "checked-out-fast-forward"


def _verify_remote_tag_matches_draft(
    ctx: ReleaseContext, expected_tag_oid: str, expected_commit: str, failure_ctx: str,
    *, tag_oids: tuple[str, str] | None = None,
) -> None:
    obj_oid, peeled_oid = tag_oids if tag_oids is not None else ctx.remote_tag_oids()
    effective = peeled_oid or obj_oid
    if not obj_oid:
        raise ReleaseError(f"remote Tag {ctx.version} is missing ({failure_ctx})")
    if obj_oid != expected_tag_oid:
        raise ReleaseError(f"remote Tag object identity does not match Draft ({failure_ctx})")
    if effective != expected_commit:
        raise ReleaseError(f"remote Tag commit does not match Draft ({failure_ctx})")


def _validate_appcast_blob(ctx: ReleaseContext, candidate_path: Path, orig_path: Path) -> None:
    meta = ctx.load_release_metadata()
    expected_key = ctx.expected_sparkle_public_key()
    prev_beta = ""
    if ctx.channel == "beta" and ctx.channel_transition_path.is_file():
        prev_beta = ctx.load_channel_transition().get("RELEASE_PREVIOUS_BETA_VERSION", "")
    validate_appcast(
        original=orig_path,
        appcast=candidate_path,
        archive=ctx.zip_path,
        version=ctx.version,
        build=meta["RELEASE_SAVED_BUILD"],
        channel=ctx.channel,
        release_notes_url=ctx.notes_url,
        notes_file=ctx.notes_file,
        download_url=f"{ctx.download_prefix}Easydict.zip",
        expected_public_key=expected_key,
        previous_beta_version=prev_beta,
        script_dir=ctx.script_dir,
        env=ctx.env,
    )


def _archive_entry_into_backup(src: Path, dst: Path) -> None:
    if not src.exists() and not src.is_symlink():
        return
    if src.is_symlink():
        raise ReleaseError(f"refusing symlinked release entry during archival: {src}")
    dst.parent.mkdir(parents=True, exist_ok=True)
    if src.is_dir():
        if dst.exists():
            shutil.rmtree(dst)
        shutil.move(str(src), str(dst))
    else:
        if dst.exists():
            dst.unlink()
        shutil.move(str(src), str(dst))


# MARK: - Replacement State Archive & Cleanup


def step_archive_replaced_local_state(ctx: ReleaseContext) -> None:
    ctx.require_version()
    if not ctx.is_replacement:
        return
    with ctx.timed_step("archive_replaced_local_state"):
        ctx.load_replacement_metadata()
        if ctx.replacement_is_complete("local-archived"):
            ctx.log("replaced local release state already archived")
            return
        if not ctx.git_no_in_progress_ops(ctx.source_root):
            raise ReleaseError(f"source repo has an in-progress Git operation: {ctx.source_root}")

        backup = ctx.replacement_backup_dir
        backup.mkdir(parents=True, exist_ok=True)
        if ctx.replacement_archive_path.is_file():
            arch = read_env_file(ctx.replacement_archive_path, error_type=ReleaseError)
            if arch.get("REPLACEMENT_ARCHIVE_VERSION") != ctx.version or not str(arch.get("REPLACEMENT_ARCHIVED_BRANCH", "")).startswith(f"release/replaced-{ctx.version}-"):
                raise ReleaseError("replacement archive metadata is invalid")
            backup_branch = arch["REPLACEMENT_ARCHIVED_BRANCH"]
        else:
            ts = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
            backup_branch = f"release/replaced-{ctx.version}-{ts}-{os.getpid()}"
            atomic_write_env(ctx.replacement_archive_path, {"REPLACEMENT_ARCHIVE_VERSION": ctx.version, "REPLACEMENT_ARCHIVED_BRANCH": backup_branch})

        # Archive registered worktrees under release_dir via git worktree move (detaching old release branch if needed)
        wt_pairs = (("worktree", ctx.worktree), ("dev-sync", ctx.dev_sync_worktree), ("publish-integration", ctx.publish_integration_worktree), ("publish-main-integration", ctx.publish_main_integration_worktree))
        for name, wt_path in wt_pairs:
            if not wt_path.exists():
                continue
            if ctx.worktree_is_registered(wt_path):
                _require_clean_registered(ctx, wt_path, f"replaced {name} worktree")
                br = ctx.git("branch", "--show-current", repo=wt_path, check=False).stdout.strip()
                if br == ctx.release_branch:
                    ctx.git("checkout", "--detach", "HEAD", repo=wt_path)
                elif br:
                    raise ReleaseError(f"replaced {name} worktree is attached to unexpected branch: {br}")
                dst_wt = backup / name
                if dst_wt.exists():
                    shutil.rmtree(dst_wt)
                ctx.git("worktree", "move", str(wt_path), str(dst_wt))
            else:
                _archive_entry_into_backup(wt_path, backup / name)

        if ctx.resolve_local_ref(f"refs/heads/{ctx.release_branch}") is not None:
            ctx.git("branch", "-m", ctx.release_branch, backup_branch)
        elif ctx.resolve_local_ref(f"refs/heads/{backup_branch}") is None:
            raise ReleaseError(f"replacement archive branch is missing: {backup_branch}")

        for name in ("state", "artifacts", "appcast", "export", "notary", "verify", "Easydict.xcarchive", "Easydict-notarization.zip"):
            _archive_entry_into_backup(ctx.release_dir / name, backup / name)

        for ref in [ln.strip() for ln in ctx.git("for-each-ref", "--format=%(refname)", f"refs/easydict-release/{ctx.version}").stdout.splitlines() if ln.strip()]:
            ctx.git("update-ref", "-d", ref)

        ctx.ensure_layout()
        ctx.mark_replacement_complete("local-archived")
        ctx.log(f"archived replaced local state into {backup}")


def step_cleanup_draft_replacement(ctx: ReleaseContext) -> None:
    ctx.require_version()
    if not ctx.is_replacement:
        return
    with ctx.timed_step("cleanup_draft_replacement"):
        if not ctx.replacement_dir.exists():
            return
        for marker in ("refs-replaced", "draft-deleted", "new-draft-created"):
            if not ctx.replacement_is_complete(marker):
                raise ReleaseError(f"refusing replacement cleanup before {marker} completes")

        for wt_name in ("worktree", "dev-sync", "publish-integration", "publish-main-integration"):
            wt = ctx.replacement_backup_dir / wt_name
            if wt.exists() and ctx.worktree_is_registered(wt):
                _require_clean_registered(ctx, wt, f"replacement backup {wt_name}")
                ctx.git("-c", "status.showUntrackedFiles=all", "worktree", "remove", str(wt))

        if ctx.replacement_archive_path.is_file():
            arch = read_env_file(ctx.replacement_archive_path, error_type=ReleaseError)
            if arch.get("REPLACEMENT_ARCHIVE_VERSION") != ctx.version or not str(arch.get("REPLACEMENT_ARCHIVED_BRANCH", "")).startswith(f"release/replaced-{ctx.version}-"):
                raise ReleaseError("replacement archive branch record is invalid")
            archived_br = arch["REPLACEMENT_ARCHIVED_BRANCH"]
            if ctx.resolve_local_ref(f"refs/heads/{archived_br}") is not None:
                ctx.git("branch", "-D", archived_br)

        shutil.rmtree(ctx.replacement_dir)
        ctx.log("cleaned temporary draft replacement backup and branches")


# MARK: - Local Dev Sync & Release Worktree


def step_sync_local_dev(ctx: ReleaseContext) -> None:
    ctx.require_version()
    with ctx.timed_step("sync_local_dev"):
        ctx.ensure_layout()
        ctx.validate_remote_urls()
        check_active_publication(ctx.source_root, ctx.version, env_map=ctx.env)
        if not ctx.git_no_in_progress_ops(ctx.source_root):
            raise ReleaseError(f"source repo has an in-progress Git operation: {ctx.source_root}")

        _fetch_refs(ctx, ctx.dev_branch, ctx.main_branch, label="dev and main")
        local_ref = f"refs/heads/{ctx.dev_branch}"
        local_dev = ctx.resolve_local_ref(local_ref)
        if local_dev is None:
            raise ReleaseError(f"local branch not found: {ctx.dev_branch}")
        remote_dev = ctx.resolve_local_ref_or_raise(_remote_tracking_ref(ctx, ctx.dev_branch))
        remote_main = ctx.resolve_local_ref_or_raise(_remote_tracking_ref(ctx, ctx.main_branch))
        if not ctx.is_ancestor(remote_main, remote_dev):
            raise ReleaseError(f"{ctx.remote}/{ctx.dev_branch} does not contain {ctx.remote}/{ctx.main_branch}; reconcile remote branches first")

        attempt_id = read_attempt_id(ctx.release_root, ctx.version) or ctx.env.get("RELEASE_ATTEMPT_ID") or "manual"
        dev_sync = ctx.dev_sync_worktree

        # Resume path if dev-sync already registered (e.g. user resolved conflict and committed).
        if dev_sync.exists():
            if not ctx.worktree_is_registered(dev_sync):
                raise ReleaseError(f"unregistered path blocks dev-sync worktree: {dev_sync}")
            if not ctx.git_no_in_progress_ops(dev_sync) or not ctx.git_clean(dev_sync):
                raise ReleaseError(f"dev-sync worktree has unresolved conflicts or uncommitted changes; resolve the conflict and commit in {dev_sync}")
        else:
            start = remote_dev if ctx.is_ancestor(local_dev, remote_dev) else local_dev
            ctx.git("worktree", "add", "--detach", str(dev_sync), start)

        _merge_into_worktree(ctx, dev_sync, local_dev, f"local {ctx.dev_branch}")
        _merge_into_worktree(ctx, dev_sync, remote_dev, f"{ctx.remote}/{ctx.dev_branch}")
        _merge_into_worktree(ctx, dev_sync, remote_main, f"{ctx.remote}/{ctx.main_branch}")
        _require_clean_registered(ctx, dev_sync, "dev-sync worktree")

        sync_head = ctx.resolve_local_ref_or_raise("HEAD", repo=dev_sync)
        if not ctx.is_ancestor(local_dev, sync_head):
            raise ReleaseError(f"dev-sync head does not contain local {ctx.dev_branch}")
        if not ctx.is_ancestor(remote_dev, sync_head):
            raise ReleaseError(f"dev-sync head does not contain {ctx.remote}/{ctx.dev_branch}")

        ctx.git("update-ref", f"refs/easydict-release/{ctx.version}/source", sync_head)
        local_update = _guarded_ff_local_dev(ctx, sync_head, expected_base=local_dev, warn_only=True)
        ctx.write_source_metadata(sync_head, remote_dev, remote_main, attempt_id=attempt_id, local_base=local_dev)
        atomic_write_env(ctx.dev_sync_metadata_path, {
            "DEV_SYNC_VERSION": ctx.version, "DEV_SYNC_SOURCE_COMMIT": sync_head, "DEV_SYNC_LOCAL_BASE": local_dev,
            "DEV_SYNC_REMOTE_DEV": remote_dev, "DEV_SYNC_REMOTE_MAIN": remote_main, "DEV_SYNC_ATTEMPT_ID": attempt_id, "DEV_SYNC_LOCAL_UPDATE": local_update,
        })
        ctx.log(f"synchronized release source baseline @ {sync_head} (local {ctx.dev_branch}: {local_update})")


def step_prepare_release_worktree(ctx: ReleaseContext) -> None:
    ctx.require_version()
    with ctx.timed_step("prepare_release_worktree"):
        ctx.ensure_layout()
        src_meta = ctx.load_source_metadata()
        source_commit = src_meta["RELEASE_SOURCE_COMMIT"]
        wt = ctx.worktree
        branch_ref = f"refs/heads/{ctx.release_branch}"

        if wt.exists():
            _require_clean_registered(ctx, wt, "release worktree")
            cur_branch = ctx.git("branch", "--show-current", repo=wt).stdout.strip()
            if cur_branch != ctx.release_branch:
                raise ReleaseError(f"release worktree is on branch {cur_branch!r}, expected {ctx.release_branch!r}")
            if not ctx.is_ancestor(source_commit, ctx.resolve_local_ref_or_raise("HEAD", repo=wt), repo=wt):
                raise ReleaseError("release worktree does not contain synced source commit")
        else:
            existing_oid = ctx.resolve_local_ref(branch_ref)
            if existing_oid is not None:
                if not ctx.is_ancestor(source_commit, existing_oid):
                    raise ReleaseError(f"existing branch {ctx.release_branch} does not contain synced source commit")
                ctx.git("worktree", "add", str(wt), ctx.release_branch)
            else:
                ctx.git("worktree", "add", "-b", ctx.release_branch, str(wt), source_commit)

        # Snapshot release notes from inside frozen release worktree
        notes_rel = f"changelog/{ctx.version}.md"
        if not ctx.notes_file.is_file():
            raise ReleaseError(f"release notes file not found in release worktree: {ctx.notes_file}")
        if ctx.git("ls-files", "--error-unmatch", "--", notes_rel, repo=wt, check=False).returncode != 0:
            raise ReleaseError(f"release notes must be tracked on {ctx.dev_branch} before releasing: {notes_rel}")
        from . import notes_sync
        if ctx.notes_metadata_path.is_file():
            ctx.verify_notes_snapshot()
        else:
            atomic_write_json(ctx.notes_metadata_path, notes_sync.notes_metadata(ctx.notes_file, ctx.version))
            ctx.verify_notes_snapshot()

        if ctx.dev_sync_worktree.exists() and ctx.worktree_is_registered(ctx.dev_sync_worktree):
            _require_clean_registered(ctx, ctx.dev_sync_worktree, "dev-sync worktree")
            ctx.git("-c", "status.showUntrackedFiles=all", "worktree", "remove", str(ctx.dev_sync_worktree))

        ctx.log(f"prepared isolated release worktree @ {wt}")


# MARK: - Draft Push & Tagging


def _ensure_local_annotated_tag(ctx: ReleaseContext, version_commit: str, *, force: bool = False) -> str:
    tag_ref = f"refs/tags/{ctx.version}"
    existing = ctx.resolve_local_ref(tag_ref)
    if existing is not None:
        peeled = ctx.git("rev-parse", f"{tag_ref}^{{commit}}").stdout.strip()
        is_annotated = ctx.git("cat-file", "-t", tag_ref, check=False).stdout.strip() == "tag"
        if peeled == version_commit and is_annotated:
            return existing
        if not force:
            raise ReleaseError(f"local tag {ctx.version} points to {peeled}, expected {version_commit}")
    args = ["tag", "-a"]
    if force:
        args.append("-f")
    args.extend([ctx.version, version_commit, "-m", f"Release {ctx.version}"])
    ctx.git(*args, repo=ctx.worktree)
    return ctx.resolve_local_ref_or_raise(tag_ref)


def push_replacement_refs(ctx: ReleaseContext) -> None:
    ctx.require_version()
    ctx.validate_remote_urls()
    meta = ctx.load_release_metadata()
    rep = ctx.load_replacement_metadata()
    ctx.verify_notes_snapshot()

    vc = meta["RELEASE_VERSION_COMMIT"]
    appcast_commit = ctx.resolve_local_ref_or_raise("HEAD", repo=ctx.worktree)
    if not ctx.is_ancestor(vc, appcast_commit):
        raise ReleaseError("replacement appcast commit does not contain version commit")
    if ctx.git("ls-tree", "HEAD", "--", "appcast.xml", repo=ctx.worktree, check=False).returncode == 0:
        ctx.verify_appcast_file_mode(appcast_commit, "replacement appcast commit")

    tag_r, tag_p, rel_r = f"refs/tags/{ctx.version}", f"refs/tags/{ctx.version}^{{}}", f"refs/heads/{ctx.release_branch}"
    r_map = ctx.remote_refs(tag_r, tag_p, rel_r)
    remote_tag_obj, remote_tag_peel, remote_rel_oid = r_map.get(tag_r, ""), r_map.get(tag_p, ""), r_map.get(rel_r, "")

    local_tag_ref = f"refs/tags/{ctx.version}"
    existing_local = ctx.resolve_local_ref(local_tag_ref)
    if existing_local is not None:
        local_peeled = ctx.git("rev-parse", f"{local_tag_ref}^{{commit}}").stdout.strip()
        local_ann = ctx.git("cat-file", "-t", local_tag_ref, check=False).stdout.strip() == "tag"
        if (
            local_ann and local_peeled == vc
            and remote_rel_oid == appcast_commit
            and remote_tag_obj == existing_local
            and (remote_tag_peel or remote_tag_obj) == vc
        ):
            ctx.write_draft_refs_metadata(vc, appcast_commit, existing_local)
            ctx.mark_replacement_complete("refs-replaced")
            ctx.log("replacement Git refs already match new Draft")
            return
        if not (local_ann and local_peeled == vc) and existing_local != rep["REPLACEMENT_OLD_TAG_OID"]:
            raise ReleaseError(f"local tag {ctx.version} changed independently during replacement ({existing_local})")

    old_tag_oid = rep["REPLACEMENT_OLD_TAG_OID"]
    old_rel_oid = rep["REPLACEMENT_OLD_RELEASE_BRANCH_OID"]
    if remote_tag_obj != old_tag_oid:
        raise ReleaseError(f"remote Tag {ctx.version} changed externally or disappeared (expected {old_tag_oid}, got {remote_tag_obj or 'missing'})")
    expected_tag_lease = old_tag_oid
    if old_rel_oid == "missing":
        if remote_rel_oid:
            raise ReleaseError(f"remote {ctx.release_branch} appeared unexpectedly ({remote_rel_oid})")
        expected_rel_lease = ""
    else:
        if remote_rel_oid != old_rel_oid:
            raise ReleaseError(f"remote {ctx.release_branch} changed externally or disappeared (expected {old_rel_oid}, got {remote_rel_oid or 'missing'})")
        expected_rel_lease = old_rel_oid
    tag_oid = _ensure_local_annotated_tag(ctx, vc, force=True)

    push_args = ["-c", "push.followTags=false", "push", "--atomic"]
    push_args.append(f"--force-with-lease=refs/heads/{ctx.release_branch}:{expected_rel_lease}")
    push_args.append(f"--force-with-lease=refs/tags/{ctx.version}:{expected_tag_lease}")
    push_args.extend([ctx.remote, f"{appcast_commit}:refs/heads/{ctx.release_branch}", f"{tag_oid}:refs/tags/{ctx.version}"])
    ctx.git(*push_args, repo=ctx.source_root)

    post = ctx.remote_refs(tag_r, tag_p, rel_r)
    _verify_remote_tag_matches_draft(ctx, tag_oid, vc, "post replacement push", tag_oids=(post.get(tag_r, ""), post.get(tag_p, "")))
    if post.get(rel_r, "") != appcast_commit:
        raise ReleaseError(f"remote {ctx.release_branch} did not reach replacement appcast commit")
    ctx.write_draft_refs_metadata(vc, appcast_commit, tag_oid)
    ctx.mark_replacement_complete("refs-replaced")
    ctx.log(f"atomically replaced Draft branch and Tag {ctx.version}")


def step_push_draft_refs(ctx: ReleaseContext) -> None:
    ctx.require_version()
    with ctx.timed_step("push_draft_refs"):
        ctx.verify_notes_snapshot()
        _require_clean_registered(ctx, ctx.worktree, "release worktree")
        if ctx.is_replacement:
            push_replacement_refs(ctx)
            return

        ctx.validate_remote_urls()
        meta = ctx.load_release_metadata()
        vc = meta["RELEASE_VERSION_COMMIT"]
        appcast_commit = ctx.resolve_local_ref_or_raise("HEAD", repo=ctx.worktree)
        if not ctx.is_ancestor(vc, appcast_commit):
            raise ReleaseError("Draft appcast commit does not contain the version commit")
        if ctx.git("ls-tree", "HEAD", "--", "appcast.xml", repo=ctx.worktree, check=False).returncode == 0:
            ctx.verify_appcast_file_mode(appcast_commit, "Draft appcast commit")

        tag_oid = _ensure_local_annotated_tag(ctx, vc, force=False)
        tag_r, tag_p, rel_r = f"refs/tags/{ctx.version}", f"refs/tags/{ctx.version}^{{}}", f"refs/heads/{ctx.release_branch}"
        r_map = ctx.remote_refs(tag_r, tag_p, rel_r)
        remote_tag_obj, remote_tag_peel, remote_rel_oid = r_map.get(tag_r, ""), r_map.get(tag_p, ""), r_map.get(rel_r, "")
        if remote_tag_obj and (remote_tag_obj != tag_oid or (remote_tag_peel or remote_tag_obj) != vc):
            raise ReleaseError(f"remote Tag {ctx.version} already exists with a different commit; use --replace-draft if replacing an unpublished Draft")
        if remote_rel_oid and not ctx.is_ancestor(remote_rel_oid, appcast_commit):
            raise ReleaseError(f"remote {ctx.release_branch} diverged ({remote_rel_oid}); resolve or redraft cleanly")

        refspecs: list[str] = []
        leases: list[str] = []
        if remote_rel_oid != appcast_commit:
            leases.append(f"--force-with-lease={rel_r}:{remote_rel_oid}")
            refspecs.append(f"{appcast_commit}:{rel_r}")
        if not remote_tag_obj:
            leases.append(f"--force-with-lease={tag_r}:")
            refspecs.append(f"{tag_oid}:{tag_r}")
        if refspecs:
            ctx.git("-c", "push.followTags=false", "push", "--atomic", *leases, ctx.remote, *refspecs)

        post = ctx.remote_refs(tag_r, tag_p, rel_r)
        _verify_remote_tag_matches_draft(ctx, tag_oid, vc, "after Draft push", tag_oids=(post.get(tag_r, ""), post.get(tag_p, "")))
        if post.get(rel_r, "") != appcast_commit:
            raise ReleaseError(f"remote {ctx.release_branch} did not reach Draft appcast commit")
        ctx.write_draft_refs_metadata(vc, appcast_commit, tag_oid)
        ctx.log(f"pushed isolated Draft branch {ctx.release_branch} and Tag {ctx.version}")


# MARK: - Publish Git Integration & Atomic Ref Push


def _diff_paths(ctx: ReleaseContext, a: str, b: str) -> list[str]:
    res = ctx.run(["git", "-C", str(ctx.source_root), "diff-tree", "-z", "-r", "--no-renames", "--name-only", a, b])
    return [p for p in res.stdout.split("\x00") if p]


def _tree_entry(ctx: ReleaseContext, commit: str, path: str) -> tuple[str, str] | None:
    res = ctx.run(["git", "-C", str(ctx.source_root), "ls-tree", "-z", commit, "--", path], check=False)
    if res.returncode != 0 or not res.stdout:
        return None
    rec = res.stdout.split("\x00")[0]
    if "\t" not in rec:
        return None
    header, entry_path = rec.split("\t", 1)
    if entry_path != path:
        return None
    parts = header.split()
    return (parts[0], parts[2]) if len(parts) >= 3 else None


def _check_diff_allowlist_and_ceiling(ctx: ReleaseContext, base_ref: str, target_ref: str, allow_target: bool) -> None:
    import xml.etree.ElementTree as ET
    for path in _diff_paths(ctx, base_ref, target_ref):
        if path == "appcast.xml":
            continue
        if path.startswith("changelog/") and path.endswith(".md") and path != f"changelog/{ctx.version}.md":
            continue
        raise ReleaseError(f"remote {ctx.main_branch} diverged with disallowed changes ({path}); resolve manually")

    meta = ctx.load_release_metadata()
    target_build = int(meta["RELEASE_SAVED_BUILD"])
    target_tuple = tuple(int(x) for x in ctx.version.split("."))
    xml_text = ctx.git("cat-file", "-p", f"{target_ref}:appcast.xml").stdout
    items = ET.fromstring(xml_text).findall("./channel/item")
    if not items:
        raise ReleaseError(f"remote {ctx.main_branch} appcast.xml has no items")
    ns = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
    for item in items:
        sv = (item.findtext(f"{ns}shortVersionString") or "").strip()
        bld = int((item.findtext(f"{ns}version") or "0").strip())
        if allow_target and sv == ctx.version and bld == target_build:
            continue
        if sv and tuple(int(x) for x in sv.split(".")) >= target_tuple:
            raise ReleaseError(f"remote {ctx.main_branch} already contains version >= {ctx.version}")
        if bld >= target_build:
            raise ReleaseError(f"remote {ctx.main_branch} already contains Sparkle build >= {target_build}")


def _write_publish_git_metadata(
    ctx: ReleaseContext,
    meta_ver_commit: str,
    prepared_head: str,
    local_dev_base: str,
    remote_dev_base: str,
    remote_main_base: str,
    remote_release_base: str,
    appcast_commit: str,
    integration_head: str = "",
    local_update_mode: str = "",
    main_head: str = "",
    main_appcast_sha: str = "",
) -> None:
    atomic_write_env(ctx.publish_git_path, {
        "PUBLISH_GIT_VERSION": ctx.version, "PUBLISH_VERSION_COMMIT": meta_ver_commit, "PUBLISH_PREPARED_HEAD": prepared_head,
        "PUBLISH_LOCAL_DEV_BASE": local_dev_base, "PUBLISH_REMOTE_DEV_BASE": remote_dev_base,
        "PUBLISH_REMOTE_MAIN_BASE": remote_main_base, "PUBLISH_REMOTE_RELEASE_BASE": remote_release_base,
        "PUBLISH_APPCAST_COMMIT": appcast_commit, "PUBLISH_INTEGRATION_HEAD": integration_head,
        "PUBLISH_LOCAL_DEV_UPDATE_MODE": local_update_mode, "PUBLISH_MAIN_HEAD": main_head, "PUBLISH_MAIN_APPCAST_SHA256": main_appcast_sha,
    })


def _require_remote_draft_refs(ctx: ReleaseContext, meta: dict[str, str], draft: dict[str, str]) -> None:
    remote_release = ctx.resolve_local_ref_or_raise(_remote_tracking_ref(ctx, ctx.release_branch))
    remote_main = ctx.resolve_local_ref_or_raise(_remote_tracking_ref(ctx, ctx.main_branch))
    if remote_release != draft["DRAFT_APPCAST_COMMIT"]:
        raise ReleaseError(f"remote {ctx.release_branch} does not match the Draft appcast commit")
    _verify_remote_tag_matches_draft(ctx, draft["DRAFT_TAG_OID"], draft["DRAFT_VERSION_COMMIT"], "publish preflight")
    if draft["DRAFT_VERSION_COMMIT"] != meta["RELEASE_VERSION_COMMIT"]:
        raise ReleaseError("Draft version commit differs from saved release metadata")
    if not ctx.is_ancestor(draft["DRAFT_VERSION_COMMIT"], draft["DRAFT_APPCAST_COMMIT"]):
        raise ReleaseError("Draft appcast commit does not contain the version commit")
    if not ctx.is_ancestor(remote_main, draft["DRAFT_APPCAST_COMMIT"]):
        raise ReleaseError(f"remote {ctx.main_branch} advanced outside the Draft; rebuild the Draft before publishing")
    ctx.verify_appcast_file_mode(draft["DRAFT_APPCAST_COMMIT"], "Draft appcast commit")


def step_prepare_publish_git(ctx: ReleaseContext) -> None:
    ctx.require_version()
    with ctx.timed_step("prepare_publish_git", global_publish=True):
        ctx.require_worktree()
        ctx.validate_remote_urls()
        check_active_publication(ctx.source_root, ctx.version, env_map=ctx.env)
        meta = ctx.load_release_metadata()
        ctx.verify_notes_snapshot()
        draft = ctx.load_draft_refs_metadata()

        _fetch_refs(ctx, ctx.dev_branch, ctx.main_branch, ctx.release_branch, label="publish refs")
        _require_remote_draft_refs(ctx, meta, draft)

        local_dev = ctx.resolve_local_ref_or_raise(f"refs/heads/{ctx.dev_branch}")
        remote_dev = ctx.resolve_local_ref_or_raise(_remote_tracking_ref(ctx, ctx.dev_branch))
        remote_main = ctx.resolve_local_ref_or_raise(_remote_tracking_ref(ctx, ctx.main_branch))
        remote_release = ctx.resolve_local_ref_or_raise(_remote_tracking_ref(ctx, ctx.release_branch))

        extra = ctx.git("rev-list", "--oneline", f"^{draft['DRAFT_APPCAST_COMMIT']}", f"^{remote_dev}", f"refs/heads/{ctx.dev_branch}").stdout.strip()
        if extra:
            raise ReleaseError(f"local {ctx.dev_branch} has unpushed commits added after Draft approval; push or isolate them before publish:\n{extra}")
        _verify_dev_checkout_ready(ctx, local_dev)

        pub_wt = ctx.publish_integration_worktree
        if ctx.worktree_is_registered(pub_wt):
            ctx.load_publish_git_metadata()
            _require_clean_registered(ctx, pub_wt, "publish integration worktree")
            ctx.log("reusing publish integration worktree")
        else:
            if pub_wt.exists():
                raise ReleaseError(f"unregistered path blocks publish integration: {pub_wt}")
            ctx.git("worktree", "add", "--detach", str(pub_wt), remote_dev)
            _write_publish_git_metadata(ctx, meta["RELEASE_VERSION_COMMIT"], remote_dev, local_dev, remote_dev, remote_main, remote_release, draft["DRAFT_APPCAST_COMMIT"])
            ctx.log(f"created isolated publish integration worktree from frozen {ctx.remote}/{ctx.dev_branch}")

        _merge_into_worktree(ctx, pub_wt, remote_dev, f"{ctx.remote}/{ctx.dev_branch}")
        _merge_into_worktree(ctx, pub_wt, draft["DRAFT_APPCAST_COMMIT"], "frozen appcast commit")
        _require_clean_registered(ctx, pub_wt, "publish integration worktree")
        prepared_head = ctx.resolve_local_ref_or_raise("HEAD", repo=pub_wt)
        ctx.git("update-ref", f"refs/easydict-release/{ctx.version}/publish-prepared", prepared_head)
        _write_publish_git_metadata(ctx, meta["RELEASE_VERSION_COMMIT"], prepared_head, local_dev, remote_dev, remote_main, remote_release, draft["DRAFT_APPCAST_COMMIT"])
        ctx.log(f"publish merge preflight completed @ {prepared_head}")


def verify_publish_baseline(ctx: ReleaseContext) -> None:
    ctx.require_version()
    ctx.require_worktree()
    ctx.validate_remote_urls()
    check_active_publication(ctx.source_root, ctx.version, env_map=ctx.env)
    meta = ctx.load_release_metadata()
    ctx.verify_notes_snapshot()
    draft = ctx.load_draft_refs_metadata()
    pub = ctx.load_publish_git_metadata()

    _fetch_refs(ctx, ctx.dev_branch, ctx.main_branch, ctx.release_branch, label="publish baseline refs")
    remote_dev = ctx.resolve_local_ref_or_raise(_remote_tracking_ref(ctx, ctx.dev_branch))
    remote_main = ctx.resolve_local_ref_or_raise(_remote_tracking_ref(ctx, ctx.main_branch))
    remote_release = ctx.resolve_local_ref_or_raise(_remote_tracking_ref(ctx, ctx.release_branch))

    if remote_main != pub["PUBLISH_REMOTE_MAIN_BASE"]:
        raise ReleaseError(f"remote {ctx.main_branch} moved after publish preflight; aborting before making Release public")
    if remote_release != pub["PUBLISH_REMOTE_RELEASE_BASE"]:
        raise ReleaseError(f"remote {ctx.release_branch} changed after publish preflight; aborting before making Release public")
    _verify_remote_tag_matches_draft(ctx, draft["DRAFT_TAG_OID"], meta["RELEASE_VERSION_COMMIT"], "immediately before Release publication")
    if not ctx.is_ancestor(pub["PUBLISH_REMOTE_DEV_BASE"], remote_dev):
        raise ReleaseError(f"remote {ctx.dev_branch} history dropped commits after publish preflight")
    if remote_dev != pub["PUBLISH_REMOTE_DEV_BASE"]:
        raise ReleaseError(f"remote {ctx.dev_branch} moved after publish preflight; rerun publish preparation before making Release public")
    ctx.log("pre-publication baseline re-verified")


def _prepare_reconciled_main_head(ctx: ReleaseContext, remote_main: str, appcast_head: str, pub: dict[str, str], vc: str) -> str:
    ctx.state_dir.mkdir(parents=True, exist_ok=True)
    if ctx.is_ancestor(remote_main, appcast_head):
        ctx.published_appcast_path.write_bytes(ctx.git("cat-file", "-p", f"{appcast_head}:appcast.xml").stdout.encode("utf-8"))
        return appcast_head

    with tempfile.TemporaryDirectory() as td:
        orig_p, cand_p = Path(td) / "orig.xml", Path(td) / "cand.xml"
        if ctx.is_ancestor(appcast_head, remote_main):
            _check_diff_allowlist_and_ceiling(ctx, appcast_head, remote_main, allow_target=True)
            cand_p.write_bytes(ctx.git("cat-file", "-p", f"{remote_main}:appcast.xml").stdout.encode("utf-8"))
            base_ref = vc if ctx.git("cat-file", "-e", f"{vc}:appcast.xml", check=False).returncode == 0 else appcast_head
            orig_p.write_bytes(ctx.git("cat-file", "-p", f"{base_ref}:appcast.xml").stdout.encode("utf-8"))
            _validate_appcast_blob(ctx, cand_p, orig_p)
            ctx.published_appcast_path.write_bytes(cand_p.read_bytes())
            return remote_main

        if not ctx.is_ancestor(pub["PUBLISH_REMOTE_MAIN_BASE"], remote_main):
            raise ReleaseError(f"remote {ctx.main_branch} rewrote history after publication; manual reconciliation required")
        _check_diff_allowlist_and_ceiling(ctx, pub["PUBLISH_REMOTE_MAIN_BASE"], remote_main, allow_target=False)
        orig_p.write_bytes(ctx.git("cat-file", "-p", f"{remote_main}:appcast.xml").stdout.encode("utf-8"))

        main_wt = ctx.publish_main_integration_worktree
        if ctx.worktree_is_registered(main_wt):
            _require_clean_registered(ctx, main_wt, "publish main integration worktree")
            head = ctx.resolve_local_ref_or_raise("HEAD", repo=main_wt)
            if not ctx.is_ancestor(pub["PUBLISH_REMOTE_MAIN_BASE"], head):
                raise ReleaseError(f"publish main integration worktree lacks saved remote main base {pub['PUBLISH_REMOTE_MAIN_BASE']}")
            _merge_into_worktree(ctx, main_wt, remote_main, f"current diverged {ctx.main_branch}")
        else:
            if main_wt.exists():
                raise ReleaseError(f"unregistered path blocks main integration: {main_wt}")
            ctx.git("worktree", "add", "--detach", str(main_wt), remote_main)

        _merge_into_worktree(ctx, main_wt, appcast_head, "frozen appcast commit")
        cand_p.write_bytes((main_wt / "appcast.xml").read_bytes())
        _validate_appcast_blob(ctx, cand_p, orig_p)
        ctx.published_appcast_path.write_bytes(cand_p.read_bytes())
        reconciled = ctx.resolve_local_ref_or_raise("HEAD", repo=main_wt)

        appcast_entry = _tree_entry(ctx, reconciled, "appcast.xml")
        if appcast_entry is None or appcast_entry[0] != "100644":
            raise ReleaseError(f"unexpected file mode for appcast.xml: {appcast_entry!r}")
        for p in _diff_paths(ctx, appcast_head, reconciled):
            if p != "appcast.xml" and (not (p.startswith("changelog/") and p.endswith(".md")) or _tree_entry(ctx, reconciled, p) != _tree_entry(ctx, remote_main, p)):
                raise ReleaseError(f"unexpected file changed relative to appcast_head: {p}")
        for p in _diff_paths(ctx, remote_main, reconciled):
            if p != "appcast.xml" and _tree_entry(ctx, reconciled, p) != _tree_entry(ctx, appcast_head, p):
                raise ReleaseError(f"unexpected change relative to remote_main: {p}")
        return reconciled


def step_push_published_refs(ctx: ReleaseContext) -> None:
    ctx.require_version()
    with ctx.timed_step("push_published_refs", global_publish=True):
        ctx.require_worktree()
        ctx.validate_remote_urls()
        meta = ctx.load_release_metadata()
        ctx.verify_notes_snapshot()
        pub = ctx.load_publish_git_metadata()
        pub_wt = ctx.publish_integration_worktree
        _require_clean_registered(ctx, pub_wt, "publish integration worktree")
        draft = ctx.load_draft_refs_metadata()
        appcast_head = draft["DRAFT_APPCAST_COMMIT"]

        _fetch_refs(ctx, ctx.dev_branch, ctx.main_branch, ctx.release_branch, label="publish refs")
        remote_dev = ctx.resolve_local_ref_or_raise(_remote_tracking_ref(ctx, ctx.dev_branch))
        remote_main = ctx.resolve_local_ref_or_raise(_remote_tracking_ref(ctx, ctx.main_branch))
        remote_release = ctx.resolve_local_ref_or_raise(_remote_tracking_ref(ctx, ctx.release_branch))

        _verify_remote_tag_matches_draft(ctx, draft["DRAFT_TAG_OID"], meta["RELEASE_VERSION_COMMIT"], "before ref push")
        if not ctx.is_ancestor(pub["PUBLISH_REMOTE_DEV_BASE"], remote_dev):
            raise ReleaseError(f"remote {ctx.dev_branch} dropped commits from saved base {pub['PUBLISH_REMOTE_DEV_BASE']}")

        saved_main, saved_int = pub.get("PUBLISH_MAIN_HEAD", ""), pub.get("PUBLISH_INTEGRATION_HEAD", "")
        if saved_main and saved_int and remote_dev == saved_int and remote_main == saved_main and remote_release == appcast_head:
            ctx.verify_appcast_file_mode(saved_main, "saved main head")
            ctx.verify_appcast_file_mode(saved_int, "saved dev head")
            mode = _guarded_ff_local_dev(ctx, saved_int, expected_base=pub["PUBLISH_LOCAL_DEV_BASE"], warn_only=True)
            _write_publish_git_metadata(
                ctx, meta["RELEASE_VERSION_COMMIT"], pub["PUBLISH_PREPARED_HEAD"], pub["PUBLISH_LOCAL_DEV_BASE"],
                pub["PUBLISH_REMOTE_DEV_BASE"], pub["PUBLISH_REMOTE_MAIN_BASE"], pub["PUBLISH_REMOTE_RELEASE_BASE"],
                appcast_head, saved_int, mode, saved_main, pub.get("PUBLISH_MAIN_APPCAST_SHA256", ""),
            )
            ctx.log("published Git refs already match saved target commits")
            return

        main_head = _prepare_reconciled_main_head(ctx, remote_main, appcast_head, pub, meta["RELEASE_VERSION_COMMIT"])
        ctx.verify_appcast_file_mode(main_head, "reconciled main head")
        import hashlib
        main_appcast_sha = hashlib.sha256(ctx.published_appcast_path.read_bytes()).hexdigest()

        _merge_into_worktree(ctx, pub_wt, pub["PUBLISH_PREPARED_HEAD"], "frozen prepared publish integration")
        _merge_into_worktree(ctx, pub_wt, remote_dev, f"current {ctx.remote}/{ctx.dev_branch}")
        _merge_into_worktree(ctx, pub_wt, main_head, f"reconciled {ctx.main_branch}")
        _require_clean_registered(ctx, pub_wt, "publish integration worktree")
        integration_head = ctx.resolve_local_ref_or_raise("HEAD", repo=pub_wt)
        ctx.verify_appcast_file_mode(integration_head, "publish integration head")

        for ancestor, label in (
            (remote_dev, "current remote dev"),
            (pub["PUBLISH_PREPARED_HEAD"], "prepared integration"),
            (appcast_head, "appcast commit"),
            (main_head, "reconciled main head"),
        ):
            if not ctx.is_ancestor(ancestor, integration_head):
                raise ReleaseError(f"publish integration does not contain {label}")
        if not ctx.is_ancestor(remote_main, main_head):
            raise ReleaseError("publishing main would not be a fast-forward")
        if not ctx.is_ancestor(remote_release, appcast_head):
            raise ReleaseError("publishing release branch would not be a fast-forward")

        with tempfile.TemporaryDirectory() as td:
            dev_p, orig_p = Path(td) / "dev.xml", Path(td) / "orig.xml"
            dev_p.write_bytes(ctx.git("cat-file", "-p", f"{integration_head}:appcast.xml").stdout.encode("utf-8"))
            base_ref = ""
            vc = meta["RELEASE_VERSION_COMMIT"]
            if ctx.is_ancestor(appcast_head, remote_main) and ctx.git("cat-file", "-e", f"{vc}:appcast.xml", check=False).returncode == 0:
                base_ref = vc
            elif ctx.git("cat-file", "-e", f"{remote_main}:appcast.xml", check=False).returncode == 0:
                base_ref = remote_main
            if base_ref:
                orig_p.write_bytes(ctx.git("cat-file", "-p", f"{base_ref}:appcast.xml").stdout.encode("utf-8"))
            else:
                orig_p.write_text('<?xml version="1.0" encoding="utf-8"?><rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel></channel></rss>', encoding="utf-8")
            _validate_appcast_blob(ctx, dev_p, orig_p)

        ctx.git("update-ref", f"refs/easydict-release/{ctx.version}/publish-integration", integration_head)
        ctx.git("update-ref", f"refs/easydict-release/{ctx.version}/publish-main", main_head)
        _write_publish_git_metadata(
            ctx, meta["RELEASE_VERSION_COMMIT"], pub["PUBLISH_PREPARED_HEAD"], pub["PUBLISH_LOCAL_DEV_BASE"],
            remote_dev, remote_main, remote_release, appcast_head, integration_head, "pending", main_head, main_appcast_sha,
        )

        leases, refspecs = [], []
        for cur_oid, new_oid, refname in (
            (remote_dev, integration_head, f"refs/heads/{ctx.dev_branch}"),
            (remote_main, main_head, f"refs/heads/{ctx.main_branch}"),
            (remote_release, appcast_head, f"refs/heads/{ctx.release_branch}"),
        ):
            if cur_oid != new_oid:
                leases.append(f"--force-with-lease={refname}:{cur_oid}")
                refspecs.append(f"{new_oid}:{refname}")
        if refspecs:
            ctx.log("atomically pushing literal OIDs for published refs")
            ctx.git("-c", "push.followTags=false", "push", "--atomic", *leases, ctx.remote, *refspecs)

        _fetch_refs(ctx, ctx.dev_branch, ctx.main_branch, ctx.release_branch, label="post-push publish refs")
        if ctx.resolve_local_ref_or_raise(_remote_tracking_ref(ctx, ctx.dev_branch)) != integration_head:
            raise ReleaseError("remote dev did not reach the publish integration")
        if ctx.resolve_local_ref_or_raise(_remote_tracking_ref(ctx, ctx.main_branch)) != main_head:
            raise ReleaseError("remote main did not reach the reconciled main commit")
        if ctx.resolve_local_ref_or_raise(_remote_tracking_ref(ctx, ctx.release_branch)) != appcast_head:
            raise ReleaseError("remote release branch did not reach the appcast commit")

        mode = _guarded_ff_local_dev(ctx, integration_head, expected_base=pub["PUBLISH_LOCAL_DEV_BASE"], warn_only=True)
        _write_publish_git_metadata(
            ctx, meta["RELEASE_VERSION_COMMIT"], pub["PUBLISH_PREPARED_HEAD"], pub["PUBLISH_LOCAL_DEV_BASE"],
            remote_dev, remote_main, remote_release, appcast_head, integration_head, mode, main_head, main_appcast_sha,
        )
        ctx.log(f"remote refs published (dev={integration_head}, main={main_head}, local={mode})")


def step_cleanup_remote_release_branch(ctx: ReleaseContext) -> None:
    ctx.require_version()
    with ctx.timed_step("cleanup_remote_release_branch", global_publish=True):
        ctx.validate_remote_urls()
        ctx.verify_notes_snapshot()
        pub = ctx.load_publish_git_metadata()
        expected_appcast = pub.get("PUBLISH_APPCAST_COMMIT", "")
        if not HEX40_RE.fullmatch(expected_appcast):
            raise ReleaseError("published appcast commit is missing from Git metadata")

        refname = f"refs/heads/{ctx.release_branch}"
        remote_rel = ctx.remote_ref_oid(refname)
        if remote_rel:
            if remote_rel != expected_appcast:
                raise ReleaseError("refusing to delete an unexpected remote release branch")
            ctx.git("-c", "push.followTags=false", "push", f"--force-with-lease={refname}:{remote_rel}", ctx.remote, f":{refname}")
        if ctx.remote_ref_oid(refname):
            raise ReleaseError("remote release branch still exists after cleanup")
        ctx.remote_branch_cleanup_marker.parent.mkdir(parents=True, exist_ok=True)
        ctx.remote_branch_cleanup_marker.touch()

        for label, wt in (("publish integration worktree", ctx.publish_integration_worktree), ("publish main integration worktree", ctx.publish_main_integration_worktree)):
            if ctx.worktree_is_registered(wt):
                _require_clean_registered(ctx, wt, label)
                ctx.git("-c", "status.showUntrackedFiles=all", "worktree", "remove", str(wt))
        ctx.log("removed temporary remote release branch and integration worktrees")


def step_cleanup_release_worktree(ctx: ReleaseContext) -> None:
    ctx.require_version()
    with ctx.timed_step("cleanup_release_worktree"):
        for label, wt in (("release worktree", ctx.worktree), ("dev-sync worktree", ctx.dev_sync_worktree)):
            if wt.exists() and ctx.worktree_is_registered(wt):
                _require_clean_registered(ctx, wt, label)
                ctx.git("-c", "status.showUntrackedFiles=all", "worktree", "remove", str(wt))
        branch_ref = f"refs/heads/{ctx.release_branch}"
        if ctx.resolve_local_ref(branch_ref) is not None:
            merged_into_main = ctx.is_ancestor(branch_ref, _remote_tracking_ref(ctx, ctx.main_branch))
            merged_into_dev = ctx.is_ancestor(branch_ref, f"refs/heads/{ctx.dev_branch}")
            if not (merged_into_main or merged_into_dev):
                raise ReleaseError(f"refusing to delete unmerged release branch: {ctx.release_branch}")
            ctx.git("branch", "-D", ctx.release_branch)
        ctx.log(f"removed temporary release worktree and branch {ctx.release_branch}")
