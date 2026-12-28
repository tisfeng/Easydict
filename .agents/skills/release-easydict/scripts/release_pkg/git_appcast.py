"""Sparkle appcast XML/Ed25519 verification, zero-worktree Git fast-paths, Draft/Publish ref push."""
from __future__ import annotations
import base64
import binascii
import copy
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile
from typing import Any
import xml.etree.ElementTree as ET
import zipfile
from .core import (
    CHANGELOG_DIR,
    HEX40_RE, SPARKLE_NS, ReleaseContext, ReleaseError,
    check_active_publication, resolve_openssl_bin, serialize_appcast,
)
ED25519_SPKI_PREFIX = bytes.fromhex("302a300506032b6570032100")
XML_LANG_ATTR = "{http://www.w3.org/XML/1998/namespace}lang"
ET.register_namespace("sparkle", SPARKLE_NS)

def sparkle_tag(name: str) -> str:
    return f"{{{SPARKLE_NS}}}{name}"

def parse_appcast(path: Path) -> ET.ElementTree:
    try:
        return ET.parse(path)
    except (ET.ParseError, OSError) as error:
        raise ReleaseError(f"failed to parse {path}: {error}") from error

def _item_val(item: ET.Element, name: str) -> str:
    el = item.find(sparkle_tag(name))
    return "" if el is None or el.text is None else el.text.strip()

def _plain_val(item: ET.Element, name: str) -> str:
    el = item.find(name)
    return "" if el is None or el.text is None else el.text.strip()

def items_by_key(tree: ET.ElementTree) -> dict[tuple[str, str], ET.Element]:
    res: dict[tuple[str, str], ET.Element] = {}
    for item in tree.getroot().findall("./channel/item"):
        key = (_item_val(item, "shortVersionString"), _item_val(item, "version"))
        if not all(key):
            raise ReleaseError(f"appcast item is missing version metadata: {key}")
        if key in res:
            raise ReleaseError(f"duplicate appcast item: {key}")
        res[key] = item
    return res

def _canonical_item(item: ET.Element) -> bytes:
    clone = copy.deepcopy(item)
    for el in clone.iter():
        if el.text is not None and not el.text.strip():
            el.text = None
        if el.tail is not None and not el.tail.strip():
            el.tail = None
    return ET.tostring(clone, encoding="UTF-8")

def _req_eq(actual: object, expected: object, label: str) -> None:
    if actual != expected:
        raise ReleaseError(f"{label}: expected {expected!r}, got {actual!r}")

def read_item_descriptions(item: ET.Element) -> list[tuple[str | None, str]]:
    return [(el.get(XML_LANG_ATTR), el.text or "") for el in item.findall("description")]

def replace_item_descriptions(item: ET.Element, descriptions: list[tuple[str | None, str]]) -> None:
    if not descriptions:
        raise ValueError("descriptions must not be empty")
    if len(descriptions) > 1 and any(lang is None or not lang.strip() for lang, _ in descriptions):
        raise ValueError("multiple appcast descriptions require explicit xml:lang attributes")
    for old in list(item.findall("description")):
        item.remove(old)
    children = list(item)
    pub = item.find("pubDate")
    idx = children.index(pub) + 1 if pub is not None else 0
    for lang, html_str in descriptions:
        desc = ET.Element("description")
        if lang is not None:
            desc.set(XML_LANG_ATTR, lang)
        desc.text = html_str
        item.insert(idx, desc)
        idx += 1

def update_appcast_description_bytes(raw_xml: bytes, version: str, descriptions: str | list[tuple[str | None, str]]) -> tuple[bytes, bool]:
    target_descs = [(None, descriptions)] if isinstance(descriptions, str) else list(descriptions)
    tree = ET.ElementTree(ET.fromstring(raw_xml))
    matches = [it for it in tree.getroot().findall("./channel/item") if _item_val(it, "shortVersionString") == version]
    if len(matches) != 1:
        raise ReleaseError(f"appcast must contain exactly one item for {version}, found {len(matches)}")
    if read_item_descriptions(matches[0]) == target_descs:
        return raw_xml, False
    replace_item_descriptions(matches[0], target_descs)
    return serialize_appcast(tree), True

def set_release_notes_link(appcast_path: Path, version: str, build: str, url: str, notes_file: Path) -> None:
    from . import notes
    tree = parse_appcast(appcast_path)
    items = items_by_key(tree)
    if (version, build) not in items:
        raise ReleaseError(f"appcast does not contain {version} ({build})")
    item = items[(version, build)]
    replace_item_descriptions(item, notes.render_appcast_descriptions(notes.read_notes(notes_file, version), url))
    old_link = item.find(sparkle_tag("releaseNotesLink"))
    if old_link is not None:
        item.remove(old_link)
    link = item.find(sparkle_tag("fullReleaseNotesLink"))
    if link is None:
        link = ET.Element(sparkle_tag("fullReleaseNotesLink"))
        children = list(item)
        sv = item.find(sparkle_tag("shortVersionString"))
        item.insert(children.index(sv) + 1 if sv is not None else len(children), link)
    link.text = url
    appcast_path.write_bytes(serialize_appcast(tree))

