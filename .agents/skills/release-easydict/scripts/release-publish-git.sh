#!/usr/bin/env bash

# Integrates a verified release into frozen publish worktrees and advances
# dev, main, and the temporary release branch with literal-OID leases.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=release-common.sh
source "$SCRIPT_DIR/release-common.sh"

remote_tracking_ref() {
    printf 'refs/remotes/%s/%s' "$RELEASE_REMOTE" "$1"
}

local_dev_ref() {
    release_local_dev_ref
}

dev_worktree_path() {
    git -C "$RELEASE_SOURCE_ROOT" worktree list --porcelain \
        | awk -v expected="refs/heads/$RELEASE_DEV_BRANCH" '
            $1 == "worktree" { path = substr($0, 10) }
            $1 == "branch" && $2 == expected { print path; exit }
        '
}

fetch_publish_refs() {
    release_log "fetching publish refs for dev, main, and $RELEASE_BRANCH"
    git -C "$RELEASE_SOURCE_ROOT" fetch --prune "$RELEASE_REMOTE" \
        "+refs/heads/$RELEASE_DEV_BRANCH:$(remote_tracking_ref "$RELEASE_DEV_BRANCH")" \
        "+refs/heads/$RELEASE_MAIN_BRANCH:$(remote_tracking_ref "$RELEASE_MAIN_BRANCH")" \
        "+refs/heads/$RELEASE_BRANCH:$(remote_tracking_ref "$RELEASE_BRANCH")"
}

remote_tag_oids() {
    release_remote_tag_oids "$RELEASE_REMOTE" "$RELEASE_VERSION"
}

write_publish_git_metadata() {
    local prepared_head="$1"
    local local_dev_base="$2"
    local remote_dev_base="$3"
    local remote_main_base="$4"
    local remote_release_base="$5"
    local appcast_commit="${6:-}"
    local integration_head="${7:-}"
    local local_update_mode="${8:-pending}"
    local main_head="${9:-}"
    local main_appcast_sha256="${10:-}"
    local temporary_path

    mkdir -p "$RELEASE_STATE_DIR"
    temporary_path="$(mktemp "$RELEASE_STATE_DIR/publish-git.XXXXXX")"
    {
        printf 'PUBLISH_GIT_VERSION=%q\n' "$RELEASE_VERSION"
        printf 'PUBLISH_VERSION_COMMIT=%q\n' "$RELEASE_VERSION_COMMIT"
        printf 'PUBLISH_PREPARED_HEAD=%q\n' "$prepared_head"
        printf 'PUBLISH_LOCAL_DEV_BASE=%q\n' "$local_dev_base"
        printf 'PUBLISH_REMOTE_DEV_BASE=%q\n' "$remote_dev_base"
        printf 'PUBLISH_REMOTE_MAIN_BASE=%q\n' "$remote_main_base"
        printf 'PUBLISH_REMOTE_RELEASE_BASE=%q\n' "$remote_release_base"
        printf 'PUBLISH_APPCAST_COMMIT=%q\n' "$appcast_commit"
        printf 'PUBLISH_MAIN_HEAD=%q\n' "$main_head"
        printf 'PUBLISH_INTEGRATION_HEAD=%q\n' "$integration_head"
        printf 'PUBLISH_MAIN_APPCAST_SHA256=%q\n' "$main_appcast_sha256"
        printf 'PUBLISH_LOCAL_DEV_UPDATE_MODE=%q\n' "$local_update_mode"
    } >"$temporary_path"
    mv "$temporary_path" "$RELEASE_PUBLISH_GIT_PATH"
}

require_clean_worktree_registered() {
    local wt_path="$1"
    local label="$2"

    release_worktree_path_is_registered "$wt_path" \
        || release_fail "$label is not registered: $wt_path"
    release_check_no_in_progress_git_ops "$wt_path" \
        || release_fail "$label has in-progress Git operation state: $wt_path"
    release_git_status_porcelain_is_clean "$wt_path" \
        || release_fail "$label has unresolved changes: $wt_path"
}

merge_into_worktree() {
    local wt_path="$1"
    local commit="$2"
    local label="$3"
    local no_ff_flag="${4:---no-ff}"
    local current_head

    current_head="$(git -C "$wt_path" rev-parse HEAD)"
    if git -C "$RELEASE_SOURCE_ROOT" merge-base --is-ancestor \
        "$commit" "$current_head"; then
        release_log "$label is already contained in integration ($wt_path)"
    elif git -C "$RELEASE_SOURCE_ROOT" merge-base --is-ancestor \
        "$current_head" "$commit"; then
        git -C "$wt_path" merge --ff-only "$commit" >/dev/null
        release_log "integration fast-forwarded to $label"
    else
        release_log "merging $label into integration"
        if ! git -C "$wt_path" merge \
            "$no_ff_flag" --no-edit "$commit" >/dev/null; then
            release_error "merge conflict while integrating $label"
            release_error "resolve it in $wt_path, commit, then resume"
            return 1
        fi
    fi
}

