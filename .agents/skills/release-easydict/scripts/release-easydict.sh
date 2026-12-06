#!/usr/bin/env bash

# Public entry point for preparing, drafting, and publishing Easydict releases.
# The actual stages are declared in .agents/skills/release-easydict/scripts/asc-workflow.json and can be resumed.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../../../.." && pwd)"
WORKFLOW_SOURCE_PATH="$SCRIPT_DIR/asc-workflow.json"
WORKFLOW_RUNTIME_DIR="$ROOT_DIR/.tmp/release/asc"
WORKFLOW_RUNS_DIR="$WORKFLOW_RUNTIME_DIR/runs"

# shellcheck source=release-auth.sh
source "$SCRIPT_DIR/release-auth.sh"

ENTRYPOINT_VERSION_LOCK_OPEN=0
ENTRYPOINT_GLOBAL_LOCK_OPEN=0

cleanup_entrypoint_locks() {
    local exit_status=$?

    if ((ENTRYPOINT_GLOBAL_LOCK_OPEN == 1)); then
        exec 6>&- || true
        ENTRYPOINT_GLOBAL_LOCK_OPEN=0
    fi
    if ((ENTRYPOINT_VERSION_LOCK_OPEN == 1)); then
        exec 8>&- || true
        ENTRYPOINT_VERSION_LOCK_OPEN=0
    fi
    return "$exit_status"
}

trap cleanup_entrypoint_locks EXIT
trap 'exit 143' TERM
trap 'exit 130' INT

usage() {
    cat <<'EOF'
Usage:
  release-easydict.sh prepare <version> [options]
  release-easydict.sh draft <version> [options]
  release-easydict.sh publish <version> [options]
  release-easydict.sh release <version> [options]
  release-easydict.sh resume <run-id>
  release-easydict.sh sync-notes <version> [options]
  release-easydict.sh cleanup <version> [--execute]

Options:
  --channel beta|stable   Sparkle channel (default: beta)
  --build-number <value> Override the next build number (prepare|draft|release)
  --replace-draft        Rebuild and safely replace the latest matching Draft
  --force-clean          Force a clean Xcode Archive
  --dry-run               Preview the asc workflow without running it
  --execute               Apply sync-notes changes or remove completed local release files
  --repo <owner/repo>     GitHub repository for sync-notes
  --notes-file <path>     Canonical changelog path for sync-notes
  --state <path>          Override sync-notes state JSON path
  -h, --help              Show this help

Workflow results are summarized in the terminal. Detailed stderr and result
JSON are saved under .tmp/release/<version>/logs/.
EOF
}

acquire_entrypoint_locks() {
    local version="$1"
    local action="$2"
    local global_publish="${3:-0}"
    local lock_root out coord_token global_token resolved_root
    local -a args

    lock_root="$(python3 "$SCRIPT_DIR/release_lock.py" lock-root --source-root "$ROOT_DIR")" \
        || fail "failed to resolve release lock root"
    mkdir -p "$lock_root"

    exec 8>>"$lock_root/$version.lock"
    args=(
        python3 "$SCRIPT_DIR/release_lock.py" coordinator-acquire
        --source-root "$ROOT_DIR"
        --version "$version"
        --action "$action"
        --version-fd 8
    )
    if ((global_publish == 1)); then
        exec 6>>"$lock_root/publish-global.lock"
        args+=(--global-publish --global-fd 6)
    fi

    if ! out="$("${args[@]}")"; then
        exec 8>&- || true
        if ((global_publish == 1)); then
            exec 6>&- || true
        fi
        fail "failed to acquire release coordinator lock for $version"
    fi

    IFS='|' read -r coord_token global_token resolved_root <<<"$out"
    export EASYDICT_VERSION_LOCK_TOKEN="$coord_token"
    export EASYDICT_VERSION_LOCK_VERSION="$version"
    export EASYDICT_LOCK_ROOT="$resolved_root"
    ENTRYPOINT_VERSION_LOCK_OPEN=1
    if ((global_publish == 1)); then
        export EASYDICT_PUBLISH_LOCK_TOKEN="$global_token"
        ENTRYPOINT_GLOBAL_LOCK_OPEN=1
    fi
}

