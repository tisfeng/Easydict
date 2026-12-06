#!/usr/bin/env bash

# Synchronizes origin/dev into an isolated local-dev source worktree, builds an
# isolated release worktree, then publishes only the temporary release branch
# and version Tag during the Draft phase.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=release-common.sh
source "$SCRIPT_DIR/release-common.sh"

remote_dev_ref() {
    printf 'refs/remotes/%s/%s' "$RELEASE_REMOTE" "$RELEASE_DEV_BRANCH"
}

remote_main_ref() {
    printf 'refs/remotes/%s/%s' "$RELEASE_REMOTE" "$RELEASE_MAIN_BRANCH"
}

local_dev_ref() {
    release_local_dev_ref
}

log_current_checkout() {
    local current_branch current_changes

    current_branch="$(git -C "$RELEASE_SOURCE_ROOT" symbolic-ref \
        --quiet --short HEAD || printf 'detached HEAD')"
    current_changes="$(git -C "$RELEASE_SOURCE_ROOT" status --porcelain \
        --untracked-files=all)" \
        || release_fail "failed to inspect source checkout status"

    if [[ -n "$current_changes" ]]; then
        release_log "current checkout: $current_branch (pending changes preserved; not used as release source)"
    else
        release_log "current checkout: $current_branch (unchanged; release source comes from local $RELEASE_DEV_BRANCH)"
    fi
}

fetch_release_refs() {
    local include_tags="${1:-yes}"
    local -a command

    release_log "fetching $RELEASE_REMOTE/$RELEASE_DEV_BRANCH and"
    release_log "$RELEASE_REMOTE/$RELEASE_MAIN_BRANCH"
    command=(git -C "$RELEASE_SOURCE_ROOT" fetch --prune "$RELEASE_REMOTE")
    command+=(
        "+refs/heads/$RELEASE_DEV_BRANCH:$(remote_dev_ref)" \
        "+refs/heads/$RELEASE_MAIN_BRANCH:$(remote_main_ref)"
    )
    if [[ "$include_tags" == yes ]]; then
        command+=(--tags)
    fi
    "${command[@]}"

    git -C "$RELEASE_SOURCE_ROOT" show-ref --verify --quiet \
        "$(remote_dev_ref)" \
        || release_fail "remote dev branch was not fetched"
    git -C "$RELEASE_SOURCE_ROOT" show-ref --verify --quiet \
        "$(remote_main_ref)" \
        || release_fail "remote main branch was not fetched"
}

worktree_is_registered() {
    release_worktree_path_is_registered "$RELEASE_WORKTREE"
}

report_branch_commits() {
    local main_only dev_only

    main_only="$(git -C "$RELEASE_SOURCE_ROOT" rev-list --count \
        "$(remote_dev_ref)..$(remote_main_ref)")"
    dev_only="$(git -C "$RELEASE_SOURCE_ROOT" rev-list --count \
        "$(remote_main_ref)..$(remote_dev_ref)")"
    release_log "remote branch delta: main-only=$main_only, dev-only=$dev_only"
}

