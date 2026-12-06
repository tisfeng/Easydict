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
print(re.sub(r"[^A-Za-z0-9_-]", "", vals.get("RELEASE_ATTEMPT_ID", "")) or "noattempt")
PY
)" || attempt_id="noattempt"
    fi
    printf '%s\n' "$attempt_id"
}

notary_upload_filename() {
    local kind="$1" ext="$2" attempt_id="$3" source_identity="$4" nonce

    nonce="$(python3 -c 'import secrets; print(secrets.token_hex(4))')"
    printf 'Easydict-%s-%s-%s-%s-%s.%s\n' \
        "$RELEASE_VERSION" "$attempt_id" "${source_identity:0:8}" "$nonce" "$kind" "$ext"
}

verify_bundle_signature_with_cdhash() {
    local label="$1" target_path="$2" strict_flag="$3"
    local signature_output authority team_id cdhash=""

    if [[ -n "$strict_flag" ]]; then
        release_capture "$label" codesign --verify --deep --strict --verbose=2 "$target_path" || return 1
    else
        release_capture "$label" codesign --verify --strict --verbose=2 "$target_path" || return 1
    fi
    if ! signature_output="$(codesign -dv --verbose=4 "$target_path" 2>&1)"; then
        release_error "codesign -dv failed for $target_path"
        return 1
    fi
    authority="$(sed -n 's/^Authority=//p' <<<"$signature_output" | head -n 1)"
    team_id="$(sed -n 's/^TeamIdentifier=//p' <<<"$signature_output" | head -n 1)"
    cdhash="$(sed -n 's/^CDHash=//p' <<<"$signature_output" | head -n 1)"
    [[ "$authority" == "$RELEASE_SIGN_IDENTITY" ]] || { release_error "unexpected $target_path signing authority: $authority"; return 1; }
    [[ "$team_id" == "$RELEASE_TEAM_ID" ]] || { release_error "unexpected $target_path team identifier: $team_id"; return 1; }
    [[ -n "$cdhash" ]] || { release_error "$target_path signature metadata missing CDHash"; return 1; }
    grep -F 'Timestamp=' <<<"$signature_output" >/dev/null || { release_error "$target_path signature has no secure timestamp"; return 1; }
    printf '%s\n' "$cdhash"
}

verify_app_signature() {
    verify_bundle_signature_with_cdhash "verify-app-signature" "$RELEASE_APP_PATH" "--deep" >/dev/null
}

verify_dmg_signature() {
    local target_dmg="${1:-$RELEASE_DMG_PATH}"
    verify_bundle_signature_with_cdhash "verify-dmg-signature" "$target_dmg" "" >/dev/null
}

file_sha256_py() {
    python3 -c 'import pathlib, sys; sys.path.insert(0, sys.argv[2]); from release_common import file_sha256; print(file_sha256(pathlib.Path(sys.argv[1])))' \
        "$1" "$SCRIPT_DIR"
}

run_notary_helper() {
    local direct_hosts="${EASYDICT_NOTARY_DIRECT_HOST-notary-submissions-prod.s3.us-west-2.amazonaws.com}"
    python3 "$SCRIPT_DIR/release_notarize.py" "$@" --direct-hosts "$direct_hosts"
}

prepare_raw_app_zip() {
    local upload_path="$1" tmp_zip
    tmp_zip="$(mktemp "$RELEASE_NOTARY_DIR/Easydict-app.XXXXXX")"
    rm -f "$tmp_zip"
    ditto -c -k --sequesterRsrc --keepParent "$RELEASE_APP_PATH" "$tmp_zip"
    mv "$tmp_zip" "$upload_path"
}

prepare_raw_dmg() {
    local upload_path="$1"
    local raw_dmg="$RELEASE_NOTARY_DIR/Easydict.dmg"
    rm -f "$raw_dmg" "$RELEASE_DMG_PATH"
    release_log "creating signed disk image"
    create-dmg \
        --overwrite \
        --no-version-in-filename \
        --identity="$RELEASE_SIGN_IDENTITY" \
        "$RELEASE_APP_PATH" \
        "$RELEASE_NOTARY_DIR"
    require_release_file "$raw_dmg"
    verify_dmg_signature "$raw_dmg" || release_fail "DMG signature verification failed before notarization"
    mv "$raw_dmg" "$upload_path"
}

