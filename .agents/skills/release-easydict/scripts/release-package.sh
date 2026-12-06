#!/usr/bin/env bash

# Notarizes the exported Easydict app, creates the final Sparkle archive, and
# builds, notarizes, and staples the downloadable disk image.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=release-common.sh
source "$SCRIPT_DIR/release-common.sh"

reject_package_symlinks() {
    local check_path

    for check_path in \
        "$RELEASE_SOURCE_ROOT/.tmp" \
        "$RELEASE_SOURCE_ROOT/.tmp/release" \
        "$RELEASE_DIR" \
        "$RELEASE_STATE_DIR" \
        "$RELEASE_NOTARY_DIR" \
        "$RELEASE_EXPORT_DIR" \
        "$RELEASE_APP_PATH" \
        "$RELEASE_ARTIFACT_DIR" \
        "$RELEASE_ZIP_PATH" \
        "$RELEASE_DMG_PATH" \
        "$(release_log_dir)"; do
        if [[ -L "$check_path" ]]; then
            release_fail "refusing symlinked release directory or artifact path: $check_path"
        fi
    done
}

read_notary_attempt_id() {
    local attempt_id="noattempt"

    if [[ -L "$RELEASE_ATTEMPT_METADATA_PATH" ]]; then
        release_fail "refusing symlinked attempt metadata: $RELEASE_ATTEMPT_METADATA_PATH"
    fi
    if [[ -f "$RELEASE_ATTEMPT_METADATA_PATH" ]]; then
        attempt_id="$(python3 - "$RELEASE_ATTEMPT_METADATA_PATH" "$SCRIPT_DIR" <<'PY'
import pathlib, re, sys
sys.path.insert(0, sys.argv[2])
from release_common import read_env_file
vals = read_env_file(pathlib.Path(sys.argv[1]), ignore_invalid_lines=True)
raw = re.sub(r"[^A-Za-z0-9_-]", "", vals.get("RELEASE_ATTEMPT_ID", ""))
print(raw or "noattempt")
PY
)" || attempt_id="noattempt"
    fi
    printf '%s\n' "$attempt_id"
}

notary_upload_filename() {
    local kind="$1"
    local ext="$2"
    local attempt_id="$3"
    local source_identity="$4"
    local nonce

    nonce="$(python3 -c 'import secrets; print(secrets.token_hex(4))')"
    printf 'Easydict-%s-%s-%s-%s-%s.%s\n' \
        "$RELEASE_VERSION" \
        "$attempt_id" \
        "${source_identity:0:8}" \
        "$nonce" \
        "$kind" \
        "$ext"
}

verify_bundle_signature_with_cdhash() {
    local label="$1"
    local target_path="$2"
    local strict_flag="$3"
    local signature_output authority team_id cdhash=""

    if [[ -n "$strict_flag" ]]; then
        release_capture "$label" \
            codesign --verify --deep --strict --verbose=2 "$target_path" \
            || return 1
    else
        release_capture "$label" \
            codesign --verify --strict --verbose=2 "$target_path" \
            || return 1
    fi
    if ! signature_output="$(codesign -dv --verbose=4 "$target_path" 2>&1)"; then
        release_error "codesign -dv failed for $target_path"
        return 1
    fi
    authority="$(sed -n 's/^Authority=//p' <<<"$signature_output" | head -n 1)"
    team_id="$(sed -n 's/^TeamIdentifier=//p' <<<"$signature_output" | head -n 1)"
    cdhash="$(sed -n 's/^CDHash=//p' <<<"$signature_output" | head -n 1)"
    if [[ "$authority" != "$RELEASE_SIGN_IDENTITY" ]]; then
        release_error "unexpected $target_path signing authority: $authority"
        return 1
    fi
    if [[ "$team_id" != "$RELEASE_TEAM_ID" ]]; then
        release_error "unexpected $target_path team identifier: $team_id"
        return 1
    fi
    if [[ -z "$cdhash" ]]; then
        release_error "$target_path signature metadata missing CDHash"
        return 1
    fi
    if ! grep -F 'Timestamp=' <<<"$signature_output" >/dev/null; then
        release_error "$target_path signature has no secure timestamp"
        return 1
    fi
    printf '%s\n' "$cdhash"
}

