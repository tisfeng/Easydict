#!/usr/bin/env bash

# Creates and verifies a GitHub draft release, uploads immutable local
# artifacts, and publishes the draft after all remote checks pass.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=release-common.sh
source "$SCRIPT_DIR/release-common.sh"

RELEASE_SNAPSHOT_FIELDS="databaseId,tagName,name,isDraft,isPrerelease,body,assets,url"
GITHUB_SNAPSHOT_TEMP=""

cleanup_github_snapshot() {
    if [[ -n "$GITHUB_SNAPSHOT_TEMP" ]]; then
        rm -f "$GITHUB_SNAPSHOT_TEMP" || true
        GITHUB_SNAPSHOT_TEMP=""
    fi
}

fetch_release_snapshot_for_version() {
    local version="$1"
    local output_path="$2"

    gh release view "$version" \
        --repo "$RELEASE_REPOSITORY" \
        --json "$RELEASE_SNAPSHOT_FIELDS" >"$output_path"
}

validate_snapshot_metadata() {
    local json_path="$1"
    local expected_draft="$2"
    local expected_prerelease="$3"

    python3 - "$json_path" "$RELEASE_VERSION" "$expected_draft" "$expected_prerelease" <<'PY'
import json
import sys

json_path, version, expected_draft, expected_prerelease = sys.argv[1:]
with open(json_path, encoding="utf-8") as handle:
    payload = json.load(handle)

db_id = payload.get("databaseId")
if not isinstance(db_id, int) or isinstance(db_id, bool) or db_id <= 0:
    raise SystemExit("error: GitHub release database ID is invalid")
if payload.get("tagName") != version:
    raise SystemExit(f"error: GitHub release tag does not match {version}")
name = payload.get("name")
if name != version:
    raise SystemExit(
        f"error: GitHub release title ({name!r}) must equal {version!r}"
    )
is_draft = payload.get("isDraft")
if not isinstance(is_draft, bool) or ("true" if is_draft else "false") != expected_draft:
    raise SystemExit("error: GitHub release draft state is unexpected")
is_prerelease = payload.get("isPrerelease")
if (
    not isinstance(is_prerelease, bool)
    or ("true" if is_prerelease else "false") != expected_prerelease
):
    raise SystemExit("error: GitHub prerelease state does not match the channel")

print(db_id)
PY
}

read_snapshot_database_id_and_draft() {
    local json_path="$1"

    python3 - "$json_path" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    payload = json.load(handle)

db_id = payload.get("databaseId")
if not isinstance(db_id, int) or isinstance(db_id, bool) or db_id <= 0:
    raise SystemExit("error: GitHub release database ID is invalid")
is_draft = payload.get("isDraft")
if not isinstance(is_draft, bool):
    raise SystemExit("error: GitHub release draft state is invalid")
print(f"{db_id} {'true' if is_draft else 'false'}")
PY
}

snapshot_asset_size() {
    local json_path="$1"
    local asset_name="$2"

    python3 - "$json_path" "$asset_name" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    payload = json.load(handle)

target = sys.argv[2]
matches = [
    asset
    for asset in (payload.get("assets") or [])
    if isinstance(asset, dict) and asset.get("name") == target
]
if len(matches) > 1:
    raise SystemExit(f"error: duplicate remote asset for {target}")
if matches:
    size = matches[0].get("size")
    if size is not None:
        print(size)
PY
}

ensure_release_asset_from_snapshot() {
    local snapshot_path="$1"
    local asset_path="$2"
    local asset_name local_size remote_size

    asset_name="$(basename "$asset_path")"
    local_size="$(release_file_size "$asset_path")"
    remote_size="$(snapshot_asset_size "$snapshot_path" "$asset_name")"
    if [[ -z "$remote_size" ]]; then
        release_log "uploading missing release asset: $asset_name"
        gh release upload "$RELEASE_VERSION" "$asset_path" \
            --repo "$RELEASE_REPOSITORY"
    elif [[ "$remote_size" != "$local_size" ]]; then
        release_fail "$asset_name exists with a different size"
    fi
}

verify_github_release_notes_from_json() {
    local snapshot_path="$1"

    verify_release_notes_snapshot || return 1
    python3 "$SCRIPT_DIR/release_notes.py" verify-release \
        --file "$RELEASE_NOTES_FILE" \
        --version "$RELEASE_VERSION" \
        --repo "$RELEASE_REPOSITORY" \
        --input-json "$snapshot_path" >/dev/null || return 1
}

