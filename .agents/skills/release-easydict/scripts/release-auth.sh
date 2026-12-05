# shellcheck shell=bash

# A profile argument additionally validates the ASC configuration and its key.
validate_release_credential() {
    python3 - "$@" <<'PY'
import ctypes
import errno
import json
import os
from pathlib import Path
import stat
import subprocess
import sys

_LIBC = ctypes.CDLL(None, use_errno=True)
_ACL_TYPE_EXTENDED = 0x00000100
_ACL_FIRST_ENTRY = 0
_LIBC.acl_get_file.argtypes = [ctypes.c_char_p, ctypes.c_int]
_LIBC.acl_get_file.restype = ctypes.c_void_p
_LIBC.acl_get_entry.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.POINTER(ctypes.c_void_p)]
_LIBC.acl_get_entry.restype = ctypes.c_int
_LIBC.acl_free.argtypes = [ctypes.c_void_p]
_LIBC.acl_free.restype = ctypes.c_int


def ensure_no_extended_acl(target: Path) -> None:
    ctypes.set_errno(0)
    acl = _LIBC.acl_get_file(os.fsencode(target), _ACL_TYPE_EXTENDED)
    if not acl:
        err = ctypes.get_errno()
        if err in (0, errno.ENOENT):
            return
        raise ValueError(f"cannot inspect ACL for {target}: errno {err}")
    try:
        entry = ctypes.c_void_p()
        if _LIBC.acl_get_entry(acl, _ACL_FIRST_ENTRY, ctypes.byref(entry)) == 0:
            raise ValueError("credential files and directories must not have ACL entries")
    finally:
        _LIBC.acl_free(acl)


def validate_private_file(path):
    if not path.is_absolute():
        raise ValueError("credential paths must be absolute regular files, not symlinks")
    info = os.lstat(path)
    if stat.S_ISLNK(info.st_mode) or not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
        raise ValueError("credential files must be regular files owned by the current user")
    if stat.S_IMODE(info.st_mode) != 0o600:
        raise ValueError("credential files must have mode 600")
    resolved_file = path.resolve()
    resolved_parent = resolved_file.parent
    parent = os.stat(resolved_parent)
    if not stat.S_ISDIR(parent.st_mode) or parent.st_uid != os.getuid() or stat.S_IMODE(parent.st_mode) != 0o700:
        raise ValueError("credential directories must be owned by the current user with mode 700")
    ensure_no_extended_acl(resolved_file)
    ensure_no_extended_acl(resolved_parent)
    result = subprocess.run(
        ["git", "-C", str(resolved_parent), "rev-parse", "--is-inside-work-tree"],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )
    if result.returncode == 0:
        raise ValueError("credentials must be stored outside Git worktrees")


try:
    path = Path(sys.argv[1])
    validate_private_file(path)
    if len(sys.argv) == 3:
        data = json.loads(path.read_text())
        profiles = [key for key in data.get("keys", []) if key.get("name") == sys.argv[2]]
        if len(profiles) != 1:
            raise ValueError("release config must contain exactly one matching profile")
        profile = profiles[0]
        if not profile.get("key_id") or not profile.get("issuer_id"):
            raise ValueError("release profile requires key_id and issuer_id")
        validate_private_file(Path(profile["private_key_path"]))
except (OSError, ValueError, KeyError, TypeError, AttributeError):
    sys.exit(1)
PY
}

# Select file-backed ASC credentials only within the release process tree.
configure_release_auth() {
    local config_path="${EASYDICT_RELEASE_ASC_CONFIG:-$HOME/.config/easydict/release/asc-config.json}"
    local profile="Easydict Release"

    if ! validate_release_credential "$config_path" "$profile"; then
        printf '%s\n' "error: release ASC file authentication is missing or invalid; use an external config and key with file mode 600 and directory mode 700" >&2
        return 1
    fi

    # Prevent ambient credentials from being mixed with the release profile.
    unset ASC_KEY_ID ASC_ISSUER_ID ASC_PRIVATE_KEY_PATH ASC_PRIVATE_KEY ASC_PRIVATE_KEY_B64 ASC_KEY_TYPE
    export ASC_CONFIG_PATH="$config_path"
    export ASC_PROFILE="$profile"
    export ASC_BYPASS_KEYCHAIN=1
    export ASC_STRICT_AUTH=1
}

configure_sparkle_signing() {
    local key_path="${SPARKLE_PRIVATE_KEY_FILE:-$HOME/.config/easydict/release/sparkle-ed25519.key}"

    if ! validate_release_credential "$key_path" || [[ ! -s "$key_path" ]]; then
        printf '%s\n' "error: Sparkle needs an existing private key outside Git with file mode 600 and directory mode 700. See docs/releases/easydict.md." >&2
        return 1
    fi
    SPARKLE_PRIVATE_KEY_FILE="$(python3 -c 'from pathlib import Path; import sys; print(Path(sys.argv[1]).resolve())' "$key_path")"
}