verify_dev_checkout_ready() {
    local expected_dev="$1"
    local checkout_path checkout_head

    checkout_path="$(dev_worktree_path)"
    if [[ -z "$checkout_path" ]]; then
        release_log "local $RELEASE_DEV_BRANCH is not checked out; it can be updated atomically"
        return
    fi

    checkout_head="$(git -C "$checkout_path" rev-parse HEAD)"
    [[ "$checkout_head" == "$expected_dev" ]] \
        || release_fail "checked-out local dev does not match refs/heads/$RELEASE_DEV_BRANCH"
    release_check_no_in_progress_git_ops "$checkout_path" \
        || release_fail "local dev checkout has an in-progress Git operation: $checkout_path"
    release_git_status_porcelain_is_clean "$checkout_path" \
        || release_fail \
            "local dev checkout must be clean before Publish: $checkout_path"
    release_log "local dev checkout is clean and ready: $checkout_path"
}

verify_remote_tag_matches_draft() {
    local expected_commit="$1"
    local failure_context="$2"
    local tag_info tag_object_oid tag_peeled_oid effective_commit

    tag_info="$(remote_tag_oids)"
    IFS='|' read -r tag_object_oid tag_peeled_oid <<<"$tag_info"
    effective_commit="${tag_peeled_oid:-$tag_object_oid}"
    [[ -n "$tag_object_oid" ]] \
        || release_fail "remote Tag $RELEASE_VERSION is missing ($failure_context)"
    [[ "$tag_object_oid" == "$DRAFT_TAG_OID" ]] \
        || release_fail "remote Tag object identity does not match Draft ($failure_context)"
    [[ "$effective_commit" == "$expected_commit" ]] \
        || release_fail "remote Tag commit does not match Draft ($failure_context)"
}

require_remote_draft_refs() {
    local remote_release remote_main

    load_draft_refs_metadata
    remote_release="$(git -C "$RELEASE_SOURCE_ROOT" rev-parse \
        "$(remote_tracking_ref "$RELEASE_BRANCH")")"
    remote_main="$(git -C "$RELEASE_SOURCE_ROOT" rev-parse \
        "$(remote_tracking_ref "$RELEASE_MAIN_BRANCH")")"

    [[ "$remote_release" == "$DRAFT_APPCAST_COMMIT" ]] \
        || release_fail "remote $RELEASE_BRANCH does not match the Draft appcast commit"
    verify_remote_tag_matches_draft "$DRAFT_VERSION_COMMIT" "publish preflight"
    [[ "$DRAFT_VERSION_COMMIT" == "$RELEASE_VERSION_COMMIT" ]] \
        || release_fail "Draft version commit differs from saved release metadata"
    git -C "$RELEASE_SOURCE_ROOT" merge-base --is-ancestor \
        "$DRAFT_VERSION_COMMIT" "$DRAFT_APPCAST_COMMIT" \
        || release_fail "Draft appcast commit does not contain the version commit"
    git -C "$RELEASE_SOURCE_ROOT" merge-base --is-ancestor \
        "$remote_main" "$DRAFT_APPCAST_COMMIT" \
        || release_fail \
            "remote main advanced outside the Draft; rebuild the Draft before publishing"
    release_verify_appcast_file_mode "$DRAFT_APPCAST_COMMIT" "Draft appcast commit"
}

prepare_publish_integration() {
    local local_dev remote_dev remote_main remote_release prepared_head
    local extra_local_dev

    require_release_worktree
    release_validate_remote_urls
    release_active_publication_check
    load_release_metadata
    verify_release_notes_snapshot
    fetch_publish_refs
    require_remote_draft_refs

    local_dev="$(git -C "$RELEASE_SOURCE_ROOT" rev-parse "$(local_dev_ref)")"
    remote_dev="$(git -C "$RELEASE_SOURCE_ROOT" rev-parse \
        "$(remote_tracking_ref "$RELEASE_DEV_BRANCH")")"
    remote_main="$(git -C "$RELEASE_SOURCE_ROOT" rev-parse \
        "$(remote_tracking_ref "$RELEASE_MAIN_BRANCH")")"
    remote_release="$(git -C "$RELEASE_SOURCE_ROOT" rev-parse \
        "$(remote_tracking_ref "$RELEASE_BRANCH")")"

    extra_local_dev="$(git -C "$RELEASE_SOURCE_ROOT" rev-list --oneline \
        "^$DRAFT_APPCAST_COMMIT" "^$remote_dev" "$(local_dev_ref)")" \
        || release_fail "failed to inspect local $RELEASE_DEV_BRANCH commits beyond Draft"
    [[ -z "$extra_local_dev" ]] \
        || release_fail "local $RELEASE_DEV_BRANCH has unpushed commits added after Draft approval; push or isolate them before publish:\n$extra_local_dev"

    verify_dev_checkout_ready "$local_dev"

    if release_worktree_path_is_registered "$RELEASE_PUBLISH_INTEGRATION_WORKTREE"; then
        load_publish_git_metadata
        require_clean_worktree_registered \
            "$RELEASE_PUBLISH_INTEGRATION_WORKTREE" "publish integration worktree"
        release_log "reusing publish integration worktree"
    else
        [[ ! -e "$RELEASE_PUBLISH_INTEGRATION_WORKTREE" ]] \
            || release_fail "unregistered path blocks publish integration:" \
                "$RELEASE_PUBLISH_INTEGRATION_WORKTREE"
        git -C "$RELEASE_SOURCE_ROOT" worktree add --detach \
            "$RELEASE_PUBLISH_INTEGRATION_WORKTREE" "$remote_dev" >/dev/null
        write_publish_git_metadata \
            "$remote_dev" "$local_dev" "$remote_dev" "$remote_main" \
            "$remote_release" "$DRAFT_APPCAST_COMMIT"
        release_log "created isolated publish integration worktree from frozen origin/dev"
    fi

    merge_into_worktree "$RELEASE_PUBLISH_INTEGRATION_WORKTREE" \
        "$remote_dev" "$RELEASE_REMOTE/$RELEASE_DEV_BRANCH"
    merge_into_worktree "$RELEASE_PUBLISH_INTEGRATION_WORKTREE" \
        "$DRAFT_APPCAST_COMMIT" "frozen appcast commit"
    require_clean_worktree_registered \
        "$RELEASE_PUBLISH_INTEGRATION_WORKTREE" "publish integration worktree"
    prepared_head="$(git -C "$RELEASE_PUBLISH_INTEGRATION_WORKTREE" rev-parse HEAD)"
    git -C "$RELEASE_SOURCE_ROOT" update-ref \
        "refs/easydict-release/$RELEASE_VERSION/publish-prepared" "$prepared_head"
    write_publish_git_metadata \
        "$prepared_head" "$local_dev" "$remote_dev" "$remote_main" \
        "$remote_release" "$DRAFT_APPCAST_COMMIT"
    release_log "publish merge preflight completed @ $prepared_head"
}