# Confirms the exported app has the expected identity, team, and timestamp.
verify_app_signature() {
    verify_bundle_signature_with_cdhash "verify-app-signature" "$RELEASE_APP_PATH" "--deep" >/dev/null
}

# Confirms create-dmg used the requested Developer ID identity.
verify_dmg_signature() {
    local target_dmg="${1:-$RELEASE_DMG_PATH}"

    verify_bundle_signature_with_cdhash "verify-dmg-signature" "$target_dmg" "" >/dev/null
}

app_source_identity() {
    local cdhash="$1"

    python3 "$SCRIPT_DIR/release_notarize.py" source-identity \
        --part "kind=app" \
        --part "cdhash=$cdhash" \
        --part "file:$RELEASE_APP_PATH/Contents/Info.plist" \
        --part "file:$RELEASE_APP_PATH/Contents/MacOS/Easydict"
}

dmg_source_identity() {
    local app_cdhash="$1"

    python3 "$SCRIPT_DIR/release_notarize.py" source-identity \
        --part "kind=dmg" \
        --part "app_cdhash=$app_cdhash" \
        --part "file:$RELEASE_ZIP_PATH" \
        --part "file:$RELEASE_APP_PATH/Contents/Info.plist"
}

parse_notary_inspect_fields() {
    local json_text="$1"

    python3 - "$json_text" <<'PY'
import json, sys
data = json.loads(sys.argv[1])
print(data.get("action", ""))
print("1" if data.get("stapled") else "0")
print(data.get("upload_artifact_path", ""))
print(data.get("upload_artifact_sha256", ""))
print(data.get("final_artifact_sha256", ""))
print(data.get("submission_id", ""))
print(data.get("log_path", ""))
print(data.get("terminal_status", ""))
PY
}

submit_and_poll_notarization() {
    local kind="$1"
    local attempt_id="$2"
    local source_identity="$3"
    local artifact_path="$4"
    local expect_resume="$5"
    local state_path="$RELEASE_STATE_DIR/notarization-$kind.json"
    local direct_hosts="${EASYDICT_NOTARY_DIRECT_HOST-notary-submissions-prod.s3.us-west-2.amazonaws.com}"
    local -a cmd_args

    mkdir -p "$RELEASE_STATE_DIR" "$(release_log_dir)"
    cmd_args=(
        python3 "$SCRIPT_DIR/release_notarize.py" run
        --state-path "$state_path"
        --log-dir "$(release_log_dir)"
        --version "$RELEASE_VERSION"
        --attempt-id "$attempt_id"
        --version-commit "$RELEASE_VERSION_COMMIT"
        --kind "$kind"
        --source-identity "$source_identity"
        --artifact-path "$artifact_path"
        --direct-hosts "$direct_hosts"
        --notary-dir "$RELEASE_NOTARY_DIR"
    )
    if [[ "$expect_resume" == 1 ]]; then
        cmd_args+=(--expect-resume)
    fi
    "${cmd_args[@]}" >/dev/null
}

handle_rejected_notarization() {
    local kind="$1"
    local attempt_id="$2"
    local source_identity="$3"
    local state_path="$4"
    local submission_id="$5"
    local terminal_status="$6"
    local log_path="$7"
    local direct_hosts="${EASYDICT_NOTARY_DIRECT_HOST-notary-submissions-prod.s3.us-west-2.amazonaws.com}"
    local updated_json

    if updated_json="$(python3 "$SCRIPT_DIR/release_notarize.py" ensure-failure-log \
        --state-path "$state_path" \
        --log-dir "$(release_log_dir)" \
        --version "$RELEASE_VERSION" \
        --attempt-id "$attempt_id" \
        --version-commit "$RELEASE_VERSION_COMMIT" \
        --kind "$kind" \
        --source-identity "$source_identity" \
        --direct-hosts "$direct_hosts" 2>/dev/null)"; then
        log_path="$(python3 -c 'import json, sys; print(json.loads(sys.argv[1]).get("log_path") or "")' "$updated_json")"
    fi
    release_fail "$kind notarization submission $submission_id previously failed with status ${terminal_status:-Invalid/Rejected}; inspect ${log_path:-$state_path}"
}