prepare_workflow_runtime() {
    local version="$1"
    local workflow_file temporary_path

    mkdir -p "$WORKFLOW_RUNTIME_DIR"
    workflow_file="$WORKFLOW_RUNTIME_DIR/asc-workflow-${version}-$(date '+%Y%m%dT%H%M%SZ')-$$-${RANDOM}.json"
    temporary_path="$(mktemp "$WORKFLOW_RUNTIME_DIR/.asc-workflow.XXXXXX")"
    cp "$WORKFLOW_SOURCE_PATH" "$temporary_path"
    mv "$temporary_path" "$workflow_file"
    printf '%s\n' "$workflow_file"
}

run_notes_sync() {
    local version="$1"
    shift
    local repo="tisfeng/Easydict"
    local notes_file=""
    local state_path=""
    local execute=0

    while (($# > 0)); do
        case "$1" in
            --execute)
                execute=1
                shift
                ;;
            --repo)
                require_value "$1" "${2:-}"
                repo="$2"
                shift 2
                ;;
            --notes-file)
                require_value "$1" "${2:-}"
                notes_file="$2"
                shift 2
                ;;
            --state)
                require_value "$1" "${2:-}"
                state_path="$2"
                shift 2
                ;;
            -h | --help)
                usage
                return
                ;;
            *)
                fail "unknown option for sync-notes: $1"
                ;;
        esac
    done

    cd "$ROOT_DIR"
    local -a command=(
        python3 "$SCRIPT_DIR/release-notes-sync.py" "$version"
        --repo "$repo"
    )
    if [[ -n "$notes_file" ]]; then
        command+=(--notes-file "$notes_file")
    fi
    if [[ -n "$state_path" ]]; then
        command+=(--state "$state_path")
    fi
    if ((execute == 1)); then
        command+=(--execute)
    fi
    "${command[@]}"
}

fail() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

require_value() {
    local option_name="$1"
    local option_value="${2:-}"

    [[ -n "$option_value" ]] || fail "$option_name requires a value"
}

detect_asc_version() {
    local raw
    if raw="$(asc --version 2>/dev/null | tail -n 1)"; then
        if [[ -n "$raw" ]]; then
            printf '%s\n' "$raw"
            return 0
        fi
    fi
    printf 'unknown\n'
}