sync_local_dev() {
    local local_commit remote_commit remote_main_commit source_commit sync_worktree
    local attempt_id actual_branch

    ensure_release_layout
    release_validate_remote_urls
    log_current_checkout
    fetch_release_refs
    report_branch_commits

    git -C "$RELEASE_SOURCE_ROOT" show-ref --verify --quiet \
        "$(local_dev_ref)" \
        || release_fail "local dev branch was not found"

    local_commit="$(git -C "$RELEASE_SOURCE_ROOT" rev-parse \
        "$(local_dev_ref)")"
    remote_commit="$(git -C "$RELEASE_SOURCE_ROOT" rev-parse \
        "$(remote_dev_ref)")"
    remote_main_commit="$(git -C "$RELEASE_SOURCE_ROOT" rev-parse \
        "$(remote_main_ref)")"
    attempt_id="${RELEASE_ATTEMPT_ID:-manual}"
    sync_worktree="$RELEASE_DEV_SYNC_WORKTREE"

    if [[ -f "$RELEASE_SOURCE_METADATA_PATH" ]] \
        && git -C "$RELEASE_SOURCE_ROOT" show-ref --verify --quiet \
            "refs/easydict-release/$RELEASE_VERSION/source"; then
        load_release_source_metadata
        local saved_anchor saved_attempt newer_tip
        saved_anchor="$(git -C "$RELEASE_SOURCE_ROOT" rev-parse \
            "refs/easydict-release/$RELEASE_VERSION/source")"
        saved_attempt="${RELEASE_SOURCE_ATTEMPT_ID:-manual}"
        if [[ "$attempt_id" != manual && "$saved_attempt" != manual && "$saved_attempt" != "$attempt_id" ]]; then
            release_log "ignoring saved source checkpoint from older attempt ($saved_attempt vs $attempt_id)"
        elif git -C "$RELEASE_SOURCE_ROOT" merge-base --is-ancestor \
            "$RELEASE_SOURCE_COMMIT" "$saved_anchor"; then
            [[ "$RELEASE_SYNCED_REMOTE_MAIN_COMMIT" == "$remote_main_commit" ]] \
                || release_fail "remote $RELEASE_MAIN_BRANCH moved ($RELEASE_SYNCED_REMOTE_MAIN_COMMIT -> $remote_main_commit) after source resolution; start fresh or inspect"
            if [[ "$RELEASE_SOURCE_COMMIT" != "$saved_anchor" \
                || "$remote_commit" != "$RELEASE_SYNCED_REMOTE_DEV_COMMIT" ]] \
                || ! git -C "$RELEASE_SOURCE_ROOT" merge-base --is-ancestor "$local_commit" "$saved_anchor"; then
                if ! git -C "$RELEASE_SOURCE_ROOT" merge-base --is-ancestor \
                    "$RELEASE_SYNCED_REMOTE_DEV_COMMIT" "$remote_commit"; then
                    release_fail "remote $RELEASE_DEV_BRANCH history was rewritten after source checkpoint"
                fi
                local dev_sync_tmp
                dev_sync_tmp="$(mktemp "$RELEASE_STATE_DIR/dev-sync.XXXXXX")"
                {
                    printf 'DEV_SYNC_VERSION=%q\n' "$RELEASE_VERSION"
                    printf 'DEV_SYNC_ATTEMPT_ID=%q\n' "$attempt_id"
                    printf 'DEV_SYNC_LOCAL_BASE=%q\n' "${RELEASE_SYNCED_LOCAL_DEV_COMMIT:-$saved_anchor}"
                    printf 'DEV_SYNC_REMOTE_DEV_BASE=%q\n' "$RELEASE_SYNCED_REMOTE_DEV_COMMIT"
                    printf 'DEV_SYNC_REMOTE_MAIN_BASE=%q\n' "$RELEASE_SYNCED_REMOTE_MAIN_COMMIT"
                } >"$dev_sync_tmp"
                mv "$dev_sync_tmp" "$RELEASE_DEV_SYNC_METADATA_PATH"
                if ! release_worktree_path_is_registered "$sync_worktree"; then
                    [[ ! -e "$sync_worktree" ]] \
                        || release_fail "unregistered path blocks dev-sync worktree: $sync_worktree"
                    git -C "$RELEASE_SOURCE_ROOT" worktree add --detach \
                        "$sync_worktree" "$saved_anchor" >/dev/null 2>&1 \
                        || release_fail "could not recreate dev-sync worktree from saved source anchor"
                else
                    release_check_no_in_progress_git_ops "$sync_worktree" \
                        || release_fail "dev-sync worktree still has unresolved Git operation state: $sync_worktree"
                    release_git_status_porcelain_is_clean "$sync_worktree" \
                        || release_fail "dev-sync worktree has uncommitted changes; stage and commit resolution in $sync_worktree"
                fi
                for newer_tip in "$remote_commit" "$local_commit"; do
                    if ! git -C "$RELEASE_SOURCE_ROOT" merge-base --is-ancestor \
                        "$newer_tip" "$(git -C "$sync_worktree" rev-parse HEAD)"; then
                        if ! git -C "$sync_worktree" merge --no-edit "$newer_tip" >/dev/null 2>&1; then
                            release_error "could not integrate $newer_tip into resolved source checkpoint"
                            release_error "resolve the conflict and commit in: $sync_worktree"
                            return 1
                        fi
                    fi
                done
                source_commit="$(git -C "$sync_worktree" rev-parse HEAD)"
                git -C "$RELEASE_SOURCE_ROOT" update-ref \
                    "refs/easydict-release/$RELEASE_VERSION/source" "$source_commit"
                write_release_source_metadata \
                    "$source_commit" \
                    "$remote_commit" \
                    "$remote_main_commit" \
                    "$attempt_id" \
                    "$local_commit"
            fi
            if release_worktree_path_is_registered "$sync_worktree"; then
                release_check_no_in_progress_git_ops "$sync_worktree" \
                    || release_fail "dev-sync worktree still has unresolved Git operation state: $sync_worktree"
                release_git_status_porcelain_is_clean "$sync_worktree" \
                    || release_fail "dev-sync worktree has uncommitted changes; stage and commit resolution in $sync_worktree"
                git -C "$RELEASE_SOURCE_ROOT" -c status.showUntrackedFiles=all \
                    worktree remove "$sync_worktree"
            fi
            rm -f "$RELEASE_DEV_SYNC_METADATA_PATH"
            release_log "reusing committed release source checkpoint @ ${source_commit:-$saved_anchor}"
            return 0
        fi
    fi

    if release_worktree_path_is_registered "$sync_worktree" \
        || [[ -e "$sync_worktree" ]]; then
        release_worktree_path_is_registered "$sync_worktree" \
            || release_fail "unregistered path blocks dev-sync worktree: $sync_worktree"
        require_release_file "$RELEASE_DEV_SYNC_METADATA_PATH"
        # shellcheck disable=SC1090
        source "$RELEASE_DEV_SYNC_METADATA_PATH"
        [[ "${DEV_SYNC_VERSION:-}" == "$RELEASE_VERSION" ]] \
            || release_fail "dev-sync metadata belongs to another version"
        if [[ "$attempt_id" != manual && "${DEV_SYNC_ATTEMPT_ID:-}" != "$attempt_id" ]]; then
            release_fail "dev-sync worktree belongs to another release attempt; clean or resume that attempt"
        fi
        actual_branch="$(git -C "$sync_worktree" branch --show-current)"
        [[ -z "$actual_branch" ]] \
            || release_fail "dev-sync worktree must stay on detached HEAD"
        release_check_no_in_progress_git_ops "$sync_worktree" \
            || release_fail "dev-sync worktree still has unresolved Git operation state: $sync_worktree"
        release_git_status_porcelain_is_clean "$sync_worktree" \
            || release_fail "dev-sync worktree has uncommitted changes; stage and commit resolution in $sync_worktree"
        git -C "$RELEASE_SOURCE_ROOT" merge-base --is-ancestor \
            "$DEV_SYNC_LOCAL_BASE" "$(git -C "$sync_worktree" rev-parse HEAD)" \
            || release_fail "dev-sync worktree does not contain saved local dev base $DEV_SYNC_LOCAL_BASE"
        git -C "$RELEASE_SOURCE_ROOT" merge-base --is-ancestor \
            "$DEV_SYNC_REMOTE_DEV_BASE" "$(git -C "$sync_worktree" rev-parse HEAD)" \
            || release_fail "dev-sync worktree does not contain saved remote dev base $DEV_SYNC_REMOTE_DEV_BASE"
        if [[ "$remote_commit" != "$DEV_SYNC_REMOTE_DEV_BASE" ]]; then
            git -C "$RELEASE_SOURCE_ROOT" merge-base --is-ancestor \
                "$DEV_SYNC_REMOTE_DEV_BASE" "$remote_commit" \
                || release_fail "remote $RELEASE_DEV_BRANCH history was rewritten during conflict resolution"
            release_log "merging newer $RELEASE_REMOTE/$RELEASE_DEV_BRANCH into resolved dev-sync worktree"
            if ! git -C "$sync_worktree" merge --no-edit "$remote_commit" >/dev/null 2>&1; then
                release_error "origin/dev could not be merged into resolved dev-sync worktree"
                release_error "resolve in $sync_worktree, commit, then resume with the asc run ID"
                return 1
            fi
        fi
        if [[ "$local_commit" != "$DEV_SYNC_LOCAL_BASE" ]] \
            && ! git -C "$RELEASE_SOURCE_ROOT" merge-base --is-ancestor \
                "$local_commit" "$(git -C "$sync_worktree" rev-parse HEAD)"; then
            release_log "merging newer local $RELEASE_DEV_BRANCH ($local_commit) into resolved dev-sync worktree"
            if ! git -C "$sync_worktree" merge --no-edit "$local_commit" >/dev/null 2>&1; then
                release_error "local $RELEASE_DEV_BRANCH could not be merged into resolved dev-sync worktree"
                release_error "resolve in $sync_worktree, commit, then resume with the asc run ID"
                return 1
            fi
        fi
    else
        local temp_meta
        temp_meta="$(mktemp "$RELEASE_STATE_DIR/dev-sync.XXXXXX")"
        {
            printf 'DEV_SYNC_VERSION=%q\n' "$RELEASE_VERSION"
            printf 'DEV_SYNC_ATTEMPT_ID=%q\n' "$attempt_id"
            printf 'DEV_SYNC_LOCAL_BASE=%q\n' "$local_commit"
            printf 'DEV_SYNC_REMOTE_DEV_BASE=%q\n' "$remote_commit"
            printf 'DEV_SYNC_REMOTE_MAIN_BASE=%q\n' "$remote_main_commit"
        } >"$temp_meta"
        mv "$temp_meta" "$RELEASE_DEV_SYNC_METADATA_PATH"

        if ! git -C "$RELEASE_SOURCE_ROOT" worktree add --detach \
            "$sync_worktree" "$local_commit" >/dev/null 2>&1; then
            release_fail "could not create isolated dev-sync worktree from local $RELEASE_DEV_BRANCH"
        fi

        release_log "created isolated dev-sync worktree from local $RELEASE_DEV_BRANCH @ $local_commit"
        if git -C "$RELEASE_SOURCE_ROOT" merge-base --is-ancestor \
            "$remote_commit" "$local_commit"; then
            release_log "isolated source already contains $RELEASE_REMOTE/$RELEASE_DEV_BRANCH"
        elif git -C "$RELEASE_SOURCE_ROOT" merge-base --is-ancestor \
            "$local_commit" "$remote_commit"; then
            release_log "fast-forwarding isolated source to $RELEASE_REMOTE/$RELEASE_DEV_BRANCH"
            git -C "$sync_worktree" merge --ff-only "$remote_commit" >/dev/null 2>&1
            release_log "isolated source fast-forward completed"
        else
            release_log "merging $RELEASE_REMOTE/$RELEASE_DEV_BRANCH into isolated local $RELEASE_DEV_BRANCH source"
            if ! git -C "$sync_worktree" merge --no-edit "$remote_commit" >/dev/null 2>&1; then
                release_error "origin/dev could not be merged into isolated local dev source"
                release_error "resolve the conflict and commit in: $sync_worktree"
                release_error "then resume this release with: release-easydict.sh resume <run-id>"
                release_error "current checkout was not modified"
                return 1
            fi
            release_log "isolated source merge completed"
        fi
    fi

    source_commit="$(git -C "$sync_worktree" rev-parse HEAD)"
    git -C "$RELEASE_SOURCE_ROOT" merge-base --is-ancestor "$remote_commit" "$source_commit" \
        || release_fail "resolved dev-sync commit does not contain $RELEASE_REMOTE/$RELEASE_DEV_BRANCH"
    git -C "$RELEASE_SOURCE_ROOT" merge-base --is-ancestor "$local_commit" "$source_commit" \
        || release_fail "resolved dev-sync commit does not contain local $RELEASE_DEV_BRANCH"
    git -C "$RELEASE_SOURCE_ROOT" update-ref \
        "refs/easydict-release/$RELEASE_VERSION/source" "$source_commit"
    write_release_source_metadata \
        "$source_commit" \
        "$remote_commit" \
        "$remote_main_commit" \
        "$attempt_id" \
        "$local_commit"
    git -C "$RELEASE_SOURCE_ROOT" -c status.showUntrackedFiles=all \
        worktree remove "$sync_worktree"
    rm -f "$RELEASE_DEV_SYNC_METADATA_PATH"
    release_log "release source: synchronized local $RELEASE_DEV_BRANCH @ $source_commit"
}