notarize_app() {
    local app_cdhash attempt_id source_identity state_path inspect_json
    local action="fresh" stapled="0" saved_upload_path="" saved_sha="" saved_final_sha="" submission_id="" log_path="" terminal_status=""
    local notary_zip tmp_zip

    reject_package_symlinks
    load_release_metadata
    require_release_dir "$RELEASE_APP_PATH"
    app_cdhash="$(verify_bundle_signature_with_cdhash "verify-app-signature" "$RELEASE_APP_PATH" "--deep")" \
        || release_fail "application signature verification failed"
    attempt_id="$(read_notary_attempt_id)"
    source_identity="$(app_source_identity "$app_cdhash")"
    state_path="$RELEASE_STATE_DIR/notarization-app.json"

    mkdir -p "$RELEASE_STATE_DIR" "$RELEASE_NOTARY_DIR"
    inspect_json="$(python3 "$SCRIPT_DIR/release_notarize.py" inspect \
        --state-path "$state_path" \
        --version "$RELEASE_VERSION" \
        --attempt-id "$attempt_id" \
        --version-commit "$RELEASE_VERSION_COMMIT" \
        --kind app \
        --source-identity "$source_identity" \
        --notary-dir "$RELEASE_NOTARY_DIR")"

    {
        IFS= read -r action || true
        IFS= read -r stapled || true
        IFS= read -r saved_upload_path || true
        IFS= read -r saved_sha || true
        IFS= read -r saved_final_sha || true
        IFS= read -r submission_id || true
        IFS= read -r log_path || true
        IFS= read -r terminal_status || true
    } <<<"$(parse_notary_inspect_fields "$inspect_json")"

    case "$action" in
        fail-rejected)
            handle_rejected_notarization app "$attempt_id" "$source_identity" "$state_path" "$submission_id" "$terminal_status" "$log_path"
            ;;
        already-accepted)
            release_log "reusing accepted app notarization $submission_id"
            ;;
        resume-poll | recover-submitting)
            notary_zip="$saved_upload_path"
            require_release_file "$notary_zip"
            release_log "resuming app notarization check ($action) for $notary_zip"
            submit_and_poll_notarization app "$attempt_id" "$source_identity" "$notary_zip" 1
            ;;
        fresh)
            notary_zip="$RELEASE_NOTARY_DIR/$(notary_upload_filename app zip "$attempt_id" "$source_identity")"
            tmp_zip="$(mktemp "$RELEASE_NOTARY_DIR/Easydict-app.XXXXXX")"
            rm -f "$tmp_zip"
            ditto -c -k --sequesterRsrc --keepParent \
                "$RELEASE_APP_PATH" "$tmp_zip"
            mv "$tmp_zip" "$notary_zip"
            release_log "submitting application for notarization: $(basename "$notary_zip")"
            submit_and_poll_notarization app "$attempt_id" "$source_identity" "$notary_zip" 0
            ;;
        *)
            release_fail "unsupported app notarization inspect action: $action"
            ;;
    esac

    if [[ "$action" != "already-accepted" || "$stapled" != 1 ]]; then
        release_capture "staple-app" xcrun stapler staple "$RELEASE_APP_PATH"
        python3 "$SCRIPT_DIR/release_notarize.py" mark-stapled \
            --state-path "$state_path" \
            --version "$RELEASE_VERSION" \
            --attempt-id "$attempt_id" \
            --version-commit "$RELEASE_VERSION_COMMIT" \
            --kind app \
            --source-identity "$source_identity" >/dev/null
    fi
    release_capture "validate-app-staple" \
        xcrun stapler validate "$RELEASE_APP_PATH"
    release_capture "assess-app" \
        spctl --assess --type execute --verbose=4 "$RELEASE_APP_PATH"
    release_log "application notarization and Gatekeeper validation passed"
}

