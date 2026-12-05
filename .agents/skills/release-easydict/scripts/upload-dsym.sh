#!/usr/bin/env bash

set -euo pipefail

dsym_path="$1"
shift

if [[ "$(uname -m)" == arm64 ]]; then
    export PATH="/opt/homebrew/bin:$PATH"
fi

if ! command -v sentry-cli >/dev/null; then
    printf '%s\n' 'sentry-cli is required to upload Easydict symbols' >&2
    exit 1
fi
if [[ -z "${SENTRY_AUTH_TOKEN:-}" && ! -f .sentryclirc ]]; then
    printf '%s\n' 'Sentry credentials are unavailable' >&2
    exit 1
fi
if [[ ! -d "$dsym_path" ]]; then
    printf '%s\n' 'Easydict dSYM is missing' >&2
    exit 1
fi

export SENTRY_ORG=izual SENTRY_PROJECT=easydict
for attempt in 1 2 3; do
    printf 'Sentry symbol upload attempt %s/3\n' "$attempt"
    if sentry-cli debug-files upload "$@" "$dsym_path"; then
        exit 0
    fi
    if [[ "$attempt" != 3 ]]; then
        sleep 2
    fi
done
exit 1