format_result() {
    local result_file="$1"
    local log_file="$2"
    local version="$3"

    python3 - "$result_file" "$log_file" "$ROOT_DIR" "$version" <<'PY'
import json
from pathlib import Path
import shlex
import sys

result_path, log_path, root_path, requested_version = sys.argv[1:]
try:
    with open(result_path, encoding="utf-8") as handle:
        result = json.load(handle)
except (OSError, json.JSONDecodeError) as error:
    print("发布工作流结果")
    print(f"- 状态：无法解析 asc 结果 JSON（{error}）")
    print(f"- 详细日志：{log_path}")
    print(f"- 结果 JSON：{result_path}")
    raise SystemExit(0)

workflow = result.get("workflow", "unknown")
status = result.get("status", "unknown")
failed_step = result.get("failed_step")
error = result.get("error")
run_id = result.get("run_id", "unknown")

print("发布工作流结果")
print(f"- 工作流：{workflow}")
print(f"- ASC 状态：{status}")
if failed_step:
    print(f"- 失败步骤：{failed_step}")
if error:
    print(f"- 错误：{error}")
print(f"- 运行 ID：{run_id}")
print(f"- 详细日志：{log_path}")
print(f"- 结果 JSON：{result_path}")

steps = result.get("steps", [])
if steps:
    print("- 步骤：")
    for step in steps:
        name = step.get("name", "unknown")
        step_status = step.get("status", "unknown")
        marker = "✓" if step_status in {"ok", "success", "completed", "resumed", "dry-run"} else "✗"
        print(f"  {marker} {name} ({step_status})")


def read_env(path):
    values = {}
    try:
        lines = path.read_text(encoding="utf-8").splitlines()
    except OSError:
        return values
    for line in lines:
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, raw = line.split("=", 1)
        try:
            parsed = shlex.split(raw)
        except ValueError:
            continue
        values[key] = parsed[0] if parsed else ""
    return values


version = result.get("params", {}).get("VERSION", "") or requested_version
if version:
    state = Path(root_path) / ".tmp" / "release" / version / "state"
    draft_refs = read_env(state / "draft-refs.env")
    publish_git = read_env(state / "publish-git.env")
    if draft_refs:
        print("- Draft Git 引用：")
        print(f"  - 临时分支：{draft_refs.get('DRAFT_RELEASE_BRANCH', 'unknown')}")
        print(f"  - 版本提交：{draft_refs.get('DRAFT_VERSION_COMMIT', 'unknown')}")
        print(f"  - appcast 提交：{draft_refs.get('DRAFT_APPCAST_COMMIT', 'unknown')}")
        print("  - dev/main：Draft 阶段未修改")
    if publish_git.get("PUBLISH_INTEGRATION_HEAD"):
        print("- Publish Git 集成：")
        print(f"  - 本地与远程 dev：{publish_git['PUBLISH_INTEGRATION_HEAD']}")
        print(f"  - 远程 main：{publish_git.get('PUBLISH_MAIN_HEAD', publish_git.get('PUBLISH_APPCAST_COMMIT', 'unknown'))}")
        print(f"  - 版本 Tag：{publish_git.get('PUBLISH_VERSION_COMMIT', 'unknown')}")
        print(f"  - 本地 dev 状态：{publish_git.get('PUBLISH_LOCAL_DEV_UPDATE_MODE', 'unknown')}")
        cleaned = state.joinpath("remote-release-branch-cleaned.complete").exists()
        print(f"  - 临时远程分支：{'已清理' if cleaned else '保留，等待验证或恢复'}")
    timings = state / "timings.json"
    try:
        timing_payload = json.loads(timings.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        timing_payload = {}
    events = timing_payload.get("events", [])
    if events:
        print("- 实际步骤耗时：")
        for event in events:
            duration = event.get("duration_ms")
            if isinstance(duration, int):
                print(f"  - {event.get('step', 'unknown')}: {duration / 1000:.1f}s")
PY
}

finish_publication() {
    RELEASE_SOURCE_ROOT="$ROOT_DIR" \
        python3 "$SCRIPT_DIR/release-completion.py" "$1" \
        --repo "${RELEASE_REPOSITORY:-tisfeng/Easydict}"
}

verify_reusable_draft() {
    local version="$1"
    local channel="$2"
    local build_number="${3:-}"
    local force_clean="${4:-0}"
    local repo="${RELEASE_REPOSITORY:-tisfeng/Easydict}"
    local release_dir="$ROOT_DIR/.tmp/release/$version"
    local state_dir="$release_dir/state"
    local draft_refs_path="$state_dir/draft-refs.env"
    local release_meta_path="$state_dir/release.env"
    local gh_out gh_err err_text

    if [[ ! -f "$release_meta_path" || ! -f "$draft_refs_path" ]]; then
        return 1
    fi

    gh_out="$(mktemp "${TMPDIR:-/tmp}/easydict-reuse-out.XXXXXX")"
    gh_err="$(mktemp "${TMPDIR:-/tmp}/easydict-reuse-err.XXXXXX")"
    if ! gh release view "$version" --repo "$repo" \
        --json databaseId,tagName,name,isDraft,isPrerelease,url >"$gh_out" 2>"$gh_err"; then
        err_text="$(cat "$gh_err" 2>/dev/null || true)"
        rm -f "$gh_out" "$gh_err"
        if grep -qiE 'release not found|not found|HTTP 404' <<<"$err_text"; then
            return 1
        fi
        fail "failed to query GitHub Release $version: $err_text"
    fi

    local state_check
    state_check="$(python3 - "$gh_out" "$version" "$channel" <<'PY'
import json, sys
path, version, channel = sys.argv[1:]
payload = json.loads(open(path, encoding="utf-8").read())
is_draft = payload.get("isDraft")
is_pre = payload.get("isPrerelease")
url = payload.get("url") or ""
if payload.get("tagName") != version:
    raise SystemExit("error: existing GitHub Release tag mismatch")
if is_draft is False:
    raise SystemExit(f"error: GitHub Release {version} is already published")
if is_draft is not True:
    raise SystemExit("error: GitHub Release draft status is invalid")
expected_pre = (channel == "beta")
if is_pre != expected_pre:
    raise SystemExit(
        f"error: existing GitHub Draft prerelease={is_pre} does not match --channel {channel}"
    )
print(url)
PY
)" || {
        rm -f "$gh_out" "$gh_err"
        exit 1
    }
    rm -f "$gh_out" "$gh_err"

    if [[ -n "$build_number" ]]; then
        fail "cannot apply --build-number when reusing existing Draft $version; pass --replace-draft to rebuild"
    fi
    if ((force_clean == 1)); then
        fail "cannot apply --force-clean when reusing existing Draft $version; pass --replace-draft to rebuild"
    fi

    # Read saved metadata safely inside Python to verify channel & check build/source match.
    python3 - "$release_meta_path" "$version" "$channel" <<'PY' \
        || fail "saved release metadata does not match requested Draft reuse parameters"
