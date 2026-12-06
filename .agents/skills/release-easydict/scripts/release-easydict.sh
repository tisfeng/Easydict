#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

case "${1:-}" in
    prepare|draft|publish|release)
        is_preview_or_help=0
        for arg in "${@:2}"; do
            case "$arg" in
                --dry-run|-h|--help)
                    is_preview_or_help=1
                    break
                    ;;
            esac
        done
        if ((is_preview_or_help == 0)); then
            # Source release-auth.sh so ASC env sanitization and strict file auth apply to child processes.
            # shellcheck source=release-auth.sh
            source "$SCRIPT_DIR/release-auth.sh"
        fi
        ;;
esac

exec python3 "$SCRIPT_DIR/release.py" "$@"