verify_github_release_notes() {
    local snapshot_path

    snapshot_path="$(mktemp "${TMPDIR:-/tmp}/easydict-release-notes.XXXXXX")"
    GITHUB_SNAPSHOT_TEMP="$snapshot_path"
    fetch_release_snapshot_for_version "$RELEASE_VERSION" "$snapshot_path" \
        || release_fail "failed to fetch GitHub release snapshot for $RELEASE_VERSION"
    verify_github_release_notes_from_json "$snapshot_path"
    rm -f "$snapshot_path"
    GITHUB_SNAPSHOT_TEMP=""
}

verify_release_state() {
    local expected_draft="$1"
    local snapshot_path="${2:-}"
    local owns_snapshot=0
    local expected_prerelease=false
    local db_id

    if [[ -z "$snapshot_path" ]]; then
        snapshot_path="$(mktemp "${TMPDIR:-/tmp}/easydict-release-state.XXXXXX")"
        GITHUB_SNAPSHOT_TEMP="$snapshot_path"
        owns_snapshot=1
        fetch_release_snapshot_for_version "$RELEASE_VERSION" "$snapshot_path" \
            || release_fail "failed to read GitHub release $RELEASE_VERSION"
    fi

    if [[ "$RELEASE_CHANNEL" == beta ]]; then
        expected_prerelease=true
    fi
    db_id="$(validate_snapshot_metadata "$snapshot_path" "$expected_draft" "$expected_prerelease")" \
        || return 1
    [[ "$db_id" =~ ^[0-9]+$ ]] || return 1

    verify_github_release_notes_from_json "$snapshot_path" || return 1
    require_release_file "$RELEASE_ZIP_PATH" || return 1
    require_release_file "$RELEASE_DMG_PATH" || return 1
    require_release_file "$RELEASE_CHECKSUM_PATH" || return 1
    python3 "$SCRIPT_DIR/release-public.py" validate-assets \
        --release-json "$snapshot_path" \
        --artifact-dir "$RELEASE_ARTIFACT_DIR" || return 1

    if ((owns_snapshot == 1)); then
        rm -f "$snapshot_path"
        GITHUB_SNAPSHOT_TEMP=""
    fi
    return 0
}

fetch_previous_release_flags() {
    local version="$1"
    local snapshot_path

    snapshot_path="$(mktemp "${TMPDIR:-/tmp}/easydict-prev-release.XXXXXX")"
    if ! gh release view "$version" \
        --repo "$RELEASE_REPOSITORY" \
        --json tagName,isDraft,isPrerelease >"$snapshot_path" 2>/dev/null; then
        rm -f "$snapshot_path"
        return 1
    fi
    python3 - "$snapshot_path" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    payload = json.load(handle)

def out(val):
    if isinstance(val, bool):
        return "true" if val else "false"
    return "" if val is None else str(val)

print(
    "\t".join(
        [
            out(payload.get("tagName")),
            out(payload.get("isDraft")),
            out(payload.get("isPrerelease")),
        ]
    )
)
PY
    rm -f "$snapshot_path"
}

verify_previous_release_ready() {
    local prev_flags prev_tag prev_draft prev_prerelease

    load_release_channel_transition
    if [[ -z "$RELEASE_PREVIOUS_BETA_VERSION" ]]; then
        return
    fi

    prev_flags="$(fetch_previous_release_flags "$RELEASE_PREVIOUS_BETA_VERSION")" \
        || release_fail \
            "previous beta release not found: $RELEASE_PREVIOUS_BETA_VERSION"
    IFS=$'\t' read -r prev_tag prev_draft prev_prerelease <<<"$prev_flags"
    [[ "$prev_tag" == "$RELEASE_PREVIOUS_BETA_VERSION" ]] \
        || release_fail "previous beta release tag is unexpected"
    [[ "$prev_draft" == false ]] \
        || release_fail "previous beta release is still a draft"
}

