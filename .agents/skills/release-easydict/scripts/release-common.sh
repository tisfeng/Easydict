#!/usr/bin/env bash

# Shared paths, configuration, and safety helpers for the Easydict release
# workflow. This file is sourced by the focused release stage scripts.

set -euo pipefail

RELEASE_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RELEASE_SKILL_ROOT="$(cd "$RELEASE_SCRIPT_DIR/.." && pwd)"
RELEASE_SOURCE_ROOT="${RELEASE_SOURCE_ROOT:-$(cd "$RELEASE_SKILL_ROOT/../../.." && pwd)}"
RELEASE_SKILL_RELATIVE_DIR=".agents/skills/release-easydict"

RELEASE_REMOTE="${RELEASE_REMOTE:-origin}"
RELEASE_REPOSITORY="${RELEASE_REPOSITORY:-tisfeng/Easydict}"
RELEASE_DEV_BRANCH="${RELEASE_DEV_BRANCH:-dev}"
RELEASE_MAIN_BRANCH="${RELEASE_MAIN_BRANCH:-main}"
RELEASE_TEAM_ID="${RELEASE_TEAM_ID:-45Z6V4YD5U}"
DEFAULT_RELEASE_IDENTITY="Developer ID Application: Canglong Dai (45Z6V4YD5U)"
RELEASE_SIGN_IDENTITY="${RELEASE_SIGN_IDENTITY:-$DEFAULT_RELEASE_IDENTITY}"
RELEASE_STEP="${RELEASE_STEP:-release}"
RELEASE_RUN_MODE="${RELEASE_RUN_MODE:-new}"

RELEASE_VERSION="${VERSION:-}"
RELEASE_CHANNEL="${CHANNEL:-beta}"
RELEASE_BUILD_OVERRIDE="${BUILD_NUMBER:-}"
RELEASE_DRAFT_MODE="${DRAFT_MODE:-normal}"
RELEASE_FORCE_CLEAN="${FORCE_CLEAN:-0}"
RELEASE_ENABLE_CAS="${EASYDICT_RELEASE_ENABLE_CAS:-1}"
RELEASE_DERIVED_DATA_KEEP_COUNT="${EASYDICT_RELEASE_DERIVED_DATA_KEEP_COUNT:-3}"
RELEASE_PUBLIC_VERIFY_ATTEMPTS="${PUBLIC_VERIFY_ATTEMPTS:-6}"
RELEASE_PUBLIC_VERIFY_INTERVAL="${PUBLIC_VERIFY_INTERVAL:-5}"
RELEASE_PUBLIC_VERIFY_TIMEOUT="${PUBLIC_VERIFY_TIMEOUT:-30}"

RELEASE_WORKFLOW_PATH="$RELEASE_SOURCE_ROOT/$RELEASE_SKILL_RELATIVE_DIR/scripts/asc-workflow.json"
RELEASE_EXPORT_OPTIONS="$RELEASE_SKILL_ROOT/assets/export-options.plist"
RELEASE_PROJECT_PATH="Easydict.xcodeproj"
RELEASE_WORKSPACE_PATH="Easydict.xcworkspace"
RELEASE_SCHEME="Easydict"
RELEASE_TARGET="Easydict"

if [[ -n "$RELEASE_VERSION" ]]; then
    RELEASE_DIR="$RELEASE_SOURCE_ROOT/.tmp/release/$RELEASE_VERSION"
    RELEASE_WORKTREE="$RELEASE_DIR/worktree"
    RELEASE_DEV_SYNC_WORKTREE="$RELEASE_DIR/dev-sync"
    RELEASE_TOOLS_SPARKLE_DIR="$RELEASE_DIR/tools/sparkle"
    RELEASE_BUILD_CACHE_DIR="$RELEASE_SOURCE_ROOT/.tmp/release/cache"
    RELEASE_BUILD_WORKTREE="$RELEASE_BUILD_CACHE_DIR/worktree"
    RELEASE_BRANCH="$(python3 "$RELEASE_SKILL_ROOT/../git-commit/scripts/branch_name.py" release --version "$RELEASE_VERSION")"
    RELEASE_STATE_DIR="$RELEASE_DIR/state"
    RELEASE_NOTES_FILE="$RELEASE_WORKTREE/changelog/$RELEASE_VERSION.md"
    RELEASE_NOTES_METADATA_PATH="$RELEASE_STATE_DIR/release-notes.json"
    RELEASE_SOURCE_METADATA_PATH="$RELEASE_STATE_DIR/source.env"
    RELEASE_DEV_SYNC_METADATA_PATH="$RELEASE_STATE_DIR/dev-sync.env"
    RELEASE_ATTEMPT_METADATA_PATH="$RELEASE_DIR/attempt.env"
    RELEASE_METADATA_PATH="$RELEASE_STATE_DIR/release.env"
    RELEASE_BUILD_METADATA_PATH="$RELEASE_STATE_DIR/build.env"
    RELEASE_CAS_METRICS_PATH="$RELEASE_STATE_DIR/cas-metrics.json"
    RELEASE_TIMINGS_PATH="$RELEASE_STATE_DIR/timings.json"
    RELEASE_CHANNEL_TRANSITION_PATH="$RELEASE_STATE_DIR/channel-transition.env"
    RELEASE_DRAFT_REFS_PATH="$RELEASE_STATE_DIR/draft-refs.env"
    RELEASE_PUBLISH_GIT_PATH="$RELEASE_STATE_DIR/publish-git.env"
    RELEASE_PUBLISHED_RELEASE_PATH="$RELEASE_STATE_DIR/published-release.json"
    RELEASE_PUBLISHED_APPCAST_PATH="$RELEASE_STATE_DIR/published-appcast.xml"
    RELEASE_PUBLISH_INTEGRATION_WORKTREE="$RELEASE_DIR/publish-integration"
    RELEASE_PUBLISH_MAIN_INTEGRATION_WORKTREE="$RELEASE_DIR/publish-main-integration"
    RELEASE_REMOTE_BRANCH_CLEANUP_MARKER="$RELEASE_STATE_DIR/remote-release-branch-cleaned.complete"
    RELEASE_ARCHIVE_PATH="$RELEASE_DIR/Easydict.xcarchive"
    RELEASE_DERIVED_DATA="$RELEASE_DIR/derived-data"
    RELEASE_EXPORT_DIR="$RELEASE_DIR/export"
    RELEASE_APP_PATH="$RELEASE_EXPORT_DIR/Easydict.app"
    RELEASE_ARTIFACT_DIR="$RELEASE_DIR/artifacts"
    RELEASE_ZIP_PATH="$RELEASE_ARTIFACT_DIR/Easydict.zip"
    RELEASE_DMG_PATH="$RELEASE_ARTIFACT_DIR/Easydict.dmg"
    RELEASE_CHECKSUM_PATH="$RELEASE_ARTIFACT_DIR/SHA256SUMS.txt"
    RELEASE_NOTARY_ZIP="$RELEASE_DIR/Easydict-notarization.zip"
    RELEASE_NOTARY_DIR="$RELEASE_DIR/notary"
    RELEASE_APPCAST_DIR="$RELEASE_DIR/appcast"
    RELEASE_APPCAST_PATH="$RELEASE_APPCAST_DIR/appcast.xml"
    RELEASE_VERIFY_DIR="$RELEASE_DIR/verify"
    RELEASE_REPLACEMENT_DIR="$RELEASE_DIR/replacement"
    RELEASE_REPLACEMENT_METADATA_PATH="$RELEASE_REPLACEMENT_DIR/metadata.env"
    RELEASE_REPLACEMENT_BUILD_PATH="$RELEASE_REPLACEMENT_DIR/build.env"
    RELEASE_REPLACEMENT_ARCHIVE_PATH="$RELEASE_REPLACEMENT_DIR/archive.env"
    RELEASE_REPLACEMENT_NEW_DRAFT_PATH="$RELEASE_REPLACEMENT_DIR/new-draft.env"
    RELEASE_REPLACEMENT_DRAFT_SNAPSHOT_PATH="$RELEASE_REPLACEMENT_DIR/github-draft.json"
    RELEASE_REPLACEMENT_BACKUP_DIR="$RELEASE_REPLACEMENT_DIR/backup"
fi

RELEASE_TIMING_STEP=""
RELEASE_TIMING_START_MS=""
RELEASE_BUILD_LOCK_HELD=0
RELEASE_STAGE_LOCK_HELD=0
RELEASE_STAGE_LOCK_FD_OPEN=0
RELEASE_VERSION_LOCK_FD_OPEN=0
RELEASE_GLOBAL_PUBLISH_LOCK_HELD=0
RELEASE_GLOBAL_PUBLISH_LOCK_FD_OPEN=0
RELEASE_LOCK_ROOT=""
RELEASE_EXIT_HOOKS=()

