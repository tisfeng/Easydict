#!/usr/bin/env python3
"""Compatibility shim for release Issue follow-up CLI/imports."""
from __future__ import annotations
from pathlib import Path
import sys
SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))
from release_pkg.issues import *  # noqa: F401, F403, E402
from release_pkg.issues import issues_cli  # noqa: E402
if __name__ == "__main__":
    raise SystemExit(issues_cli())
