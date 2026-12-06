#!/usr/bin/env python3
"""Unified CLI entrypoint for Easydict release workflow steps and lifecycle actions."""

from __future__ import annotations

from pathlib import Path
import sys

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from release_pkg.appcast import (  # noqa: E402
    step_generate_appcast_candidate,
    step_install_appcast,
    step_prepare_channel_transition,
)
from release_pkg.build_cache import (  # noqa: E402
    step_archive_application,
    step_export_application,
    step_update_version,
)
from release_pkg.core import ReleaseContext, ReleaseError, validate_release_credential  # noqa: E402
from release_pkg.git_flow import (  # noqa: E402
    step_archive_replaced_local_state,
    step_cleanup_draft_replacement,
    step_cleanup_release_worktree,
    step_cleanup_remote_release_branch,
    step_prepare_publish_git,
    step_prepare_release_worktree,
    step_push_draft_refs,
    step_push_published_refs,
    step_sync_local_dev,
)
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
)
from release_pkg.lifecycle import (  # noqa: E402
    cli_main,
    step_preflight_environment,
    step_preflight_publish,
    step_preflight_release,
)
from release_pkg.package_notary import (  # noqa: E402
    step_create_notarized_dmg,
    step_create_sparkle_zip,
    step_notarize_application,
)


STEP_HANDLERS = {
    "preflight_environment": step_preflight_environment,
    "snapshot_draft_replacement": step_snapshot_draft_replacement,
    "archive_replaced_local_state": step_archive_replaced_local_state,
    "sync_local_dev": step_sync_local_dev,
    "prepare_release_worktree": step_prepare_release_worktree,
    "preflight_release": step_preflight_release,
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
    "push_draft_refs": step_push_draft_refs,
    "delete_replaced_github_draft": step_delete_replaced_github_draft,
    "create_github_draft": step_create_github_draft,
    "verify_github_draft": step_verify_github_draft,
    "cleanup_draft_replacement": step_cleanup_draft_replacement,
    "preflight_publish": step_preflight_publish,
    "prepare_publish_git": step_prepare_publish_git,
    "publish_github_release": step_publish_github_release,
    "verify_public_release_assets": step_verify_public_release_assets,
    "verify_github_release": step_verify_github_release,
    "push_published_refs": step_push_published_refs,
    "promote_previous_github_release": step_promote_previous_github_release,
    "verify_remote_release": step_verify_remote_release,
    "cleanup_remote_release_branch": step_cleanup_remote_release_branch,
    "cleanup_release_worktree": step_cleanup_release_worktree,
}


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
        return cli_main(args, SCRIPT_DIR)
    except ReleaseError as error:
        print(f"error: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