release_timestamp() {
    date '+%Y-%m-%d %H:%M:%S'
}

release_now_ms() {
    python3 -c 'import time; print(time.time_ns() // 1_000_000)'
}

release_timing_start() {
    local step="${1:-${RELEASE_STEP:-release}}"

    [[ -n "${RELEASE_TIMINGS_PATH:-}" ]] || return 0
    RELEASE_TIMING_STEP="$step"
    RELEASE_TIMING_START_MS="$(release_now_ms)"
}

release_timing_finish() {
    local exit_status="${1:-0}"
    local finished_ms timing_path step started_ms

    [[ -n "${RELEASE_TIMING_STEP:-}" && -n "${RELEASE_TIMING_START_MS:-}" ]] \
        || return 0
    timing_path="$RELEASE_TIMINGS_PATH"
    [[ -L "$timing_path" || -L "$(dirname "$timing_path")" ]] && return 0
    step="$RELEASE_TIMING_STEP"
    started_ms="$RELEASE_TIMING_START_MS"
    finished_ms="$(release_now_ms)"
    mkdir -p "$(dirname "$timing_path")"
    python3 - "$timing_path" "$step" "$started_ms" "$finished_ms" \
        "$exit_status" <<'PY'
import json
import os
import sys
import tempfile
from datetime import datetime, timezone
from pathlib import Path

path, step, started, finished, status = sys.argv[1:]
path = Path(path)
try:
    payload = json.loads(path.read_text(encoding="utf-8"))
except (FileNotFoundError, json.JSONDecodeError):
    payload = {"schema_version": 1, "events": []}

started_ms = int(started)
finished_ms = int(finished)
payload.setdefault("schema_version", 1)
payload.setdefault("events", []).append(
    {
        "step": step,
        "started_at": datetime.fromtimestamp(
            started_ms / 1000, tz=timezone.utc
        ).isoformat(),
        "finished_at": datetime.fromtimestamp(
            finished_ms / 1000, tz=timezone.utc
        ).isoformat(),
        "duration_ms": max(0, finished_ms - started_ms),
        "status": "ok" if status == "0" else "failed",
        "exit_status": int(status),
    }
)
path.parent.mkdir(parents=True, exist_ok=True)
with tempfile.NamedTemporaryFile(
    mode="w", encoding="utf-8", dir=path.parent, delete=False
) as handle:
    json.dump(payload, handle, indent=2)
    handle.write("\n")
    temporary = handle.name
os.replace(temporary, path)
PY
    RELEASE_TIMING_STEP=""
    RELEASE_TIMING_START_MS=""
}