def find_previous_beta(appcast_path: Path, version: str, build: str, channel: str) -> str:
    if channel != "beta":
        return ""
    tree = parse_appcast(appcast_path)
    items_map = items_by_key(tree)
    if (version, build) not in items_map:
        raise ReleaseError(f"appcast does not contain {version} ({build})")
    cur = items_map[(version, build)]
    _req_eq(_item_val(cur, "channel"), "beta", "Sparkle channel")
    all_items = tree.getroot().findall("./channel/item")
    for item in all_items[all_items.index(cur) + 1 :]:
        v = _item_val(item, "shortVersionString")
        # Never cross a newer stable release to promote a stale Beta.
        if v != version:
            return v if _item_val(item, "channel") == "beta" else ""
    return ""

def promote_previous_beta(appcast_path: Path, version: str, build: str, previous_version: str) -> None:
    if not previous_version:
        return
    tree = parse_appcast(appcast_path)
    items_map = items_by_key(tree)
    cur = items_map[(version, build)]
    _req_eq(_item_val(cur, "channel"), "beta", "Sparkle channel")
    matches = [i for i in tree.getroot().findall("./channel/item") if _item_val(i, "shortVersionString") == previous_version]
    _req_eq(len(matches), 1, f"previous beta item count for {previous_version}")
    ch = matches[0].find(sparkle_tag("channel"))
    if ch is not None:
        _req_eq(ch.text, "beta", "previous Sparkle channel")
        matches[0].remove(ch)
        appcast_path.write_bytes(serialize_appcast(tree))

def read_app_info_plist_from_zip(archive_path: Path) -> tuple[str, str]:
    try:
        with zipfile.ZipFile(archive_path, "r") as zf:
            cands = [n for n in zf.namelist() if n == "Easydict.app/Contents/Info.plist" or n.endswith("/Easydict.app/Contents/Info.plist")]
            member = "Easydict.app/Contents/Info.plist" if "Easydict.app/Contents/Info.plist" in cands else (cands[0] if len(cands) == 1 else "")
            if not member:
                raise ReleaseError(f"archive {archive_path} must contain Easydict.app/Contents/Info.plist")
            plist_data = plistlib.loads(zf.read(member))
    except (OSError, zipfile.BadZipFile, plistlib.InvalidFileException) as error:
        raise ReleaseError(f"failed to read Info.plist from {archive_path}: {error}") from error
    min_sys, pub_key = plist_data.get("LSMinimumSystemVersion"), plist_data.get("SUPublicEDKey")
    if not isinstance(min_sys, str) or not min_sys.strip() or not isinstance(pub_key, str) or not pub_key.strip():
        raise ReleaseError(f"LSMinimumSystemVersion or SUPublicEDKey missing in {archive_path}")
    return min_sys.strip(), pub_key.strip()

def verify_ed25519_signature(archive_path: Path, signature_b64: str, public_key_b64: str, env: dict[str, str] | None = None) -> None:
    try:
        raw_pub = base64.b64decode(public_key_b64, validate=True)
        raw_sig = base64.b64decode(signature_b64, validate=True)
    except (binascii.Error, ValueError) as error:
        raise ReleaseError(f"invalid base64 Sparkle key/signature: {error}") from error
    if len(raw_pub) != 32 or len(raw_sig) != 64:
        raise ReleaseError(f"invalid Ed25519 lengths: pub={len(raw_pub)}, sig={len(raw_sig)}")
    openssl_bin = resolve_openssl_bin(env)
    with tempfile.TemporaryDirectory() as tmp_dir:
        tp = Path(tmp_dir)
        pub_p, sig_p = tp / "sparkle-pub.der", tp / "sparkle-sig.bin"
        pub_p.write_bytes(ED25519_SPKI_PREFIX + raw_pub)
        sig_p.write_bytes(raw_sig)
        res = subprocess.run(
            [openssl_bin, "pkeyutl", "-verify", "-rawin", "-pubin", "-keyform", "DER", "-inkey", str(pub_p), "-sigfile", str(sig_p), "-in", str(archive_path)],
            check=False, capture_output=True, text=True,
        )
    if res.returncode != 0:
        raise ReleaseError(f"Sparkle Ed25519 signature verification failed: {res.stderr.strip() or res.stdout.strip()}")

