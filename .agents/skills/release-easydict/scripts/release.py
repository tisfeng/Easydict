#!/usr/bin/env python3
"""Unified CLI entrypoint for Easydict release workflow steps and actions."""

from __future__ import annotations

import argparse
import json
from pathlib import Path
import sys

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from release_pkg.appcast import (  # noqa: E402
    set_release_notes_link,
    step_generate_appcast_candidate,
    step_install_appcast,
    step_prepare_channel_transition,
    validate_appcast,
)
from release_pkg.build_cache import (  # noqa: E402
    compute_build_fingerprint,
    parse_keep_count,
    prune_derived_data,
    step_archive_application,
    step_export_application,
    step_update_version,
    touch_usage,
    validate_derived_data_root,
)
from release_pkg.core import ReleaseContext, ReleaseError, validate_release_credential  # noqa: E402
from release_pkg.github_verify import (  # noqa: E402
    step_create_github_draft,
    step_delete_replaced_github_draft,
    step_promote_previous_github_release,
    step_publish_github_release,
    step_revalidate_draft_replacement,
    step_snapshot_draft_replacement,
    step_verify_github_draft,
    step_verify_github_release,
    step_verify_local_release,
    step_verify_public_release_assets,
    step_verify_remote_release,
    verify_github_release_ready,
    verify_previous_release_ready,
    verify_published_refs,
)
from release_pkg.package_notary import (  # noqa: E402
    step_create_notarized_dmg,
    step_create_sparkle_zip,
    step_notarize_application,
)


STEP_HANDLERS = {
    "snapshot_draft_replacement": step_snapshot_draft_replacement,
    "update_version": step_update_version,
    "archive_application": step_archive_application,
    "export_application": step_export_application,
    "notarize_application": step_notarize_application,
    "create_sparkle_zip": step_create_sparkle_zip,
    "create_notarized_dmg": step_create_notarized_dmg,
    "generate_appcast_candidate": step_generate_appcast_candidate,
    "verify_local_release": step_verify_local_release,
    "revalidate_draft_replacement": step_revalidate_draft_replacement,
    "prepare_channel_transition": step_prepare_channel_transition,
    "install_appcast": step_install_appcast,
    "delete_replaced_github_draft": step_delete_replaced_github_draft,
    "create_github_draft": step_create_github_draft,
    "verify_github_draft": step_verify_github_draft,
    "publish_github_release": step_publish_github_release,
    "verify_public_release_assets": step_verify_public_release_assets,
    "verify_github_release": step_verify_github_release,
    "promote_previous_github_release": step_promote_previous_github_release,
    "verify_remote_release": step_verify_remote_release,
}


def _run_helper(args: list[str]) -> int:
    if not args:
        raise ReleaseError("missing helper command")
    sub = args[0]
    if sub == "appcast-validate":
        p = argparse.ArgumentParser()
        for f in ("--original", "--appcast", "--archive", "--version", "--build", "--channel", "--release-notes-url", "--notes-file", "--download-url", "--expected-public-key"):
            p.add_argument(f, required=True)
        p.add_argument("--previous-beta-version", default="")
        a = p.parse_args(args[1:])
        validate_appcast(
            original=Path(a.original), appcast=Path(a.appcast), archive=Path(a.archive),
            version=a.version, build=a.build, channel=a.channel,
            release_notes_url=a.release_notes_url, notes_file=Path(a.notes_file),
            download_url=a.download_url, expected_public_key=a.expected_public_key,
            previous_beta_version=a.previous_beta_version, script_dir=SCRIPT_DIR,
        )
        return 0
    if sub == "appcast-set-link":
        p = argparse.ArgumentParser()
        for f in ("--appcast", "--version", "--build", "--url", "--notes-file"):
            p.add_argument(f, required=True)
        a = p.parse_args(args[1:])
        set_release_notes_link(Path(a.appcast), a.version, a.build, a.url, Path(a.notes_file), SCRIPT_DIR)
        return 0
    if sub == "verify-ready":
        ctx = ReleaseContext.from_env()
        ctx.load_release_metadata()
        verify_github_release_ready(ctx)
        return 0
    if sub == "verify-previous-ready":
        ctx = ReleaseContext.from_env()
        ctx.load_release_metadata()
        verify_previous_release_ready(ctx)
        return 0
    if sub == "verify-published-refs":
        ctx = ReleaseContext.from_env()
        meta = ctx.load_release_metadata()
        verify_published_refs(ctx, meta)
        return 0
    if sub == "build-cache":
        return _run_build_cache_helper(args[1:])
    raise ReleaseError(f"unknown helper command: {sub}")


