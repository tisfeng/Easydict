#!/usr/bin/env python3
"""Build or test Easydict Debug products with isolated DerivedData and shared CAS."""

from __future__ import annotations

import importlib.util
import math
import os
from pathlib import Path
import re
import subprocess
import sys
import time

ACTIONS = {"build", "test", "build-for-testing", "test-without-building", "prune"}
FORBIDDEN_OPTIONS = {
    "-configuration",
    "-derivedDataPath",
    "-project",
    "-workspace",
    "-scheme",
    "build",
    "test",
    "build-for-testing",
    "test-without-building",
    "clean",
    "archive",
    "install",
    "installhdrs",
    "installsrc",
    "analyze",
}
CAS_LIMIT_RE = re.compile(r"^(0|[1-9][0-9]*)([KMGT]?)$")
CAS_PERCENT_RE = re.compile(r"^(0|[1-9][0-9]*)$")
CAS_SUFFIX_MULTIPLIERS = {"": 1, "K": 1 << 10, "M": 1 << 20, "G": 1 << 30, "T": 1 << 40}
INT64_MAX = (1 << 63) - 1
CACHE_METRIC_RE = re.compile(rb"^note: (\d+ hits? / \d+ cacheable tasks?(?: \(\d+%\))?)")
DIAGNOSTIC_WARNING_RE = re.compile(r"^(.+?):\d+(?::\d+)?:\s*warning:\s")
PROJECT_TARGET_MARKERS = ("(in target 'Easydict'", "(in target 'EasydictTests'")
PROJECT_REL_PREFIXES = ("Easydict/", "EasydictTests/", "BuildTools/")
SWIFTLINT_MISSING_MARKER = "warning: `swiftlint` command not found"
DEFAULT_CAS_LIMIT = "16G"
DEFAULT_PRUNE_DAYS = "3"


def is_project_warning(line: str, worktree_prefixes: tuple[str, ...]) -> bool:
    """Return whether a diagnostic line belongs to Easydict sources or targets."""
    if SWIFTLINT_MISSING_MARKER in line:
        return True
    if "warning:" not in line:
        return False
    if any(marker in line for marker in PROJECT_TARGET_MARKERS):
        return True
    match = DIAGNOSTIC_WARNING_RE.match(line)
    if not match:
        return False
    path = match.group(1).strip()
    return path.startswith(worktree_prefixes) or path.startswith(PROJECT_REL_PREFIXES)


def record_warning(
    line: str,
    worktree_prefixes: tuple[str, ...],
    project_warnings: list[str],
    seen_project: set[str],
    other_warnings: list[str],
    seen_other: set[str],
) -> None:
    """Classify and deduplicate a single xcodebuild output line by warning ownership."""
    if "warning:" not in line:
        return
    if is_project_warning(line, worktree_prefixes):
        if line not in seen_project:
            seen_project.add(line)
            project_warnings.append(line)
    elif line not in seen_other:
        seen_other.add(line)
        other_warnings.append(line)


def _load_packages_module(script_dir: Path):
    spec = importlib.util.spec_from_file_location(
        "prewarm_source_packages", script_dir / "prewarm-source-packages.py"
    )
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def usage(stream=sys.stderr) -> None:
    print(
        "Usage: .agents/scripts/agent-xcodebuild.sh "
        "{build|test|build-for-testing|test-without-building|prune} [xcodebuild options]",
        file=stream,
    )


def parse_prune_days(raw: str) -> float:
    try:
        days = float(raw)
    except ValueError as error:
        raise ValueError(f"Invalid EASYDICT_AGENT_PRUNE_DAYS: {raw!r}") from error
    if not math.isfinite(days) or days < 0:
        raise ValueError(f"Invalid EASYDICT_AGENT_PRUNE_DAYS: {raw!r}")
    return days


def validate_cas_limit(raw: str, *, allow_empty: bool = False) -> str:
    if allow_empty and raw == "":
        return ""
    match = CAS_LIMIT_RE.fullmatch(raw)
    if not match:
        raise ValueError(
            f"Invalid COMPILATION_CACHE_LIMIT_SIZE: {raw!r}. "
            "Expected 0 or positive integer in bytes or with uppercase K/M/G/T suffix."
        )
    limit_bytes = int(match.group(1)) * CAS_SUFFIX_MULTIPLIERS[match.group(2)]
    if limit_bytes > INT64_MAX:
        raise ValueError(f"Invalid COMPILATION_CACHE_LIMIT_SIZE: {raw!r}. Exceeds Int64 maximum.")
    return raw


def validate_cas_percent(raw: str) -> str:
    if not CAS_PERCENT_RE.fullmatch(raw) or not (0 <= int(raw) <= 100):
        raise ValueError(
            f"Invalid COMPILATION_CACHE_LIMIT_PERCENT: {raw!r}. Expected integer between 0 and 100."
        )
    return raw


