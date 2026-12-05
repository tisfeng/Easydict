#!/usr/bin/env bash

# Updates release metadata, creates an Xcode archive, and exports a Developer
# ID application from the synchronized release worktree.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=release-common.sh
source "$SCRIPT_DIR/release-common.sh"

read_project_value() {
    local key="$1"

    asc xcode version view \
        --project "$RELEASE_WORKTREE/Easydict.xcodeproj" \
        --target "$RELEASE_TARGET" \
        --configuration Release \
        --output json \
        | python3 -c \
            "import json,sys; print(json.load(sys.stdin)['$key'])"
}

resolve_build_number() {
    local current_version="$1"
    local current_build="$2"
    local latest_appcast_build target_build

    if release_is_replacement; then
        if [[ -f "$RELEASE_REPLACEMENT_BUILD_PATH" ]]; then
            load_replacement_build
            printf '%s\n' "$REPLACEMENT_BUILD_NUMBER"
            return
        fi
        load_replacement_metadata
        latest_appcast_build="$(xmllint --xpath \
            'string((//*[local-name()="version"])[1])' \
            "$RELEASE_WORKTREE/appcast.xml")"
        target_build="$(next_replacement_build \
            "$REPLACEMENT_OLD_BUILD" \
            "$current_build" \
            "$latest_appcast_build")"
        write_replacement_build "$target_build"
        printf '%s\n' "$target_build"
    elif [[ -f "$RELEASE_METADATA_PATH" ]]; then
        load_release_metadata
        printf '%s\n' "$RELEASE_SAVED_BUILD"
    elif [[ -n "$RELEASE_BUILD_OVERRIDE" ]]; then
        printf '%s\n' "$RELEASE_BUILD_OVERRIDE"
    elif [[ "$current_version" == "$RELEASE_VERSION" ]]; then
        printf '%s\n' "$current_build"
    else
        printf '%s\n' "$((10#$current_build + 1))"
    fi
}

# Applies and commits the version metadata inside the release worktree only.
update_version() {
    local current_version current_build target_build
    local latest_appcast_build version_commit

    require_release_worktree
    current_version="$(read_project_value version)"
    current_build="$(read_project_value buildNumber)"
    target_build="$(resolve_build_number "$current_version" "$current_build")"
    latest_appcast_build="$(xmllint --xpath \
        'string((//*[local-name()="version"])[1])' \
        "$RELEASE_WORKTREE/appcast.xml")"

    [[ "$target_build" =~ ^[0-9]+$ ]] \
        || release_fail "resolved build number is not an integer"
    [[ "$latest_appcast_build" =~ ^[0-9]+$ ]] \
        || release_fail "latest appcast build is not an integer"
    integer_is_greater "$target_build" "$latest_appcast_build" \
        || release_fail "build $target_build must be greater than $latest_appcast_build"

    if [[ "$current_version" != "$RELEASE_VERSION" \
        || "$current_build" != "$target_build" ]]; then
        release_log "updating version to $RELEASE_VERSION ($target_build)"
        asc xcode version edit \
            --project "$RELEASE_WORKTREE/Easydict.xcodeproj" \
            --target "$RELEASE_TARGET" \
            --version "$RELEASE_VERSION" \
            --build-number "$target_build" \
            --output table
    fi

    [[ "$(read_project_value version)" == "$RELEASE_VERSION" ]] \
        || release_fail "marketing version update did not persist"
    [[ "$(read_project_value buildNumber)" == "$target_build" ]] \
        || release_fail "build number update did not persist"

    git -C "$RELEASE_WORKTREE" diff --check
    git -C "$RELEASE_WORKTREE" add -- \
        Easydict.xcodeproj/project.pbxproj
    if ! git -C "$RELEASE_WORKTREE" diff --cached --quiet; then
        git -C "$RELEASE_WORKTREE" commit \
            -m "build(release): bump version metadata to $RELEASE_VERSION"
    fi

    version_commit="$(git -C "$RELEASE_WORKTREE" rev-parse HEAD)"
    write_release_metadata "$target_build" "$version_commit"
    release_log "version commit: $version_commit"
}

