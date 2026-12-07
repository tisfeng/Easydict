"""Sparkle appcast generation, predecessor beta promotion, XML editing, and Ed25519 verification."""

from __future__ import annotations

import base64
import binascii
import copy
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET
import zipfile

from .core import (
    SPARKLE_NS,
    ReleaseContext,
    ReleaseError,
    atomic_write_bytes,
    configure_sparkle_signing_env,
    resolve_openssl_bin,
    serialize_appcast,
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
    return "" if el is None or el.text is None else el.text


def _plain_val(item: ET.Element, name: str) -> str:
    el = item.find(name)
    return "" if el is None or el.text is None else el.text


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


def _find_target(tree: ET.ElementTree, version: str, build: str) -> ET.Element:
    items = items_by_key(tree)
    if (version, build) not in items:
        raise ReleaseError(f"appcast does not contain {version} ({build})")
    return items[(version, build)]


def _canonical_item(item: ET.Element) -> bytes:
    clone = copy.deepcopy(item)
    for el in clone.iter():
        if el.text is not None and not el.text.strip():
            el.text = None
        if el.tail is not None and not el.tail.strip():
            el.tail = None
    return ET.tostring(clone, encoding="UTF-8")


def read_item_descriptions(item: ET.Element) -> list[tuple[str | None, str]]:
    """Return ordered `(xml:lang, text)` pairs for every `<description>` child."""
    return [(el.get(XML_LANG_ATTR), el.text or "") for el in item.findall("description")]


def replace_item_descriptions(
    item: ET.Element, descriptions: list[tuple[str | None, str]]
) -> None:
    """Replace all `<description>` children on `item`, validating Sparkle `xml:lang` rules."""
    if not descriptions:
        raise ValueError("descriptions must not be empty")
    if len(descriptions) > 1 and any(lang is None or not lang.strip() for lang, _ in descriptions):
        raise ValueError("multiple appcast descriptions require explicit xml:lang attributes")
    for old in list(item.findall("description")):
        item.remove(old)
    children = list(item)
    pub = item.find("pubDate")
    insert_index = children.index(pub) + 1 if pub is not None else 0
    for lang, html in descriptions:
        desc = ET.Element("description")
        if lang is not None:
            desc.set(XML_LANG_ATTR, lang)
        desc.text = html
        item.insert(insert_index, desc)
        insert_index += 1


def canonical_item_without_descriptions(item: ET.Element) -> bytes:
    """Serialize an appcast `<item>` without any `<description>` elements for invariance checks."""
    clone = copy.deepcopy(item)
    for el in clone.iter():
        if el.text is not None and not el.text.strip():
            el.text = None
        if el.tail is not None and not el.tail.strip():
            el.tail = None
    for desc in list(clone.findall("description")):
        clone.remove(desc)
    return ET.tostring(clone, encoding="UTF-8")


def _req_eq(actual: object, expected: object, label: str) -> None:
    if actual != expected:
        raise ReleaseError(f"{label}: expected {expected!r}, got {actual!r}")


def _render_notes_descriptions(notes_file: Path, version: str, script_dir: Path) -> list[tuple[str | None, str]]:
    del script_dir
    from . import notes_sync
    return notes_sync.render_appcast_descriptions(notes_sync.read_notes(notes_file, version))


def set_release_notes_link(appcast_path: Path, version: str, build: str, url: str, notes_file: Path, script_dir: Path) -> None:
    tree = parse_appcast(appcast_path)
    item = _find_target(tree, version, build)
    replace_item_descriptions(item, _render_notes_descriptions(notes_file, version, script_dir))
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
    atomic_write_bytes(appcast_path, serialize_appcast(tree))


def set_release_notes_description(appcast_path: Path, version: str, build: str, notes_file: Path, script_dir: Path) -> None:
    tree = parse_appcast(appcast_path)
    item = _find_target(tree, version, build)
    replace_item_descriptions(item, _render_notes_descriptions(notes_file, version, script_dir))
    atomic_write_bytes(appcast_path, serialize_appcast(tree))


def find_previous_beta(appcast_path: Path, version: str, build: str, channel: str) -> str:
    if channel != "beta":
        return ""
    tree = parse_appcast(appcast_path)
    cur = _find_target(tree, version, build)
    _req_eq(_item_val(cur, "channel"), "beta", "Sparkle channel")
    items = tree.getroot().findall("./channel/item")
    for item in items[items.index(cur) + 1 :]:
        v = _item_val(item, "shortVersionString")
        if v != version and _item_val(item, "channel") == "beta":
            return v
    return ""


def promote_previous_beta(appcast_path: Path, version: str, build: str, previous_version: str) -> None:
    if not previous_version:
        return
    tree = parse_appcast(appcast_path)
    cur = _find_target(tree, version, build)
    _req_eq(_item_val(cur, "channel"), "beta", "Sparkle channel")
    matches = [i for i in tree.getroot().findall("./channel/item") if _item_val(i, "shortVersionString") == previous_version]
    _req_eq(len(matches), 1, f"previous beta item count for {previous_version}")
    prev = matches[0]
    ch = prev.find(sparkle_tag("channel"))
    if ch is None:
        return
    _req_eq(ch.text, "beta", "previous Sparkle channel")
    prev.remove(ch)
    atomic_write_bytes(appcast_path, serialize_appcast(tree))


def read_app_info_plist_from_zip(archive_path: Path) -> tuple[str, str]:
    try:
        with zipfile.ZipFile(archive_path, "r") as zf:
            cands = [n for n in zf.namelist() if n == "Easydict.app/Contents/Info.plist" or n.endswith("/Easydict.app/Contents/Info.plist")]
            member = "Easydict.app/Contents/Info.plist" if "Easydict.app/Contents/Info.plist" in cands else (cands[0] if len(cands) == 1 else "")
            if not member:
                raise ReleaseError(f"archive {archive_path} must contain Easydict.app/Contents/Info.plist")
            plist_data = plistlib.loads(zf.read(member))
    except (OSError, zipfile.BadZipFile, plistlib.InvalidFileException) as error:
        raise ReleaseError(f"failed to read Info.plist from archive {archive_path}: {error}") from error
    if not isinstance(plist_data, dict):
        raise ReleaseError(f"invalid Info.plist payload in archive {archive_path}")
    min_sys, pub_key = plist_data.get("LSMinimumSystemVersion"), plist_data.get("SUPublicEDKey")
    if not isinstance(min_sys, str) or not min_sys.strip():
        raise ReleaseError(f"LSMinimumSystemVersion missing from archive Info.plist: {archive_path}")
    if not isinstance(pub_key, str) or not pub_key.strip():
        raise ReleaseError(f"SUPublicEDKey missing from archive Info.plist: {archive_path}")
    return min_sys.strip(), pub_key.strip()


def verify_ed25519_signature(archive_path: Path, signature_b64: str, public_key_b64: str, env: dict[str, str] | None = None) -> None:
    try:
        raw_pub = base64.b64decode(public_key_b64, validate=True)
    except (binascii.Error, ValueError) as error:
        raise ReleaseError(f"invalid base64 Sparkle public key: {error}") from error
    if len(raw_pub) != 32:
        raise ReleaseError(f"Sparkle public key must decode to 32 bytes, got {len(raw_pub)}")
    try:
        raw_sig = base64.b64decode(signature_b64, validate=True)
    except (binascii.Error, ValueError) as error:
        raise ReleaseError(f"invalid base64 Sparkle EdDSA signature: {error}") from error
    if len(raw_sig) != 64:
        raise ReleaseError(f"Sparkle EdDSA signature must decode to 64 bytes, got {len(raw_sig)}")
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
        raise ReleaseError(f"Sparkle Ed25519 signature verification failed: {res.stderr.strip() or res.stdout.strip() or 'verification failed'}")


def validate_appcast(
    *,
    original: Path,
    appcast: Path,
    archive: Path,
    version: str,
    build: str,
    channel: str,
    release_notes_url: str,
    notes_file: Path,
    download_url: str,
    expected_public_key: str,
    previous_beta_version: str = "",
    script_dir: Path,
    env: dict[str, str] | None = None,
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

    item = cand_items[target_key]
    _req_eq(_plain_val(item, "title"), version, "item title")
    if not _plain_val(item, "pubDate"):
        raise ReleaseError("target appcast item has no publication date")
    _req_eq(_item_val(item, "fullReleaseNotesLink") or _item_val(item, "releaseNotesLink"), release_notes_url, "release notes URL")
    actual_descriptions = read_item_descriptions(item)
    if not actual_descriptions:
        raise ReleaseError("target appcast item has no release notes description")
    if len(actual_descriptions) > 1 and any(lang is None or not lang.strip() for lang, _ in actual_descriptions):
        raise ReleaseError("multiple appcast descriptions require explicit xml:lang attributes")
    _req_eq(actual_descriptions, _render_notes_descriptions(notes_file, version, script_dir), "release notes description")
    if not expected_public_key.strip():
        raise ReleaseError("expected_public_key must be non-empty")
    min_sys, arch_pub = read_app_info_plist_from_zip(archive)
    _req_eq(arch_pub, expected_public_key.strip(), "Sparkle public key")
    _req_eq(_item_val(item, "minimumSystemVersion"), min_sys, "minimum system version")
    _req_eq(_item_val(item, "channel"), "beta" if channel == "beta" else "", "Sparkle channel")
    enclosure = item.find("enclosure")
    if enclosure is None:
        raise ReleaseError("target appcast item has no enclosure")
    _req_eq(enclosure.get("url"), download_url, "download URL")
    _req_eq(enclosure.get("length"), str(archive.stat().st_size), "archive length")
    _req_eq(enclosure.get("type"), "application/octet-stream", "archive content type")
    sig = enclosure.get(sparkle_tag("edSignature"), "")
    if not sig:
        raise ReleaseError("target enclosure has no Sparkle EdDSA signature")
    verify_ed25519_signature(archive, sig, arch_pub, env=env)


def resolve_generate_appcast(ctx: ReleaseContext, meta: dict[str, str] | None = None) -> Path:
    vc = (meta or {}).get("RELEASE_VERSION_COMMIT", "")
    gen = ctx.env.get("GENERATE_APPCAST", "")
    sdir = ctx.env.get("SPARKLE_BIN_DIR", "")
    if gen:
        cand = Path(gen)
    elif sdir:
        cand = Path(sdir) / "generate_appcast"
    elif ctx.attempt_metadata_path.is_file() or ctx.env.get("RELEASE_ATTEMPT_ID") or (ctx.tools_sparkle_dir / "generate_appcast").is_file():
        cand = ctx.tools_sparkle_dir / "generate_appcast"
        if not cand.is_file() or not os.access(cand, os.X_OK):
            raise ReleaseError(f"staged Sparkle executable missing for Phase 2 release: {cand}")
        marker = ctx.tools_sparkle_dir / ".staged-commit"
        if not marker.is_file():
            raise ReleaseError("staged Sparkle tools lack .staged-commit provenance marker")
        if vc and marker.read_text(encoding="utf-8").strip() != vc:
            raise ReleaseError(f"staged Sparkle tools belong to commit {marker.read_text(encoding='utf-8').strip()}, expected {vc}")
    elif which_gen := shutil.which("generate_appcast"):
        cand = Path(which_gen)
    else:
        from .core import read_env_file
        bmeta = read_env_file(ctx.build_metadata_path, error_type=ReleaseError) if ctx.build_metadata_path.is_file() else {}
        dd = Path(bmeta.get("RELEASE_BUILD_DERIVED_DATA") or (ctx.release_dir / "derived-data"))
        cand = dd / "SourcePackages/artifacts/sparkle/Sparkle/bin/generate_appcast"
    if not cand.is_file() or not os.access(cand, os.X_OK):
        raise ReleaseError(f"Sparkle generate_appcast not found: {cand}")
    return cand


def validate_candidate_appcast(ctx: ReleaseContext, original_path: Path, build_number: str) -> None:
    expected_pub = ctx.expected_sparkle_public_key()
    prev_beta = ""
    if ctx.channel_transition_path.is_file():
        prev_beta = ctx.load_channel_transition().get("RELEASE_PREVIOUS_BETA_VERSION", "")
    validate_appcast(
        original=original_path, appcast=ctx.appcast_path, archive=ctx.zip_path,
        version=ctx.version, build=build_number, channel=ctx.channel,
        release_notes_url=ctx.notes_url, notes_file=ctx.notes_file,
        download_url=f"{ctx.download_prefix}Easydict.zip", expected_public_key=expected_pub,
        previous_beta_version=prev_beta, script_dir=ctx.script_dir, env=ctx.env,
    )


def step_generate_appcast_candidate(ctx: ReleaseContext) -> None:
    ctx.require_version()
    with ctx.timed_step("generate_appcast_candidate"):
        ctx.require_worktree()
        meta = ctx.load_release_metadata()
        ctx.verify_notes_snapshot()
        ctx.require_file(ctx.zip_path)
        ctx.require_file(ctx.worktree / "appcast.xml")
        key_path = configure_sparkle_signing_env(ctx.env)
        gen = resolve_generate_appcast(ctx, meta)
        ctx.safe_reset_dir(ctx.appcast_dir)
        shutil.copy2(ctx.worktree / "appcast.xml", ctx.appcast_path)
        shutil.copy2(ctx.zip_path, ctx.appcast_dir / "Easydict.zip")
        cmd = [
            str(gen), "--ed-key-file", str(key_path), "--download-url-prefix", ctx.download_prefix,
            "--versions", meta["RELEASE_SAVED_BUILD"], "--maximum-versions", "0",
            *(["--channel", "beta"] if ctx.channel == "beta" else []),
            str(ctx.appcast_dir),
        ]
        ctx.log("generating Sparkle appcast candidate")
        ctx.run(cmd)
        ctx.require_file(ctx.appcast_path)
        set_release_notes_link(ctx.appcast_path, ctx.version, meta["RELEASE_SAVED_BUILD"], ctx.notes_url, ctx.notes_file, ctx.script_dir)
        ctx.run(["xmllint", "--noout", str(ctx.appcast_path)])
        validate_candidate_appcast(ctx, ctx.worktree / "appcast.xml", meta["RELEASE_SAVED_BUILD"])


def step_prepare_channel_transition(ctx: ReleaseContext) -> None:
    ctx.require_version()
    with ctx.timed_step("prepare_channel_transition"):
        ctx.require_worktree()
        meta = ctx.load_release_metadata()
        ctx.verify_notes_snapshot()
        ctx.require_file(ctx.worktree / "appcast.xml")
        ctx.require_file(ctx.appcast_path)
        build = meta["RELEASE_SAVED_BUILD"]
        if not ctx.channel_transition_path.is_file():
            prev = find_previous_beta(ctx.appcast_path, ctx.version, build, ctx.channel)
            ctx.write_channel_transition(prev)
        prev_beta = ctx.load_channel_transition().get("RELEASE_PREVIOUS_BETA_VERSION", "")
        if prev_beta:
            promote_previous_beta(ctx.appcast_path, ctx.version, build, prev_beta)
            ctx.log(f"previous beta prepared for stable promotion: {prev_beta}")
        else:
            ctx.log("no previous beta requires promotion")
        validate_candidate_appcast(ctx, ctx.worktree / "appcast.xml", build)


def step_install_appcast(ctx: ReleaseContext) -> None:
    ctx.require_version()
    with ctx.timed_step("install_appcast"):
        ctx.require_worktree()
        meta = ctx.load_release_metadata()
        ctx.verify_notes_snapshot()
        ctx.require_file(ctx.appcast_path)
        validate_candidate_appcast(ctx, ctx.worktree / "appcast.xml", meta["RELEASE_SAVED_BUILD"])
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