# Archives the stapled app that Sparkle will sign and distribute.
create_sparkle_zip() {
    reject_package_symlinks
    load_release_metadata
    require_release_dir "$RELEASE_APP_PATH"
    release_capture "validate-app-staple" \
        xcrun stapler validate "$RELEASE_APP_PATH"
    safe_reset_release_dir "$RELEASE_ARTIFACT_DIR"

    release_log "creating final Sparkle archive"
    ditto -c -k --sequesterRsrc --keepParent \
        "$RELEASE_APP_PATH" "$RELEASE_ZIP_PATH"
    require_release_file "$RELEASE_ZIP_PATH"
}

write_release_checksums() {
    local tmp_sum

    tmp_sum="$(cd "$RELEASE_ARTIFACT_DIR" && mktemp ".SHA256SUMS.XXXXXX")"
    if ! (
        cd "$RELEASE_ARTIFACT_DIR"
        shasum -a 256 Easydict.zip Easydict.dmg >"$tmp_sum"
    ); then
        rm -f "$RELEASE_ARTIFACT_DIR/$tmp_sum"
        release_fail "failed to generate SHA256SUMS.txt"
    fi
    mv "$RELEASE_ARTIFACT_DIR/$tmp_sum" "$RELEASE_CHECKSUM_PATH"
    require_release_file "$RELEASE_CHECKSUM_PATH"
}