verify_release_source_ancestry() {
    git -C "$RELEASE_WORKTREE" merge-base --is-ancestor \
        "$RELEASE_SOURCE_COMMIT" HEAD \
        || release_fail "release worktree does not contain the saved local dev source"
    git -C "$RELEASE_WORKTREE" merge-base --is-ancestor \
        "$RELEASE_SYNCED_REMOTE_MAIN_COMMIT" HEAD \
        || release_fail "release worktree does not contain the saved remote main source"
}

release_worktree_matches_source() {
    git -C "$RELEASE_WORKTREE" merge-base --is-ancestor \
        "$RELEASE_SOURCE_COMMIT" HEAD \
        && git -C "$RELEASE_WORKTREE" merge-base --is-ancestor \
            "$RELEASE_SYNCED_REMOTE_MAIN_COMMIT" HEAD \
        || return 1

    if [[ "$RELEASE_RUN_MODE" == new && -f "$RELEASE_METADATA_PATH" ]]; then
        # A new run may reuse matching artifacts, but never mix channels from
        # an earlier attempt for the same version.
        # shellcheck disable=SC1090
        source "$RELEASE_METADATA_PATH"
        [[ "${RELEASE_SAVED_VERSION:-}" == "$RELEASE_VERSION" ]] \
            || return 1
        [[ "${RELEASE_SAVED_CHANNEL:-}" == "$RELEASE_CHANNEL" ]] \
            || return 1
    fi
    return 0
}

