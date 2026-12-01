#!/bin/bash
# Build local Debug products in a checkout-specific DerivedData directory.
set -euo pipefail

usage() {
    echo "Usage: $0 {build|test|build-for-testing|test-without-building} [xcodebuild options]" >&2
}
action=${1:-}
case "$action" in
    build|test|build-for-testing|test-without-building) shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage; exit 2 ;;
esac

script_dir=$(CDPATH= cd -- "$(dirname "$0")" && pwd -P)
cd "$script_dir/../.."
worktree=$(pwd -P)
checkout_hash=$(printf '%s' "$worktree" | shasum -a 256 | cut -c1-12)
slug=${worktree#"$HOME/"}
checkout_slug=$(printf '%s' "${slug#/}" | sed -e 's/^\.//' -e 's/[^A-Za-z0-9._-]/_/g' | cut -c1-64)
agent_root="$HOME/Library/Developer/Xcode/DerivedData/Easydict-Agent"
derived_data=${EASYDICT_AGENT_DERIVED_DATA_PATH:-"$agent_root/$checkout_slug-$checkout_hash"}
cache=${EASYDICT_AGENT_CAS_PATH:-"$agent_root/CompilationCache.noindex"}
if [[ "$derived_data" != /* || "$cache" != /* ]]; then
    echo "DerivedData and CAS overrides must be absolute paths." >&2
    exit 2
fi

if [[ -n "${ENABLE_PREVIEWS:-}" ]]; then
    echo "Leave ENABLE_PREVIEWS managed by Xcode; do not set it via environment variables or arguments." >&2
    exit 2
fi

options=(-workspace Easydict.xcworkspace -scheme Easydict -configuration Debug -derivedDataPath "$derived_data")
for arg in "$@"; do
    case "$arg" in
        -configuration|-derivedDataPath|-project|-workspace|-scheme|build|test|build-for-testing|test-without-building|clean|archive|install|installhdrs|installsrc|analyze)
            echo "This entry point owns the Debug action, workspace, scheme and DerivedData. Unexpected: $arg" >&2
            exit 2 ;;
        COMPILATION_CACHE_CAS_PATH=*|COMPILATION_CACHE_ENABLE_CACHING=*)
            echo "Configure the cache with EASYDICT_AGENT_CAS_PATH or EASYDICT_AGENT_DISABLE_CAS." >&2
            exit 2 ;;
        ENABLE_PREVIEWS=*)
            echo "Leave ENABLE_PREVIEWS managed by Xcode; do not pass ENABLE_PREVIEWS on the command line." >&2
            exit 2 ;;
    esac
done

cache_summary="reusing test products"
if [[ "$action" != test-without-building ]]; then
    mkdir -p "$derived_data"
    /usr/bin/python3 "$script_dir/prewarm-source-packages.py" "$derived_data" "$agent_root" \
        Easydict.xcworkspace/xcshareddata/swiftpm/Package.resolved
    disable_cache=${EASYDICT_AGENT_DISABLE_CAS:-0}
    case "$worktree$derived_data" in
        *'='*|*'"'*|*'\'*) disable_cache=1 ;;
    esac
    if [[ "$disable_cache" == 1 ]]; then
        options+=(COMPILATION_CACHE_ENABLE_CACHING=NO)
        cache_summary="disabled (explicit opt-out or unsupported prefix-map path)"
    else
        maps="\"$worktree=/^wt\" \"$derived_data=/^dd\""
        options+=(COMPILATION_CACHE_ENABLE_CACHING=YES "COMPILATION_CACHE_CAS_PATH=$cache"
            SWIFT_ENABLE_PREFIX_MAPPING=YES SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=YES
            CLANG_ENABLE_PREFIX_MAPPING=YES CLANG_ENABLE_PROJECT_PREFIX_MAPPING=YES
            "SWIFT_OTHER_PREFIX_MAPPINGS=$maps" "CLANG_OTHER_PREFIX_MAPPINGS=$maps"
            COMPILER_INDEX_STORE_ENABLE=NO INDEX_ENABLE_DATA_STORE=NO)
        cache_summary=$cache
    fi
fi

started=$SECONDS
status=0
xcodebuild "$action" "${options[@]}" "$@" 2>&1 | awk '
    { print }
    /^note: [0-9]+ hits? \/ [0-9]+ cacheable tasks?/ { metrics = substr($0, 7) }
    END {
        fflush()
        print "Compilation cache: " (metrics ? metrics : "no metrics reported") > "/dev/stderr"
    }
' || status=$?
printf 'DerivedData: %s\nCAS: %s\n' "$derived_data" "$cache_summary" >&2
echo "xcodebuild $action: $((SECONDS - started))s (total ${SECONDS}s), exit $status" >&2
exit "$status"
