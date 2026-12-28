#!/usr/bin/env python3
"""Unified CLI entrypoint for Easydict release workflow."""
from __future__ import annotations
from pathlib import Path
import sys
SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

def main(argv: list[str] | None = None) -> int:
    args = list(sys.argv[1:] if argv is None else argv)
    from release_pkg.core import ReleaseError, validate_release_credential
    try:
        if args and args[0] == "auth-validate":
            if len(args) not in (2, 3):
                raise ReleaseError("usage: release.py auth-validate <path> [profile]")
            validate_release_credential(Path(args[1]), args[2] if len(args) == 3 else None)
            return 0
        from release_pkg import github
        return github.cli_main(args, SCRIPT_DIR)
    except ReleaseError as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
if __name__ == "__main__":
    raise SystemExit(main())