verify_previous_release_promoted() {
    local prev_flags prev_tag prev_draft prev_prerelease

    load_release_channel_transition
    if [[ -z "$RELEASE_PREVIOUS_BETA_VERSION" ]]; then
        return
    fi

    prev_flags="$(fetch_previous_release_flags "$RELEASE_PREVIOUS_BETA_VERSION")" \
        || release_fail \
            "previous beta release not found: $RELEASE_PREVIOUS_BETA_VERSION"
    IFS=$'\t' read -r prev_tag prev_draft prev_prerelease <<<"$prev_flags"
    [[ "$prev_tag" == "$RELEASE_PREVIOUS_BETA_VERSION" ]] \
        || release_fail "previous beta release tag is unexpected"
    [[ "$prev_draft" == false ]] \
        || release_fail "previous beta release is still a draft"
    [[ "$prev_prerelease" == false ]] \
        || release_fail "previous beta release is still marked as a prerelease"
}

promote_previous_release() {
    local prev_flags prev_tag prev_draft prev_prerelease

    release_active_publication_check
    verify_github_release_notes
    load_release_channel_transition
    if [[ -z "$RELEASE_PREVIOUS_BETA_VERSION" ]]; then
        release_log "no previous GitHub prerelease requires promotion"
        return
    fi

    prev_flags="$(fetch_previous_release_flags "$RELEASE_PREVIOUS_BETA_VERSION")" \
        || release_fail \
            "previous beta release not found: $RELEASE_PREVIOUS_BETA_VERSION"
    IFS=$'\t' read -r prev_tag prev_draft prev_prerelease <<<"$prev_flags"
    [[ "$prev_tag" == "$RELEASE_PREVIOUS_BETA_VERSION" ]] \
        || release_fail "previous beta release tag is unexpected"
    [[ "$prev_draft" == false ]] \
        || release_fail "previous beta release is still a draft"

    if [[ "$prev_prerelease" == true ]]; then
        release_log \
            "promoting GitHub release $RELEASE_PREVIOUS_BETA_VERSION to stable"
        gh release edit "$RELEASE_PREVIOUS_BETA_VERSION" \
            --repo "$RELEASE_REPOSITORY" \
            --prerelease=false
    else
        release_log \
            "GitHub release $RELEASE_PREVIOUS_BETA_VERSION is already stable"
    fi
    verify_previous_release_promoted
}

record_replacement_draft() {
    local draft_id="${1:-}"
    local temporary_path

    if ! release_is_replacement; then
        return
    fi
    load_replacement_metadata
    if [[ -z "$draft_id" ]]; then
        draft_id="$(gh release view "$RELEASE_VERSION" \
            --repo "$RELEASE_REPOSITORY" \
            --json databaseId \
            --jq '.databaseId')"
    fi
    [[ "$draft_id" =~ ^[0-9]+$ ]] \
        || release_fail "new GitHub Draft database ID is invalid"
    [[ "$draft_id" != "$REPLACEMENT_DRAFT_ID" ]] \
        || release_fail "GitHub returned the old Draft during replacement"

    temporary_path="$(mktemp "$RELEASE_REPLACEMENT_DIR/new-draft.XXXXXX")"
    {
        printf 'REPLACEMENT_NEW_DRAFT_VERSION=%q\n' "$RELEASE_VERSION"
        printf 'REPLACEMENT_NEW_DRAFT_ID=%q\n' "$draft_id"
    } >"$temporary_path"
    mv "$temporary_path" "$RELEASE_REPLACEMENT_NEW_DRAFT_PATH"
    mark_replacement_complete new-draft-created
}