def validate_appcast(
    *,
    original: Path, appcast: Path, archive: Path, version: str, build: str, channel: str,
    release_notes_url: str, notes_file: Path, download_url: str, expected_public_key: str,
    previous_beta_version: str = "", env: dict[str, str] | None = None,
) -> None:
    orig_items = items_by_key(parse_appcast(original))
    cand_items = items_by_key(parse_appcast(appcast))
    target_key = (version, build)
    _req_eq(set(cand_items), set(orig_items) | {target_key}, "appcast versions")
    _req_eq(list(cand_items), [target_key] + [k for k in orig_items if k != target_key], "appcast item order")
    promoted_keys: list[tuple[str, str]] = []
    for key, orig_item in orig_items.items():
        if key == target_key:
            continue
        cand_item = cand_items[key]
        if key[0] == previous_beta_version:
            if cand_item.find(sparkle_tag("channel")) is not None:
                raise ReleaseError(f"promoted appcast item still has a channel: {key}")
            exp_item = copy.deepcopy(orig_item)
            ch = exp_item.find(sparkle_tag("channel"))
            if ch is not None:
                _req_eq(ch.text, "beta", f"original channel for promoted appcast item {key}")
                exp_item.remove(ch)
            _req_eq(_canonical_item(cand_item), _canonical_item(exp_item), f"unexpected change to promoted appcast item {key}")
            promoted_keys.append(key)
        else:
            _req_eq(_canonical_item(cand_item), _canonical_item(orig_item), f"unexpected change to old appcast item {key}")
    if previous_beta_version:
        _req_eq(len(promoted_keys), 1, f"promoted appcast item count for {previous_beta_version}")
    validate_item(cand_items[target_key], version=version, channel=channel, archive=archive,
                  release_notes_url=release_notes_url, notes_file=notes_file, download_url=download_url,
                  expected_public_key=expected_public_key, env=env)

def validate_item(item: ET.Element, *, version: str, channel: str, archive: Path, release_notes_url: str,
                  notes_file: Path, download_url: str, expected_public_key: str, env: dict[str, str] | None = None) -> None:
    from . import notes
    _req_eq(_plain_val(item, "title"), version, "item title")
    if not _plain_val(item, "pubDate"):
        raise ReleaseError("target appcast item has no publication date")
    _req_eq(_item_val(item, "fullReleaseNotesLink") or _item_val(item, "releaseNotesLink"), release_notes_url, "release notes URL")
    actual_descs = read_item_descriptions(item)
    if not actual_descs:
        raise ReleaseError("target appcast item has no release notes description")
    if len(actual_descs) > 1 and any(lang is None or not lang.strip() for lang, _ in actual_descs):
        raise ReleaseError("multiple appcast descriptions require explicit xml:lang attributes")
    _req_eq(actual_descs, notes.render_appcast_descriptions(notes.read_notes(notes_file, version), release_notes_url), "release notes description")
    min_sys, arch_pub = read_app_info_plist_from_zip(archive)
    _req_eq(arch_pub, expected_public_key.strip(), "Sparkle public key")
    _req_eq(_item_val(item, "minimumSystemVersion"), min_sys, "minimum system version")
    _req_eq(_item_val(item, "channel"), "beta" if channel == "beta" else "", "Sparkle channel")
    enc = item.find("enclosure")
    if enc is None:
        raise ReleaseError("target appcast item has no enclosure")
    _req_eq(enc.get("url"), download_url, "download URL")
    _req_eq(enc.get("length"), str(archive.stat().st_size), "archive length")
    _req_eq(enc.get("type"), "application/octet-stream", "archive content type")
    sig = enc.get(sparkle_tag("edSignature"), "")
    if not sig:
        raise ReleaseError("target enclosure has no Sparkle EdDSA signature")
    verify_ed25519_signature(archive, sig, arch_pub, env=env)

def compare_appcast_items(expected: Path, actual: Path, version: str, build: str) -> None:
    exp_map, act_map = items_by_key(parse_appcast(expected)), items_by_key(parse_appcast(actual))
    key = (version, build)
    if key not in exp_map or key not in act_map:
        raise ReleaseError(f"missing {version} ({build}) in appcast comparison")
    if _canonical_item(exp_map[key]) != _canonical_item(act_map[key]):
        raise ReleaseError("remote appcast target item does not match expected candidate")

# MARK: - Git Helpers (Zero-Worktree Fast Paths)
def _remote_ref(ctx: ReleaseContext, branch: str) -> str:
    return f"refs/remotes/{ctx.remote}/{branch}"

def _fetch_refs(ctx: ReleaseContext, *branches: str) -> None:
    if branches:
        ctx.git("fetch", "--no-tags", "--prune", ctx.remote, *[f"+refs/heads/{b}:{_remote_ref(ctx, b)}" for b in branches])

def _checked_out_worktree(ctx: ReleaseContext, branch: str) -> Path | None:
    target = f"refs/heads/{branch}"
    cur_path: str | None = None
    for line in ctx.git("worktree", "list", "--porcelain").stdout.splitlines():
        if line.startswith("worktree "):
            cur_path = line[9:]
        elif line == f"branch {target}" and cur_path:
            return Path(cur_path)
        elif not line.strip():
            cur_path = None
    return None

def _require_clean_wt(ctx: ReleaseContext, wt: Path, label: str) -> None:
    if not ctx.worktree_is_registered(wt) or not ctx.git_no_in_progress_ops(wt) or not ctx.git_clean(wt):
        raise ReleaseError(f"{label} is unregistered, dirty, or mid-operation: {wt}")