release_branch_matches_source() {
    git -C "$RELEASE_SOURCE_ROOT" merge-base --is-ancestor \
        "$RELEASE_SOURCE_COMMIT" "refs/heads/$RELEASE_BRANCH" \
        && git -C "$RELEASE_SOURCE_ROOT" merge-base --is-ancestor \
            "$RELEASE_SYNCED_REMOTE_MAIN_COMMIT" "refs/heads/$RELEASE_BRANCH"
}

require_no_remote_version_tag() {
    local status

    if git -C "$RELEASE_SOURCE_ROOT" ls-remote --exit-code "$RELEASE_REMOTE" \
        "refs/tags/$RELEASE_VERSION" >/dev/null 2>&1; then
        release_fail "remote tag $RELEASE_VERSION already exists; refusing to rebuild release state"
    else
        status=$?
    fi

    case "$status" in
        2)
            ;;
        *)
            release_fail "unable to verify whether remote tag $RELEASE_VERSION exists"
            ;;
    esac
}

archive_stale_branch() {
    local archived_branch

    [[ "$RELEASE_RUN_MODE" != resume ]] \
        || release_fail "resumed release branch is stale; refusing to replace its saved release source"
    require_no_remote_version_tag
    archived_branch="release/stale-$RELEASE_VERSION-$(date '+%Y%m%dT%H%M%S')-$$"
    git -C "$RELEASE_SOURCE_ROOT" branch -m \
        "$RELEASE_BRANCH" "$archived_branch"
    release_log "archived stale release branch as $archived_branch"
}