# Creates the immutable draft or fills only assets that are still absent.
create_draft() {
    local asset_path snapshot_path db_id expected_prerelease=false
    local -a command

    load_release_metadata
    verify_release_notes_snapshot
    if release_is_replacement; then
        load_replacement_metadata
        replacement_is_complete draft-deleted \
            || release_fail "old GitHub Draft must be deleted before creating its replacement"
    fi
    require_release_file "$RELEASE_ZIP_PATH"
    require_release_file "$RELEASE_DMG_PATH"
    require_release_file "$RELEASE_CHECKSUM_PATH"
    if [[ "$RELEASE_CHANNEL" == beta ]]; then
        expected_prerelease=true
    fi

    snapshot_path="$(mktemp "${TMPDIR:-/tmp}/easydict-draft-check.XXXXXX")"
    GITHUB_SNAPSHOT_TEMP="$snapshot_path"
    if fetch_release_snapshot_for_version "$RELEASE_VERSION" "$snapshot_path" 2>/dev/null; then
        db_id="$(validate_snapshot_metadata "$snapshot_path" true "$expected_prerelease")"
        if release_is_replacement && [[ "$db_id" == "$REPLACEMENT_DRAFT_ID" ]]; then
            release_fail "old GitHub Draft still occupies $RELEASE_VERSION"
        fi
        verify_github_release_notes_from_json "$snapshot_path"
        for asset_path in \
            "$RELEASE_ZIP_PATH" \
            "$RELEASE_DMG_PATH" \
            "$RELEASE_CHECKSUM_PATH"; do
            ensure_release_asset_from_snapshot "$snapshot_path" "$asset_path"
        done
        rm -f "$snapshot_path"
        GITHUB_SNAPSHOT_TEMP=""
        record_replacement_draft "$db_id"
        return
    fi
    rm -f "$snapshot_path"
    GITHUB_SNAPSHOT_TEMP=""

    command=(
        gh release create "$RELEASE_VERSION"
        "$RELEASE_ZIP_PATH"
        "$RELEASE_DMG_PATH"
        "$RELEASE_CHECKSUM_PATH"
        --repo "$RELEASE_REPOSITORY"
        --title "$RELEASE_VERSION"
        --draft
        --verify-tag
    )
    if [[ "$RELEASE_CHANNEL" == beta ]]; then
        command+=(--prerelease)
    fi
    command+=(--notes-file "$RELEASE_NOTES_FILE")

    release_log "creating GitHub draft release"
    "${command[@]}"
    record_replacement_draft
}

write_published_release_evidence() {
    local status="$1"
    local snapshot_path="$2"
    local body_sha="$3"
    local notes_sha="$4"
    local initial_channel="$5"
    local tag_oid="${6:-}"
    local temporary_path

    mkdir -p "$RELEASE_STATE_DIR"
    temporary_path="$(mktemp "$RELEASE_STATE_DIR/published-release.XXXXXX")"
    python3 - "$snapshot_path" "$temporary_path" "$RELEASE_REPOSITORY" \
        "$RELEASE_VERSION" "$RELEASE_SAVED_BUILD" "$initial_channel" \
        "$status" "$body_sha" "$notes_sha" "$RELEASE_VERSION_COMMIT" "$tag_oid" <<'PY'
import json
import sys
from datetime import datetime, timezone

(
    snap_path,
    out_path,
    repo,
    version,
    build,
    initial_channel,
    status,
    body_sha,
    notes_sha,
    version_commit,
    tag_oid,
) = sys.argv[1:]

with open(snap_path, encoding="utf-8") as handle:
    snap = json.load(handle)

db_id = snap.get("databaseId") if "databaseId" in snap else snap.get("id")
html_url = snap.get("url") or snap.get("html_url")
is_prerelease = (
    snap.get("isPrerelease")
    if "isPrerelease" in snap
    else snap.get("prerelease")
)
payload = {
    "schema_version": 1,
    "status": status,
    "repository": repo,
    "version": version,
    "build": build,
    "release_id": db_id,
    "tag_name": snap.get("tagName") or snap.get("tag_name") or version,
    "name": snap.get("name"),
    "url": html_url,
    "initial_channel": initial_channel,
    "observed_prerelease": is_prerelease,
    "body_sha256": body_sha,
    "release_notes_sha256": notes_sha,
    "version_commit": version_commit,
    "tag_oid": tag_oid,
    "recorded_at": datetime.now(timezone.utc).isoformat().replace("+00:00", "Z"),
}
with open(out_path, "w", encoding="utf-8") as handle:
    json.dump(payload, handle, ensure_ascii=False, indent=2, sort_keys=True)
    handle.write("\n")
PY
    mv "$temporary_path" "$RELEASE_PUBLISHED_RELEASE_PATH"
}

read_notes_metadata_hash() {
    python3 - "$RELEASE_NOTES_METADATA_PATH" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as handle:
    print(json.load(handle)["markdown_sha256"])
PY
}