def _merge_tree_or_worktree(
    ctx: ReleaseContext, base_a: str, base_b: str, message: str, fallback_wt: Path, label: str
) -> str:
    """Fast-path FF or clean `git merge-tree --write-tree`; falls back to worktree on conflict."""
    if base_a == base_b or ctx.is_ancestor(base_b, base_a):
        return base_a
    if ctx.is_ancestor(base_a, base_b):
        return base_b
    mt = ctx.git("merge-tree", "--write-tree", base_a, base_b, check=False)
    if mt.returncode == 0:
        tree_oid = mt.stdout.splitlines()[0].strip()
        if HEX40_RE.fullmatch(tree_oid):
            return ctx.git("commit-tree", tree_oid, "-p", base_a, "-p", base_b, "-m", message).stdout.strip()
    if fallback_wt.exists():
        _require_clean_wt(ctx, fallback_wt, label)
        cur_head = ctx.resolve_local_ref_or_raise("HEAD", repo=fallback_wt)
        if ctx.is_ancestor(base_a, cur_head, repo=fallback_wt) and ctx.is_ancestor(base_b, cur_head, repo=fallback_wt):
            return cur_head
        if not ctx.is_ancestor(base_a, cur_head, repo=fallback_wt):
            ctx.git("checkout", "--detach", base_a, repo=fallback_wt)
    else:
        ctx.git("worktree", "add", "--detach", str(fallback_wt), base_a)
    res = ctx.git("merge", "--no-ff", "--no-edit", "-m", message, base_b, repo=fallback_wt, check=False)
    if res.returncode != 0:
        raise ReleaseError(f"merge conflict integrating {label} in {fallback_wt}: resolve and commit in {fallback_wt}")
    merged_oid = ctx.resolve_local_ref_or_raise("HEAD", repo=fallback_wt)
    if not ctx.is_ancestor(base_a, merged_oid, repo=fallback_wt) or not ctx.is_ancestor(base_b, merged_oid, repo=fallback_wt):
        raise ReleaseError(f"merged tree in {fallback_wt} is missing required parent")
    return merged_oid

def _guarded_ff_local_dev(ctx: ReleaseContext, target_head: str, expected_base: str | None = None) -> str:
    local_ref = f"refs/heads/{ctx.dev_branch}"
    cur = ctx.resolve_local_ref_or_raise(local_ref)
    if cur == target_head:
        return "already-at-target"
    if (expected_base and cur != expected_base) or not ctx.is_ancestor(cur, target_head):
        ctx.error(f"local {ctx.dev_branch} moved or diverged; fast-forward manually to {target_head}")
        return "pending_manual_ff"
    checkout = _checked_out_worktree(ctx, ctx.dev_branch)
    if checkout is None:
        ctx.git("update-ref", local_ref, target_head, cur)
        return "update-ref"
    if ctx.resolve_local_ref_or_raise("HEAD", repo=checkout) != cur or not ctx.git_no_in_progress_ops(checkout) or not ctx.git_clean(checkout):
        ctx.log(f"warning: remote sync succeeded, manually run git merge --ff-only {target_head} in {checkout}")
        return "pending_manual_ff"
    ctx.git("merge", "--ff-only", target_head, repo=checkout)
    return "checked-out-fast-forward"

# MARK: - Workflow Git & Appcast Steps
def _equivalent_appcast_sync(ctx: ReleaseContext, dev: str, main: str) -> bool:
    """sync-notes can write the same feed on different parents. Check every main-only change."""
    commits = f"{dev}..{main}"
    if ctx.git("merge-base", dev, main, check=False).returncode != 0:
        return False
    if ctx.git("rev-list", "--merges", "-1", commits).stdout.strip():
        return False
    paths = ctx.git("log", "--format=", "--name-only", "--no-renames", "-z", commits).stdout
    if set(paths.rstrip("\0").split("\0")) != {"appcast.xml"}:
        return False
    entry = ctx.git("ls-tree", main, "--", "appcast.xml").stdout
    return entry.startswith("100644 blob ") and entry == ctx.git("ls-tree", dev, "--", "appcast.xml").stdout

