#!/usr/bin/env python3
"""Unified CLI entrypoint for Easydict release workflow steps and lifecycle actions."""
from __future__ import annotations

from pathlib import Path
import sys

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from release_pkg import appcast, build_cache, git_flow, github_verify, lifecycle, package_notary  # noqa: E402
from release_pkg.core import ReleaseContext, ReleaseError, validate_release_credential  # noqa: E402

_STEP_MODULES = (
    (appcast, ("generate_appcast_candidate", "install_appcast", "prepare_channel_transition")),
    (build_cache, ("archive_application", "export_application", "update_version")),
    (git_flow, (
        "archive_replaced_local_state", "cleanup_draft_replacement", "cleanup_release_worktree",
        "cleanup_remote_release_branch", "prepare_publish_git", "prepare_release_worktree",
        "push_draft_refs", "push_published_refs", "sync_local_dev",
    )),
    (github_verify, (
        "create_github_draft", "delete_replaced_github_draft", "promote_previous_github_release",
        "publish_github_release", "revalidate_draft_replacement", "snapshot_draft_replacement",
        "verify_github_draft", "verify_github_release", "verify_local_release",
        "verify_public_release_assets", "verify_remote_release",
    )),
    (lifecycle, ("preflight_environment", "preflight_publish", "preflight_release")),
    (package_notary, ("create_notarized_dmg", "create_sparkle_zip", "notarize_application")),
)
STEP_HANDLERS = {name: getattr(mod, f"step_{name}") for mod, names in _STEP_MODULES for name in names}


def main(argv: list[str] | None = None) -> int:
    args = list(sys.argv[1:] if argv is None else argv)
    try:
        if args and args[0] == "step":
            if len(args) != 2 or args[1] not in STEP_HANDLERS:
                raise ReleaseError(f"unknown release step: {args[1:]}")
            STEP_HANDLERS[args[1]](ReleaseContext.from_env())
            return 0
        if args and args[0] == "auth-validate":
            if len(args) not in (2, 3):
                raise ReleaseError("usage: release.py auth-validate <path> [profile]")
            validate_release_credential(Path(args[1]), args[2] if len(args) == 3 else None)
            return 0
        return lifecycle.cli_main(args, SCRIPT_DIR)
    except ReleaseError as error:
        print(f"error: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
