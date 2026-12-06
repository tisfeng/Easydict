#!/usr/bin/env python3
"""Compatible CLI and module shim delegating to release_pkg.issues."""

from __future__ import annotations
from pathlib import Path
import sys
sys.path[:0] = [p for p in [str(Path(__file__).resolve().parent)] if p not in sys.path]
from release_pkg.issues import *  # noqa: F401,F403,E402
from release_pkg.issues import issues_cli  # noqa: E402
main = issues_cli
if __name__ == "__main__":
    raise SystemExit(main())