def step_sync_local_dev(ctx: ReleaseContext) -> None:
    ctx.require_version()
    ctx.ensure_layout()
    ctx.validate_remote_urls()
    check_active_publication(ctx.source_root, ctx.version, env_map=ctx.env)
    if not ctx.git_no_in_progress_ops(ctx.source_root):
        raise ReleaseError(f"source repo has an in-progress Git operation: {ctx.source_root}")
    _fetch_refs(ctx, ctx.dev_branch, ctx.main_branch)
    local_dev = ctx.resolve_local_ref_or_raise(f"refs/heads/{ctx.dev_branch}")
    remote_dev = ctx.resolve_local_ref_or_raise(_remote_ref(ctx, ctx.dev_branch))
    remote_main = ctx.resolve_local_ref_or_raise(_remote_ref(ctx, ctx.main_branch))
    isolated_sync = not ctx.is_ancestor(remote_main, remote_dev)
    if isolated_sync and not _equivalent_appcast_sync(ctx, remote_dev, remote_main):
        raise ReleaseError(f"{ctx.remote}/{ctx.dev_branch} does not contain {ctx.remote}/{ctx.main_branch}")
    if ctx.dev_sync_worktree.exists():
        _require_clean_wt(ctx, ctx.dev_sync_worktree, "dev-sync worktree")
        sync_head = ctx.resolve_local_ref_or_raise("HEAD", repo=ctx.dev_sync_worktree)
    else:
        sync_head = _merge_tree_or_worktree(ctx, local_dev, remote_dev, f"Merge {ctx.remote}/{ctx.dev_branch} into {ctx.dev_branch}", ctx.dev_sync_worktree, "dev-sync")
    if not ctx.is_ancestor(local_dev, sync_head) or not ctx.is_ancestor(remote_dev, sync_head):
        raise ReleaseError("synced source does not contain both local and remote dev")
    # A resumed dev-sync worktree may only contain the resolution of the first merge.
    sync_head = _merge_tree_or_worktree(ctx, sync_head, remote_main, f"Merge {ctx.remote}/{ctx.main_branch} into {ctx.dev_branch}", ctx.dev_sync_worktree, "dev-sync")
    if not ctx.is_ancestor(remote_main, sync_head):
        raise ReleaseError("synced source does not contain remote main")
    local_update = "isolated-appcast-sync" if isolated_sync else _guarded_ff_local_dev(ctx, sync_head, expected_base=local_dev)
    ctx.state.section("source").update({
        "commit": sync_head, "local_base": local_dev, "remote_dev": remote_dev, "remote_main": remote_main, "local_update": local_update,
    })
    ctx.state.save()
    ctx.log(f"synchronized release source baseline @ {sync_head} ({local_update})")

def verify_review_tree(ctx: ReleaseContext, *, versioned: bool = False) -> None:
    """Only the two Xcode version fields may differ from the reviewed tree."""
    expected = ctx.state.data["review"]["source"]["tree"]
    head = ctx.resolve_local_ref_or_raise("HEAD", repo=ctx.worktree)
    if not ctx.git_clean(ctx.worktree):
        raise ReleaseError("release worktree is dirty")
    if not versioned:
        if ctx.resolve_local_ref_or_raise(f"{head}^{{tree}}") != expected:
            raise ReleaseError("release worktree differs from reviewed source")
        return
    if head != ctx.state.data["release"]["version_commit"]:
        raise ReleaseError("version commit changed")
    project = "Easydict.xcodeproj/project.pbxproj"
    paths = ctx.git("diff", "--name-only", "--no-renames", expected, head).stdout.splitlines()
    if not paths:
        return
    if paths != [project]:
        raise ReleaseError("unexpected files changed after review")
    def without_versions(ref: str) -> str:
        contents = ctx.git("show", f"{ref}:{project}").stdout
        return re.sub(r"(?m)^(\s*(?:CURRENT_PROJECT_VERSION|MARKETING_VERSION) = )[0-9.]+;", r"\1;", contents)
    if without_versions(expected) != without_versions(head):
        raise ReleaseError("unexpected project changes after review")


def step_prepare_release_worktree(ctx: ReleaseContext) -> None:
    from . import notes
    ctx.require_version()
    src_commit = ctx.state.section("source").get("commit") or ""
    if not HEX40_RE.fullmatch(src_commit):
        raise ReleaseError("missing synced source commit")
    wt = ctx.worktree
    branch_ref = f"refs/heads/{ctx.release_branch}"
    if wt.exists():
        _require_clean_wt(ctx, wt, "release worktree")
        legacy = ctx.state.data.get("interrupted_head")
        if legacy and ctx.state.data.get("review") and ctx.resolve_local_ref_or_raise("HEAD", repo=wt) == legacy:
            # Preserve the interrupted version commit before using the reviewed source.
            if ctx.git("branch", "--show-current", repo=wt).stdout.strip() != ctx.release_branch:
                raise ReleaseError("legacy draft branch changed")
            backup = f"{ctx.release_branch}-interrupted-{legacy[:10]}"
            if ctx.resolve_local_ref(f"refs/heads/{backup}") != legacy:
                ctx.git("branch", backup, legacy, repo=wt)
            ctx.git("checkout", "-B", ctx.release_branch, src_commit, repo=wt)
        if ctx.is_replacement and ctx.run_mode == "new":
            ctx.git("checkout", "-B", ctx.release_branch, src_commit, repo=wt)
        if ctx.git("branch", "--show-current", repo=wt).stdout.strip() != ctx.release_branch:
            raise ReleaseError(f"release worktree is not on {ctx.release_branch}")
        if not ctx.is_ancestor(src_commit, ctx.resolve_local_ref_or_raise("HEAD", repo=wt), repo=wt):
            raise ReleaseError("release worktree does not contain synced source commit")
    elif ctx.resolve_local_ref(branch_ref) is not None:
        if ctx.is_replacement:
            ctx.git("worktree", "add", "--force", "-B", ctx.release_branch, str(wt), src_commit)
        else:
            existing = ctx.resolve_local_ref_or_raise(branch_ref)
            if not ctx.is_ancestor(src_commit, existing):
                raise ReleaseError(f"existing branch {ctx.release_branch} does not contain synced source commit")
            ctx.git("worktree", "add", str(wt), ctx.release_branch)
    else:
        ctx.git("worktree", "add", "-b", ctx.release_branch, str(wt), src_commit)
    notes_rel = f"{CHANGELOG_DIR}/{ctx.version}.md"
    if not ctx.notes_file.is_file() or ctx.git("ls-files", "--error-unmatch", "--", notes_rel, repo=wt, check=False).returncode != 0:
        raise ReleaseError(f"release notes must be tracked on {ctx.dev_branch}: {notes_rel}")
    meta = notes.notes_metadata(ctx.notes_file, ctx.version, repo=ctx.repository)
    ctx.state.data["notes"] = meta
    ctx.state.save()
    if ctx.dev_sync_worktree.exists() and ctx.worktree_is_registered(ctx.dev_sync_worktree):
        _require_clean_wt(ctx, ctx.dev_sync_worktree, "dev-sync worktree")
        ctx.git("-c", "status.showUntrackedFiles=all", "worktree", "remove", str(ctx.dev_sync_worktree))
    ctx.log(f"prepared isolated release worktree @ {wt}")

