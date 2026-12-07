#!/usr/bin/env python3
"""Parallel test runner using stdlib ProcessPoolExecutor with pre-warmed shared fixtures."""

from __future__ import annotations

from concurrent.futures import ProcessPoolExecutor
import io
import os
from pathlib import Path
import shutil
import sys
import tempfile
import time
import unittest

TESTS_DIR = Path(__file__).resolve().parent
SCRIPTS_DIR = TESTS_DIR.parent / "scripts"
SLOW_MODULES = frozenset({"test_release_git_flow", "test_release_notes", "test_release_github_verify", "test_release_lifecycle"})


def _init_worker(keypair_dir: str, template_dir: str) -> None:
    os.environ["EASYDICT_TEST_KEYPAIR_DIR"] = keypair_dir
    os.environ["EASYDICT_TEST_TEMPLATE_DIR"] = template_dir
    for p in (str(TESTS_DIR), str(SCRIPTS_DIR)):
        if p not in sys.path:
            sys.path.insert(0, p)


def _run_target(target: str) -> tuple[int, bool, str]:
    buf = io.StringIO()
    res = unittest.TextTestRunner(stream=buf, verbosity=0).run(unittest.defaultTestLoader.loadTestsFromName(target))
    return res.testsRun, res.wasSuccessful(), buf.getvalue()


def _collect_targets() -> list[str]:
    targets: list[str] = []
    for p in sorted(TESTS_DIR.glob("test_*.py")):
        if p.stem not in SLOW_MODULES:
            targets.append(p.stem)
            continue
        stack = [unittest.defaultTestLoader.loadTestsFromName(p.stem)]
        while stack:
            cur = stack.pop()
            if isinstance(cur, unittest.TestSuite):
                stack.extend(reversed(list(cur)))
            else:
                targets.append(cur.id())
    return targets


def main() -> int:
    t0 = time.monotonic()
    for p in (str(TESTS_DIR), str(SCRIPTS_DIR)):
        if p not in sys.path:
            sys.path.insert(0, p)
    import helpers
    kp_priv, pub_b64 = helpers.cached_ed25519_keypair()
    warm_dir = Path(tempfile.mkdtemp(prefix="easydict-fast-warm-"))
    try:
        tpl_dir = warm_dir / "tpl"
        helpers.create_template_repo(tpl_dir)
        (tpl_dir / "pub.b64").write_text(pub_b64, encoding="ascii")
        targets = _collect_targets()
        total, ok = 0, True
        with ProcessPoolExecutor(max_workers=min(len(targets), max(1, os.cpu_count() or 4)), initializer=_init_worker, initargs=(str(kp_priv.parent), str(tpl_dir))) as pool:
            for count, passed, output in pool.map(_run_target, targets):
                total += count
                if not passed:
                    ok = False
                    sys.stderr.write(output)
        print(f"Ran {total} tests in {time.monotonic() - t0:.3f}s\n\n{'OK' if ok else 'FAILED'}")
        return 0 if ok else 1
    finally:
        shutil.rmtree(warm_dir, ignore_errors=True)


if __name__ == "__main__":
    raise SystemExit(main())