# Builds and notarizes the DMG without mutating the unstamped upload artifact,
# then staples a copy atomically into artifacts/ and records checksums.
create_notarized_dmg() {
    local app_cdhash attempt_id source_identity state_path inspect_json
    local action="fresh" stapled="0" saved_upload_path="" saved_sha="" saved_final_sha="" submission_id="" log_path="" terminal_status=""
    local notary_dmg raw_dmg staging_dmg actual_sha="" actual_final_sha=""
    local need_staple=1

    reject_package_symlinks
    load_release_metadata
    require_release_dir "$RELEASE_APP_PATH"
    require_release_file "$RELEASE_ZIP_PATH"
    app_cdhash="$(verify_bundle_signature_with_cdhash "verify-app-signature" "$RELEASE_APP_PATH" "--deep")" \
        || release_fail "application signature verification failed"
    attempt_id="$(read_notary_attempt_id)"
    source_identity="$(dmg_source_identity "$app_cdhash")"
    state_path="$RELEASE_STATE_DIR/notarization-dmg.json"

    mkdir -p "$RELEASE_STATE_DIR" "$RELEASE_NOTARY_DIR" "$RELEASE_ARTIFACT_DIR"
    inspect_json="$(python3 "$SCRIPT_DIR/release_notarize.py" inspect \
        --state-path "$state_path" \
        --version "$RELEASE_VERSION" \
        --attempt-id "$attempt_id" \
        --version-commit "$RELEASE_VERSION_COMMIT" \
        --kind dmg \
        --source-identity "$source_identity" \
        --notary-dir "$RELEASE_NOTARY_DIR")"

    {
        IFS= read -r action || true
        IFS= read -r stapled || true
        IFS= read -r saved_upload_path || true
        IFS= read -r saved_sha || true
        IFS= read -r saved_final_sha || true
        IFS= read -r submission_id || true
        IFS= read -r log_path || true
        IFS= read -r terminal_status || true
    } <<<"$(parse_notary_inspect_fields "$inspect_json")"

    case "$action" in
        fail-rejected)
            handle_rejected_notarization dmg "$attempt_id" "$source_identity" "$state_path" "$submission_id" "$terminal_status" "$log_path"
            ;;
        already-accepted)
            release_log "reusing accepted DMG notarization $submission_id"
            notary_dmg="$saved_upload_path"
            if [[ "$stapled" == 1 && -n "$saved_final_sha" && -f "$RELEASE_DMG_PATH" && ! -L "$RELEASE_DMG_PATH" ]]; then
                actual_final_sha="$(python3 -c 'import pathlib, sys; sys.path.insert(0, sys.argv[2]); from release_common import file_sha256; print(file_sha256(pathlib.Path(sys.argv[1])))' "$RELEASE_DMG_PATH" "$SCRIPT_DIR")"
                if [[ "$actual_final_sha" == "$saved_final_sha" ]] \
                    && verify_dmg_signature "$RELEASE_DMG_PATH" \
                    && release_capture "validate-dmg-staple" xcrun stapler validate "$RELEASE_DMG_PATH"; then
                    need_staple=0
                fi
            fi
            ;;
        resume-poll | recover-submitting)
            notary_dmg="$saved_upload_path"
            require_release_file "$notary_dmg"
            release_log "resuming DMG notarization check ($action) for $notary_dmg"
            submit_and_poll_notarization dmg "$attempt_id" "$source_identity" "$notary_dmg" 1
            ;;
        fresh)
            notary_dmg="$RELEASE_NOTARY_DIR/$(notary_upload_filename dmg dmg "$attempt_id" "$source_identity")"
            raw_dmg="$RELEASE_NOTARY_DIR/Easydict.dmg"
            rm -f "$raw_dmg" "$RELEASE_DMG_PATH"
            release_log "creating signed disk image"
            create-dmg \
                --overwrite \
                --no-version-in-filename \
                --identity="$RELEASE_SIGN_IDENTITY" \
                "$RELEASE_APP_PATH" \
                "$RELEASE_NOTARY_DIR"
            require_release_file "$raw_dmg"
            verify_dmg_signature "$raw_dmg" \
                || release_fail "DMG signature verification failed before notarization"
            mv "$raw_dmg" "$notary_dmg"
            release_log "submitting disk image for notarization: $(basename "$notary_dmg")"
            submit_and_poll_notarization dmg "$attempt_id" "$source_identity" "$notary_dmg" 0
            ;;
        *)
            release_fail "unsupported DMG notarization inspect action: $action"
            ;;
    esac

    if ((need_staple == 1)); then
        if [[ -z "$notary_dmg" || -L "$notary_dmg" ]]; then
            release_fail "invalid unstaped DMG path for stapling: $notary_dmg"
        fi
        require_release_file "$notary_dmg"
        saved_sha="$(python3 -c 'import json, pathlib, sys; data = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")); print(data.get("upload_artifact_sha256") or "")' "$state_path")"
        [[ -n "$saved_sha" ]] \
            || release_fail "missing persisted upload_artifact_sha256 in $state_path"
        actual_sha="$(python3 -c 'import pathlib, sys; sys.path.insert(0, sys.argv[2]); from release_common import file_sha256; print(file_sha256(pathlib.Path(sys.argv[1])))' "$notary_dmg" "$SCRIPT_DIR")"
        [[ "$actual_sha" == "$saved_sha" ]] \
            || release_fail "unstaped DMG SHA-256 changed before stapling"
        staging_dmg="$RELEASE_ARTIFACT_DIR/.Easydict.staging.$$.dmg"
        rm -f "$staging_dmg"
        cp "$notary_dmg" "$staging_dmg"
        if ! release_capture "staple-dmg" xcrun stapler staple "$staging_dmg" \
            || ! release_capture "validate-dmg-staple" xcrun stapler validate "$staging_dmg" \
            || ! verify_dmg_signature "$staging_dmg"; then
            rm -f "$staging_dmg"
            release_fail "failed to staple or verify disk image"
        fi
        mv "$staging_dmg" "$RELEASE_DMG_PATH"
        python3 "$SCRIPT_DIR/release_notarize.py" mark-stapled \
            --state-path "$state_path" \
            --version "$RELEASE_VERSION" \
            --attempt-id "$attempt_id" \
            --version-commit "$RELEASE_VERSION_COMMIT" \
            --kind dmg \
            --source-identity "$source_identity" \
            --final-artifact-path "$RELEASE_DMG_PATH" >/dev/null
    fi

    write_release_checksums
}

main() {
    local action="${1:-}"

    require_release_version
    reject_package_symlinks
    case "$action" in
        notarize-app)
            release_set_step "notarize_application"
            notarize_app
            ;;
        zip)
            release_set_step "create_sparkle_zip"
            create_sparkle_zip
            ;;
        dmg)
            release_set_step "create_notarized_dmg"
            create_notarized_dmg
            ;;
        *)
            release_fail "usage: release-package.sh notarize-app|zip|dmg"
            ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