def step_install_appcast(ctx: ReleaseContext) -> None:
    ctx.require_version()
    ctx.require_worktree()
    rel_meta = ctx.state.section("release")
    ctx.verify_notes_snapshot()
    ctx.require_file(ctx.appcast_path)
    prev_beta = ctx.state.section("channel_transition").get("previous_beta_version", "")
    validate_appcast(
        original=ctx.worktree / "appcast.xml", appcast=ctx.appcast_path, archive=ctx.zip_path,
        version=ctx.version, build=rel_meta["build_number"], channel=ctx.channel,
        release_notes_url=ctx.notes_url, notes_file=ctx.notes_file,
        download_url=f"{ctx.download_prefix}Easydict.zip", expected_public_key=ctx.expected_sparkle_public_key(),
        previous_beta_version=prev_beta, env=ctx.env,
    )
    dest = ctx.worktree / "appcast.xml"
    shutil.copy2(ctx.appcast_path, dest)
    os.chmod(dest, 0o644)
    ctx.git("diff", "--check", repo=ctx.worktree)
    ctx.git("add", "--", "appcast.xml", repo=ctx.worktree)
    ctx.git("update-index", "--chmod=-x", "appcast.xml", repo=ctx.worktree)
    subj = f"build(release): add {ctx.version} appcast entry"
    if ctx.git("diff", "--cached", "--quiet", repo=ctx.worktree, check=False).returncode != 0:
        ctx.git("commit", "-m", subj, repo=ctx.worktree)
    elif ctx.git("log", "-1", "--format=%s", repo=ctx.worktree).stdout.strip() != subj:
        raise ReleaseError("appcast candidate produced no publishable change")

def step_push_draft_refs(ctx: ReleaseContext) -> None:
    ctx.require_version()
    ctx.verify_notes_snapshot()
    _require_clean_wt(ctx, ctx.worktree, "release worktree")
    ctx.validate_remote_urls()
    rel_meta = ctx.state.section("release")
    vc = rel_meta["version_commit"]
    appcast_commit = ctx.resolve_local_ref_or_raise("HEAD", repo=ctx.worktree)
    if not ctx.is_ancestor(vc, appcast_commit):
        raise ReleaseError("Draft appcast commit does not contain version commit")
    ctx.verify_appcast_file_mode(appcast_commit, "Draft appcast commit")
    tag_r, tag_p, rel_r = f"refs/tags/{ctx.version}", f"refs/tags/{ctx.version}^{{}}", f"refs/heads/{ctx.release_branch}"
    r_map = ctx.remote_refs(tag_r, tag_p, rel_r)
    rem_tag, rem_peel, rem_rel = r_map.get(tag_r, ""), r_map.get(tag_p, ""), r_map.get(rel_r, "")
    if ctx.is_replacement:
        rep = ctx.state.section("replacement")
        if rem_tag != rep["old_tag_oid"]:
            raise ReleaseError(f"remote Tag {ctx.version} changed externally")
        if rem_rel != ("" if rep["old_release_branch_oid"] == "missing" else rep["old_release_branch_oid"]):
            raise ReleaseError(f"remote {ctx.release_branch} changed externally")
        ctx.git("tag", "-a", "-f", ctx.version, vc, "-m", f"Release {ctx.version}", repo=ctx.worktree)
        tag_oid = ctx.resolve_local_ref_or_raise(tag_r)
        ctx.git("-c", "push.followTags=false", "push", "--atomic",
                f"--force-with-lease={rel_r}:{rem_rel}", f"--force-with-lease={tag_r}:{rem_tag}",
                ctx.remote, f"{appcast_commit}:{rel_r}", f"{tag_oid}:{tag_r}")
        rep["refs_replaced"] = True
    else:
        local_tag = ctx.resolve_local_ref(tag_r)
        if local_tag is None or ctx.git("rev-parse", f"{tag_r}^{{commit}}").stdout.strip() != vc or ctx.git("cat-file", "-t", tag_r, check=False).stdout.strip() != "tag":
            if local_tag is not None:
                raise ReleaseError(f"local tag {ctx.version} already exists pointing elsewhere")
            ctx.git("tag", "-a", ctx.version, vc, "-m", f"Release {ctx.version}", repo=ctx.worktree)
        tag_oid = ctx.resolve_local_ref_or_raise(tag_r)
        if rem_tag and (rem_tag != tag_oid or (rem_peel or rem_tag) != vc):
            raise ReleaseError(f"remote Tag {ctx.version} already exists; use --replace-draft")
        if rem_rel and not ctx.is_ancestor(rem_rel, appcast_commit):
            raise ReleaseError(f"remote {ctx.release_branch} diverged")
        leases, refspecs = [], []
        if rem_rel != appcast_commit:
            leases.append(f"--force-with-lease={rel_r}:{rem_rel}")
            refspecs.append(f"{appcast_commit}:{rel_r}")
        if not rem_tag:
            leases.append(f"--force-with-lease={tag_r}:")
            refspecs.append(f"{tag_oid}:{tag_r}")
        if refspecs:
            ctx.git("-c", "push.followTags=false", "push", "--atomic", *leases, ctx.remote, *refspecs)
    ctx.state.section("draft_refs").update({"version_commit": vc, "appcast_commit": appcast_commit, "tag_oid": tag_oid})
    ctx.state.save()
    ctx.log(f"pushed isolated Draft branch {ctx.release_branch} and Tag {ctx.version}")