def _run_build_cache_helper(args: list[str]) -> int:
    p = argparse.ArgumentParser()
    sp = p.add_subparsers(dest="cmd", required=True)
    fp = sp.add_parser("fingerprint")
    for f in ("--build-worktree", "--xcode-version", "--sdk-version", "--sdk-build-version", "--scheme", "--configuration", "--destination", "--team", "--identity", "--enable-cas"):
        fp.add_argument(f, required=True)
    fp.add_argument("--flag", action="append", default=[])
    vr = sp.add_parser("validate-root")
    vr.add_argument("--source-root", required=True)
    vr.add_argument("--derived-data-root", required=True)
    vkc = sp.add_parser("validate-keep-count")
    vkc.add_argument("--value", required=True)
    tu = sp.add_parser("touch-usage")
    for f in ("--source-root", "--derived-data-root", "--target-dir"):
        tu.add_argument(f, required=True)
    pr = sp.add_parser("prune")
    for f in ("--source-root", "--derived-data-root", "--active-fingerprint"):
        pr.add_argument(f, required=True)
    pr.add_argument("--keep-count", default="3")
    a = p.parse_args(args)
    if a.cmd == "fingerprint":
        print(compute_build_fingerprint(
            build_worktree=Path(a.build_worktree), xcode_version=a.xcode_version, sdk_version=a.sdk_version,
            sdk_build_version=a.sdk_build_version, scheme=a.scheme, configuration=a.configuration,
            destination=a.destination, team=a.team, identity=a.identity, enable_cas=a.enable_cas, flags=a.flag,
        ))
    elif a.cmd == "validate-root":
        print(validate_derived_data_root(Path(a.source_root), Path(a.derived_data_root)))
    elif a.cmd == "validate-keep-count":
        print(parse_keep_count(a.value))
    elif a.cmd == "touch-usage":
        print(touch_usage(Path(a.source_root), Path(a.derived_data_root), Path(a.target_dir)))
    elif a.cmd == "prune":
        print(json.dumps(prune_derived_data(
            source_root=Path(a.source_root), derived_data_root=Path(a.derived_data_root),
            active_fingerprint=a.active_fingerprint, keep_count=parse_keep_count(a.keep_count),
        )))
    return 0


def main(argv: list[str] | None = None) -> int:
    args = list(sys.argv[1:] if argv is None else argv)
    if not args:
        print("usage: release.py <step|auth-validate|helper> ...", file=sys.stderr)
        return 2
    cmd = args[0]
    try:
        if cmd == "step":
            if len(args) != 2 or args[1] not in STEP_HANDLERS:
                raise ReleaseError(f"unknown release step: {args[1:]}")
            ctx = ReleaseContext.from_env()
            STEP_HANDLERS[args[1]](ctx)
            return 0
        if cmd == "auth-validate":
            if len(args) not in (2, 3):
                raise ReleaseError("usage: release.py auth-validate <path> [profile]")
            validate_release_credential(Path(args[1]), args[2] if len(args) == 3 else None)
            return 0
        if cmd == "helper":
            return _run_helper(args[1:])
        raise ReleaseError(f"unknown command: {cmd}")
    except ReleaseError as error:
        print(f"error: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