prewarm_release_packages() {
    local agent_root="$HOME/Library/Developer/Xcode/DerivedData/Easydict-Agent"
    local lockfile="$RELEASE_BUILD_WORKTREE/$RELEASE_WORKSPACE_PATH/xcshareddata/swiftpm/Package.resolved"

    python3 "$RELEASE_BUILD_WORKTREE/.agents/scripts/prewarm-source-packages.py" \
        "$RELEASE_DERIVED_DATA" "$agent_root" "$lockfile" \
        "$RELEASE_BUILD_CACHE_DIR/derived-data" \
        || release_log "warning: dependency prewarm failed; Xcode will resolve dependencies"
}

# Produces the signed archive that all later artifacts derive from.
archive_application() {
    local archive_command
    local build_worktree
    local archive_mode="incremental"

    require_release_worktree
    load_release_metadata
    [[ "$RELEASE_ENABLE_CAS" == 0 || "$RELEASE_ENABLE_CAS" == 1 ]] \
        || release_fail "EASYDICT_RELEASE_ENABLE_CAS must be 0 or 1"
    [[ "$(git -C "$RELEASE_WORKTREE" rev-parse HEAD)" \
        == "$RELEASE_VERSION_COMMIT" ]] \
        || release_fail "release worktree moved beyond the version commit"

    acquire_release_build_lock
    prepare_release_build_environment "$RELEASE_VERSION_COMMIT"
    prewarm_release_packages
    build_worktree="$RELEASE_BUILD_WORKTREE"
    archive_command=(
        asc xcode archive
        --workspace "$build_worktree/$RELEASE_WORKSPACE_PATH"
        --scheme "$RELEASE_SCHEME"
        --configuration Release \
        --archive-path "$RELEASE_ARCHIVE_PATH" \
        --overwrite \
        --xcodebuild-flag=-destination \
        --xcodebuild-flag=generic/platform=macOS \
        --xcodebuild-flag=-derivedDataPath \
        --xcodebuild-flag="$RELEASE_DERIVED_DATA" \
        --xcodebuild-flag="DEVELOPMENT_TEAM=$RELEASE_TEAM_ID" \
        --xcodebuild-flag=CODE_SIGN_STYLE=Manual \
        --xcodebuild-flag="CODE_SIGN_IDENTITY=$RELEASE_SIGN_IDENTITY" \
        --xcodebuild-flag=OTHER_CODE_SIGN_FLAGS=--timestamp \
        --xcodebuild-flag=DEPLOYMENT_POSTPROCESSING=YES \
        --xcodebuild-flag=ENABLE_DEBUG_DYLIB=NO \
        --xcodebuild-flag=EASYDICT_RELEASE_PACKAGING=YES \
        --xcodebuild-flag=COMPILER_INDEX_STORE_ENABLE=NO \
        --xcodebuild-flag=INDEX_ENABLE_DATA_STORE=NO \
        --output table
    )
    if [[ "$RELEASE_ENABLE_CAS" == 1 ]]; then
        archive_command+=(
            --xcodebuild-flag=COMPILATION_CACHE_ENABLE_CACHING=YES
            --xcodebuild-flag=COMPILATION_CACHE_ENABLE_DIAGNOSTIC_REMARKS=YES
            --xcodebuild-flag="COMPILATION_CACHE_CAS_PATH=$RELEASE_BUILD_CACHE_DIR/CompilationCache.noindex"
            --xcodebuild-flag=COMPILATION_CACHE_LIMIT_SIZE=16G
        )
    else
        archive_command+=(--xcodebuild-flag=COMPILATION_CACHE_ENABLE_CACHING=NO)
    fi
    if [[ "$RELEASE_FORCE_CLEAN" == 1 ]]; then
        archive_command+=(--clean)
        archive_mode="forced-clean"
    fi

    write_release_build_metadata \
        "$RELEASE_BUILD_FINGERPRINT" "$RELEASE_VERSION_COMMIT" "$archive_mode"
    release_log "archiving Easydict $RELEASE_VERSION ($RELEASE_SAVED_BUILD; $archive_mode)"
    if "${archive_command[@]}"; then
        require_release_dir "$RELEASE_ARCHIVE_PATH"
        return
    fi

    if [[ "$RELEASE_FORCE_CLEAN" == 1 ]]; then
        release_fail "forced clean Archive failed"
    fi

    release_log "incremental Archive failed; clearing only the release cache and retrying clean"
    safe_reset_release_derived_data "$RELEASE_DERIVED_DATA"
    prewarm_release_packages
    rm -rf "$RELEASE_ARCHIVE_PATH"
    write_release_build_metadata \
        "$RELEASE_BUILD_FINGERPRINT" "$RELEASE_VERSION_COMMIT" "clean-fallback"
    archive_command+=(--clean)
    "${archive_command[@]}"
    require_release_dir "$RELEASE_ARCHIVE_PATH"
}

