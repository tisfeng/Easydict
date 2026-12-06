#!/usr/bin/env python3
"""Compatible CLI and module shim delegating to release_pkg.notes_sync."""

from __future__ import annotations

from pathlib import Path
import sys

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from release_pkg.notes_sync import *  # noqa: F401,F403,E402
from release_pkg.notes_sync import content_cli  # noqa: E402


def main() -> int:
    return content_cli()


if __name__ == "__main__":
    raise SystemExit(main())