verify_publish_baseline() {
    local remote_dev remote_main remote_release

    require_release_worktree
    release_validate_remote_urls
    release_active_publication_check
    load_release_metadata
    verify_release_notes_snapshot
    load_draft_refs_metadata
    load_publish_git_metadata
    fetch_publish_refs

    remote_dev="$(git -C "$RELEASE_SOURCE_ROOT" rev-parse \
        "$(remote_tracking_ref "$RELEASE_DEV_BRANCH")")"
    remote_main="$(git -C "$RELEASE_SOURCE_ROOT" rev-parse \
        "$(remote_tracking_ref "$RELEASE_MAIN_BRANCH")")"
    remote_release="$(git -C "$RELEASE_SOURCE_ROOT" rev-parse \
        "$(remote_tracking_ref "$RELEASE_BRANCH")")"

    [[ "$remote_main" == "$PUBLISH_REMOTE_MAIN_BASE" ]] \
        || release_fail "remote $RELEASE_MAIN_BRANCH moved after publish preflight; aborting before making Release public"
    [[ "$remote_release" == "$PUBLISH_REMOTE_RELEASE_BASE" ]] \
        || release_fail "remote $RELEASE_BRANCH changed after publish preflight; aborting before making Release public"
    verify_remote_tag_matches_draft "$RELEASE_VERSION_COMMIT" "immediately before Release publication"
    git -C "$RELEASE_SOURCE_ROOT" merge-base --is-ancestor \
        "$PUBLISH_REMOTE_DEV_BASE" "$remote_dev" \
        || release_fail "remote $RELEASE_DEV_BRANCH history dropped commits after publish preflight"
    [[ "$remote_dev" == "$PUBLISH_REMOTE_DEV_BASE" ]] \
        || release_fail "remote $RELEASE_DEV_BRANCH moved after publish preflight; rerun publish preparation before making Release public"
    git -C "$RELEASE_SOURCE_ROOT" merge-base --is-ancestor \
        "$DRAFT_APPCAST_COMMIT" "$PUBLISH_PREPARED_HEAD" \
        || release_fail "saved publish prepared integration lacks Draft appcast commit"
    git -C "$RELEASE_SOURCE_ROOT" merge-base --is-ancestor \
        "$PUBLISH_REMOTE_DEV_BASE" "$PUBLISH_PREPARED_HEAD" \
        || release_fail "saved publish prepared integration lacks frozen remote dev base"
    release_verify_appcast_file_mode "$DRAFT_APPCAST_COMMIT" "Draft appcast commit"
    release_verify_appcast_file_mode "$PUBLISH_PREPARED_HEAD" "prepared publish integration commit"
    release_log "pre-publication baseline re-verified"
}

validate_appcast_blob() {
    local appcast_path="$1"
    local original_path="$2"
    local expected_public_key
    local -a transition_args=()

    expected_public_key="$(release_expected_sparkle_public_key)" || return 1
    if [[ -f "$RELEASE_CHANNEL_TRANSITION_PATH" ]]; then
        load_release_channel_transition
        if [[ -n "$RELEASE_PREVIOUS_BETA_VERSION" ]]; then
            transition_args+=(--previous-beta-version "$RELEASE_PREVIOUS_BETA_VERSION")
        fi
    fi
    python3 "$SCRIPT_DIR/release.py" helper appcast-validate \
        --original "$original_path" \
        --appcast "$appcast_path" \
        --archive "$RELEASE_ZIP_PATH" \
        --version "$RELEASE_SAVED_VERSION" \
        --build "$RELEASE_SAVED_BUILD" \
        --channel "$RELEASE_SAVED_CHANNEL" \
        --release-notes-url "$(release_notes_url)" \
        --notes-file "$RELEASE_NOTES_FILE" \
        --download-url "$(release_download_prefix)Easydict.zip" \
        --expected-public-key "$expected_public_key" \
        ${transition_args[@]+"${transition_args[@]}"}
}