archive_stale_worktree() {
    local archived_branch archive_dir generated_path
    local actual_branch

    [[ "$RELEASE_RUN_MODE" != resume ]] \
        || release_fail "resumed release worktree is stale; refusing to replace its saved release source"
    require_release_worktree
    release_git_status_porcelain_is_clean "$RELEASE_WORKTREE" \
        || release_fail "existing release worktree has pending changes; use asc resume"
    actual_branch="$(git -C "$RELEASE_WORKTREE" branch --show-current)"
    [[ "$actual_branch" == "$RELEASE_BRANCH" ]] \
        || release_fail "release worktree is attached to unexpected branch: $actual_branch"
    require_no_remote_version_tag

    mkdir -p "$RELEASE_DIR/stale"
    archive_dir="$(mktemp -d "$RELEASE_DIR/stale/attempt.XXXXXX")"
    archived_branch="release/stale-$RELEASE_VERSION-$(date '+%Y%m%dT%H%M%S')-$$"
    git -C "$RELEASE_WORKTREE" switch --detach >/dev/null
    git -C "$RELEASE_SOURCE_ROOT" branch -m \
        "$RELEASE_BRANCH" "$archived_branch"
    git -C "$RELEASE_SOURCE_ROOT" worktree move \
        "$RELEASE_WORKTREE" "$archive_dir/worktree"

    for generated_path in \
        state Easydict.xcarchive derived-data export artifacts appcast \
        Easydict-notarization.zip notary verify tools; do
        if [[ -e "$RELEASE_DIR/$generated_path" ]]; then
            mv "$RELEASE_DIR/$generated_path" "$archive_dir/$generated_path"
        fi
    done

    release_log "archived stale release worktree: $archive_dir/worktree"
    release_log "archived stale release branch: $archived_branch"
}