# Exports the Developer ID app and checks its embedded version metadata.
export_application() {
    local exported_version exported_build

    load_release_metadata
    require_release_dir "$RELEASE_ARCHIVE_PATH"
    safe_reset_release_dir "$RELEASE_EXPORT_DIR"

    release_log "exporting Developer ID application"
    release_capture "export-archive" xcodebuild -exportArchive \
        -archivePath "$RELEASE_ARCHIVE_PATH" \
        -exportPath "$RELEASE_EXPORT_DIR" \
        -exportOptionsPlist "$RELEASE_EXPORT_OPTIONS"
    require_release_dir "$RELEASE_APP_PATH"

    exported_version="$(/usr/libexec/PlistBuddy \
        -c 'Print :CFBundleShortVersionString' \
        "$RELEASE_APP_PATH/Contents/Info.plist")"
    exported_build="$(/usr/libexec/PlistBuddy \
        -c 'Print :CFBundleVersion' \
        "$RELEASE_APP_PATH/Contents/Info.plist")"
    [[ "$exported_version" == "$RELEASE_VERSION" ]] \
        || release_fail "exported app has version $exported_version"
    [[ "$exported_build" == "$RELEASE_SAVED_BUILD" ]] \
        || release_fail "exported app has build $exported_build"
}

upload_archived_symbols() {
    local dsym_path="$RELEASE_ARCHIVE_PATH/dSYMs/Easydict.app.dSYM"
    local log_path source_head source_status direct_hosts
    local -a upload_options=()

    load_release_metadata
    require_release_file "$RELEASE_CHECKSUM_PATH"
    require_release_dir "$dsym_path"
    acquire_release_build_lock

    if source_head="$(git -C "$RELEASE_BUILD_WORKTREE" rev-parse HEAD 2>/dev/null)" \
        && [[ "$source_head" == "$RELEASE_VERSION_COMMIT" ]] \
        && source_status="$(git -C "$RELEASE_BUILD_WORKTREE" status --porcelain --untracked-files=all)" \
        && [[ -z "$source_status" ]]; then
        upload_options+=(--include-sources)
    else
        release_log "archived source checkout is unavailable or changed; uploading symbols without source context"
    fi

    direct_hosts="$(release_no_proxy "${EASYDICT_SENTRY_DIRECT_HOSTS-sentry.io,.sentry.io}")"
    log_path="$(release_command_log sentry)"
    if (
        cd "$RELEASE_SOURCE_ROOT"
        umask 077
        NO_PROXY="$direct_hosts" no_proxy="$direct_hosts" \
            bash "$SCRIPT_DIR/upload-dsym.sh" "$dsym_path" ${upload_options[@]+"${upload_options[@]}"} \
            >"$log_path" 2>&1
    ); then
        release_log "Sentry symbols uploaded (details: $log_path)"
    else
        release_fail "Sentry symbol upload failed (details: $log_path); retry via VERSION=$RELEASE_VERSION release-build.sh symbols"
    fi
}

main() {
    local action="${1:-}"

    require_release_version
    ensure_release_layout
    case "$action" in
        version)
            release_set_step "update_version"
            update_version
            ;;
        archive)
            release_set_step "archive_application"
            archive_application
            ;;
        export)
            release_set_step "export_application"
            export_application
            ;;
        symbols)
            release_set_step "upload_sentry_symbols"
            upload_archived_symbols
            ;;
        *)
            release_fail "usage: release-build.sh version|archive|export|symbols"
            ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