check_diff_allowlist_and_appcast_ceiling() {
    local base_ref="$1"
    local target_ref="$2"
    local allow_target_item="$3"
    local remote_main_xml

    git -C "$RELEASE_SOURCE_ROOT" diff -z --no-renames --name-only "$base_ref..$target_ref" \
        | python3 -c '
import sys

version = sys.argv[1]
raw = sys.stdin.buffer.read()
for entry in raw.split(b"\x00"):
    if not entry:
        continue
    path = entry.decode("utf-8", errors="surrogateescape")
    if path == "appcast.xml":
        continue
    if path.startswith("changelog/") and path.endswith(".md") and path != f"changelog/{version}.md":
        continue
    raise SystemExit(f"error: disallowed diverged file on remote main: {path!r}")
' "$RELEASE_VERSION" \
        || release_fail "remote $RELEASE_MAIN_BRANCH diverged with non-reconcilable changes; resolve manually"

    remote_main_xml="$(git -C "$RELEASE_SOURCE_ROOT" cat-file -p "$target_ref:appcast.xml")" \
        || release_fail "failed to read appcast.xml from remote $RELEASE_MAIN_BRANCH"
    python3 - "$RELEASE_VERSION" "$RELEASE_SAVED_BUILD" "$allow_target_item" "$remote_main_xml" <<'PY' \
        || release_fail "remote $RELEASE_MAIN_BRANCH already contains an equal or newer version or build"
import sys
import xml.etree.ElementTree as ET

SPARKLE_SHORT = "{http://www.andymatuschak.org/xml-namespaces/sparkle}shortVersionString"
SPARKLE_VER = "{http://www.andymatuschak.org/xml-namespaces/sparkle}version"
version, target_build_raw, allow_target_raw, xml_text = sys.argv[1:]
target_build = int(target_build_raw)
allow_target = (allow_target_raw == "1")
root = ET.fromstring(xml_text)
items = root.findall("./channel/item")
if not items:
    raise SystemExit("error: remote main appcast has no items")
def ver_tuple(v: str):
    return tuple(int(x) for x in v.split("."))

other_versions = []
other_builds = []
for item in items:
    short_ver = (item.findtext(SPARKLE_SHORT) or "").strip()
    build = int((item.findtext(SPARKLE_VER) or "0").strip())
    if allow_target and short_ver == version and build == target_build:
        continue
    if short_ver:
        other_versions.append(short_ver)
    other_builds.append(build)

if other_versions and ver_tuple(max(other_versions, key=ver_tuple)) >= ver_tuple(version):
    raise SystemExit(f"error: remote main appcast contains version >= {version}")
if other_builds and max(other_builds) >= target_build:
    raise SystemExit(f"error: remote main max Sparkle build {max(other_builds)} >= {target_build}")
PY
}

check_main_divergence_bounds() {
    local remote_main="$1"

    git -C "$RELEASE_SOURCE_ROOT" merge-base --is-ancestor \
        "$PUBLISH_REMOTE_MAIN_BASE" "$remote_main" \
        || release_fail "remote $RELEASE_MAIN_BRANCH rewrote history after publication; manual reconciliation required"
    check_diff_allowlist_and_appcast_ceiling "$PUBLISH_REMOTE_MAIN_BASE" "$remote_main" "0"
}

