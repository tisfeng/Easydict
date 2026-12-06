#!/usr/bin/env bash

# Validates the local release toolchain, credentials, version, and staged
# release state before an expensive or externally visible workflow phase.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=release-common.sh
source "$SCRIPT_DIR/release-common.sh"
# shellcheck source=release-auth.sh
source "$SCRIPT_DIR/release-auth.sh"

validate_create_dmg() {
    local help_output

    help_output="$(create-dmg --help 2>&1)" \
        || release_fail "failed to run create-dmg --help"
    grep -F 'create-dmg <app> [destination]' <<<"$help_output" >/dev/null \
        || release_fail "unsupported create-dmg implementation"
    grep -F -- '--identity=<value>' <<<"$help_output" >/dev/null \
        || release_fail "create-dmg does not support signing identities"
    grep -F -- '--no-version-in-filename' <<<"$help_output" >/dev/null \
        || release_fail "create-dmg cannot create the expected filename"
}

validate_release_tooling() {
    local tooling_status

    tooling_status="$(git -C "$RELEASE_SOURCE_ROOT" status --porcelain \
        --untracked-files=all -- .agents/skills/release-easydict)"
    [[ -z "$tooling_status" ]] \
        || release_fail "release tooling has uncommitted changes"
}

# Ensures the running scripts are part of the remote histories being released.
validate_synced_tooling() {
    local source_tree release_tree checkout_tree tooling_path

    load_release_source_metadata
    for tooling_path in .agents/skills/release-easydict changelog; do
        source_tree="$(git -C "$RELEASE_SOURCE_ROOT" rev-parse \
            "$RELEASE_SOURCE_COMMIT:$tooling_path")"
        release_tree="$(git -C "$RELEASE_WORKTREE" rev-parse \
            "HEAD:$tooling_path")"
        [[ "$source_tree" == "$release_tree" ]] \
            || release_fail "$tooling_path differs from the release worktree"
    done
    if git -C "$RELEASE_SOURCE_ROOT" rev-parse --verify --quiet \
        "HEAD:.agents/skills/release-easydict" >/dev/null; then
        checkout_tree="$(git -C "$RELEASE_SOURCE_ROOT" rev-parse \
            "HEAD:.agents/skills/release-easydict")"
        release_tree="$(git -C "$RELEASE_WORKTREE" rev-parse \
            "HEAD:.agents/skills/release-easydict")"
        [[ "$checkout_tree" == "$release_tree" ]] \
            || release_fail "executing checkout release tooling differs from release worktree; sync dev or resume original revision"
    fi
}

validate_signing_identity() {
    local identities

    [[ "$RELEASE_SIGN_IDENTITY" == Developer\ ID\ Application:* ]] \
        || release_fail "release identity must be a Developer ID Application"
    identities="$(security find-identity -v -p codesigning)"
    grep -F "\"$RELEASE_SIGN_IDENTITY\"" <<<"$identities" \
        | grep -v 'CSSMERR_TP_CERT_REVOKED' >/dev/null \
        || release_fail "signing identity not found: $RELEASE_SIGN_IDENTITY"
}

validate_environment() {
    local command_name
    local configured_team
    local openssl_bin

    require_release_version
    validate_release_cas_setting
    validate_release_derived_data_keep_count
    for command_name in \
        asc cmp codesign create-dmg curl ditto gh git hdiutil plutil python3 \
        security shasum spctl stat xcodebuild xmllint xcrun; do
        require_release_command "$command_name"
    done

    require_release_file "$RELEASE_WORKFLOW_PATH"
    require_release_file "$RELEASE_EXPORT_OPTIONS"
    require_release_file "$RELEASE_SOURCE_ROOT/appcast.xml"
    require_release_dir "$RELEASE_SOURCE_ROOT/Easydict.xcodeproj"
    require_release_dir "$RELEASE_SOURCE_ROOT/Easydict.xcworkspace"

    plutil -lint "$RELEASE_EXPORT_OPTIONS" >/dev/null
    configured_team="$(/usr/libexec/PlistBuddy \
        -c 'Print :teamID' "$RELEASE_EXPORT_OPTIONS")"
    [[ "$configured_team" == "$RELEASE_TEAM_ID" ]] \
        || release_fail "export team ID differs from RELEASE_TEAM_ID"

    release_validate_remote_urls

    [[ -n "$(git -C "$RELEASE_SOURCE_ROOT" config user.name)" ]] \
        || release_fail "git user.name is not configured"
    [[ -n "$(git -C "$RELEASE_SOURCE_ROOT" config user.email)" ]] \
        || release_fail "git user.email is not configured"

    openssl_bin="$(release_resolve_openssl_bin)"
    release_log "using OpenSSL binary for Ed25519 verification: $openssl_bin"
    validate_create_dmg
    validate_release_tooling
    validate_signing_identity
    configure_sparkle_signing
    asc auth status --validate >/dev/null
    gh auth status >/dev/null

    ensure_release_layout
    release_log "toolchain and credentials are ready"
}