def verify_draft_tag(ctx: ReleaseContext) -> None:
    draft = ctx.state.section("draft_refs")
    tag, peeled = ctx.remote_tag_oids()
    if not tag or tag != draft.get("tag_oid") or (peeled or tag) != draft.get("version_commit"):
        raise ReleaseError(f"remote tag {ctx.version} no longer matches the verified Draft")

def step_prepare_publish_git(ctx: ReleaseContext) -> None:
    ctx.require_version()
    ctx.require_worktree()
    ctx.validate_remote_urls()
    check_active_publication(ctx.source_root, ctx.version, env_map=ctx.env)
    verify_draft_tag(ctx)
    rel_meta = ctx.state.section("release")
    draft = ctx.state.section("draft_refs")
    ctx.verify_notes_snapshot()
    _fetch_refs(ctx, ctx.dev_branch, ctx.main_branch, ctx.release_branch)
    local_dev = ctx.resolve_local_ref_or_raise(f"refs/heads/{ctx.dev_branch}")
    rem_dev = ctx.resolve_local_ref_or_raise(_remote_ref(ctx, ctx.dev_branch))
    rem_main = ctx.resolve_local_ref_or_raise(_remote_ref(ctx, ctx.main_branch))
    rem_rel = ctx.resolve_local_ref_or_raise(_remote_ref(ctx, ctx.release_branch))
    if rem_rel != draft["appcast_commit"]:
        raise ReleaseError(f"remote {ctx.release_branch} does not match Draft appcast commit")
    if not ctx.is_ancestor(rem_main, draft["appcast_commit"]):
        raise ReleaseError(f"remote {ctx.main_branch} advanced outside Draft; rebuild Draft before publishing")
    ctx.verify_appcast_file_mode(draft["appcast_commit"], "Draft appcast commit")
    extra = ctx.git("rev-list", "--oneline", f"^{draft['appcast_commit']}", f"^{rem_dev}", f"refs/heads/{ctx.dev_branch}").stdout.strip()
    if extra:
        raise ReleaseError(f"local {ctx.dev_branch} has unpushed commits added after Draft approval:\n{extra}")
    co = _checked_out_worktree(ctx, ctx.dev_branch)
    if co and (ctx.resolve_local_ref_or_raise("HEAD", repo=co) != local_dev or not ctx.git_no_in_progress_ops(co) or not ctx.git_clean(co)):
        raise ReleaseError(f"checked-out local {ctx.dev_branch} must be clean before Publish: {co}")
    prepared_head = _merge_tree_or_worktree(
        ctx, rem_dev, draft["appcast_commit"], f"Merge {ctx.release_branch} into {ctx.dev_branch}", ctx.publish_integration_worktree, "publish-integration"
    )
    ctx.state.section("publish").update({
        "prepared_head": prepared_head, "local_dev_base": local_dev, "remote_dev_base": rem_dev,
        "remote_main_base": rem_main, "remote_release_base": rem_rel, "appcast_commit": draft["appcast_commit"],
        "version_commit": rel_meta["version_commit"],
    })
    ctx.state.save()
    ctx.log(f"publish merge preflight completed @ {prepared_head}")