prepare_reconciled_main_head() {
    local remote_main="$1"
    local appcast_head="$2"
    local remote_main_orig merged_appcast

    mkdir -p "$RELEASE_STATE_DIR"
    remote_main_orig="$(mktemp "${TMPDIR:-/tmp}/easydict-main-orig.XXXXXX")"
    merged_appcast="$(mktemp "${TMPDIR:-/tmp}/easydict-main-merged.XXXXXX")"

    if [[ "$remote_main" == "$appcast_head" ]]; then
        git -C "$RELEASE_SOURCE_ROOT" cat-file -p "$appcast_head:appcast.xml" >"$RELEASE_PUBLISHED_APPCAST_PATH"
        rm -f "$remote_main_orig" "$merged_appcast"
        printf '%s\n' "$appcast_head"
        return 0
    fi

    if git -C "$RELEASE_SOURCE_ROOT" merge-base --is-ancestor "$remote_main" "$appcast_head"; then
        git -C "$RELEASE_SOURCE_ROOT" cat-file -p "$appcast_head:appcast.xml" >"$RELEASE_PUBLISHED_APPCAST_PATH"
        rm -f "$remote_main_orig" "$merged_appcast"
        printf '%s\n' "$appcast_head"
        return 0
    fi

    if git -C "$RELEASE_SOURCE_ROOT" merge-base --is-ancestor "$appcast_head" "$remote_main"; then
        check_diff_allowlist_and_appcast_ceiling "$appcast_head" "$remote_main" "1"
        git -C "$RELEASE_SOURCE_ROOT" cat-file -p "$remote_main:appcast.xml" >"$merged_appcast"
        if git -C "$RELEASE_SOURCE_ROOT" cat-file -e "$RELEASE_VERSION_COMMIT:appcast.xml" 2>/dev/null; then
            git -C "$RELEASE_SOURCE_ROOT" cat-file -p "$RELEASE_VERSION_COMMIT:appcast.xml" >"$remote_main_orig"
        else
            git -C "$RELEASE_SOURCE_ROOT" cat-file -p "$appcast_head:appcast.xml" >"$remote_main_orig"
        fi
        if ! validate_appcast_blob "$merged_appcast" "$remote_main_orig" >/dev/null 2>&1; then
            rm -f "$remote_main_orig" "$merged_appcast"
            release_fail "remote $RELEASE_MAIN_BRANCH ahead of Draft and failed appcast verification"
        fi
        cp "$merged_appcast" "$RELEASE_PUBLISHED_APPCAST_PATH"
        rm -f "$remote_main_orig" "$merged_appcast"
        printf '%s\n' "$remote_main"
        return 0
    fi

    check_main_divergence_bounds "$remote_main"
    git -C "$RELEASE_SOURCE_ROOT" cat-file -p "$remote_main:appcast.xml" >"$remote_main_orig"

    if release_worktree_path_is_registered "$RELEASE_PUBLISH_MAIN_INTEGRATION_WORKTREE"; then
        require_clean_worktree_registered \
            "$RELEASE_PUBLISH_MAIN_INTEGRATION_WORKTREE" "publish main integration worktree"
        local existing_main_int_head
        existing_main_int_head="$(git -C "$RELEASE_PUBLISH_MAIN_INTEGRATION_WORKTREE" rev-parse HEAD)"
        git -C "$RELEASE_SOURCE_ROOT" merge-base --is-ancestor \
            "$PUBLISH_REMOTE_MAIN_BASE" "$existing_main_int_head" \
            || { rm -f "$remote_main_orig" "$merged_appcast"; release_fail "publish main integration worktree lacks saved remote main base $PUBLISH_REMOTE_MAIN_BASE"; }
        if ! merge_into_worktree "$RELEASE_PUBLISH_MAIN_INTEGRATION_WORKTREE" \
            "$remote_main" "current diverged $RELEASE_MAIN_BRANCH"; then
            rm -f "$remote_main_orig" "$merged_appcast"
            release_fail "main reconciliation hit merge conflict integrating newer $RELEASE_MAIN_BRANCH in $RELEASE_PUBLISH_MAIN_INTEGRATION_WORKTREE"
        fi
    else
        [[ ! -e "$RELEASE_PUBLISH_MAIN_INTEGRATION_WORKTREE" ]] \
            || { rm -f "$remote_main_orig" "$merged_appcast"; release_fail "unregistered path blocks main integration: $RELEASE_PUBLISH_MAIN_INTEGRATION_WORKTREE"; }
        git -C "$RELEASE_SOURCE_ROOT" worktree add --detach \
            "$RELEASE_PUBLISH_MAIN_INTEGRATION_WORKTREE" "$remote_main" >/dev/null
    fi

    if ! merge_into_worktree "$RELEASE_PUBLISH_MAIN_INTEGRATION_WORKTREE" \
        "$appcast_head" "frozen appcast commit"; then
        rm -f "$remote_main_orig" "$merged_appcast"
        release_fail "main reconciliation hit merge conflict in $RELEASE_PUBLISH_MAIN_INTEGRATION_WORKTREE"
    fi
    cp "$RELEASE_PUBLISH_MAIN_INTEGRATION_WORKTREE/appcast.xml" "$merged_appcast"
    if ! validate_appcast_blob "$merged_appcast" "$remote_main_orig"; then
        rm -f "$remote_main_orig" "$merged_appcast"
        release_fail "reconciled main appcast failed validation against diverged remote main"
    fi
    cp "$merged_appcast" "$RELEASE_PUBLISHED_APPCAST_PATH"
    rm -f "$remote_main_orig" "$merged_appcast"
    local reconciled_main_head
    reconciled_main_head="$(git -C "$RELEASE_PUBLISH_MAIN_INTEGRATION_WORKTREE" rev-parse HEAD)"
    python3 - "$RELEASE_SOURCE_ROOT" "$reconciled_main_head" "$appcast_head" "$remote_main" <<'PY' \
        || release_fail "reconciled main head contains unapproved edits beyond remote main and frozen appcast commit"
import subprocess, sys

repo, reconciled, appcast_head, remote_main = sys.argv[1:]

def diff_paths(a: str, b: str) -> list[str]:
    res = subprocess.run(
        ["git", "-C", repo, "diff-tree", "-z", "-r", "--no-renames", "--name-only", a, b],
        capture_output=True, check=True,
    )
    return [
        entry.decode("utf-8", errors="surrogateescape")
        for entry in res.stdout.split(b"\x00")
        if entry
    ]

def tree_entry(commit: str, path: str) -> tuple[str, str] | None:
    res = subprocess.run(
        ["git", "-C", repo, "ls-tree", "-z", commit, "--", path],
        capture_output=True, check=False,
    )
    if res.returncode != 0 or not res.stdout:
        return None
    record = res.stdout.split(b"\x00")[0].decode("utf-8", errors="surrogateescape")
    if "\t" not in record:
        return None
    header, entry_path = record.split("\t", 1)
    if entry_path != path:
        return None
    meta = header.split()
    return (meta[0], meta[2]) if len(meta) >= 3 else None

appcast_entry = tree_entry(reconciled, "appcast.xml")
if appcast_entry is None or appcast_entry[0] != "100644":
    raise SystemExit(f"unexpected file mode for appcast.xml: {appcast_entry!r}")

for path in diff_paths(appcast_head, reconciled):
    if path == "appcast.xml":
        continue
    if not (path.startswith("changelog/") and path.endswith(".md")):
        raise SystemExit(f"unexpected file changed relative to appcast_head: {path}")
    if tree_entry(reconciled, path) != tree_entry(remote_main, path):
        raise SystemExit(f"changelog divergence tree entry mismatch for {path}")

for path in diff_paths(remote_main, reconciled):
    if path == "appcast.xml":
        continue
    if tree_entry(reconciled, path) != tree_entry(appcast_head, path):
        raise SystemExit(f"unexpected change relative to remote_main: {path}")
PY
    printf '%s\n' "$reconciled_main_head"
}

