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

run_archive_capture() {
    local label="$1"
    shift
    local log_path status

    if ! mkdir -p "$(release_log_dir)"; then
        release_fail "failed to create archive log directory: $(release_log_dir)"
    fi
    log_path="$(release_command_log "$label")"
    if ! : >"$log_path"; then
        release_fail "failed to prepare archive log file: $log_path"
    fi
    RELEASE_LAST_ARCHIVE_LOG="$log_path"
    if "$@" >"$log_path" 2>&1; then
        release_log "$label completed (details: $log_path)"
        return 0
    else
        status=$?
    fi

    release_error "$label failed with exit status $status (details: $log_path)"
    printf '[%s] [ERROR] [%s] last 40 lines from %s:\n' \
        "$(release_timestamp)" "$RELEASE_STEP" "$log_path" >&2
    tail -n 40 "$log_path" >&2 || true
    return "$status"
}

record_release_cas_metrics() {
    local archive_mode="$1"
    local archive_invocation_id="$2"
    local exit_status="$3"
    local log_path="$4"
    local pruned_count="$5"
    local attempt_id=""

    if [[ -f "$RELEASE_ATTEMPT_METADATA_PATH" ]]; then
        attempt_id="$(python3 - "$RELEASE_ATTEMPT_METADATA_PATH" "$RELEASE_SCRIPT_DIR" <<'PY'
import pathlib, sys
sys.path.insert(0, sys.argv[2])
from release_common import read_env_file
vals = read_env_file(pathlib.Path(sys.argv[1]), ignore_invalid_lines=True)
print(vals.get("RELEASE_ATTEMPT_ID", ""))
PY
)" || attempt_id=""
    fi

    python3 "$RELEASE_SCRIPT_DIR/release_build_cache.py" record-cas-metrics \
        --state-path "$RELEASE_CAS_METRICS_PATH" \
        --version "$RELEASE_VERSION" \
        --attempt-id "$attempt_id" \
        --archive-invocation-id "$archive_invocation_id" \
        --version-commit "$RELEASE_VERSION_COMMIT" \
        --build-fingerprint "$RELEASE_BUILD_FINGERPRINT" \
        --archive-mode "$archive_mode" \
        --enable-cas "$RELEASE_ENABLE_CAS" \
        --archive-exit-status "$exit_status" \
        --log-path "$log_path" \
        --pruned-count "$pruned_count" \
        --keep-count "$RELEASE_DERIVED_DATA_KEEP_COUNT" >/dev/null
}