create_release_worktree() {
    git -C "$RELEASE_SOURCE_ROOT" worktree add \
        -b "$RELEASE_BRANCH" \
        "$RELEASE_WORKTREE" \
        "$RELEASE_SOURCE_COMMIT" >/dev/null 2>&1 \
        || release_fail "could not create release worktree: $RELEASE_WORKTREE"
    release_log "created release worktree: $RELEASE_WORKTREE"
    release_log "merging saved remote main into the local dev release source"
    if ! git -C "$RELEASE_WORKTREE" merge --no-edit \
        "$RELEASE_SYNCED_REMOTE_MAIN_COMMIT" >/dev/null 2>&1; then
        release_error "saved remote main could not be merged into release worktree"
        release_error "resolve the merge conflict in $RELEASE_WORKTREE, commit, then resume with the asc run ID"
        return 1
    fi
    release_log "release worktree merge completed"
}

# Builds a clean release source from the synchronized local dev and main.
prepare_worktree() {
    local created_worktree=0

    ensure_release_layout
    if [[ -f "$RELEASE_SOURCE_METADATA_PATH" ]]; then
        load_release_source_metadata
    else
        sync_local_dev
        load_release_source_metadata
    fi
    git -C "$RELEASE_SOURCE_ROOT" cat-file -e \
        "$RELEASE_SOURCE_COMMIT^{commit}" \
        || release_fail "saved local dev source commit is unavailable"
    git -C "$RELEASE_SOURCE_ROOT" cat-file -e \
        "$RELEASE_SYNCED_REMOTE_MAIN_COMMIT^{commit}" \
        || release_fail "saved remote main source commit is unavailable"
    report_branch_commits

    if worktree_is_registered; then
        require_release_worktree
        release_log "reusing release worktree: $RELEASE_WORKTREE"
        release_check_no_in_progress_git_ops "$RELEASE_WORKTREE" \
            || release_fail "existing release worktree has unresolved Git operation state: $RELEASE_WORKTREE"
        if ! release_worktree_matches_source; then
            release_log "stale release worktree detected; rebuilding from local dev source"
            archive_stale_worktree
            created_worktree=1
        fi
    else
        [[ ! -e "$RELEASE_WORKTREE" ]] \
            || release_fail "unregistered path blocks release worktree: $RELEASE_WORKTREE"

        if git -C "$RELEASE_SOURCE_ROOT" show-ref --verify --quiet \
            "refs/heads/$RELEASE_BRANCH"; then
            if release_branch_matches_source; then
                git -C "$RELEASE_SOURCE_ROOT" worktree add \
                    "$RELEASE_WORKTREE" "$RELEASE_BRANCH" >/dev/null 2>&1 \
                    || release_fail "could not attach the matching release worktree"
            else
                archive_stale_branch
                created_worktree=1
            fi
        else
            created_worktree=1
        fi
    fi

    if ((created_worktree == 1)); then
        create_release_worktree
    else
        release_check_no_in_progress_git_ops "$RELEASE_WORKTREE" \
            || release_fail "existing release worktree has unresolved Git operation state: $RELEASE_WORKTREE"
        release_git_status_porcelain_is_clean "$RELEASE_WORKTREE" \
            || release_fail "existing release worktree has pending changes; use asc resume"
    fi

    write_release_source_metadata \
        "$RELEASE_SOURCE_COMMIT" \
        "$RELEASE_SYNCED_REMOTE_DEV_COMMIT" \
        "$RELEASE_SYNCED_REMOTE_MAIN_COMMIT"
    verify_release_source_ancestry
    release_log "release worktree contains local dev and remote main source histories"
}

ensure_tag() {
    local version_commit tag_commit

    version_commit="$RELEASE_VERSION_COMMIT"
    if git -C "$RELEASE_WORKTREE" show-ref --verify --quiet \
        "refs/tags/$RELEASE_VERSION"; then
        tag_commit="$(git -C "$RELEASE_WORKTREE" rev-list -n 1 \
            "$RELEASE_VERSION")"
        [[ "$tag_commit" == "$version_commit" ]] \
            || release_fail "tag $RELEASE_VERSION points to another commit"
    else
        git -C "$RELEASE_WORKTREE" tag -a "$RELEASE_VERSION" \
            "$version_commit" \
            -m "Easydict $RELEASE_VERSION"
    fi
}