import shlex, sys
path, version, channel = sys.argv[1:]
vals = {}
for line in open(path, encoding="utf-8"):
    if "=" in line:
        k, v = line.strip().split("=", 1)
        vals[k] = shlex.split(v)[0]
if vals.get("RELEASE_SAVED_VERSION") != version or vals.get("RELEASE_SAVED_CHANNEL") != channel:
    raise SystemExit(1)
PY

    RELEASE_SOURCE_ROOT="$ROOT_DIR" VERSION="$version" CHANNEL="$channel" DRAFT_MODE=normal \
        python3 "$SCRIPT_DIR/release.py" step verify_local_release \
        || fail "existing local Draft artifacts failed read-only verification; inspect or use --replace-draft"
    RELEASE_SOURCE_ROOT="$ROOT_DIR" VERSION="$version" CHANNEL="$channel" DRAFT_MODE=normal \
        python3 "$SCRIPT_DIR/release.py" step verify_github_draft \
        || fail "existing GitHub Draft failed read-only verification; inspect or use --replace-draft"

    # Also confirm remote temporary release branch & Tag OID match frozen draft-refs.env.
    RELEASE_SOURCE_ROOT="$ROOT_DIR" VERSION="$version" CHANNEL="$channel" DRAFT_MODE=normal \
        bash -c '
            set -euo pipefail
            source "$1"
            load_release_metadata
            load_draft_refs_metadata
            tag_info="$(release_remote_tag_oids "$RELEASE_REMOTE" "$RELEASE_VERSION")"
            tag_oid="${tag_info%%|*}"
            peeled="${tag_info#*|}"
            branch_oid="$(release_remote_ref_oid "$RELEASE_REMOTE" "refs/heads/$DRAFT_RELEASE_BRANCH")"
            [[ "$tag_oid" == "$DRAFT_TAG_OID" ]] || release_fail "remote Tag OID differs from Draft metadata"
            [[ "${peeled:-$tag_oid}" == "$DRAFT_VERSION_COMMIT" ]] || release_fail "remote Tag commit differs from Draft metadata"
            [[ "$branch_oid" == "$DRAFT_APPCAST_COMMIT" ]] || release_fail "remote Draft branch OID differs from Draft metadata"
            release_verify_appcast_file_mode "$DRAFT_APPCAST_COMMIT" "reusable Draft appcast commit"
        ' bash "$SCRIPT_DIR/release-common.sh" \
        || fail "existing Draft Git references failed read-only verification; inspect or use --replace-draft"

    printf '已复用并通过只读校验的 Draft：%s (%s)\n' "$version" "$channel"
    printf '- GitHub Draft：%s\n' "$state_check"
    printf '- Changelog：%s/worktree/changelog/%s.md\n' "$release_dir" "$version"
    return 0
}