release_register_exit_hook() {
    local fn="$1"
    local existing

    if ((${#RELEASE_EXIT_HOOKS[@]} > 0)); then
        for existing in "${RELEASE_EXIT_HOOKS[@]}"; do
            if [[ "$existing" == "$fn" ]]; then
                return 0
            fi
        done
    fi
    RELEASE_EXIT_HOOKS+=("$fn")
}

release_resolve_lock_root() {
    if [[ -n "$RELEASE_LOCK_ROOT" ]]; then
        printf '%s\n' "$RELEASE_LOCK_ROOT"
        return 0
    fi
    RELEASE_LOCK_ROOT="$(python3 "$RELEASE_SCRIPT_DIR/release_lock.py" lock-root \
        --source-root "$RELEASE_SOURCE_ROOT")" || return 1
    printf '%s\n' "$RELEASE_LOCK_ROOT"
}

release_acquire_stage_lock() {
    local require_global="${1:-}"
    local lock_root out hold_ver token inode hold_global global_token resolved_root
    local version_lock stage_lock global_lock
    local -a cmd_args

    [[ -n "$RELEASE_VERSION" ]] || return 0
    lock_root="$(release_resolve_lock_root)" || release_fail "failed to resolve release lock root"

    if ((RELEASE_STAGE_LOCK_HELD == 1)); then
        if [[ "$require_global" == --global-publish ]] && ((RELEASE_GLOBAL_PUBLISH_LOCK_HELD == 0)); then
            if [[ -n "${EASYDICT_PUBLISH_LOCK_TOKEN:-}" ]]; then
                python3 "$RELEASE_SCRIPT_DIR/release_lock.py" verify-global-publish \
                    --source-root "$RELEASE_SOURCE_ROOT" \
                    --version "$RELEASE_VERSION" \
                    || release_fail "global publication lock check failed"
            else
                local global_meta_json global_token
                mkdir -p "$lock_root"
                global_lock="$lock_root/publish-global.lock"
                exec 6>>"$global_lock"
                global_token="$(python3 -c 'import secrets; print(secrets.token_hex(16))')"
                global_meta_json="$(python3 -c 'import json, os, sys; print(json.dumps({"version": sys.argv[1], "action": sys.argv[2], "token": sys.argv[3], "pid": os.getpid()}))' "$RELEASE_VERSION" "$RELEASE_STEP" "$global_token")"
                python3 "$RELEASE_SCRIPT_DIR/release_lock.py" lock-fd \
                    --fd 6 \
                    --lock-file "$global_lock" \
                    --owner-file "$lock_root/publish-global.owner.json" \
                    --label "global publication lock" \
                    --meta-json "$global_meta_json" \
                    || {
                        exec 6>&-
                        release_fail "failed to acquire global publication lock"
                    }
                export EASYDICT_PUBLISH_LOCK_TOKEN="$global_token"
                RELEASE_GLOBAL_PUBLISH_LOCK_FD_OPEN=1
            fi
            RELEASE_GLOBAL_PUBLISH_LOCK_HELD=1
        fi
        return 0
    fi

    if [[ -n "${EASYDICT_STAGE_LOCK_FD:-}" ]]; then
        cmd_args=(
            python3 "$RELEASE_SCRIPT_DIR/release_lock.py" verify-inherited-stage
            --source-root "$RELEASE_SOURCE_ROOT"
            --version "$RELEASE_VERSION"
            --stage-fd "$EASYDICT_STAGE_LOCK_FD"
        )
        if [[ "$require_global" == --global-publish ]]; then
            cmd_args+=(--global-publish)
        fi
        "${cmd_args[@]}" >/dev/null || release_fail "failed to verify inherited release stage lock"
        RELEASE_STAGE_LOCK_HELD=1
        if [[ "$require_global" == --global-publish ]]; then
            RELEASE_GLOBAL_PUBLISH_LOCK_HELD=1
        fi
        return 0
    fi

    mkdir -p "$lock_root"
    version_lock="$lock_root/$RELEASE_VERSION.lock"
    stage_lock="$lock_root/$RELEASE_VERSION.stage.lock"
    exec 7>>"$stage_lock"
    exec 8>>"$version_lock"
    cmd_args=(
        python3 "$RELEASE_SCRIPT_DIR/release_lock.py" stage-acquire
        --source-root "$RELEASE_SOURCE_ROOT"
        --version "$RELEASE_VERSION"
        --action "$RELEASE_STEP"
        --stage-fd 7
        --version-fd 8
    )
    if [[ "$require_global" == --global-publish && -z "${EASYDICT_PUBLISH_LOCK_TOKEN:-}" ]]; then
        global_lock="$lock_root/publish-global.lock"
        exec 6>>"$global_lock"
        cmd_args+=(--global-publish --global-fd 6)
    elif [[ "$require_global" == --global-publish ]]; then
        cmd_args+=(--global-publish)
    fi

    if ! out="$("${cmd_args[@]}")"; then
        exec 7>&-
        exec 8>&-
        if [[ "$require_global" == --global-publish && -z "${EASYDICT_PUBLISH_LOCK_TOKEN:-}" ]]; then
            exec 6>&-
        fi
        release_fail "failed to acquire release lock for $RELEASE_VERSION"
    fi

    IFS='|' read -r hold_ver token inode hold_global global_token resolved_root <<<"$out"
    export EASYDICT_VERSION_LOCK_TOKEN="$token"
    export EASYDICT_VERSION_LOCK_VERSION="$RELEASE_VERSION"
    export EASYDICT_LOCK_ROOT="$resolved_root"
    export EASYDICT_STAGE_LOCK_FD=7
    export EASYDICT_STAGE_LOCK_INODE="$inode"
    RELEASE_LOCK_ROOT="$resolved_root"
    RELEASE_STAGE_LOCK_FD_OPEN=1
    RELEASE_STAGE_LOCK_HELD=1

    if [[ "$hold_ver" == 1 ]]; then
        RELEASE_VERSION_LOCK_FD_OPEN=1
    else
        exec 8>&-
    fi

    if [[ "$require_global" == --global-publish ]]; then
        if [[ "$hold_global" == 1 ]]; then
            export EASYDICT_PUBLISH_LOCK_TOKEN="$global_token"
            RELEASE_GLOBAL_PUBLISH_LOCK_FD_OPEN=1
        fi
        RELEASE_GLOBAL_PUBLISH_LOCK_HELD=1
    fi
}

release_release_locks() {
    release_build_lock || true
    if ((RELEASE_STAGE_LOCK_FD_OPEN == 1)); then
        exec 7>&- || true
        RELEASE_STAGE_LOCK_FD_OPEN=0
    fi
    RELEASE_STAGE_LOCK_HELD=0
    if ((RELEASE_GLOBAL_PUBLISH_LOCK_FD_OPEN == 1)); then
        exec 6>&- || true
        RELEASE_GLOBAL_PUBLISH_LOCK_FD_OPEN=0
    fi
    RELEASE_GLOBAL_PUBLISH_LOCK_HELD=0
    if ((RELEASE_VERSION_LOCK_FD_OPEN == 1)); then
        exec 8>&- || true
        RELEASE_VERSION_LOCK_FD_OPEN=0
    fi
}

release_on_exit() {
    local exit_status=$?
    local hook_count=${#RELEASE_EXIT_HOOKS[@]}
    local idx

    trap - EXIT TERM INT || true
    for ((idx = hook_count - 1; idx >= 0; idx--)); do
        "${RELEASE_EXIT_HOOKS[$idx]}" "$exit_status" || true
    done
    release_timing_finish "$exit_status" || true
    release_release_locks || true
    return "$exit_status"
}

trap release_on_exit EXIT
trap 'exit 143' TERM
trap 'exit 130' INT

release_set_step() {
    local step_name="$1"
    local global_flag="${2:-}"

    release_timing_finish 0
    RELEASE_STEP="$step_name"
    export RELEASE_STEP
    release_acquire_stage_lock "$global_flag"
    release_timing_start "$step_name"
}

release_log() {
    printf '[%s] [INFO] [%s] %s\n' \
        "$(release_timestamp)" "$RELEASE_STEP" "$*" >&2
}

release_error() {
    printf '[%s] [ERROR] [%s] %s\n' \
        "$(release_timestamp)" "$RELEASE_STEP" "$*" >&2
}

release_fail() {
    release_error "$*"
    exit 1
}

release_log_dir() {
    if [[ -n "${RELEASE_DIR:-}" ]]; then
        printf '%s/logs\n' "$RELEASE_DIR"
    else
        printf '%s/.tmp/release/logs\n' "$RELEASE_SOURCE_ROOT"
    fi
}

release_safe_label() {
    local label="$1"

    label="${label//[^[:alnum:]_.-]/-}"
    printf '%s\n' "$label"
}

release_git_status_porcelain_is_clean() {
    local repo_dir="$1"
    local status_output

    status_output="$(git -C "$repo_dir" status --porcelain \
        --untracked-files=all)" || return 1
    [[ -z "$status_output" ]]
}

release_local_dev_ref() {
    printf 'refs/heads/%s\n' "$RELEASE_DEV_BRANCH"
}

release_remote_ref_oid() {
    local remote_name="$1"
    local ref_name="$2"
    local ls_output

    ls_output="$(git -C "$RELEASE_SOURCE_ROOT" ls-remote \
        "$remote_name" "$ref_name")" \
        || release_fail "unable to inspect remote ref: $ref_name"
    awk -v expected="$ref_name" '$2 == expected { print $1; exit }' \
        <<<"$ls_output"
}

release_remote_tag_oids() {
    local remote_name="$1"
    local tag_name="$2"
    local ls_output object_oid peeled_oid

    ls_output="$(git -C "$RELEASE_SOURCE_ROOT" ls-remote \
        "$remote_name" \
        "refs/tags/$tag_name" \
        "refs/tags/$tag_name^{}")" \
        || release_fail "unable to inspect remote tag: $tag_name"
    object_oid="$(awk -v ref="refs/tags/$tag_name" \
        '$2 == ref { print $1; exit }' <<<"$ls_output")"
    peeled_oid="$(awk -v ref="refs/tags/$tag_name^{}" \
        '$2 == ref { print $1; exit }' <<<"$ls_output")"
    printf '%s|%s\n' "${object_oid:-}" "${peeled_oid:-}"
}

release_xcode_version_info() {
    local project_path="$1"
    local raw_json

    raw_json="$(asc xcode version view \
        --project "$project_path" \
        --target "$RELEASE_TARGET" \
        --configuration Release \
        --output json)" || return 1
    python3 - "$raw_json" <<'PY'
import json
import sys

payload = json.loads(sys.argv[1])
print(f"{payload['version']}\t{payload['buildNumber']}")
PY
}

release_validate_remote_url_matches_repository() {
    local remote_url="$1"
    local label="$2"

    python3 - "$remote_url" "$RELEASE_REPOSITORY" "$label" <<'PY'
import sys
from urllib.parse import urlsplit

remote_url, repo, label = sys.argv[1:]
if "://" not in remote_url and remote_url.startswith("git@"):
    authority, separator, remote_path = remote_url.partition(":")
    remote_host = authority.rsplit("@", 1)[-1]
    if not separator:
        remote_path = ""
else:
    parsed = urlsplit(remote_url)
    scheme = parsed.scheme.lower()
    if scheme not in ("https", "ssh"):
        raise SystemExit(
            f"error: {label} ({remote_url}) must use GitHub HTTPS or SSH transport"
        )
    if scheme == "ssh" and parsed.username and parsed.username != "git":
        raise SystemExit(
            f"error: {label} ({remote_url}) uses unsupported SSH user"
        )
    remote_host = parsed.hostname or ""
    remote_path = parsed.path

if remote_host.lower() != "github.com":
    raise SystemExit(
        f"error: {label} ({remote_url}) is not a GitHub repository"
    )
remote_repo = remote_path.strip("/").removesuffix(".git")
if remote_repo.lower() != repo.lower():
    raise SystemExit(
        f"error: {label} {remote_repo} does not match RELEASE_REPOSITORY {repo}"
    )
PY
}

release_validate_remote_urls() {
    local repo_dir="${1:-$RELEASE_SOURCE_ROOT}"
    local fetch_urls push_urls url
    local seen=0

    fetch_urls="$(git -C "$repo_dir" remote get-url --all "$RELEASE_REMOTE")" \
        || release_fail "failed to read $RELEASE_REMOTE fetch URLs"
    while IFS= read -r url; do
        [[ -n "$url" ]] || continue
        seen=1
        release_validate_remote_url_matches_repository \
            "$url" "$RELEASE_REMOTE fetch URL"
    done <<<"$fetch_urls"
    ((seen == 1)) || release_fail "$RELEASE_REMOTE has no fetch URLs configured"

    seen=0
    push_urls="$(git -C "$repo_dir" remote get-url --all --push "$RELEASE_REMOTE")" \
        || release_fail "failed to read $RELEASE_REMOTE push URLs"
    while IFS= read -r url; do
        [[ -n "$url" ]] || continue
        seen=1
        release_validate_remote_url_matches_repository \
            "$url" "$RELEASE_REMOTE push URL"
    done <<<"$push_urls"
    ((seen == 1)) || release_fail "$RELEASE_REMOTE has no push URLs configured"
}

release_resolve_openssl_bin() {
    local candidate

    if [[ -n "${OPENSSL_BIN:-}" ]]; then
        if "$OPENSSL_BIN" pkeyutl -help 2>&1 | grep -Fq -- '-rawin'; then
            printf '%s\n' "$OPENSSL_BIN"
            return 0
        fi
        release_fail "OPENSSL_BIN does not support Ed25519 pkeyutl -rawin: $OPENSSL_BIN"
    fi

    for candidate in \
        /opt/homebrew/bin/openssl \
        /opt/homebrew/opt/openssl@3/bin/openssl \
        openssl; do
        command -v "$candidate" >/dev/null 2>&1 || continue
        if "$candidate" pkeyutl -help 2>&1 | grep -Fq -- '-rawin'; then
            command -v "$candidate"
            return 0
        fi
    done

    release_fail \
        "OpenSSL with Ed25519 pkeyutl -rawin support is required (install Homebrew openssl@3 or set OPENSSL_BIN)"
}

release_expected_sparkle_public_key() {
    local remote_main_spec="refs/remotes/$RELEASE_REMOTE/$RELEASE_MAIN_BRANCH:Easydict/App/Info.plist"
    local key_value

    if [[ -n "${RELEASE_SPARKLE_PUBLIC_KEY:-}" ]]; then
        printf '%s\n' "$RELEASE_SPARKLE_PUBLIC_KEY"
        return 0
    fi

    git -C "$RELEASE_SOURCE_ROOT" cat-file -e "$remote_main_spec" 2>/dev/null \
        || release_fail \
            "trusted remote main Info.plist is unavailable ($remote_main_spec); cannot resolve SUPublicEDKey"
    key_value="$(
        git -C "$RELEASE_SOURCE_ROOT" cat-file -p "$remote_main_spec" \
            | python3 -c '
import plistlib, sys
data = plistlib.loads(sys.stdin.buffer.read())
value = data.get("SUPublicEDKey", "")
if not isinstance(value, str) or not value.strip():
    raise SystemExit(1)
print(value.strip())
'
    )" || release_fail "failed to read SUPublicEDKey from $remote_main_spec"
    printf '%s\n' "$key_value"
}

release_verify_appcast_file_mode() {
    local commit="$1"
    local label="${2:-target}"

    python3 - "$RELEASE_SOURCE_ROOT" "$commit" <<'PY' \
        || release_fail "$label has invalid file mode for appcast.xml"
import subprocess, sys
repo, commit = sys.argv[1:]
res = subprocess.run(
    ["git", "-C", repo, "ls-tree", "-z", commit, "--", "appcast.xml"],
    capture_output=True,
    check=False,
)
rec = res.stdout.split(b"\x00")[0].decode("utf-8", errors="surrogateescape") if res.returncode == 0 and res.stdout else ""
if not rec or "\t" not in rec:
    raise SystemExit(1)
header, path = rec.split("\t", 1)
if path != "appcast.xml" or header.split()[0] != "100644":
    raise SystemExit(1)
PY
}

release_verify_frozen_publish_appcast() {
    local expected_public_key frozen_appcast

    release_resolve_openssl_bin >/dev/null
    require_release_worktree
    load_release_metadata
    load_draft_refs_metadata
    verify_release_notes_snapshot
    require_release_file "$RELEASE_ZIP_PATH"
    require_release_file "$RELEASE_DMG_PATH"
    require_release_file "$RELEASE_CHECKSUM_PATH"
    require_release_file "$RELEASE_APPCAST_PATH"
    require_release_file "$RELEASE_WORKTREE/appcast.xml"
    require_release_file "$RELEASE_CHANNEL_TRANSITION_PATH"
    release_verify_appcast_file_mode "$DRAFT_APPCAST_COMMIT" "frozen Draft appcast commit"

    frozen_appcast="$(mktemp "${TMPDIR:-/tmp}/easydict-frozen-appcast.XXXXXX")"
    if ! git -C "$RELEASE_SOURCE_ROOT" cat-file -p "$DRAFT_APPCAST_COMMIT:appcast.xml" >"$frozen_appcast"; then
        rm -f "$frozen_appcast"
        release_fail "failed to read appcast.xml from frozen commit $DRAFT_APPCAST_COMMIT"
    fi
    if ! cmp -s "$frozen_appcast" "$RELEASE_APPCAST_PATH"; then
        rm -f "$frozen_appcast"
        release_fail "frozen commit $DRAFT_APPCAST_COMMIT appcast.xml differs from staged candidate appcast"
    fi
    if ! cmp -s "$RELEASE_WORKTREE/appcast.xml" "$RELEASE_APPCAST_PATH"; then
        rm -f "$frozen_appcast"
        release_fail "frozen worktree appcast.xml differs from staged candidate appcast"
    fi
    expected_public_key="$(release_expected_sparkle_public_key)" || {
        rm -f "$frozen_appcast"
        release_fail "failed to resolve expected Sparkle public key"
    }
    if ! python3 "$RELEASE_SCRIPT_DIR/release.py" helper appcast-validate \
        --original "$frozen_appcast" \
        --appcast "$frozen_appcast" \
        --archive "$RELEASE_ZIP_PATH" \
        --version "$RELEASE_SAVED_VERSION" \
        --build "$RELEASE_SAVED_BUILD" \
        --channel "$RELEASE_SAVED_CHANNEL" \
        --release-notes-url "$(release_notes_url)" \
        --notes-file "$RELEASE_NOTES_FILE" \
        --download-url "$(release_download_prefix)Easydict.zip" \
        --expected-public-key "$expected_public_key"; then
        rm -f "$frozen_appcast"
        return 1
    fi
    rm -f "$frozen_appcast"
}

release_worktree_path_is_registered() {
    local worktree_path="$1"
    local expected_path="$worktree_path"

    if [[ -d "$worktree_path" ]]; then
        expected_path="$(cd "$worktree_path" && pwd -P)"
    fi

    git -C "$RELEASE_SOURCE_ROOT" worktree list --porcelain \
        | awk -v expected="$expected_path" '
            $1 == "worktree" && substr($0, 10) == expected { found = 1 }
            END { exit(found ? 0 : 1) }
        '
}

acquire_release_build_lock() {
    local lock_root lock_file owner_file meta_json legacy_lock

    lock_root="$(release_resolve_lock_root)" \
        || release_fail "failed to resolve release lock root"
    release_validate_cache_layout
    mkdir -p "$lock_root" "$RELEASE_BUILD_CACHE_DIR"
    legacy_lock="$RELEASE_BUILD_CACHE_DIR/build.lock"
    if [[ -e "$legacy_lock" ]]; then
        release_fail "legacy release build lock exists; inspect or remove $legacy_lock"
    fi

    if ((RELEASE_BUILD_LOCK_HELD == 1)); then
        return 0
    fi

    lock_file="$lock_root/build-cache.lock"
    owner_file="$lock_root/build-cache.owner.json"
    exec 9>>"$lock_file"
    meta_json="$(python3 -c 'import json, os, sys; print(json.dumps({"version": sys.argv[1], "pid": os.getpid()}))' "$RELEASE_VERSION")"
    if ! python3 "$RELEASE_SCRIPT_DIR/release_lock.py" lock-fd \
        --fd 9 \
        --lock-file "$lock_file" \
        --owner-file "$owner_file" \
        --label "release build cache" \
        --meta-json "$meta_json"; then
        exec 9>&- || true
        exit 1
    fi
    RELEASE_BUILD_LOCK_HELD=1
}

release_build_lock() {
    if ((RELEASE_BUILD_LOCK_HELD == 1)); then
        exec 9>&- || true
        RELEASE_BUILD_LOCK_HELD=0
    fi
}

release_active_publication_check() {
    python3 "$RELEASE_SCRIPT_DIR/release_lock.py" active-publication check \
        --source-root "$RELEASE_SOURCE_ROOT" \
        --version "$RELEASE_VERSION"
}

release_active_publication_set() {
    local status="$1"
    local release_id="${2:-}"
    local tag_name="${3:-$RELEASE_VERSION}"
    local payload_json

    payload_json="$(python3 - "$RELEASE_VERSION" "$status" "$release_id" "$tag_name" <<'PY'
import json, sys
ver, st, rid, tag = sys.argv[1:]
payload = {"version": ver, "status": st, "tag_name": tag}
if rid:
    payload["release_id"] = int(rid) if rid.isdigit() else rid
print(json.dumps(payload))
PY
)" || release_fail "failed to encode active publication record"
    python3 "$RELEASE_SCRIPT_DIR/release_lock.py" active-publication set \
        --source-root "$RELEASE_SOURCE_ROOT" \
        --version "$RELEASE_VERSION" \
        --payload-json "$payload_json"
}

release_active_publication_clear() {
    python3 "$RELEASE_SCRIPT_DIR/release_lock.py" active-publication clear \
        --source-root "$RELEASE_SOURCE_ROOT" \
        --version "$RELEASE_VERSION"
}

release_check_no_in_progress_git_ops() {
    local repo_dir="$1"
    local marker git_path

    for marker in \
        MERGE_HEAD \
        REBASE_HEAD \
        CHERRY_PICK_HEAD \
        REVERT_HEAD \
        BISECT_LOG \
        rebase-merge \
        rebase-apply; do
        git_path="$(git -C "$repo_dir" rev-parse --git-path "$marker")" || return 1
        if [[ "$git_path" != /* ]]; then
            git_path="$repo_dir/$git_path"
        fi
        if [[ -e "$git_path" ]]; then
            return 1
        fi
    done
    return 0
}

release_archive_effective_flags() {
    printf '%s\n' "DEVELOPMENT_TEAM=$RELEASE_TEAM_ID"
    printf '%s\n' "CODE_SIGN_STYLE=Manual"
    printf '%s\n' "CODE_SIGN_IDENTITY=$RELEASE_SIGN_IDENTITY"
    printf '%s\n' "OTHER_CODE_SIGN_FLAGS=--timestamp"
    printf '%s\n' "DEPLOYMENT_POSTPROCESSING=YES"
    printf '%s\n' "ENABLE_DEBUG_DYLIB=NO"
    printf '%s\n' "EASYDICT_RELEASE_PACKAGING=YES"
    printf '%s\n' "COMPILER_INDEX_STORE_ENABLE=NO"
    printf '%s\n' "INDEX_ENABLE_DATA_STORE=NO"
    if [[ "$RELEASE_ENABLE_CAS" == 1 ]]; then
        printf '%s\n' "COMPILATION_CACHE_ENABLE_CACHING=YES"
    else
        printf '%s\n' "COMPILATION_CACHE_ENABLE_CACHING=NO"
    fi
}

calculate_release_build_fingerprint() {
    local xcode_version sdk_version sdk_build_version flag
    local -a cmd_args

    xcode_version="$(xcodebuild -version)" \
        || release_fail "failed to query Xcode version for build fingerprint"
    sdk_version="$(xcrun --sdk macosx --show-sdk-version)" \
        || release_fail "failed to query macOS SDK version for build fingerprint"
    sdk_build_version="$(xcrun --sdk macosx --show-sdk-build-version)" \
        || release_fail "failed to query macOS SDK build version for build fingerprint"

    cmd_args=(
        --build-worktree "$RELEASE_BUILD_WORKTREE"
        --xcode-version "$xcode_version"
        --sdk-version "$sdk_version"
        --sdk-build-version "$sdk_build_version"
        --scheme "$RELEASE_SCHEME"
        --configuration Release
        --destination "generic/platform=macOS"
        --team "$RELEASE_TEAM_ID"
        --identity "$RELEASE_SIGN_IDENTITY"
        --enable-cas "$RELEASE_ENABLE_CAS"
    )
    while IFS= read -r flag; do
        [[ -n "$flag" ]] || continue
        cmd_args+=(--flag "$flag")
    done <<EOF
$(release_archive_effective_flags)
EOF

    python3 "$RELEASE_SCRIPT_DIR/release.py" helper build-cache fingerprint \
        "${cmd_args[@]}"
}

release_touch_derived_data_usage() {
    local target_dir="$1"

    python3 "$RELEASE_SCRIPT_DIR/release.py" helper build-cache touch-usage \
        --source-root "$RELEASE_SOURCE_ROOT" \
        --derived-data-root "$RELEASE_BUILD_CACHE_DIR/derived-data" \
        --target-dir "$target_dir" >/dev/null
}

release_validate_cache_layout() {
    python3 "$RELEASE_SCRIPT_DIR/release.py" helper build-cache validate-root \
        --source-root "$RELEASE_SOURCE_ROOT" \
        --derived-data-root "$RELEASE_BUILD_CACHE_DIR/derived-data" >/dev/null \
        || release_fail "unsafe release cache directory layout"
}

prune_release_derived_data_cache() {
    local active_fingerprint="$1"

    python3 "$RELEASE_SCRIPT_DIR/release.py" helper build-cache prune \
        --source-root "$RELEASE_SOURCE_ROOT" \
        --derived-data-root "$RELEASE_BUILD_CACHE_DIR/derived-data" \
        --active-fingerprint "$active_fingerprint" \
        --keep-count "$RELEASE_DERIVED_DATA_KEEP_COUNT"
}

prepare_release_build_environment() {
    local version_commit="$1"

    require_release_worktree
    release_validate_cache_layout
    mkdir -p "$RELEASE_BUILD_CACHE_DIR/derived-data"
    if [[ ! -e "$RELEASE_BUILD_WORKTREE" ]]; then
        git -C "$RELEASE_SOURCE_ROOT" worktree add --detach \
            "$RELEASE_BUILD_WORKTREE" "$version_commit" >/dev/null \
            || release_fail "could not create persistent release build worktree"
    else
        release_worktree_path_is_registered "$RELEASE_BUILD_WORKTREE" \
            || release_fail "persistent release build worktree is not registered"
        release_git_status_porcelain_is_clean "$RELEASE_BUILD_WORKTREE" \
            || release_fail "persistent release build worktree is dirty or unreadable"
        git -C "$RELEASE_BUILD_WORKTREE" checkout --detach "$version_commit" \
            >/dev/null \
            || release_fail "could not update persistent release build worktree"
    fi

    [[ "$(git -C "$RELEASE_BUILD_WORKTREE" rev-parse HEAD)" == "$version_commit" ]] \
        || release_fail "persistent release build worktree is at an unexpected commit"
    RELEASE_BUILD_FINGERPRINT="$(calculate_release_build_fingerprint)"
    RELEASE_DERIVED_DATA="$RELEASE_BUILD_CACHE_DIR/derived-data/$RELEASE_BUILD_FINGERPRINT"
    mkdir -p "$RELEASE_DERIVED_DATA"
    release_touch_derived_data_usage "$RELEASE_DERIVED_DATA"
}

write_release_build_metadata() {
    local fingerprint="$1"
    local version_commit="$2"
    local mode="${3:-incremental}"
    local archive_id="${4:-}"
    local temporary_path

    mkdir -p "$RELEASE_STATE_DIR"
    temporary_path="$(mktemp "$RELEASE_STATE_DIR/build.XXXXXX")"
    {
        printf 'RELEASE_BUILD_VERSION=%q\n' "$RELEASE_VERSION"
        printf 'RELEASE_BUILD_VERSION_COMMIT=%q\n' "$version_commit"
        printf 'RELEASE_BUILD_FINGERPRINT=%q\n' "$fingerprint"
        printf 'RELEASE_BUILD_WORKTREE=%q\n' "$RELEASE_BUILD_WORKTREE"
        printf 'RELEASE_BUILD_DERIVED_DATA=%q\n' "$RELEASE_DERIVED_DATA"
        printf 'RELEASE_BUILD_MODE=%q\n' "$mode"
        printf 'RELEASE_BUILD_ARCHIVE_ID=%q\n' "$archive_id"
    } >"$temporary_path"
    mv "$temporary_path" "$RELEASE_BUILD_METADATA_PATH"
}

load_release_build_metadata() {
    local require_worktree_head="${1:-no}"

    require_release_file "$RELEASE_BUILD_METADATA_PATH"
    # shellcheck disable=SC1090
    source "$RELEASE_BUILD_METADATA_PATH"
    [[ "$RELEASE_BUILD_VERSION" == "$RELEASE_VERSION" ]] \
        || release_fail "release build metadata belongs to another version"
    [[ "$RELEASE_BUILD_VERSION_COMMIT" =~ ^[0-9a-f]{40}$ ]] \
        || release_fail "release build version commit is invalid"
    [[ "$RELEASE_BUILD_VERSION_COMMIT" == "$RELEASE_VERSION_COMMIT" ]] \
        || release_fail "release build version commit differs from release metadata"
    [[ "$RELEASE_BUILD_WORKTREE" == "$RELEASE_BUILD_CACHE_DIR/worktree" ]] \
        || release_fail "release build worktree path is outside the release cache"
    case "$RELEASE_BUILD_DERIVED_DATA" in
        "$RELEASE_BUILD_CACHE_DIR/derived-data"/*)
            ;;
        *)
            release_fail "release DerivedData path is outside the release cache"
            ;;
    esac
    [[ -n "$RELEASE_BUILD_FINGERPRINT" && -n "$RELEASE_BUILD_WORKTREE" \
        && -n "$RELEASE_BUILD_DERIVED_DATA" ]] \
        || release_fail "release build metadata is incomplete"
    if [[ "$require_worktree_head" == --require-worktree-head \
        || "$require_worktree_head" == yes ]]; then
        release_worktree_path_is_registered "$RELEASE_BUILD_WORKTREE" \
            || release_fail "release build worktree is no longer registered"
        [[ "$(git -C "$RELEASE_BUILD_WORKTREE" rev-parse HEAD)" \
            == "$RELEASE_BUILD_VERSION_COMMIT" ]] \
            || release_fail "release build worktree commit differs from release metadata"
    fi
    RELEASE_DERIVED_DATA="$RELEASE_BUILD_DERIVED_DATA"
}

safe_reset_release_derived_data() {
    local directory_path="$1"

    case "$directory_path" in
        "$RELEASE_BUILD_CACHE_DIR/derived-data"/*)
            ;;
        *)
            release_fail "refusing to reset derived data outside release cache: $directory_path"
            ;;
    esac
    rm -rf "$directory_path"
    mkdir -p "$directory_path"
}

release_command_log() {
    local label="$1"

    printf '%s/%s.%s.log\n' \
        "$(release_log_dir)" "$RELEASE_STEP" "$(release_safe_label "$label")"
}

release_merge_no_proxy() {
    local existing="$1"
    local direct_hosts="$2"

    if [[ "$existing" == "*" ]]; then
        printf '*\n'
    elif [[ -n "$existing" ]]; then
        printf '%s,%s\n' "$existing" "$direct_hosts"
    else
        printf '%s\n' "$direct_hosts"
    fi
}

release_run_with_direct_hosts() {
    local direct_hosts="$1"
    shift
    local -a env_args=()

    if [[ -n "$direct_hosts" ]]; then
        if [[ -z "${NO_PROXY+x}" && -z "${no_proxy+x}" ]]; then
            env_args+=(
                "NO_PROXY=$direct_hosts"
                "no_proxy=$direct_hosts"
            )
        else
            if [[ -n "${NO_PROXY+x}" ]]; then
                env_args+=("NO_PROXY=$(release_merge_no_proxy "$NO_PROXY" "$direct_hosts")")
            fi
            if [[ -n "${no_proxy+x}" ]]; then
                env_args+=("no_proxy=$(release_merge_no_proxy "$no_proxy" "$direct_hosts")")
            fi
        fi
    fi

    if ((${#env_args[@]} > 0)); then
        env "${env_args[@]}" "$@"
    else
        "$@"
    fi
}

# Runs a noisy command into a durable per-step log. Only the command summary is
# shown on success; a bounded tail is shown on failure for immediate diagnosis.
release_capture() {
    local label="$1"
    shift
    local log_path status

    mkdir -p "$(release_log_dir)"
    log_path="$(release_command_log "$label")"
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

require_release_command() {
    local command_name="$1"

    command -v "$command_name" >/dev/null 2>&1 \
        || release_fail "required command not found: $command_name"
}

require_release_file() {
    local file_path="$1"

    [[ -f "$file_path" ]] \
        || release_fail "required file not found: $file_path"
}

require_release_dir() {
    local directory_path="$1"

    [[ -d "$directory_path" ]] \
        || release_fail "required directory not found: $directory_path"
}

require_release_version() {
    [[ "$RELEASE_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] \
        || release_fail "VERSION must use x.y.z format"

    case "$RELEASE_CHANNEL" in
        beta | stable)
            ;;
        *)
            release_fail "CHANNEL must be beta or stable"
            ;;
    esac

    case "$RELEASE_DRAFT_MODE" in
        normal | replace)
            ;;
        *)
            release_fail "DRAFT_MODE must be normal or replace"
            ;;
    esac

    [[ "$RELEASE_PUBLIC_VERIFY_ATTEMPTS" =~ ^[1-9][0-9]*$ ]] \
        || release_fail "PUBLIC_VERIFY_ATTEMPTS must be a positive integer"
    [[ "$RELEASE_PUBLIC_VERIFY_INTERVAL" =~ ^[0-9]+$ ]] \
        || release_fail "PUBLIC_VERIFY_INTERVAL must be a non-negative integer"
    [[ "$RELEASE_PUBLIC_VERIFY_TIMEOUT" =~ ^[1-9][0-9]*$ ]] \
        || release_fail "PUBLIC_VERIFY_TIMEOUT must be a positive integer"

    case "$RELEASE_FORCE_CLEAN" in
        0 | 1)
            ;;
        *)
            release_fail "FORCE_CLEAN must be 0 or 1"
            ;;
    esac

    if [[ -n "$RELEASE_BUILD_OVERRIDE" ]]; then
        [[ "$RELEASE_BUILD_OVERRIDE" =~ ^[0-9]+$ ]] \
            || release_fail "BUILD_NUMBER must be a positive integer"
        ((10#$RELEASE_BUILD_OVERRIDE > 0)) \
            || release_fail "BUILD_NUMBER must be greater than zero"
    fi
}

validate_release_cas_setting() {
    case "$RELEASE_ENABLE_CAS" in
        0 | 1)
            ;;
        *)
            release_fail "EASYDICT_RELEASE_ENABLE_CAS must be 0 or 1"
            ;;
    esac
}

validate_release_derived_data_keep_count() {
    python3 "$RELEASE_SCRIPT_DIR/release.py" helper build-cache validate-keep-count \
        --value "$RELEASE_DERIVED_DATA_KEEP_COUNT" >/dev/null \
        || release_fail "EASYDICT_RELEASE_DERIVED_DATA_KEEP_COUNT must be an integer >= 1"
}

release_is_replacement() {
    [[ "$RELEASE_DRAFT_MODE" == replace ]]
}

replacement_marker_path() {
    local marker_name="$1"

    printf '%s/%s.complete\n' "$RELEASE_REPLACEMENT_DIR" "$marker_name"
}

replacement_is_complete() {
    [[ -f "$(replacement_marker_path "$1")" ]]
}

mark_replacement_complete() {
    local marker_path

    mkdir -p "$RELEASE_REPLACEMENT_DIR"
    marker_path="$(replacement_marker_path "$1")"
    : >"$marker_path"
}

load_replacement_metadata() {
    require_release_file "$RELEASE_REPLACEMENT_METADATA_PATH"
    # shellcheck disable=SC1090
    source "$RELEASE_REPLACEMENT_METADATA_PATH"

    [[ "$REPLACEMENT_VERSION" == "$RELEASE_VERSION" ]] \
        || release_fail "replacement metadata belongs to another version"
    [[ "$REPLACEMENT_CHANNEL" == "$RELEASE_CHANNEL" ]] \
        || release_fail "replacement metadata belongs to another channel"
    [[ "$REPLACEMENT_DRAFT_ID" =~ ^[0-9]+$ ]] \
        || release_fail "replacement Draft database ID is invalid"
    [[ "$REPLACEMENT_OLD_BUILD" =~ ^[0-9]+$ ]] \
        || release_fail "replacement source build is invalid"
    [[ "$REPLACEMENT_OLD_VERSION_COMMIT" =~ ^[0-9a-f]{40}$ ]] \
        || release_fail "replacement source commit is invalid"
    [[ "$REPLACEMENT_OLD_TAG_OID" =~ ^[0-9a-f]{40}$ ]] \
        || release_fail "replacement Tag object ID is invalid"
    [[ "$REPLACEMENT_OLD_TAG_COMMIT" =~ ^[0-9a-f]{40}$ ]] \
        || release_fail "replacement Tag commit is invalid"
    REPLACEMENT_OLD_RELEASE_BRANCH_OID="${REPLACEMENT_OLD_RELEASE_BRANCH_OID:-missing}"
    [[ "$REPLACEMENT_OLD_RELEASE_BRANCH_OID" == missing \
        || "$REPLACEMENT_OLD_RELEASE_BRANCH_OID" =~ ^[0-9a-f]{40}$ ]] \
        || release_fail "replacement release branch object ID is invalid"
}

load_replacement_build() {
    require_release_file "$RELEASE_REPLACEMENT_BUILD_PATH"
    # shellcheck disable=SC1090
    source "$RELEASE_REPLACEMENT_BUILD_PATH"

    [[ "$REPLACEMENT_BUILD_VERSION" == "$RELEASE_VERSION" ]] \
        || release_fail "replacement build belongs to another version"
    [[ "$REPLACEMENT_BUILD_NUMBER" =~ ^[0-9]+$ ]] \
        || release_fail "replacement build number is invalid"
}

write_replacement_build() {
    local build_number="$1"
    local temporary_path

    mkdir -p "$RELEASE_REPLACEMENT_DIR"
    temporary_path="$(mktemp "$RELEASE_REPLACEMENT_DIR/build.XXXXXX")"
    {
        printf 'REPLACEMENT_BUILD_VERSION=%q\n' "$RELEASE_VERSION"
        printf 'REPLACEMENT_BUILD_NUMBER=%q\n' "$build_number"
    } >"$temporary_path"
    mv "$temporary_path" "$RELEASE_REPLACEMENT_BUILD_PATH"
}

next_replacement_build() {
    local old_build="$1"
    local current_build="$2"
    local appcast_build="$3"
    local maximum

    [[ "$old_build" =~ ^[0-9]+$ \
        && "$current_build" =~ ^[0-9]+$ \
        && "$appcast_build" =~ ^[0-9]+$ ]] \
        || release_fail "replacement build inputs must be integers"

    maximum=$((10#$old_build))
    if ((10#$current_build > maximum)); then
        maximum=$((10#$current_build))
    fi
    if ((10#$appcast_build > maximum)); then
        maximum=$((10#$appcast_build))
    fi
    printf '%s\n' "$((maximum + 1))"
}

integer_is_greater() {
    local candidate="$1"
    local current="$2"

    python3 - "$candidate" "$current" <<'PY'
import re, sys

candidate, current = sys.argv[1:]
if not re.fullmatch(r"[0-9]+", candidate) or not re.fullmatch(r"[0-9]+", current):
    raise SystemExit(1)
raise SystemExit(0 if int(candidate) > int(current) else 1)
PY
}

release_published_appcast_version_and_build() {
    local commit_ref="${1:-${RELEASE_SYNCED_REMOTE_MAIN_COMMIT:-}}"
    local raw_xml

    [[ -n "$commit_ref" ]] \
        || release_fail "synced remote main commit is required to read published appcast"
    raw_xml="$(git -C "$RELEASE_SOURCE_ROOT" cat-file -p "$commit_ref:appcast.xml")" \
        || release_fail "failed to read appcast.xml from $commit_ref"
    python3 - "$raw_xml" <<'PY'
import re
import sys
import xml.etree.ElementTree as ET

SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
SPARKLE_VERSION = f"{{{SPARKLE_NS}}}version"
SPARKLE_SHORT = f"{{{SPARKLE_NS}}}shortVersionString"

try:
    root = ET.fromstring(sys.argv[1])
except ET.ParseError as error:
    raise SystemExit(f"error: remote main appcast.xml is invalid XML: {error}")

items = root.findall("./channel/item")
if not items:
    raise SystemExit("error: remote main appcast.xml contains no release items")
first = items[0]
short_ver = (first.findtext(SPARKLE_SHORT) or "").strip()
build_str = (first.findtext(SPARKLE_VERSION) or "").strip()
if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", short_ver):
    raise SystemExit(f"error: invalid latest published appcast version: {short_ver!r}")
if not re.fullmatch(r"[0-9]+", build_str) or int(build_str) <= 0:
    raise SystemExit(f"error: invalid latest published appcast build: {build_str!r}")
print(f"{short_ver}\t{build_str}")
PY
}

version_is_greater() {
    local candidate="$1"
    local current="$2"
    local candidate_major candidate_minor candidate_patch
    local current_major current_minor current_patch

    IFS=. read -r candidate_major candidate_minor candidate_patch \
        <<<"$candidate"
    IFS=. read -r current_major current_minor current_patch <<<"$current"

    if ((10#$candidate_major != 10#$current_major)); then
        ((10#$candidate_major > 10#$current_major))
    elif ((10#$candidate_minor != 10#$current_minor)); then
        ((10#$candidate_minor > 10#$current_minor))
    else
        ((10#$candidate_patch > 10#$current_patch))
    fi
}

safe_reset_release_dir() {
    local directory_path="$1"

    case "$directory_path" in
        "$RELEASE_DIR"/*)
            ;;
        *)
            release_fail "refusing to reset path outside release directory: $directory_path"
            ;;
    esac

    rm -rf "$directory_path"
    mkdir -p "$directory_path"
}

ensure_release_layout() {
    require_release_version
    mkdir -p \
        "$RELEASE_DIR" \
        "$RELEASE_STATE_DIR" \
        "$RELEASE_ARTIFACT_DIR" \
        "$(release_log_dir)"
}

require_release_worktree() {
    require_release_dir "$RELEASE_WORKTREE"
    git -C "$RELEASE_WORKTREE" rev-parse --is-inside-work-tree \
        >/dev/null 2>&1 \
        || release_fail "invalid release worktree: $RELEASE_WORKTREE"
}

validate_release_notes_file() {
    local notes_file="$1"

    python3 "$RELEASE_SCRIPT_DIR/release_notes.py" validate \
        --file "$notes_file" \
        --version "$RELEASE_VERSION" >/dev/null
}

verify_release_notes_worktree() {
    local relative_path="changelog/$RELEASE_VERSION.md"

    require_release_worktree
    git -C "$RELEASE_WORKTREE" ls-files --error-unmatch \
        -- "$relative_path" >/dev/null 2>&1 \
        || release_fail "release notes are not tracked: $relative_path"
    git -C "$RELEASE_WORKTREE" diff --cached --quiet HEAD -- "$relative_path" \
        || release_fail "staged release notes differ from the frozen release commit"
    git -C "$RELEASE_WORKTREE" diff --quiet -- "$relative_path" \
        || release_fail "unstaged release notes differ from the frozen release commit"
    validate_release_notes_file "$RELEASE_NOTES_FILE"
}

snapshot_release_notes() {
    verify_release_notes_worktree
    python3 "$RELEASE_SCRIPT_DIR/release_notes.py" snapshot \
        --file "$RELEASE_NOTES_FILE" \
        --version "$RELEASE_VERSION" \
        --state "$RELEASE_NOTES_METADATA_PATH" >/dev/null
}

verify_release_notes_snapshot() {
    verify_release_notes_worktree
    python3 "$RELEASE_SCRIPT_DIR/release_notes.py" verify-state \
        --file "$RELEASE_NOTES_FILE" \
        --version "$RELEASE_VERSION" \
        --state "$RELEASE_NOTES_METADATA_PATH" >/dev/null
}

# Persists only non-secret values needed to resume a later workflow stage.
write_release_metadata() {
    local build_number="$1"
    local version_commit="$2"
    local temporary_path

    mkdir -p "$RELEASE_STATE_DIR"
    temporary_path="$(mktemp "$RELEASE_STATE_DIR/release.XXXXXX")"
    {
        printf 'RELEASE_SAVED_VERSION=%q\n' "$RELEASE_VERSION"
        printf 'RELEASE_SAVED_BUILD=%q\n' "$build_number"
        printf 'RELEASE_SAVED_CHANNEL=%q\n' "$RELEASE_CHANNEL"
        printf 'RELEASE_VERSION_COMMIT=%q\n' "$version_commit"
    } >"$temporary_path"
    mv "$temporary_path" "$RELEASE_METADATA_PATH"
    rm -f "$RELEASE_CHANNEL_TRANSITION_PATH"
}

# Persists the beta release being promoted so interrupted publish runs can
# resume without rediscovering a different predecessor.
write_release_channel_transition() {
    local previous_beta_version="$1"
    local temporary_path

    mkdir -p "$RELEASE_STATE_DIR"
    temporary_path="$(mktemp "$RELEASE_STATE_DIR/channel-transition.XXXXXX")"
    {
        printf 'RELEASE_TRANSITION_VERSION=%q\n' "$RELEASE_VERSION"
        printf 'RELEASE_TRANSITION_CHANNEL=%q\n' "$RELEASE_CHANNEL"
        printf 'RELEASE_PREVIOUS_BETA_VERSION=%q\n' "$previous_beta_version"
    } >"$temporary_path"
    mv "$temporary_path" "$RELEASE_CHANNEL_TRANSITION_PATH"
}

load_release_channel_transition() {
    require_release_file "$RELEASE_CHANNEL_TRANSITION_PATH"
    # shellcheck disable=SC1090
    source "$RELEASE_CHANNEL_TRANSITION_PATH"

    [[ "$RELEASE_TRANSITION_VERSION" == "$RELEASE_VERSION" ]] \
        || release_fail "channel transition belongs to another version"
    [[ "$RELEASE_TRANSITION_CHANNEL" == "$RELEASE_CHANNEL" ]] \
        || release_fail "channel transition belongs to another channel"
    if [[ -n "$RELEASE_PREVIOUS_BETA_VERSION" ]]; then
        [[ "$RELEASE_PREVIOUS_BETA_VERSION" \
            =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] \
            || release_fail "previous beta version is invalid"
        version_is_greater \
            "$RELEASE_VERSION" "$RELEASE_PREVIOUS_BETA_VERSION" \
            || release_fail "previous beta is not older than the release"
    fi
}

# Persists the local dev snapshot and the remote refs used to create the
# release worktree. These values make a resumed run independent of later
# changes to the caller's checkout or remote branches.
write_release_source_metadata() {
    local source_commit="$1"
    local remote_dev_commit="$2"
    local remote_main_commit="$3"
    local attempt_id="${4:-${RELEASE_ATTEMPT_ID:-manual}}"
    local local_base="${5:-}"
    local temporary_path

    mkdir -p "$RELEASE_STATE_DIR"
    temporary_path="$(mktemp "$RELEASE_STATE_DIR/source.XXXXXX")"
    {
        printf 'RELEASE_SOURCE_BRANCH=%q\n' "$RELEASE_DEV_BRANCH"
        printf 'RELEASE_SOURCE_COMMIT=%q\n' "$source_commit"
        printf 'RELEASE_SYNCED_REMOTE_DEV_COMMIT=%q\n' "$remote_dev_commit"
        printf 'RELEASE_SYNCED_REMOTE_MAIN_COMMIT=%q\n' "$remote_main_commit"
        printf 'RELEASE_SOURCE_ATTEMPT_ID=%q\n' "$attempt_id"
        printf 'RELEASE_SOURCE_LOCAL_BASE=%q\n' "$local_base"
    } >"$temporary_path"
    mv "$temporary_path" "$RELEASE_SOURCE_METADATA_PATH"
}

# Loads the immutable source snapshot selected before the build begins.
load_release_source_metadata() {
    require_release_file "$RELEASE_SOURCE_METADATA_PATH"
    # shellcheck disable=SC1090
    source "$RELEASE_SOURCE_METADATA_PATH"

    [[ "$RELEASE_SOURCE_BRANCH" == "$RELEASE_DEV_BRANCH" ]] \
        || release_fail "release source branch differs from configured dev branch"
    [[ "$RELEASE_SOURCE_COMMIT" =~ ^[0-9a-f]{40}$ ]] \
        || release_fail "release source commit is invalid"
    [[ "$RELEASE_SYNCED_REMOTE_DEV_COMMIT" =~ ^[0-9a-f]{40}$ ]] \
        || release_fail "synced remote dev commit is invalid"
    [[ "$RELEASE_SYNCED_REMOTE_MAIN_COMMIT" =~ ^[0-9a-f]{40}$ ]] \
        || release_fail "synced remote main commit is invalid"
}

# Loads the immutable version/build/channel chosen by the version stage.
load_release_metadata() {
    require_release_file "$RELEASE_METADATA_PATH"
    # shellcheck disable=SC1090
    source "$RELEASE_METADATA_PATH"

    [[ "$RELEASE_SAVED_VERSION" == "$RELEASE_VERSION" ]] \
        || release_fail "release metadata belongs to another version"
    [[ "$RELEASE_SAVED_CHANNEL" == "$RELEASE_CHANNEL" ]] \
        || release_fail "release channel differs from saved metadata"
}

write_draft_refs_metadata() {
    local version_commit="$1"
    local appcast_commit="$2"
    local tag_oid="$3"
    local temporary_path

    mkdir -p "$RELEASE_STATE_DIR"
    temporary_path="$(mktemp "$RELEASE_STATE_DIR/draft-refs.XXXXXX")"
    {
        printf 'DRAFT_REFS_VERSION=%q\n' "$RELEASE_VERSION"
        printf 'DRAFT_RELEASE_BRANCH=%q\n' "$RELEASE_BRANCH"
        printf 'DRAFT_VERSION_COMMIT=%q\n' "$version_commit"
        printf 'DRAFT_APPCAST_COMMIT=%q\n' "$appcast_commit"
        printf 'DRAFT_TAG_OID=%q\n' "$tag_oid"
    } >"$temporary_path"
    mv "$temporary_path" "$RELEASE_DRAFT_REFS_PATH"
}

load_draft_refs_metadata() {
    require_release_file "$RELEASE_DRAFT_REFS_PATH"
    # shellcheck disable=SC1090
    source "$RELEASE_DRAFT_REFS_PATH"

    [[ "$DRAFT_REFS_VERSION" == "$RELEASE_VERSION" ]] \
        || release_fail "Draft Git refs belong to another version"
    [[ "$DRAFT_RELEASE_BRANCH" == "$RELEASE_BRANCH" ]] \
        || release_fail "Draft release branch differs from configured branch"
    for commit_name in DRAFT_VERSION_COMMIT DRAFT_APPCAST_COMMIT; do
        [[ "${!commit_name}" =~ ^[0-9a-f]{40}$ ]] \
            || release_fail "Draft Git refs have invalid $commit_name"
    done
    [[ "$DRAFT_TAG_OID" =~ ^[0-9a-f]{40}$ ]] \
        || release_fail "Draft Tag object ID is invalid"
    git -C "$RELEASE_SOURCE_ROOT" merge-base --is-ancestor \
        "$DRAFT_VERSION_COMMIT" "$DRAFT_APPCAST_COMMIT" \
        || release_fail "Draft appcast commit is not based on the version commit"
}

# Loads the frozen Git refs and integration result used by publish/resume.
load_publish_git_metadata() {
    require_release_file "$RELEASE_PUBLISH_GIT_PATH"
    # shellcheck disable=SC1090
    source "$RELEASE_PUBLISH_GIT_PATH"

    [[ "$PUBLISH_GIT_VERSION" == "$RELEASE_VERSION" ]] \
        || release_fail "publish Git metadata belongs to another version"
    for commit_name in \
        PUBLISH_VERSION_COMMIT \
        PUBLISH_PREPARED_HEAD \
        PUBLISH_LOCAL_DEV_BASE \
        PUBLISH_REMOTE_DEV_BASE \
        PUBLISH_REMOTE_MAIN_BASE \
        PUBLISH_REMOTE_RELEASE_BASE; do
        [[ "${!commit_name}" =~ ^[0-9a-f]{40}$ ]] \
            || release_fail "publish Git metadata has invalid $commit_name"
    done
    if [[ -n "${PUBLISH_APPCAST_COMMIT:-}" ]]; then
        [[ "$PUBLISH_APPCAST_COMMIT" =~ ^[0-9a-f]{40}$ ]] \
            || release_fail "publish appcast commit is invalid"
    fi
    if [[ -n "${PUBLISH_MAIN_HEAD:-}" ]]; then
        [[ "$PUBLISH_MAIN_HEAD" =~ ^[0-9a-f]{40}$ ]] \
            || release_fail "publish main head commit is invalid"
    fi
    if [[ -n "${PUBLISH_INTEGRATION_HEAD:-}" ]]; then
        [[ "$PUBLISH_INTEGRATION_HEAD" =~ ^[0-9a-f]{40}$ ]] \
            || release_fail "publish integration commit is invalid"
    fi
    if [[ -n "${PUBLISH_MAIN_APPCAST_SHA256:-}" ]]; then
        [[ "$PUBLISH_MAIN_APPCAST_SHA256" =~ ^[0-9a-f]{64}$ ]] \
            || release_fail "publish main appcast digest is invalid"
    fi
}

# Locates Sparkle's generator independently of the shared build worktree HEAD.
resolve_generate_appcast() {
    local candidate_path

    if [[ -n "${GENERATE_APPCAST:-}" ]]; then
        candidate_path="$GENERATE_APPCAST"
    elif [[ -n "${SPARKLE_BIN_DIR:-}" ]]; then
        candidate_path="$SPARKLE_BIN_DIR/generate_appcast"
    elif [[ -f "${RELEASE_ATTEMPT_METADATA_PATH:-}" || -n "${RELEASE_ATTEMPT_ID:-}" ]]; then
        [[ -n "${RELEASE_TOOLS_SPARKLE_DIR:-}" && -x "$RELEASE_TOOLS_SPARKLE_DIR/generate_appcast" ]] \
            || release_fail "staged Sparkle executable missing for Phase 2 release: ${RELEASE_TOOLS_SPARKLE_DIR:-<unset>}/generate_appcast"
        [[ -f "$RELEASE_TOOLS_SPARKLE_DIR/.staged-commit" ]] \
            || release_fail "staged Sparkle tools lack .staged-commit provenance marker"
        if [[ -n "${RELEASE_VERSION_COMMIT:-}" ]]; then
            local staged_commit
            staged_commit="$(tr -d '[:space:]' <"$RELEASE_TOOLS_SPARKLE_DIR/.staged-commit" 2>/dev/null || true)"
            [[ "$staged_commit" == "$RELEASE_VERSION_COMMIT" ]] \
                || release_fail "staged Sparkle tools belong to commit $staged_commit, expected $RELEASE_VERSION_COMMIT"
        fi
        candidate_path="$RELEASE_TOOLS_SPARKLE_DIR/generate_appcast"
    elif [[ -n "${RELEASE_TOOLS_SPARKLE_DIR:-}" \
        && -x "$RELEASE_TOOLS_SPARKLE_DIR/generate_appcast" ]]; then
        [[ -f "$RELEASE_TOOLS_SPARKLE_DIR/.staged-commit" ]] \
            || release_fail "staged Sparkle tools lack .staged-commit provenance marker"
        if [[ -n "${RELEASE_VERSION_COMMIT:-}" ]]; then
            local staged_commit
            staged_commit="$(tr -d '[:space:]' <"$RELEASE_TOOLS_SPARKLE_DIR/.staged-commit" 2>/dev/null || true)"
            [[ "$staged_commit" == "$RELEASE_VERSION_COMMIT" ]] \
                || release_fail "staged Sparkle tools belong to commit $staged_commit, expected $RELEASE_VERSION_COMMIT"
        fi
        candidate_path="$RELEASE_TOOLS_SPARKLE_DIR/generate_appcast"
    elif candidate_path="$(command -v generate_appcast 2>/dev/null)"; then
        :
    else
        if [[ -f "${RELEASE_BUILD_METADATA_PATH:-}" ]]; then
            load_release_build_metadata
        fi
        candidate_path="$RELEASE_DERIVED_DATA/SourcePackages/artifacts"
        candidate_path+="/sparkle/Sparkle/bin/generate_appcast"
    fi

    [[ -x "$candidate_path" ]] \
        || release_fail "Sparkle generate_appcast not found: $candidate_path"
    printf '%s\n' "$candidate_path"
}

release_download_prefix() {
    printf 'https://github.com/%s/releases/download/%s/' \
        "$RELEASE_REPOSITORY" "$RELEASE_VERSION"
}

release_notes_url() {
    printf 'https://github.com/%s/releases/tag/%s' \
        "$RELEASE_REPOSITORY" "$RELEASE_VERSION"
}

release_appcast_url() {
    printf 'https://raw.githubusercontent.com/%s/%s/appcast.xml' \
        "$RELEASE_REPOSITORY" "$RELEASE_MAIN_BRANCH"
}

release_file_size() {
    stat -f '%z' "$1"
}