remote_ref_oid() {
    release_remote_ref_oid "$RELEASE_REMOTE" "$1"
}

# Tags the version commit and publishes only the temporary release branch.
# dev and main remain untouched until the verified Publish transaction.
push_draft_refs() {
    local version_commit appcast_commit local_tag_oid remote_branch_oid remote_tag_oid

    require_release_worktree
    release_validate_remote_urls "$RELEASE_WORKTREE"
    load_release_metadata
    verify_release_notes_snapshot
    if release_is_replacement; then
        "$SCRIPT_DIR/release-redraft-git.sh" push-refs
        return
    fi

    appcast_commit="$(git -C "$RELEASE_WORKTREE" rev-parse HEAD)"
    version_commit="$RELEASE_VERSION_COMMIT"
    git -C "$RELEASE_SOURCE_ROOT" merge-base --is-ancestor \
        "$version_commit" "$appcast_commit" \
        || release_fail "appcast commit is not based on the saved version commit"

    ensure_tag
    local_tag_oid="$(git -C "$RELEASE_WORKTREE" rev-parse \
        "refs/tags/$RELEASE_VERSION")"
    remote_branch_oid="$(remote_ref_oid "refs/heads/$RELEASE_BRANCH")"
    remote_tag_oid="$(remote_ref_oid "refs/tags/$RELEASE_VERSION")"

    [[ -z "$remote_branch_oid" || "$remote_branch_oid" == "$appcast_commit" ]] \
        || release_fail "remote $RELEASE_BRANCH points to another commit"
    [[ -z "$remote_tag_oid" || "$remote_tag_oid" == "$local_tag_oid" ]] \
        || release_fail "remote Tag $RELEASE_VERSION has another identity"

    if [[ "$remote_branch_oid" != "$appcast_commit" \
        || "$remote_tag_oid" != "$local_tag_oid" ]]; then
        release_log \
            "atomically publishing $RELEASE_BRANCH and Tag $RELEASE_VERSION"
        git -C "$RELEASE_WORKTREE" push --atomic "$RELEASE_REMOTE" \
            "$appcast_commit:refs/heads/$RELEASE_BRANCH" \
            "refs/tags/$RELEASE_VERSION:refs/tags/$RELEASE_VERSION"
    else
        release_log "Draft branch and Tag are already published"
    fi

    [[ "$(remote_ref_oid "refs/heads/$RELEASE_BRANCH")" == "$appcast_commit" ]] \
        || release_fail "remote release branch did not reach the appcast commit"
    [[ "$(remote_ref_oid "refs/tags/$RELEASE_VERSION")" == "$local_tag_oid" ]] \
        || release_fail "remote Tag did not reach the expected object"
    write_draft_refs_metadata "$version_commit" "$appcast_commit" "$local_tag_oid"
}

# Removes only a clean registered worktree after remote verification succeeds.
cleanup_worktree() {
    if ! worktree_is_registered; then
        release_log "release worktree is already removed"
        return
    fi

    release_git_status_porcelain_is_clean "$RELEASE_WORKTREE" \
        || release_fail "refusing to remove a dirty release worktree"
    git -C "$RELEASE_SOURCE_ROOT" -c status.showUntrackedFiles=all \
        worktree remove "$RELEASE_WORKTREE"
    if git -C "$RELEASE_SOURCE_ROOT" merge-base --is-ancestor \
        "refs/heads/$RELEASE_BRANCH" "$(local_dev_ref)"; then
        git -C "$RELEASE_SOURCE_ROOT" branch -D "$RELEASE_BRANCH" >/dev/null
        release_log "removed local temporary release branch: $RELEASE_BRANCH"
    else
        release_log "temporary branch retained: $RELEASE_BRANCH"
    fi
}

main() {
    local action="${1:-}"

    require_release_version
    case "$action" in
        sync-dev)
            release_set_step "sync_local_dev"
            sync_local_dev
            ;;
        prepare)
            release_set_step "prepare_release_worktree"
            prepare_worktree
            ;;
        push-version)
            release_set_step "push_draft_refs"
            push_draft_refs
            ;;
        cleanup)
            release_set_step "cleanup_release_worktree"
            cleanup_worktree
            ;;
        *)
            release_fail "usage: release-branch-sync.sh sync-dev|prepare|push-version|cleanup"
            ;;
    esac
}

main "$@"