run_workflow() {
    local version="$1"
    local workflow_name="$2"
    local dry_run="$3"
    local workflow_file="$4"
    local channel="$5"
    local draft_mode="$6"
    local attempt_id="$7"
    local asc_version="$8"
    local build_number="$9"
    local force_clean="${10}"
    shift 10
    local log_dir="$ROOT_DIR/.tmp/release/$version/logs"
    local work_dir
    local result_tmp
    local live_tmp
    local live_pipe
    local progress_tmp
    local run_id=""
    local safe_run_id
    local result_file
    local log_file
    local tee_pid
    local exit_code

    mkdir -p "$log_dir"
    work_dir="$(mktemp -d "$log_dir/.workflow.XXXXXX")"
    result_tmp="$work_dir/result.json"
    live_tmp="$work_dir/live.log"
    live_pipe="$work_dir/live.pipe"
    progress_tmp="$work_dir/progress.jsonl"
    mkfifo "$live_pipe"

    local -a asc_cmd=("$1" "$2" "$3" --progress-file "$progress_tmp")
    shift 3
    asc_cmd+=("$@")

    local launch_spec="$work_dir/launch-spec.json"
    local is_new_live=0
    if ((dry_run == 0)) && [[ "${RELEASE_RUN_MODE:-new}" != resume ]]; then
        is_new_live=1
    fi
    if ((is_new_live == 1)); then
        python3 "$SCRIPT_DIR/release_manifest.py" prepare-launch \
            --output "$launch_spec" \
            --source-root "$ROOT_DIR" \
            --script-dir "$SCRIPT_DIR" \
            --version "$version" \
            --workflow "$workflow_name" \
            --channel "$channel" \
            --draft-mode "$draft_mode" \
            --build-number "$build_number" \
            --force-clean "$force_clean" \
            --attempt-id "$attempt_id" \
            --workflow-file "$workflow_file" \
            --asc-version "$asc_version" \
            --repository "${RELEASE_REPOSITORY:-tisfeng/Easydict}" \
            --remote "${RELEASE_REMOTE:-origin}" \
            --dev-branch "${RELEASE_DEV_BRANCH:-dev}" \
            --main-branch "${RELEASE_MAIN_BRANCH:-main}" \
            || fail "failed to prepare immutable launch manifest for $version"
    fi

    # Keep stdout as a file for machine-readable asc JSON while teeing only
    # human-readable stderr to the terminal and its durable log. Close coordinator
    # lock FDs in the background tee subshell without redirecting stderr itself.
    (
        { exec 6>&-; } 2>/dev/null || true
        { exec 8>&-; } 2>/dev/null || true
        exec tee "$live_tmp" <"$live_pipe" >&2
    ) &
    tee_pid=$!
    set +e
    if ((is_new_live == 1)); then
        python3 "$SCRIPT_DIR/release_lock.py" run-isolated \
            --launch-spec "$launch_spec" \
            --progress-file "$progress_tmp" \
            --result-file "$result_tmp" \
            -- "${asc_cmd[@]}" \
            >"$result_tmp" 2>"$live_pipe"
    else
        python3 "$SCRIPT_DIR/release_lock.py" run-isolated -- "${asc_cmd[@]}" \
            >"$result_tmp" 2>"$live_pipe"
    fi
    exit_code=$?
    set -e
    wait "$tee_pid" || true

    run_id="$(python3 "$SCRIPT_DIR/release_manifest.py" extract-run-id \
        --result "$result_tmp" --progress "$progress_tmp" 2>/dev/null || true)"

    if [[ -n "$run_id" ]] && ((is_new_live == 1)); then
        python3 "$SCRIPT_DIR/release_manifest.py" bind-launch \
            --launch-spec "$launch_spec" \
            --run-id "$run_id" \
            || fail "failed to bind immutable release launch manifest for $run_id"
    fi

    if [[ -n "$run_id" ]]; then
        safe_run_id="${run_id//[^[:alnum:]_.-]/-}"
    else
        safe_run_id="unknown-$$"
    fi
    result_file="$log_dir/workflow-$safe_run_id.json"
    log_file="$log_dir/workflow-$safe_run_id.log"
    mv "$result_tmp" "$result_file"
    mv "$live_tmp" "$log_file"
    rm -f "$live_pipe" "$progress_tmp" "$launch_spec"
    rmdir "$work_dir"

    format_result "$result_file" "$log_file" "$version"
    if [[ "$exit_code" != 0 && "$dry_run" == 0 ]]; then
        if [[ -n "$run_id" ]]; then
            printf '[%s] [INFO] [workflow] 若需查看断点或恢复，可执行: release-easydict.sh resume %s\n' \
                "$(date '+%Y-%m-%d %H:%M:%S')" "$run_id" >&2
        fi
    fi
    if [[ "$exit_code" == 0 && "$dry_run" == 0 && \
        ( "$workflow_name" == publish || "$workflow_name" == release ) ]]; then
        [[ -n "$run_id" ]] || fail "successful ASC publication has no run ID"
        local completion_status=0
        finish_publication "$run_id" || completion_status=$?
        [[ "$completion_status" != 3 ]] || fail "cannot verify ASC publication run: $run_id"
        return "$completion_status"
    fi
    return "$exit_code"
}

