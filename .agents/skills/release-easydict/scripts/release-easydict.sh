#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

case "${1:-}" in
    prepare|draft|publish|release|resume)
        # Source release-auth.sh so ASC env sanitization and config export apply to child processes.
        # shellcheck source=release-auth.sh
        source "$SCRIPT_DIR/release-auth.sh"
        ;;
esac

exec python3 "$SCRIPT_DIR/release.py" "$@"
