#!/usr/bin/env bash

# Updates release metadata, creates an Xcode archive, and exports a Developer
# ID application from the synchronized release worktree.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=release-common.sh
source "$SCRIPT_DIR/release-common.sh"

read_project_version_and_build() {
    release_xcode_version_info "$RELEASE_WORKTREE/Easydict.xcodeproj"
}

resolve_build_number() {
    local current_version="$1"
    local current_build="$2"
    local latest_appcast_build="$3"
    local target_build

    if release_is_replacement; then
        if [[ -f "$RELEASE_REPLACEMENT_BUILD_PATH" ]]; then
            load_replacement_build
            printf '%s\n' "$REPLACEMENT_BUILD_NUMBER"
            return
        fi
        load_replacement_metadata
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
        python3 - "$current_build" <<'PY'
import re, sys
val = sys.argv[1]
if not re.fullmatch(r"[0-9]+", val):
    raise SystemExit(1)
print(int(val) + 1)
PY
    fi
}

# Applies and commits the version metadata inside the release worktree only.
update_version() {
    local version_info current_version current_build target_build
    local persisted_version persisted_build
    local published_info latest_appcast_version latest_appcast_build version_commit

    require_release_worktree
    load_release_source_metadata
    published_info="$(release_published_appcast_version_and_build)" \
        || release_fail "failed to read published appcast baseline from frozen remote main"
    IFS=$'\t' read -r latest_appcast_version latest_appcast_build <<<"$published_info"

    version_info="$(read_project_version_and_build)" \
        || release_fail "failed to query Xcode version metadata"
    IFS=$'\t' read -r current_version current_build <<<"$version_info"
    target_build="$(resolve_build_number "$current_version" "$current_build" "$latest_appcast_build")" \
        || release_fail "failed to resolve target build number"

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

    version_info="$(read_project_version_and_build)" \
        || release_fail "failed to verify updated Xcode version metadata"
    IFS=$'\t' read -r persisted_version persisted_build <<<"$version_info"
    [[ "$persisted_version" == "$RELEASE_VERSION" ]] \
        || release_fail "marketing version update did not persist"
    [[ "$persisted_build" == "$target_build" ]] \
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

stage_sparkle_tools() {
    local src_bin="$RELEASE_DERIVED_DATA/SourcePackages/artifacts/sparkle/Sparkle/bin"
    local tmp_dir

    if [[ -x "$src_bin/generate_appcast" ]]; then
        mkdir -p "$(dirname "$RELEASE_TOOLS_SPARKLE_DIR")"
        tmp_dir="$(mktemp -d "$(dirname "$RELEASE_TOOLS_SPARKLE_DIR")/sparkle.XXXXXX")"
        cp -R "$src_bin"/. "$tmp_dir/"
        printf '%s\n' "${RELEASE_VERSION_COMMIT:-}" >"$tmp_dir/.staged-commit"
        rm -rf "$RELEASE_TOOLS_SPARKLE_DIR"
        mv "$tmp_dir" "$RELEASE_TOOLS_SPARKLE_DIR"
        return 0
    fi

    rm -rf "$RELEASE_TOOLS_SPARKLE_DIR"
    if [[ -n "${GENERATE_APPCAST:-}" && -x "$GENERATE_APPCAST" ]]; then
        return 0
    fi
    if [[ -n "${SPARKLE_BIN_DIR:-}" && -x "$SPARKLE_BIN_DIR/generate_appcast" ]]; then
        return 0
    fi
    release_fail "Sparkle generate_appcast missing after build at $src_bin"
}

# Produces the signed archive that all later artifacts derive from.
archive_application() {
    local archive_command
    local build_worktree
    local archive_mode="incremental"

    require_release_worktree
    load_release_metadata
    validate_release_cas_setting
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
        stage_sparkle_tools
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
    stage_sparkle_tools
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
        *)
            release_fail "usage: release-build.sh version|archive|export"
            ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