verify_pending_publish_id_and_channel() {
    local db_id="$1"
    local initial_channel="$RELEASE_CHANNEL"

    python3 "$SCRIPT_DIR/release_lock.py" active-publication check \
        --source-root "$RELEASE_SOURCE_ROOT" \
        --version "$RELEASE_VERSION" \
        --release-id "$db_id" \
        || release_fail "live GitHub Release ID ($db_id) conflicts with active publication lock"

    if [[ -f "$RELEASE_PUBLISHED_RELEASE_PATH" ]]; then
        initial_channel="$(python3 - "$RELEASE_PUBLISHED_RELEASE_PATH" "$RELEASE_REPOSITORY" "$RELEASE_VERSION" "$db_id" "$RELEASE_CHANNEL" <<'PY'
import json, sys
path, repo, ver, rid_s, fallback = sys.argv[1:]
rid = int(rid_s)
data = json.loads(open(path, encoding="utf-8").read())
if data.get("repository") != repo or data.get("version") != ver:
    raise SystemExit(1)
saved_rid = data.get("release_id")
if isinstance(saved_rid, int) and saved_rid > 0 and saved_rid != rid:
    raise SystemExit(1)
saved_initial = data.get("initial_channel")
print(saved_initial if saved_initial in ("beta", "stable") else fallback)
PY
)" || release_fail "live GitHub Release ID ($db_id) conflicts with recorded published-release evidence"
    fi
    printf '%s\n' "$initial_channel"
}

# Publishing is idempotent so an interrupted asc step can safely resume.
publish_release() {
    local snapshot_path db_id fresh_db_id post_db_id is_draft fresh_is_draft post_is_draft notes_sha tag_oid="" initial_channel

    release_active_publication_check
    release_verify_frozen_publish_appcast
    load_draft_refs_metadata
    tag_oid="$DRAFT_TAG_OID"
    notes_sha="$(read_notes_metadata_hash)"

    snapshot_path="$(mktemp "${TMPDIR:-/tmp}/easydict-publish-check.XXXXXX")"
    GITHUB_SNAPSHOT_TEMP="$snapshot_path"
    fetch_release_snapshot_for_version "$RELEASE_VERSION" "$snapshot_path" \
        || release_fail "failed to read GitHub release $RELEASE_VERSION"
    read -r db_id is_draft <<<"$(read_snapshot_database_id_and_draft "$snapshot_path")"
    rm -f "$snapshot_path"
    GITHUB_SNAPSHOT_TEMP=""

    initial_channel="$(verify_pending_publish_id_and_channel "$db_id")"

    if [[ "$is_draft" == true ]]; then
        [[ -f "$RELEASE_PUBLISH_GIT_PATH" ]] \
            || release_fail "publish Git preflight metadata missing ($RELEASE_PUBLISH_GIT_PATH); run publish-prepare before publishing Release"
        "$SCRIPT_DIR/release-publish-git.sh" verify-baseline

        # Re-fetch live Draft immediately before PATCH so asset/body changes during verify-baseline cannot slip through.
        snapshot_path="$(mktemp "${TMPDIR:-/tmp}/easydict-publish-preflight.XXXXXX")"
        GITHUB_SNAPSHOT_TEMP="$snapshot_path"
        fetch_release_snapshot_for_version "$RELEASE_VERSION" "$snapshot_path" \
            || release_fail "failed to re-read GitHub release $RELEASE_VERSION before publish"
        read -r fresh_db_id fresh_is_draft <<<"$(read_snapshot_database_id_and_draft "$snapshot_path")"
        [[ "$fresh_db_id" == "$db_id" ]] \
            || release_fail "GitHub Release ID changed ($db_id -> $fresh_db_id) before publication"

        if [[ "$fresh_is_draft" == true ]]; then
            verify_release_state true "$snapshot_path"
            write_published_release_evidence \
                "publishing" "$snapshot_path" "$notes_sha" "$notes_sha" \
                "$initial_channel" "$tag_oid"
            release_active_publication_set "publishing" "$db_id" "$RELEASE_VERSION"
            rm -f "$snapshot_path"
            GITHUB_SNAPSHOT_TEMP=""
            release_log "publishing GitHub release $RELEASE_VERSION (ID $db_id)"
            gh api --method PATCH \
                "repos/$RELEASE_REPOSITORY/releases/$db_id" \
                -F draft=false >/dev/null
            snapshot_path="$(mktemp "${TMPDIR:-/tmp}/easydict-published-confirm.XXXXXX")"
            GITHUB_SNAPSHOT_TEMP="$snapshot_path"
            fetch_release_snapshot_for_version "$RELEASE_VERSION" "$snapshot_path" \
                || release_fail "failed to re-fetch GitHub release $RELEASE_VERSION after publish"
            read -r post_db_id post_is_draft <<<"$(read_snapshot_database_id_and_draft "$snapshot_path")"
            [[ "$post_db_id" == "$db_id" ]] \
                || release_fail "GitHub Release ID mismatch after PATCH (expected $db_id, got $post_db_id)"
            [[ "$post_is_draft" == false ]] \
                || release_fail "GitHub Release $RELEASE_VERSION remained in Draft state after PATCH"
        fi
        verify_release_state false "$snapshot_path"
        write_published_release_evidence \
            "published" "$snapshot_path" "$notes_sha" "$notes_sha" \
            "$initial_channel" "$tag_oid"
        release_active_publication_set "published-refs-pending" "$db_id" "$RELEASE_VERSION"
        rm -f "$snapshot_path"
        GITHUB_SNAPSHOT_TEMP=""
    else
        snapshot_path="$(mktemp "${TMPDIR:-/tmp}/easydict-published-recover.XXXXXX")"
        GITHUB_SNAPSHOT_TEMP="$snapshot_path"
        fetch_release_snapshot_for_version "$RELEASE_VERSION" "$snapshot_path" \
            || release_fail "failed to re-read published GitHub release $RELEASE_VERSION"
        read -r post_db_id post_is_draft <<<"$(read_snapshot_database_id_and_draft "$snapshot_path")"
        [[ "$post_db_id" == "$db_id" && "$post_is_draft" == false ]] \
            || release_fail "published GitHub release identity or state changed during recovery"
        verify_release_state false "$snapshot_path"
        write_published_release_evidence \
            "published" "$snapshot_path" "$notes_sha" "$notes_sha" \
            "$initial_channel" "$tag_oid"
        release_active_publication_set "published-refs-pending" "$db_id" "$RELEASE_VERSION"
        rm -f "$snapshot_path"
        GITHUB_SNAPSHOT_TEMP=""
        release_log "GitHub release $RELEASE_VERSION is already published"
    fi
}

