#!/usr/bin/env bash
# Source this helper in macOS /bin/bash 3.2+ before invoking asc release commands.

_EASYDICT_AUTH_SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

validate_release_credential() {
    python3 "$_EASYDICT_AUTH_SCRIPT_DIR/release.py" auth-validate "$@"
}

configure_release_auth() {
    local cfg profile="Easydict Release"
    cfg="${EASYDICT_RELEASE_ASC_CONFIG:-$HOME/.config/easydict/release/asc-config.json}"
    if [[ ! -e "$cfg" ]]; then
        echo "error: ASC_CONFIG_PATH does not exist: $cfg; use an external config and key with file mode 600 and directory mode 700" >&2
        return 1
    fi
    if ! validate_release_credential "$cfg" "$profile"; then
        echo "error: release ASC file authentication is invalid: $cfg" >&2
        return 1
    fi
    unset ASC_KEY_ID ASC_ISSUER_ID ASC_PRIVATE_KEY_PATH ASC_PRIVATE_KEY ASC_PRIVATE_KEY_B64 ASC_KEY_TYPE
    export ASC_CONFIG_PATH="$cfg"
    export ASC_PROFILE="$profile"
    export ASC_BYPASS_KEYCHAIN=1
    export ASC_STRICT_AUTH=1
}

configure_sparkle_signing() {
    local key_path="${SPARKLE_PRIVATE_KEY_FILE:-$HOME/.config/easydict/release/sparkle-ed25519.key}"
    if ! validate_release_credential "$key_path" || [[ ! -s "$key_path" ]]; then
        echo "error: Sparkle needs an existing private key outside Git with file mode 600 and directory mode 700. See docs/releases/easydict.md." >&2
        return 1
    fi
    SPARKLE_PRIVATE_KEY_FILE="$(python3 -c 'from pathlib import Path; import sys; print(Path(sys.argv[1]).resolve())' "$key_path")"
    export SPARKLE_PRIVATE_KEY_FILE
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    echo "release-auth.sh must be sourced, not executed directly" >&2
    exit 1
fi

if [[ "${EASYDICT_RELEASE_AUTH_LIB_ONLY:-0}" != 1 ]]; then
    configure_release_auth
fi
