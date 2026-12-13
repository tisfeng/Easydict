#!/usr/bin/env bash
# Source in macOS /bin/bash 3.2+ before invoking asc release commands manually.

_EASYDICT_AUTH_SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

validate_release_credential() {
    python3 "$_EASYDICT_AUTH_SCRIPT_DIR/release.py" auth-validate "$@"
}

configure_release_auth() {
    local cfg="${EASYDICT_RELEASE_ASC_CONFIG:-$HOME/.config/easydict/release/asc-config.json}"
    local profile="Easydict Release"
    [[ -e "$cfg" ]] || { echo "error: ASC_CONFIG_PATH does not exist: $cfg" >&2; return 1; }
    validate_release_credential "$cfg" "$profile" || return 1
    unset ASC_KEY_ID ASC_ISSUER_ID ASC_PRIVATE_KEY_PATH ASC_PRIVATE_KEY ASC_PRIVATE_KEY_B64 ASC_KEY_TYPE
    export ASC_CONFIG_PATH="$cfg" ASC_PROFILE="$profile" ASC_BYPASS_KEYCHAIN=1 ASC_STRICT_AUTH=1
}

configure_sparkle_signing() {
    local key_path="${SPARKLE_PRIVATE_KEY_FILE:-$HOME/.config/easydict/release/sparkle-ed25519.key}"
    validate_release_credential "$key_path" && [[ -s "$key_path" ]] || return 1
    SPARKLE_PRIVATE_KEY_FILE="$(python3 -c 'from pathlib import Path; import sys; print(Path(sys.argv[1]).resolve())' "$key_path")"
    export SPARKLE_PRIVATE_KEY_FILE
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    echo "release-auth.sh must be sourced, not executed directly" >&2
    exit 1
fi
[[ "${EASYDICT_RELEASE_AUTH_LIB_ONLY:-0}" == 1 ]] || configure_release_auth