# Drives inspect -> resume/submit/poll across both app and dmg notarization flows.
notarize_artifact_flow() {
    local kind="$1" ext="$2" source_identity="$3" builder_fn="$4"
    local inspect_json terminal_status="" submission_id="" log_path=""

    NOTARY_ATTEMPT_ID="$(read_notary_attempt_id)"
    NOTARY_SOURCE_ID="$source_identity"
    NOTARY_STATE_PATH="$RELEASE_STATE_DIR/notarization-$kind.json"
    NOTARY_ACTION="fresh"
    NOTARY_STAPLED="0"
    NOTARY_UPLOAD_PATH=""
    NOTARY_FINAL_SHA=""
    NOTARY_SUBMISSION_ID=""

    mkdir -p "$RELEASE_STATE_DIR" "$RELEASE_NOTARY_DIR" "$(release_log_dir)"
    inspect_json="$(python3 "$SCRIPT_DIR/release_notarize.py" inspect \
        --state-path "$NOTARY_STATE_PATH" \
        --version "$RELEASE_VERSION" \
        --attempt-id "$NOTARY_ATTEMPT_ID" \
        --version-commit "$RELEASE_VERSION_COMMIT" \
        --kind "$kind" \
        --source-identity "$NOTARY_SOURCE_ID" \
        --notary-dir "$RELEASE_NOTARY_DIR")"

    {
        IFS= read -r NOTARY_ACTION || true
        IFS= read -r NOTARY_STAPLED || true
        IFS= read -r NOTARY_UPLOAD_PATH || true
        IFS= read -r _ || true
        IFS= read -r NOTARY_FINAL_SHA || true
        IFS= read -r submission_id || true
        IFS= read -r log_path || true
        IFS= read -r terminal_status || true
    } <<<"$(python3 - "$inspect_json" <<'PY'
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
)"
    NOTARY_SUBMISSION_ID="$submission_id"

    local -a common_flags=(
        --state-path "$NOTARY_STATE_PATH"
        --log-dir "$(release_log_dir)"
        --version "$RELEASE_VERSION"
        --attempt-id "$NOTARY_ATTEMPT_ID"
        --version-commit "$RELEASE_VERSION_COMMIT"
        --kind "$kind"
        --source-identity "$NOTARY_SOURCE_ID"
    )

    case "$NOTARY_ACTION" in
        fail-rejected)
            local updated_json
            if updated_json="$(run_notary_helper ensure-failure-log "${common_flags[@]}" 2>/dev/null)"; then
                log_path="$(python3 -c 'import json, sys; print(json.loads(sys.argv[1]).get("log_path") or "")' "$updated_json")"
            fi
            release_fail "$kind notarization submission $submission_id previously failed with status ${terminal_status:-Invalid/Rejected}; inspect ${log_path:-$NOTARY_STATE_PATH}"
            ;;
        already-accepted)
            release_log "reusing accepted $kind notarization $submission_id"
            ;;
        resume-poll | recover-submitting)
            require_release_file "$NOTARY_UPLOAD_PATH"
            release_log "resuming $kind notarization check ($NOTARY_ACTION) for $NOTARY_UPLOAD_PATH"
            run_notary_helper run "${common_flags[@]}" --artifact-path "$NOTARY_UPLOAD_PATH" --notary-dir "$RELEASE_NOTARY_DIR" --expect-resume >/dev/null
            ;;
        fresh)
            NOTARY_UPLOAD_PATH="$RELEASE_NOTARY_DIR/$(notary_upload_filename "$kind" "$ext" "$NOTARY_ATTEMPT_ID" "$NOTARY_SOURCE_ID")"
            "$builder_fn" "$NOTARY_UPLOAD_PATH"
            release_log "submitting $kind for notarization: $(basename "$NOTARY_UPLOAD_PATH")"
            run_notary_helper run "${common_flags[@]}" --artifact-path "$NOTARY_UPLOAD_PATH" --notary-dir "$RELEASE_NOTARY_DIR" >/dev/null
            ;;
        *)
            release_fail "unsupported $kind notarization inspect action: $NOTARY_ACTION"
            ;;
    esac
}

notarize_app() {
    local app_cdhash source_identity

    reject_package_symlinks
    load_release_metadata
    require_release_dir "$RELEASE_APP_PATH"
    app_cdhash="$(verify_bundle_signature_with_cdhash "verify-app-signature" "$RELEASE_APP_PATH" "--deep")" \
        || release_fail "application signature verification failed"
    source_identity="$(python3 "$SCRIPT_DIR/release_notarize.py" source-identity \
        --part "kind=app" --part "cdhash=$app_cdhash" \
        --part "file:$RELEASE_APP_PATH/Contents/Info.plist" --part "file:$RELEASE_APP_PATH/Contents/MacOS/Easydict")"

    notarize_artifact_flow app zip "$source_identity" prepare_raw_app_zip
    if [[ "$NOTARY_ACTION" != "already-accepted" || "$NOTARY_STAPLED" != 1 ]]; then
        release_capture "staple-app" xcrun stapler staple "$RELEASE_APP_PATH"
        python3 "$SCRIPT_DIR/release_notarize.py" mark-stapled \
            --state-path "$NOTARY_STATE_PATH" --version "$RELEASE_VERSION" --attempt-id "$NOTARY_ATTEMPT_ID" \
            --version-commit "$RELEASE_VERSION_COMMIT" --kind app --source-identity "$NOTARY_SOURCE_ID" >/dev/null
    fi
    release_capture "validate-app-staple" xcrun stapler validate "$RELEASE_APP_PATH"
    release_capture "assess-app" spctl --assess --type execute --verbose=4 "$RELEASE_APP_PATH"
    release_log "application notarization and Gatekeeper validation passed"
}