main() {
    local action="${1:-}"

    case "$action" in
        -h | --help | help | '')
            usage
            return
            ;;
        resume)
            local run_id="${2:-}"
            local resume_info resume_workflow resume_attempt resume_version resume_channel resume_draft_mode completed_ok run_status
            local asc_ver
            require_value resume "$run_id"
            [[ $# -eq 2 ]] || fail "resume accepts only a run ID"

            local workflow_name="${run_id%%-*}"
            case "$workflow_name" in
                prepare | draft | publish | release)
                    ;;
                *)
                    fail "cannot infer workflow from run ID: $run_id"
                    ;;
            esac

            [[ "$run_id" =~ ^[[:alnum:]][[:alnum:]_.-]*$ ]] \
                || fail "invalid run ID: $run_id"

            cd "$ROOT_DIR"
            asc_ver="$(detect_asc_version)"

            # Resolve version from receipt or run file so coordinator lock is acquired first.
            local run_file="$WORKFLOW_RUNS_DIR/$run_id.json"
            local receipt_file="$WORKFLOW_RUNTIME_DIR/completion/$run_id.json"
            resume_version="$(python3 - "$run_file" "$receipt_file" <<'PY'
import json, sys
from pathlib import Path
for raw in sys.argv[1:]:
    p = Path(raw)
    if p.is_file():
        try:
            d = json.loads(p.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            continue
        v = d.get("params", {}).get("VERSION") or d.get("version") or ""
        if v:
            print(v)
            raise SystemExit(0)
raise SystemExit(1)
PY
)" || fail "cannot determine version for run: $run_id"

            local need_global=0
            if [[ "$workflow_name" == publish || "$workflow_name" == release ]]; then
                need_global=1
            fi
            acquire_entrypoint_locks "$resume_version" "resume" "$need_global"

            if [[ "$workflow_name" == publish || "$workflow_name" == release ]]; then
                python3 "$SCRIPT_DIR/release_manifest.py" recover-launch \
                    --source-root "$ROOT_DIR" \
                    --run-id "$run_id" >/dev/null \
                    || fail "failed to recover launch manifest for $run_id"
                local completion_status=0
                finish_publication "$run_id" || completion_status=$?
                if [[ "$completion_status" != 3 ]]; then
                    return "$completion_status"
                fi
            fi

            resume_info="$(python3 "$SCRIPT_DIR/release_manifest.py" verify-resume \
                --source-root "$ROOT_DIR" \
                --script-dir "$SCRIPT_DIR" \
                --run-id "$run_id" \
                --asc-version "$asc_ver" \
                --repository "${RELEASE_REPOSITORY:-tisfeng/Easydict}" \
                --remote "${RELEASE_REMOTE:-origin}" \
                --dev-branch "${RELEASE_DEV_BRANCH:-dev}" \
                --main-branch "${RELEASE_MAIN_BRANCH:-main}")" \
                || fail "resume precheck failed for $run_id"
            IFS='|' read -r resume_attempt resume_version resume_channel resume_draft_mode completed_ok run_status resume_workflow <<<"$resume_info"

            configure_release_auth
            asc workflow validate --file "$resume_workflow" >/dev/null
            export RELEASE_RUN_MODE=resume
            if [[ -n "$resume_attempt" ]]; then
                export RELEASE_ATTEMPT_ID="$resume_attempt"
            fi

            local rc=0
            run_workflow "$resume_version" "$workflow_name" 0 \
                "$resume_workflow" "$resume_channel" "$resume_draft_mode" \
                "$resume_attempt" "$asc_ver" "" "0" \
                asc workflow run --pretty --file "$resume_workflow" \
                "$workflow_name" --resume "$run_id" || rc=$?
            if [[ "$rc" != 0 && "$completed_ok" == 0 ]]; then
                printf 'error: run %s had 0 completed steps (status=%s); start a fresh %s run if asc reports it non-resumable\n' \
                    "$run_id" "${run_status:-unknown}" "$workflow_name" >&2
            fi
            return "$rc"
            ;;
        sync-notes)
            local sync_version="${2:-}"
            require_value sync-notes "$sync_version"
            [[ "$sync_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] \
                || fail "version must use x.y.z format"
            shift 2
            run_notes_sync "$sync_version" "$@"
            return $?
            ;;
        cleanup)
            local cleanup_version="${2:-}"
            require_value cleanup "$cleanup_version"
            [[ "$cleanup_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] \
                || fail "version must use x.y.z format"
            shift 2
            [[ $# -eq 0 || ( $# -eq 1 && "$1" == --execute ) ]] \
                || fail "cleanup accepts only --execute"
            RELEASE_SOURCE_ROOT="$ROOT_DIR" \
                python3 "$SCRIPT_DIR/release-cleanup.py" "$cleanup_version" "$@"
            return $?
            ;;
        prepare | draft | publish | release)
            ;;
        *)
            fail "unknown action: $action"
            ;;
    esac

    shift
    local version="${1:-}"
    require_value "$action" "$version"
    [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] \
        || fail "version must use x.y.z format"
    shift

    local channel="beta"
    local build_number=""
    local draft_mode="normal"
    local force_clean=0
    local dry_run=0

    while (($# > 0)); do
        case "$1" in
            --channel)
                require_value "$1" "${2:-}"
                channel="$2"
                shift 2
                ;;
            --build-number)
                require_value "$1" "${2:-}"
                build_number="$2"
                shift 2
                ;;
            --replace-draft)
                draft_mode="replace"
                shift
                ;;
            --force-clean)
                [[ "$action" == prepare || "$action" == draft || "$action" == release ]] \
                    || fail "--force-clean is supported only with prepare, draft, or release"
                force_clean=1
                shift
                ;;
            --dry-run)
                dry_run=1
                shift
                ;;
            -h | --help)
                usage
                return
                ;;
            *)
                fail "unknown option: $1"
                ;;
        esac
    done

    [[ "$channel" == beta || "$channel" == stable ]] \
        || fail "channel must be beta or stable"
    if [[ "$draft_mode" == replace ]]; then
        [[ "$action" == draft ]] \
            || fail "--replace-draft is supported only with draft"
        [[ -z "$build_number" ]] \
            || fail "--replace-draft chooses the next build number automatically"
    fi
    if [[ -n "$build_number" ]]; then
        [[ "$action" == prepare || "$action" == draft || "$action" == release ]] \
            || fail "--build-number is supported only with prepare, draft, or release"
        [[ "$build_number" =~ ^[0-9]+$ ]] \
            || fail "build number must be a positive integer"
        ((10#$build_number > 0)) \
            || fail "build number must be greater than zero"
    fi

    cd "$ROOT_DIR"
    configure_release_auth

    local workflow_file asc_ver attempt_id=""
    local need_global=0
    if [[ "$action" == publish || "$action" == release ]]; then
        need_global=1
    fi

    if ((dry_run == 0)); then
        acquire_entrypoint_locks "$version" "$action" "$need_global"
    fi

    if [[ "$action" == draft && "$draft_mode" == normal && "$dry_run" == 0 ]]; then
        if verify_reusable_draft "$version" "$channel" "$build_number" "$force_clean"; then
            return 0
        fi
    fi

    if ((dry_run == 0)); then
        local attempt_mode="fresh"
        if [[ "$action" == publish ]]; then
            attempt_mode="reuse"
        fi
        attempt_id="$(python3 "$SCRIPT_DIR/release_manifest.py" ensure-attempt \
            --version-dir "$ROOT_DIR/.tmp/release/$version" \
            --mode "$attempt_mode")" \
            || fail "failed to record release attempt identity"
        export RELEASE_ATTEMPT_ID="$attempt_id"
    fi

    asc_ver="$(detect_asc_version)"
    workflow_file="$(prepare_workflow_runtime "$version")"
    asc workflow validate --file "$workflow_file" >/dev/null

    local -a command=(
        asc workflow run
        --pretty
        --file "$workflow_file"
    )
    if ((dry_run == 1)); then
        command+=(--dry-run)
    fi
    command+=(
        "$action"
        "VERSION:$version"
        "CHANNEL:$channel"
        "BUILD_NUMBER:$build_number"
        "DRAFT_MODE:$draft_mode"
        "FORCE_CLEAN:$force_clean"
    )

    export RELEASE_RUN_MODE=new
    run_workflow "$version" "$action" "$dry_run" \
        "$workflow_file" "$channel" "$draft_mode" "$attempt_id" "$asc_ver" \
        "$build_number" "$force_clean" \
        "${command[@]}"
}

main "$@"