update_local_dev_guarded() {
    local integration_head="$1"
    local expected_base="$2"
    local current_dev checkout_path checkout_head

    current_dev="$(git -C "$RELEASE_SOURCE_ROOT" rev-parse "$(local_dev_ref)")"
    if [[ "$current_dev" == "$integration_head" ]]; then
        printf 'already-at-target\n'
        return 0
    fi
    if [[ "$current_dev" != "$expected_base" ]]; then
        release_error "local $RELEASE_DEV_BRANCH moved after preflight; remote refs are published; fast-forward local $RELEASE_DEV_BRANCH manually to $integration_head"
        printf 'pending_manual_ff\n'
        return 0
    fi
    if ! git -C "$RELEASE_SOURCE_ROOT" merge-base --is-ancestor "$current_dev" "$integration_head"; then
        release_error "local $RELEASE_DEV_BRANCH cannot fast-forward to $integration_head; reconcile locally"
        printf 'pending_manual_ff\n'
        return 0
    fi

    checkout_path="$(dev_worktree_path)"
    if [[ -z "$checkout_path" ]]; then
        git -C "$RELEASE_SOURCE_ROOT" update-ref \
            "$(local_dev_ref)" "$integration_head" "$current_dev"
        printf 'update-ref\n'
        return 0
    fi

    checkout_head="$(git -C "$checkout_path" rev-parse HEAD)"
    if [[ "$checkout_head" != "$current_dev" ]] \
        || ! release_check_no_in_progress_git_ops "$checkout_path" \
        || ! release_git_status_porcelain_is_clean "$checkout_path"; then
        release_error "local dev checkout is dirty or changed; remote refs are published; merge --ff-only $integration_head in $checkout_path"
        printf 'pending_manual_ff\n'
        return 0
    fi
    git -C "$checkout_path" merge --ff-only "$integration_head" >/dev/null
    printf 'checked-out-fast-forward\n'
}