# Archives the stapled app that Sparkle will sign and distribute.
create_sparkle_zip() {
    reject_package_symlinks
    load_release_metadata
    require_release_dir "$RELEASE_APP_PATH"
    release_capture "validate-app-staple" xcrun stapler validate "$RELEASE_APP_PATH"
    safe_reset_release_dir "$RELEASE_ARTIFACT_DIR"

    release_log "creating final Sparkle archive"
    ditto -c -k --sequesterRsrc --keepParent "$RELEASE_APP_PATH" "$RELEASE_ZIP_PATH"
    require_release_file "$RELEASE_ZIP_PATH"
}

write_release_checksums() {
    local tmp_sum
    tmp_sum="$(cd "$RELEASE_ARTIFACT_DIR" && mktemp ".SHA256SUMS.XXXXXX")"
    if ! (
        cd "$RELEASE_ARTIFACT_DIR"
        shasum -a 256 "$(basename "$RELEASE_ZIP_PATH")" "$(basename "$RELEASE_DMG_PATH")" >"$tmp_sum"
    ); then
        rm -f "$RELEASE_ARTIFACT_DIR/$tmp_sum"
        release_fail "failed to compute release checksums"
    fi
    mv "$RELEASE_ARTIFACT_DIR/$tmp_sum" "$RELEASE_ARTIFACT_DIR/SHA256SUMS.txt"
    release_log "packaged Sparkle ZIP and notarized DMG cleanly"
}

# Creates, signs, notarizes, and staples the user-facing DMG without mutating the source upload.
create_notarized_dmg() {
    local app_cdhash source_identity saved_sha actual_sha need_staple=1 staging_dmg=""

    reject_package_symlinks
    load_release_metadata
    require_release_dir "$RELEASE_APP_PATH"
    require_release_file "$RELEASE_ZIP_PATH"
    app_cdhash="$(verify_bundle_signature_with_cdhash "verify-app-signature" "$RELEASE_APP_PATH" "--deep")" \
        || release_fail "application signature verification failed"
    source_identity="$(python3 "$SCRIPT_DIR/release_notarize.py" source-identity \
        --part "kind=dmg" --part "app_cdhash=$app_cdhash" \
        --part "file:$RELEASE_ZIP_PATH" --part "file:$RELEASE_APP_PATH/Contents/Info.plist")"

    mkdir -p "$RELEASE_ARTIFACT_DIR"
    notarize_artifact_flow dmg dmg "$source_identity" prepare_raw_dmg
    if [[ "$NOTARY_ACTION" == "already-accepted" && "$NOTARY_STAPLED" == 1 && -n "$NOTARY_FINAL_SHA" && -f "$RELEASE_DMG_PATH" && ! -L "$RELEASE_DMG_PATH" ]]; then
        if [[ "$(file_sha256_py "$RELEASE_DMG_PATH")" == "$NOTARY_FINAL_SHA" ]] \
            && verify_dmg_signature "$RELEASE_DMG_PATH" \
            && release_capture "validate-dmg-staple" xcrun stapler validate "$RELEASE_DMG_PATH"; then
            need_staple=0
        fi
    fi

    if ((need_staple == 1)); then
        if [[ -z "$NOTARY_UPLOAD_PATH" || -L "$NOTARY_UPLOAD_PATH" ]]; then
            release_fail "invalid unstaped DMG path for stapling: $NOTARY_UPLOAD_PATH"
        fi
        require_release_file "$NOTARY_UPLOAD_PATH"
        saved_sha="$(python3 -c 'import json, pathlib, sys; print(json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")).get("upload_artifact_sha256") or "")' "$NOTARY_STATE_PATH")"
        [[ -n "$saved_sha" ]] || release_fail "missing persisted upload_artifact_sha256 in $NOTARY_STATE_PATH"
        actual_sha="$(file_sha256_py "$NOTARY_UPLOAD_PATH")"
        [[ "$actual_sha" == "$saved_sha" ]] || release_fail "unstaped DMG SHA-256 changed before stapling"
        staging_dmg="$RELEASE_ARTIFACT_DIR/.Easydict.staging.$$.dmg"
        rm -f "$staging_dmg"
        cp "$NOTARY_UPLOAD_PATH" "$staging_dmg"
        if ! release_capture "staple-dmg" xcrun stapler staple "$staging_dmg" \
            || ! release_capture "validate-dmg-staple" xcrun stapler validate "$staging_dmg" \
            || ! verify_dmg_signature "$staging_dmg"; then
            rm -f "$staging_dmg"
            release_fail "failed to staple or verify disk image"
        fi
        mv "$staging_dmg" "$RELEASE_DMG_PATH"
        python3 "$SCRIPT_DIR/release_notarize.py" mark-stapled \
            --state-path "$NOTARY_STATE_PATH" --version "$RELEASE_VERSION" --attempt-id "$NOTARY_ATTEMPT_ID" \
            --version-commit "$RELEASE_VERSION_COMMIT" --kind dmg --source-identity "$NOTARY_SOURCE_ID" \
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