def main(argv: list[str] | None = None) -> int:
    args = list(sys.argv[1:] if argv is None else argv)
    if not args:
        usage()
        return 2
    action = args[0]
    if action in ("-h", "--help"):
        usage(sys.stdout)
        return 0
    if action not in ACTIONS:
        usage()
        return 2
    rest = args[1:]

    script_dir = Path(__file__).resolve().parent
    worktree_raw = Path(os.path.abspath(str(script_dir.parents[1])))
    worktree = worktree_raw.resolve()
    worktree_prefixes = tuple(dict.fromkeys([f"{worktree}/", f"{worktree_raw}/", "/^wt/"]))
    os.chdir(worktree)

    packages = _load_packages_module(script_dir)
    agent_root = Path.home() / "Library/Developer/Xcode/DerivedData/Easydict-Agent"
    lockfile = worktree / "Easydict.xcworkspace/xcshareddata/swiftpm/Package.resolved"

    if action == "prune":
        if rest:
            if rest == ["-h"] or rest == ["--help"]:
                usage(sys.stdout)
                return 0
            usage()
            return 2
        if os.environ.get("EASYDICT_AGENT_DISABLE_PRUNE") == "1":
            print("Agent DerivedData pruning is disabled via EASYDICT_AGENT_DISABLE_PRUNE=1.", flush=True)
            return 0
        try:
            prune_days = parse_prune_days(os.environ.get("EASYDICT_AGENT_PRUNE_DAYS", DEFAULT_PRUNE_DAYS))
        except ValueError as error:
            print(str(error), file=sys.stderr)
            return 2
        packages.prune_derived_data(agent_root, worktree, max_age_days=prune_days, lockfile=lockfile)
        return 0

    derived_override = os.environ.get("EASYDICT_AGENT_DERIVED_DATA_PATH")
    derived_data = (
        Path(derived_override) if derived_override else agent_root / packages.checkout_dir_name(worktree)
    )
    cache_path = Path(
        os.environ.get("EASYDICT_AGENT_CAS_PATH")
        or (Path.home() / "Library/Caches/Easydict/CompilationCache.noindex")
    )
    if not derived_data.is_absolute() or not cache_path.is_absolute():
        print("DerivedData and CAS overrides must be absolute paths.", file=sys.stderr)
        return 2

    if os.environ.get("ENABLE_PREVIEWS"):
        print(
            "Leave ENABLE_PREVIEWS managed by Xcode; do not set it via environment variables or arguments.",
            file=sys.stderr,
        )
        return 2

    has_size_override = False
    has_percent_override = False
    for arg in rest:
        if arg in FORBIDDEN_OPTIONS:
            print(
                f"This entry point owns the Debug action, workspace, scheme and DerivedData. Unexpected: {arg}",
                file=sys.stderr,
            )
            return 2
        if arg.startswith(("COMPILATION_CACHE_CAS_PATH=", "COMPILATION_CACHE_ENABLE_CACHING=")):
            print(
                "Configure the cache with EASYDICT_AGENT_CAS_PATH or EASYDICT_AGENT_DISABLE_CAS.",
                file=sys.stderr,
            )
            return 2
        if arg.startswith("ENABLE_PREVIEWS="):
            print(
                "Leave ENABLE_PREVIEWS managed by Xcode; do not pass ENABLE_PREVIEWS on the command line.",
                file=sys.stderr,
            )
            return 2
        if arg.startswith("COMPILATION_CACHE_LIMIT_SIZE="):
            try:
                validate_cas_limit(arg.split("=", 1)[1], allow_empty=True)
            except ValueError as error:
                print(str(error), file=sys.stderr)
                return 2
            has_size_override = True
        elif arg.startswith("COMPILATION_CACHE_LIMIT_PERCENT="):
            try:
                validate_cas_percent(arg.split("=", 1)[1])
            except ValueError as error:
                print(str(error), file=sys.stderr)
                return 2
            has_percent_override = True

    try:
        cas_limit = (
            None
            if has_size_override or has_percent_override
            else validate_cas_limit(os.environ.get("EASYDICT_AGENT_CAS_LIMIT_SIZE", DEFAULT_CAS_LIMIT))
        )
        prune_days = (
            0.0
            if os.environ.get("EASYDICT_AGENT_DISABLE_PRUNE") == "1"
            else parse_prune_days(os.environ.get("EASYDICT_AGENT_PRUNE_DAYS", DEFAULT_PRUNE_DAYS))
        )
    except ValueError as error:
        print(str(error), file=sys.stderr)
        return 2

    options = [
        "-workspace",
        "Easydict.xcworkspace",
        "-scheme",
        "Easydict",
        "-configuration",
        "Debug",
        "-derivedDataPath",
        str(derived_data),
    ]

    cache_summary = "reusing test products"
    builds_products = action != "test-without-building"
    started = time.monotonic()
    derived_data.mkdir(parents=True, exist_ok=True)
    try:
        with packages.checkout_lock(derived_data) as lock:
            packages.record_checkout_metadata(derived_data, worktree)
            if builds_products:
                packages.prewarm(derived_data.resolve(), agent_root, lockfile)
            if not derived_override and prune_days > 0:
                packages.prune_derived_data(
                    agent_root,
                    worktree,
                    current_directory=derived_data,
                    max_age_days=prune_days,
                    lockfile=lockfile,
                )
            if builds_products:
                disable_cache = os.environ.get("EASYDICT_AGENT_DISABLE_CAS") == "1"
                if any(ch in f"{worktree}{derived_data}{cache_path}" for ch in ('=', '"', '\\', '$', '\n')):
                    disable_cache = True
                if disable_cache:
                    options.append("COMPILATION_CACHE_ENABLE_CACHING=NO")
                    cache_summary = "disabled (explicit opt-out or unsupported prefix-map path)"
                else:
                    cache_path.parent.mkdir(parents=True, exist_ok=True)
                    maps = f'"{worktree}=/^wt" "{derived_data}=/^dd"'
                    options.extend([
                        "COMPILATION_CACHE_ENABLE_CACHING=YES",
                        f"COMPILATION_CACHE_CAS_PATH={cache_path}",
                        "SWIFT_ENABLE_PREFIX_MAPPING=YES",
                        "SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=YES",
                        "CLANG_ENABLE_PREFIX_MAPPING=YES",
                        "CLANG_ENABLE_PROJECT_PREFIX_MAPPING=YES",
                        f"SWIFT_OTHER_PREFIX_MAPPINGS={maps}",
                        f"CLANG_OTHER_PREFIX_MAPPINGS={maps}",
                        "COMPILER_INDEX_STORE_ENABLE=NO",
                        "INDEX_ENABLE_DATA_STORE=NO",
                    ])
                    if not has_size_override:
                        if has_percent_override:
                            options.append("COMPILATION_CACHE_LIMIT_SIZE=")
                        else:
                            options.append(f"COMPILATION_CACHE_LIMIT_SIZE={cas_limit}")
                    cache_summary = str(cache_path)
            cmd = ["xcodebuild", action, *options, *rest]
            metrics = None
            project_warnings: list[str] = []
            seen_project: set[str] = set()
            other_warnings: list[str] = []
            seen_other: set[str] = set()
            with subprocess.Popen(
                cmd,
                cwd=worktree,
                pass_fds=(lock.fileno(),),
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
            ) as process:
                for line in process.stdout:
                    sys.stdout.buffer.write(line)
                    sys.stdout.buffer.flush()
                    match = CACHE_METRIC_RE.match(line)
                    if match:
                        metrics = match[1].decode("ascii")
                    if builds_products:
                        decoded = line.decode("utf-8", errors="replace").rstrip("\r\n")
                        record_warning(
                            decoded,
                            worktree_prefixes,
                            project_warnings,
                            seen_project,
                            other_warnings,
                            seen_other,
                        )
                status = process.wait()

            elapsed = int(time.monotonic() - started)
            print(f"Compilation cache: {metrics or 'no metrics reported'}", file=sys.stderr)
            if builds_products:
                print(f"Project warnings: {len(project_warnings)}", file=sys.stderr)
                for warning in project_warnings:
                    print(f"  {warning}", file=sys.stderr)
                if other_warnings:
                    print(f"Other warnings (toolchain/third-party): {len(other_warnings)}", file=sys.stderr)
            print(f"DerivedData: {derived_data}", file=sys.stderr)
            print(f"CAS: {cache_summary}", file=sys.stderr)
            print(f"xcodebuild {action}: {elapsed}s (total {elapsed}s), exit {status}", file=sys.stderr)
            if (
                builds_products
                and status == 0
                and project_warnings
                and os.environ.get("EASYDICT_AGENT_ALLOW_WARNINGS") != "1"
            ):
                print(
                    f"Failing build due to {len(project_warnings)} project warning(s). "
                    "Set EASYDICT_AGENT_ALLOW_WARNINGS=1 to allow warnings.",
                    file=sys.stderr,
                )
                return 1
            return status if status >= 0 else 128 - status
    except BlockingIOError:
        print(
            f"Another build or package prewarm is using {derived_data}. Retry after it finishes.",
            file=sys.stderr,
        )
        return 1


if __name__ == "__main__":
    sys.exit(main())