push_published_refs() {
    local appcast_head integration_head main_head main_appcast_sha
    local remote_dev remote_main remote_release local_update_mode
    local -a push_args

    require_release_worktree
    release_validate_remote_urls
    load_release_metadata
    verify_release_notes_snapshot
    load_publish_git_metadata
    require_clean_worktree_registered \
        "$RELEASE_PUBLISH_INTEGRATION_WORKTREE" "publish integration worktree"
    load_draft_refs_metadata
    appcast_head="$DRAFT_APPCAST_COMMIT"

    fetch_publish_refs
    remote_dev="$(git -C "$RELEASE_SOURCE_ROOT" rev-parse \
        "$(remote_tracking_ref "$RELEASE_DEV_BRANCH")")"
    remote_main="$(git -C "$RELEASE_SOURCE_ROOT" rev-parse \
        "$(remote_tracking_ref "$RELEASE_MAIN_BRANCH")")"
    remote_release="$(git -C "$RELEASE_SOURCE_ROOT" rev-parse \
        "$(remote_tracking_ref "$RELEASE_BRANCH")")"

    verify_remote_tag_matches_draft "$RELEASE_VERSION_COMMIT" "before ref push"
    git -C "$RELEASE_SOURCE_ROOT" merge-base --is-ancestor \
        "$PUBLISH_REMOTE_DEV_BASE" "$remote_dev" \
        || release_fail "remote $RELEASE_DEV_BRANCH dropped commits from saved base $PUBLISH_REMOTE_DEV_BASE; refusing to re-introduce dropped history"

    if [[ -n "${PUBLISH_MAIN_HEAD:-}" \
        && -n "${PUBLISH_INTEGRATION_HEAD:-}" \
        && "$remote_dev" == "$PUBLISH_INTEGRATION_HEAD" \
        && "$remote_main" == "$PUBLISH_MAIN_HEAD" \
        && "$remote_release" == "$appcast_head" ]]; then
        release_verify_appcast_file_mode "$PUBLISH_MAIN_HEAD" "saved main head"
        release_verify_appcast_file_mode "$PUBLISH_INTEGRATION_HEAD" "saved dev head"
        local_update_mode="$(update_local_dev_guarded \
            "$PUBLISH_INTEGRATION_HEAD" "$PUBLISH_LOCAL_DEV_BASE")"
        write_publish_git_metadata \
            "$PUBLISH_PREPARED_HEAD" "$PUBLISH_LOCAL_DEV_BASE" "$PUBLISH_REMOTE_DEV_BASE" \
            "$PUBLISH_REMOTE_MAIN_BASE" "$PUBLISH_REMOTE_RELEASE_BASE" \
            "$appcast_head" "$PUBLISH_INTEGRATION_HEAD" "$local_update_mode" \
            "$PUBLISH_MAIN_HEAD" "${PUBLISH_MAIN_APPCAST_SHA256:-}"
        release_log "published Git refs already match saved target commits"
        return
    fi

    main_head="$(prepare_reconciled_main_head "$remote_main" "$appcast_head")"
    release_verify_appcast_file_mode "$main_head" "reconciled main head"
    main_appcast_sha="$(shasum -a 256 "$RELEASE_PUBLISHED_APPCAST_PATH" | awk '{print $1}')"

    merge_into_worktree "$RELEASE_PUBLISH_INTEGRATION_WORKTREE" \
        "$PUBLISH_PREPARED_HEAD" "frozen prepared publish integration"
    merge_into_worktree "$RELEASE_PUBLISH_INTEGRATION_WORKTREE" \
        "$remote_dev" "current $RELEASE_REMOTE/$RELEASE_DEV_BRANCH"
    merge_into_worktree "$RELEASE_PUBLISH_INTEGRATION_WORKTREE" \
        "$main_head" "reconciled $RELEASE_MAIN_BRANCH"
    require_clean_worktree_registered \
        "$RELEASE_PUBLISH_INTEGRATION_WORKTREE" "publish integration worktree"
    integration_head="$(git -C "$RELEASE_PUBLISH_INTEGRATION_WORKTREE" rev-parse HEAD)"
    release_verify_appcast_file_mode "$integration_head" "publish integration head"

    git -C "$RELEASE_SOURCE_ROOT" merge-base --is-ancestor \
        "$remote_dev" "$integration_head" \
        || release_fail "publish integration does not contain current remote dev"
    git -C "$RELEASE_SOURCE_ROOT" merge-base --is-ancestor \
        "$PUBLISH_PREPARED_HEAD" "$integration_head" \
        || release_fail "publish integration does not contain prepared integration"
    git -C "$RELEASE_SOURCE_ROOT" merge-base --is-ancestor \
        "$appcast_head" "$integration_head" \
        || release_fail "publish integration does not contain the appcast commit"
    git -C "$RELEASE_SOURCE_ROOT" merge-base --is-ancestor \
        "$main_head" "$integration_head" \
        || release_fail "publish integration does not contain reconciled main head"
    git -C "$RELEASE_SOURCE_ROOT" merge-base --is-ancestor \
        "$remote_main" "$main_head" \
        || release_fail "publishing main would not be a fast-forward"
    git -C "$RELEASE_SOURCE_ROOT" merge-base --is-ancestor \
        "$remote_release" "$appcast_head" \
        || release_fail "publishing release branch would not be a fast-forward"

    local dev_appcast_tmp main_orig_tmp
    dev_appcast_tmp="$(mktemp "${TMPDIR:-/tmp}/easydict-dev-appcast.XXXXXX")"
    main_orig_tmp="$(mktemp "${TMPDIR:-/tmp}/easydict-main-orig2.XXXXXX")"
    git -C "$RELEASE_SOURCE_ROOT" cat-file -p "$integration_head:appcast.xml" >"$dev_appcast_tmp"
    if git -C "$RELEASE_SOURCE_ROOT" cat-file -e "$remote_main:appcast.xml" 2>/dev/null; then
        git -C "$RELEASE_SOURCE_ROOT" cat-file -p "$remote_main:appcast.xml" >"$main_orig_tmp"
        if ! validate_appcast_blob "$dev_appcast_tmp" "$main_orig_tmp" >/dev/null 2>&1; then
            # Validate against target item only if dev already has extra or diverged historical items.
            validate_appcast_blob "$dev_appcast_tmp" "$dev_appcast_tmp" || {
                rm -f "$dev_appcast_tmp" "$main_orig_tmp"
                release_fail "integrated dev appcast.xml failed validation"
            }
        fi
    else
        validate_appcast_blob "$dev_appcast_tmp" "$dev_appcast_tmp" || {
            rm -f "$dev_appcast_tmp" "$main_orig_tmp"
            release_fail "integrated dev appcast.xml failed validation"
        }
    fi
    rm -f "$dev_appcast_tmp" "$main_orig_tmp"

    git -C "$RELEASE_SOURCE_ROOT" update-ref \
        "refs/easydict-release/$RELEASE_VERSION/publish-integration" "$integration_head"
    git -C "$RELEASE_SOURCE_ROOT" update-ref \
        "refs/easydict-release/$RELEASE_VERSION/publish-main" "$main_head"
    write_publish_git_metadata \
        "$PUBLISH_PREPARED_HEAD" "$PUBLISH_LOCAL_DEV_BASE" "$remote_dev" \
        "$remote_main" "$remote_release" "$appcast_head" \
        "$integration_head" "pending" "$main_head" "$main_appcast_sha"

    push_args=(-c push.followTags=false push --atomic)
    local -a push_refspecs=()
    if [[ "$remote_dev" != "$integration_head" ]]; then
        push_args+=("--force-with-lease=refs/heads/$RELEASE_DEV_BRANCH:$remote_dev")
        push_refspecs+=("$integration_head:refs/heads/$RELEASE_DEV_BRANCH")
    fi
    if [[ "$remote_main" != "$main_head" ]]; then
        push_args+=("--force-with-lease=refs/heads/$RELEASE_MAIN_BRANCH:$remote_main")
        push_refspecs+=("$main_head:refs/heads/$RELEASE_MAIN_BRANCH")
    fi
    if [[ "$remote_release" != "$appcast_head" ]]; then
        push_args+=("--force-with-lease=refs/heads/$RELEASE_BRANCH:$remote_release")
        push_refspecs+=("$appcast_head:refs/heads/$RELEASE_BRANCH")
    fi
    if ((${#push_refspecs[@]} > 0)); then
        release_log "atomically pushing literal OIDs for published refs"
        git -C "$RELEASE_SOURCE_ROOT" "${push_args[@]}" \
            "$RELEASE_REMOTE" "${push_refspecs[@]}"
    fi

    fetch_publish_refs
    [[ "$(git -C "$RELEASE_SOURCE_ROOT" rev-parse \
        "$(remote_tracking_ref "$RELEASE_DEV_BRANCH")")" == "$integration_head" ]] \
        || release_fail "remote dev did not reach the publish integration"
    [[ "$(git -C "$RELEASE_SOURCE_ROOT" rev-parse \
        "$(remote_tracking_ref "$RELEASE_MAIN_BRANCH")")" == "$main_head" ]] \
        || release_fail "remote main did not reach the reconciled main commit"
    [[ "$(git -C "$RELEASE_SOURCE_ROOT" rev-parse \
        "$(remote_tracking_ref "$RELEASE_BRANCH")")" == "$appcast_head" ]] \
        || release_fail "remote release branch did not reach the appcast commit"

    local_update_mode="$(update_local_dev_guarded \
        "$integration_head" "$PUBLISH_LOCAL_DEV_BASE")"
    write_publish_git_metadata \
        "$PUBLISH_PREPARED_HEAD" "$PUBLISH_LOCAL_DEV_BASE" "$remote_dev" \
        "$remote_main" "$remote_release" "$appcast_head" \
        "$integration_head" "$local_update_mode" "$main_head" "$main_appcast_sha"
    release_log "remote refs published (dev=$integration_head, main=$main_head, local=$local_update_mode)"
}

cleanup_remote_release_branch() {
    local remote_release expected_appcast

    release_validate_remote_urls
    verify_release_notes_snapshot
    load_publish_git_metadata
    expected_appcast="${PUBLISH_APPCAST_COMMIT:-}"
    [[ -n "$expected_appcast" ]] \
        || release_fail "published appcast commit is missing from Git metadata"
    remote_release="$(release_remote_ref_oid \
        "$RELEASE_REMOTE" "refs/heads/$RELEASE_BRANCH")"
    if [[ -n "$remote_release" ]]; then
        [[ "$remote_release" == "$expected_appcast" ]] \
            || release_fail "refusing to delete an unexpected remote release branch"
        git -C "$RELEASE_SOURCE_ROOT" -c push.followTags=false push \
            "--force-with-lease=refs/heads/$RELEASE_BRANCH:$remote_release" \
            "$RELEASE_REMOTE" ":refs/heads/$RELEASE_BRANCH"
    fi
    remote_release="$(release_remote_ref_oid \
        "$RELEASE_REMOTE" "refs/heads/$RELEASE_BRANCH")" \
        || release_fail "failed to check whether remote release branch still exists"
    [[ -z "$remote_release" ]] \
        || release_fail "remote release branch still exists after cleanup"
    : >"$RELEASE_REMOTE_BRANCH_CLEANUP_MARKER"

    if release_worktree_path_is_registered "$RELEASE_PUBLISH_INTEGRATION_WORKTREE"; then
        require_clean_worktree_registered \
            "$RELEASE_PUBLISH_INTEGRATION_WORKTREE" "publish integration worktree"
        git -C "$RELEASE_SOURCE_ROOT" -c status.showUntrackedFiles=all \
            worktree remove "$RELEASE_PUBLISH_INTEGRATION_WORKTREE"
    fi
    if release_worktree_path_is_registered "$RELEASE_PUBLISH_MAIN_INTEGRATION_WORKTREE"; then
        require_clean_worktree_registered \
            "$RELEASE_PUBLISH_MAIN_INTEGRATION_WORKTREE" "publish main integration worktree"
        git -C "$RELEASE_SOURCE_ROOT" -c status.showUntrackedFiles=all \
            worktree remove "$RELEASE_PUBLISH_MAIN_INTEGRATION_WORKTREE"
    fi
    release_log "removed temporary remote release branch and integration worktrees"
}

main() {
    local action="${1:-}"

    require_release_version
    case "$action" in
        prepare)
            release_set_step "prepare_publish_git" --global-publish
            prepare_publish_integration
            ;;
        verify-baseline)
            release_set_step "verify_publish_baseline" --global-publish
            verify_publish_baseline
            ;;
        push)
            release_set_step "push_published_refs" --global-publish
            push_published_refs
            ;;
        cleanup)
            release_set_step "cleanup_remote_release_branch" --global-publish
            cleanup_remote_release_branch
            ;;
        *)
            release_fail "usage: release-publish-git.sh prepare|verify-baseline|push|cleanup"
            ;;
    esac
}

main "$@"