# Produces the signed archive that all later artifacts derive from.
archive_application() {
    local archive_command
    local build_worktree
    local archive_mode="incremental"
    local archive_invocation_id
    local flags_text flag archive_rc=0
    local prune_json pruned_count=0
    local archive_log=""

    require_release_worktree
    load_release_metadata
    validate_release_cas_setting
    validate_release_derived_data_keep_count
    [[ "$(git -C "$RELEASE_WORKTREE" rev-parse HEAD)" \
        == "$RELEASE_VERSION_COMMIT" ]] \
        || release_fail "release worktree moved beyond the version commit"

    acquire_release_build_lock
    prepare_release_build_environment "$RELEASE_VERSION_COMMIT"
    prewarm_release_packages
    build_worktree="$RELEASE_BUILD_WORKTREE"
    archive_invocation_id="$(python3 -c 'import secrets; from datetime import datetime, timezone; print("arc-" + datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ") + "-" + secrets.token_hex(4))')"
    rm -f "$RELEASE_CAS_METRICS_PATH"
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
    )
    flags_text="$(release_archive_effective_flags)"
    while IFS= read -r flag; do
        [[ -n "$flag" ]] || continue
        archive_command+=(--xcodebuild-flag="$flag")
    done <<<"$flags_text"
    if [[ "$RELEASE_ENABLE_CAS" == 1 ]]; then
        archive_command+=(
            --xcodebuild-flag="COMPILATION_CACHE_CAS_PATH=$RELEASE_BUILD_CACHE_DIR/CompilationCache.noindex"
            --xcodebuild-flag=COMPILATION_CACHE_LIMIT_SIZE=16G
        )
    fi
    archive_command+=(--output table)
    if [[ "$RELEASE_FORCE_CLEAN" == 1 ]]; then
        archive_command+=(--clean)
        archive_mode="forced-clean"
    fi

    write_release_build_metadata \
        "$RELEASE_BUILD_FINGERPRINT" "$RELEASE_VERSION_COMMIT" "$archive_mode" "$archive_invocation_id"
    release_log "archiving Easydict $RELEASE_VERSION ($RELEASE_SAVED_BUILD; $archive_mode)"
    RELEASE_LAST_ARCHIVE_LOG=""
    if run_archive_capture "archive-$archive_mode-$archive_invocation_id" "${archive_command[@]}"; then
        archive_log="$RELEASE_LAST_ARCHIVE_LOG"
        require_release_dir "$RELEASE_ARCHIVE_PATH"
        stage_sparkle_tools
        release_touch_derived_data_usage "$RELEASE_DERIVED_DATA"
        prune_json="$(prune_release_derived_data_cache "$RELEASE_BUILD_FINGERPRINT")" \
            || release_fail "failed to prune stale DerivedData directories"
        pruned_count="$(python3 -c 'import json, sys; print(json.loads(sys.argv[1])["pruned_count"])' "$prune_json")"
        if ((pruned_count > 0)); then
            release_log "pruned $pruned_count stale DerivedData cache directories"
        fi
        record_release_cas_metrics "$archive_mode" "$archive_invocation_id" 0 "$archive_log" "$pruned_count" \
            || release_fail "failed to persist CAS metrics after archive"
        return 0
    else
        archive_rc=$?
        archive_log="$RELEASE_LAST_ARCHIVE_LOG"
    fi

    if [[ "$RELEASE_FORCE_CLEAN" == 1 ]]; then
        record_release_cas_metrics "$archive_mode" "$archive_invocation_id" "$archive_rc" "$archive_log" 0 || true
        return "$archive_rc"
    fi

    release_log "incremental Archive failed (exit $archive_rc); clearing only the release cache and retrying clean"
    safe_reset_release_derived_data "$RELEASE_DERIVED_DATA"
    release_touch_derived_data_usage "$RELEASE_DERIVED_DATA"
    prewarm_release_packages
    rm -rf "$RELEASE_ARCHIVE_PATH"
    write_release_build_metadata \
        "$RELEASE_BUILD_FINGERPRINT" "$RELEASE_VERSION_COMMIT" "clean-fallback" "$archive_invocation_id"
    archive_command+=(--clean)
    RELEASE_LAST_ARCHIVE_LOG=""
    if run_archive_capture "archive-clean-fallback-$archive_invocation_id" "${archive_command[@]}"; then
        archive_log="$RELEASE_LAST_ARCHIVE_LOG"
        require_release_dir "$RELEASE_ARCHIVE_PATH"
        stage_sparkle_tools
        release_touch_derived_data_usage "$RELEASE_DERIVED_DATA"
        prune_json="$(prune_release_derived_data_cache "$RELEASE_BUILD_FINGERPRINT")" \
            || release_fail "failed to prune stale DerivedData directories"
        pruned_count="$(python3 -c 'import json, sys; print(json.loads(sys.argv[1])["pruned_count"])' "$prune_json")"
        if ((pruned_count > 0)); then
            release_log "pruned $pruned_count stale DerivedData cache directories"
        fi
        record_release_cas_metrics "clean-fallback" "$archive_invocation_id" 0 "$archive_log" "$pruned_count" \
            || release_fail "failed to persist CAS metrics after clean-fallback archive"
        return 0
    else
        archive_rc=$?
        archive_log="$RELEASE_LAST_ARCHIVE_LOG"
    fi

    record_release_cas_metrics "clean-fallback" "$archive_invocation_id" "$archive_rc" "$archive_log" 0 || true
    return "$archive_rc"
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