def _reconcile_main_head(ctx: ReleaseContext, remote_main: str, appcast_head: str, pub: dict[str, Any]) -> str:
    ctx.state_dir.mkdir(parents=True, exist_ok=True)
    if ctx.is_ancestor(remote_main, appcast_head):
        ctx.published_appcast_path.write_bytes(ctx.git("cat-file", "-p", f"{appcast_head}:appcast.xml").stdout.encode("utf-8"))
        return appcast_head
    if not ctx.is_ancestor(pub["remote_main_base"], remote_main):
        raise ReleaseError(f"remote {ctx.main_branch} rewrote history after publication; manual reconciliation required")
    for p in ctx.run(["git", "-C", str(ctx.source_root), "diff-tree", "-z", "-r", "--no-renames", "--name-only", pub["remote_main_base"], remote_main]).stdout.split("\x00"):
        if p and p != "appcast.xml" and not (p.startswith(f"{CHANGELOG_DIR}/") and p.endswith(".md") and p != f"{CHANGELOG_DIR}/{ctx.version}.md"):
            raise ReleaseError(f"remote {ctx.main_branch} diverged with disallowed changes ({p})")
    reconciled = _merge_tree_or_worktree(
        ctx, remote_main, appcast_head, f"Merge {ctx.release_branch} into {ctx.main_branch}", ctx.publish_main_integration_worktree, "publish-main-integration"
    )
    ctx.verify_appcast_file_mode(reconciled, "reconciled main head")
    ctx.published_appcast_path.write_bytes(ctx.git("cat-file", "-p", f"{reconciled}:appcast.xml").stdout.encode("utf-8"))
    return reconciled

def step_push_published_refs(ctx: ReleaseContext) -> None:
    ctx.require_version()
    ctx.require_worktree()
    ctx.validate_remote_urls()
    pub = ctx.state.section("publish")
    draft = ctx.state.section("draft_refs")
    appcast_head = draft["appcast_commit"]
    _fetch_refs(ctx, ctx.dev_branch, ctx.main_branch, ctx.release_branch)
    rem_dev = ctx.resolve_local_ref_or_raise(_remote_ref(ctx, ctx.dev_branch))
    rem_main = ctx.resolve_local_ref_or_raise(_remote_ref(ctx, ctx.main_branch))
    rem_rel = ctx.resolve_local_ref_or_raise(_remote_ref(ctx, ctx.release_branch))
    if rem_rel != pub["remote_release_base"] or rem_rel != appcast_head:
        raise ReleaseError("remote release branch moved after publish preflight")
    if not ctx.is_ancestor(pub["remote_dev_base"], rem_dev):
        raise ReleaseError(f"remote {ctx.dev_branch} dropped commits from saved base")
    main_head = _reconcile_main_head(ctx, rem_main, appcast_head, pub)
    int_head = _merge_tree_or_worktree(ctx, rem_dev, pub["prepared_head"], f"Merge prepared publish integration into {ctx.dev_branch}", ctx.publish_integration_worktree, "publish-integration")
    int_head = _merge_tree_or_worktree(ctx, int_head, main_head, f"Merge reconciled {ctx.main_branch} into {ctx.dev_branch}", ctx.publish_integration_worktree, "publish-integration")
    ctx.verify_appcast_file_mode(int_head, "publish integration head")
    leases, refspecs = [], []
    for cur_oid, new_oid, refname in (
        (rem_dev, int_head, f"refs/heads/{ctx.dev_branch}"),
        (rem_main, main_head, f"refs/heads/{ctx.main_branch}"),
    ):
        if cur_oid != new_oid:
            leases.append(f"--force-with-lease={refname}:{cur_oid}")
            refspecs.append(f"{new_oid}:{refname}")
    verify_draft_tag(ctx)
    if refspecs:
        ctx.git("-c", "push.followTags=false", "push", "--atomic", *leases, ctx.remote, *refspecs)
    mode = _guarded_ff_local_dev(ctx, int_head, expected_base=pub["local_dev_base"])
    pub.update({"integration_head": int_head, "main_head": main_head, "local_dev_update_mode": mode})
    ctx.state.save()
    ctx.log(f"remote refs published (dev={int_head}, main={main_head}, local={mode})")

def cleanup_release_worktrees_and_remote_branch(ctx: ReleaseContext) -> None:
    rel_ref = f"refs/heads/{ctx.release_branch}"
    expected_appcast = ctx.state.section("publish").get("appcast_commit") or ctx.state.section("draft_refs").get("appcast_commit", "")
    rem_rel = ctx.remote_refs(rel_ref).get(rel_ref, "")
    if rem_rel and rem_rel != expected_appcast:
        raise ReleaseError("remote release branch changed before cleanup")
    if rem_rel:
        ctx.git("-c", "push.followTags=false", "push", f"--force-with-lease={rel_ref}:{rem_rel}", ctx.remote, f":{rel_ref}")
    for wt in (ctx.publish_integration_worktree, ctx.publish_main_integration_worktree, ctx.worktree, ctx.dev_sync_worktree):
        if wt.exists() and ctx.worktree_is_registered(wt):
            _require_clean_wt(ctx, wt, wt.name)
            ctx.git("-c", "status.showUntrackedFiles=all", "worktree", "remove", str(wt))
    if ctx.resolve_local_ref(rel_ref) is not None:
        if ctx.is_ancestor(rel_ref, _remote_ref(ctx, ctx.main_branch)) or ctx.is_ancestor(rel_ref, f"refs/heads/{ctx.dev_branch}"):
            ctx.git("branch", "-D", ctx.release_branch)