verify_ready() {
    local snapshot_path db_id is_draft

    snapshot_path="$(mktemp "${TMPDIR:-/tmp}/easydict-ready-check.XXXXXX")"
    GITHUB_SNAPSHOT_TEMP="$snapshot_path"
    fetch_release_snapshot_for_version "$RELEASE_VERSION" "$snapshot_path" \
        || release_fail "failed to read GitHub release $RELEASE_VERSION"
    read -r db_id is_draft <<<"$(read_snapshot_database_id_and_draft "$snapshot_path")"

    if [[ "$is_draft" == true ]]; then
        verify_release_state true "$snapshot_path"
    else
        verify_release_state false "$snapshot_path"
    fi
    rm -f "$snapshot_path"
    GITHUB_SNAPSHOT_TEMP=""
}

main() {
    local action="${1:-}"

    release_register_exit_hook cleanup_github_snapshot
    require_release_version
    case "$action" in
        draft)
            release_set_step "create_github_draft"
            create_draft
            ;;
        verify-draft)
            release_set_step "verify_github_draft"
            load_release_metadata
            verify_release_state true
            ;;
        verify-ready)
            release_set_step "verify_github_release_ready" --global-publish
            load_release_metadata
            verify_ready
            ;;
        verify-previous-ready)
            release_set_step "verify_previous_github_release_ready" --global-publish
            load_release_metadata
            verify_previous_release_ready
            ;;
        publish)
            release_set_step "publish_github_release" --global-publish
            load_release_metadata
            publish_release
            ;;
        verify-published)
            release_set_step "verify_github_release" --global-publish
            load_release_metadata
            verify_release_state false
            ;;
        promote-previous)
            release_set_step "promote_previous_github_release" --global-publish
            load_release_metadata
            promote_previous_release
            ;;
        verify-previous)
            release_set_step "verify_previous_github_release" --global-publish
            load_release_metadata
            verify_previous_release_promoted
            ;;
        *)
            release_fail \
                "usage: release-github.sh draft|verify-draft|verify-ready|verify-previous-ready|publish|verify-published|promote-previous|verify-previous"
            ;;
    esac
}

main "$@"
