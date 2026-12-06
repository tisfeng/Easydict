#!/usr/bin/env bash
# Source this helper in macOS /bin/bash 3.2+ before invoking asc release commands.

_easydict_load_release_auth() {
    local auth_dir explicit cfg profile
    auth_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
    unset ASC_KEY_ID ASC_ISSUER_ID ASC_PRIVATE_KEY_PATH ASC_PRIVATE_KEY ASC_PRIVATE_KEY_B64 ASC_KEY_TYPE ASC_BYPASS_KEYCHAIN

    explicit="${EASYDICT_RELEASE_ASC_CONFIG:-${ASC_CONFIG_PATH:-}}"
    cfg="${explicit:-$HOME/.config/easydict/release/asc-config.json}"
    profile="${ASC_PROFILE:-Easydict Release}"
    if [[ ! -e "$cfg" ]]; then
        if [[ -n "$explicit" ]]; then
            echo "ASC_CONFIG_PATH does not exist: $explicit" >&2
            return 1
        fi
        unset ASC_CONFIG_PATH ASC_PROFILE ASC_STRICT_AUTH
        return 0
    fi

    python3 "$auth_dir/release.py" auth-validate "$cfg" "$profile" || return 1
    export ASC_CONFIG_PATH="$cfg"
    export ASC_PROFILE="$profile"
    export ASC_BYPASS_KEYCHAIN=1
    export ASC_STRICT_AUTH=1
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    echo "release-auth.sh must be sourced, not executed directly" >&2
    exit 1
fi

_easydict_load_release_auth