# Rejects version or build regressions before any expensive build begins.
validate_release() {
    local published_info latest_version latest_build version_info current_version current_build
    local existing_draft

    require_release_worktree
    require_release_file "$RELEASE_WORKTREE/appcast.xml"
    require_release_file "$RELEASE_NOTES_FILE"
    validate_synced_tooling
    snapshot_release_notes
    python3 "$RELEASE_WORKTREE/.agents/skills/release-easydict/scripts/release_content.py" \
        validate-pr-policy \
        --repo "$RELEASE_REPOSITORY" \
        --version "$RELEASE_VERSION" \
        --notes "$RELEASE_NOTES_FILE" \
        --git-dir "$RELEASE_WORKTREE" \
        --release-ref HEAD >/dev/null

    published_info="$(release_published_appcast_version_and_build)" \
        || release_fail "failed to read published appcast baseline from frozen remote main"
    IFS=$'\t' read -r latest_version latest_build <<<"$published_info"
    [[ -n "$latest_version" && -n "$latest_build" ]] \
        || release_fail "failed to read the latest published appcast version"

    version_info="$(release_xcode_version_info "$RELEASE_WORKTREE/Easydict.xcodeproj")" \
        || release_fail "failed to query Xcode version metadata"
    IFS=$'\t' read -r current_version current_build <<<"$version_info"

    version_is_greater "$RELEASE_VERSION" "$latest_version" \
        || release_fail "$RELEASE_VERSION must be newer than published $latest_version"

    if [[ -n "$RELEASE_BUILD_OVERRIDE" ]]; then
        integer_is_greater "$RELEASE_BUILD_OVERRIDE" "$latest_build" \
            || release_fail "build number must be greater than $latest_build"
    elif release_is_replacement; then
        # The version stage freezes max(old Draft, current project, published appcast)+1.
        :
    elif [[ "$current_version" == "$RELEASE_VERSION" ]]; then
        integer_is_greater "$current_build" "$latest_build" \
            || release_fail "prepared build number must be greater than $latest_build"
    fi

    local gh_out gh_err
    gh_out="$(mktemp "${TMPDIR:-/tmp}/easydict-preflight-gh-out.XXXXXX")"
    gh_err="$(mktemp "${TMPDIR:-/tmp}/easydict-preflight-gh-err.XXXXXX")"
    if gh release view "$RELEASE_VERSION" \
        --repo "$RELEASE_REPOSITORY" \
        --json isDraft \
        --jq '.isDraft' >"$gh_out" 2>"$gh_err"; then
        existing_draft="$(cat "$gh_out")"
        rm -f "$gh_out" "$gh_err"
        [[ "$existing_draft" == true ]] \
            || release_fail "$RELEASE_VERSION is already published"
        if release_is_replacement; then
            load_replacement_metadata
            release_log "rebuilding the frozen GitHub Draft for $RELEASE_VERSION"
        else
            require_release_file "$RELEASE_METADATA_PATH"
            release_log "reusing the existing GitHub draft for $RELEASE_VERSION"
        fi
    else
        local gh_err_text
        gh_err_text="$(cat "$gh_err" 2>/dev/null || true)"
        rm -f "$gh_out" "$gh_err"
        if ! grep -qiE 'release not found|not found|HTTP 404' <<<"$gh_err_text"; then
            release_fail "failed to query existing GitHub Release $RELEASE_VERSION: $gh_err_text"
        fi
        if release_is_replacement; then
            release_fail "the frozen GitHub Draft disappeared before local preparation completed"
        fi
    fi

    release_log "release version $RELEASE_VERSION passed preflight"
}

validate_publish() {
    require_release_version
    release_validate_remote_urls
    release_active_publication_check
    release_verify_frozen_publish_appcast
    python3 "$SCRIPT_DIR/release.py" helper verify-ready
    python3 "$SCRIPT_DIR/release.py" helper verify-previous-ready
}

main() {
    local action="${1:-}"

    case "$action" in
        environment)
            release_set_step "preflight_environment"
            validate_environment
            ;;
        release)
            release_set_step "preflight_release"
            validate_release
            ;;
        publish)
            release_set_step "preflight_publish" --global-publish
            validate_publish
            ;;
        *)
            release_fail "usage: release-preflight.sh environment|release|publish"
            ;;
    esac
}

main "$@"
