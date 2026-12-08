#!/usr/bin/env python3
"""Build or test Easydict Debug products with isolated DerivedData and shared CAS."""

from __future__ import annotations

import importlib.util, math, os, re, subprocess, sys, time
from pathlib import Path

ACTIONS = {"build", "test", "build-for-testing", "test-without-building", "prune"}
FORBIDDEN_OPTIONS = {"-configuration", "-derivedDataPath", "-project", "-workspace", "-scheme", "build", "test", "build-for-testing", "test-without-building", "clean", "archive", "install", "installhdrs", "installsrc", "analyze"}
CAS_LIMIT_RE = re.compile(r"^(0|[1-9][0-9]*)[KMGT]?$")
CACHE_METRIC_RE = re.compile(rb"^note: (\d+ hits? / \d+ cacheable tasks?(?: \(\d+%\))?)")
DIAGNOSTIC_WARNING_RE = re.compile(r"^(.+?):\d+(?::\d+)?:\s*warning:\s")
PROJECT_TARGET_MARKERS = ("(in target 'Easydict'", "(in target 'EasydictTests'")
PROJECT_REL_PREFIXES = ("Easydict/", "EasydictTests/", "BuildTools/")
SWIFTLINT_MISSING_MARKER = "warning: `swiftlint` command not found"


def is_project_warning(line: str, worktree_prefixes: tuple[str, ...]) -> bool:
    if SWIFTLINT_MISSING_MARKER in line:
        return True
    if "warning:" not in line:
        return False
    if any(m in line for m in PROJECT_TARGET_MARKERS):
        return True
    match = DIAGNOSTIC_WARNING_RE.match(line)
    return bool(match and match.group(1).strip().startswith(worktree_prefixes + PROJECT_REL_PREFIXES))


def record_warning(line: str, worktree_prefixes: tuple[str, ...], project_warnings: list[str], seen_project: set[str], other_warnings: list[str], seen_other: set[str]) -> None:
    if "warning:" not in line:
        return
    target, seen = (project_warnings, seen_project) if is_project_warning(line, worktree_prefixes) else (other_warnings, seen_other)
    if line not in seen:
        seen.add(line)
        target.append(line)


def _fail(msg: str) -> int:
    print(msg, file=sys.stderr)
    return 2


def parse_prune_days(raw: str) -> float:
    try:
        days = float(raw)
    except ValueError as error:
        raise ValueError(f"Invalid EASYDICT_AGENT_PRUNE_DAYS: {raw!r}") from error
    if not math.isfinite(days) or days < 0:
        raise ValueError(f"Invalid EASYDICT_AGENT_PRUNE_DAYS: {raw!r}")
    return days


def validate_cas_limit(raw: str, *, allow_empty: bool = False) -> str:
    if (allow_empty and raw == "") or CAS_LIMIT_RE.fullmatch(raw):
        return raw
    raise ValueError(f"Invalid COMPILATION_CACHE_LIMIT_SIZE: {raw!r}.")


def main(argv: list[str] | None = None) -> int:
    args = list(sys.argv[1:] if argv is None else argv)
    usage = "Usage: .agents/scripts/agent-xcodebuild.sh {build|test|build-for-testing|test-without-building|prune} [xcodebuild options]"
    if not args:
        return _fail(usage)
    action, rest = args[0], args[1:]
    if action in ("-h", "--help"):
        print(usage)
        return 0
    if action not in ACTIONS:
        return _fail(usage)

    script_dir = Path(__file__).resolve().parent
    worktree_raw = Path(os.path.abspath(str(script_dir.parents[1])))
    worktree = worktree_raw.resolve()
    worktree_prefixes = tuple(dict.fromkeys([f"{worktree}/", f"{worktree_raw}/", "/^wt/"]))
    os.chdir(worktree)

    spec = importlib.util.spec_from_file_location("prewarm_source_packages", script_dir / "prewarm-source-packages.py")
    packages = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(packages)
    agent_root = Path.home() / "Library/Developer/Xcode/DerivedData/Easydict-Agent"
    lockfile = worktree / "Easydict.xcworkspace/xcshareddata/swiftpm/Package.resolved"

    try:
        prune_days = 0.0 if os.environ.get("EASYDICT_AGENT_DISABLE_PRUNE") == "1" else parse_prune_days(os.environ.get("EASYDICT_AGENT_PRUNE_DAYS", "3"))
    except ValueError as error:
        return _fail(str(error))

    if action == "prune":
        if rest in (["-h"], ["--help"]):
            print(usage)
            return 0
        if rest:
            return _fail(usage)
        if os.environ.get("EASYDICT_AGENT_DISABLE_PRUNE") == "1":
            print("Agent DerivedData pruning is disabled via EASYDICT_AGENT_DISABLE_PRUNE=1.", flush=True)
            return 0
        packages.prune_derived_data(agent_root, worktree, max_age_days=prune_days, lockfile=lockfile)
        return 0

    derived_override = os.environ.get("EASYDICT_AGENT_DERIVED_DATA_PATH")
    derived_data = Path(derived_override) if derived_override else agent_root / packages.checkout_dir_name(worktree)
    cache_path = Path(os.environ.get("EASYDICT_AGENT_CAS_PATH") or (Path.home() / "Library/Caches/Easydict/CompilationCache.noindex"))
    if not derived_data.is_absolute() or not cache_path.is_absolute():
        return _fail("DerivedData and CAS overrides must be absolute paths.")
    if os.environ.get("ENABLE_PREVIEWS"):
        return _fail("Leave ENABLE_PREVIEWS managed by Xcode; do not set it via environment variables or arguments.")

    has_size_override = has_percent_override = False
    try:
        for arg in rest:
            if arg in FORBIDDEN_OPTIONS:
                return _fail(f"This entry point owns the Debug action, workspace, scheme and DerivedData. Unexpected: {arg}")
            if arg.startswith(("COMPILATION_CACHE_CAS_PATH=", "COMPILATION_CACHE_ENABLE_CACHING=")):
                return _fail("Configure the cache with EASYDICT_AGENT_CAS_PATH or EASYDICT_AGENT_DISABLE_CAS.")
            if arg.startswith("ENABLE_PREVIEWS="):
                return _fail("Leave ENABLE_PREVIEWS managed by Xcode; do not pass ENABLE_PREVIEWS on the command line.")
            if arg.startswith("COMPILATION_CACHE_LIMIT_SIZE="):
                validate_cas_limit(arg.split("=", 1)[1], allow_empty=True)
                has_size_override = True
            elif arg.startswith("COMPILATION_CACHE_LIMIT_PERCENT="):
                raw_pct = arg.split("=", 1)[1]
                if not (raw_pct.isdigit() and 0 <= int(raw_pct) <= 100):
                    raise ValueError(f"Invalid COMPILATION_CACHE_LIMIT_PERCENT: {raw_pct!r}.")
                has_percent_override = True
        cas_limit = None if (has_size_override or has_percent_override) else validate_cas_limit(os.environ.get("EASYDICT_AGENT_CAS_LIMIT_SIZE", "16G"))
    except ValueError as error:
        return _fail(str(error))

    options = ["-workspace", "Easydict.xcworkspace", "-scheme", "Easydict", "-configuration", "Debug", "-derivedDataPath", str(derived_data)]
    builds_products, cache_summary, started = action != "test-without-building", "reusing test products", time.monotonic()
    derived_data.mkdir(parents=True, exist_ok=True)
    try:
        with packages.checkout_lock(derived_data) as lock:
            packages.record_checkout_metadata(derived_data, worktree)
            if builds_products:
                packages.prewarm(derived_data.resolve(), agent_root, lockfile)
            if not derived_override and prune_days > 0:
                packages.prune_derived_data(agent_root, worktree, current_directory=derived_data, max_age_days=prune_days, lockfile=lockfile, throttle_seconds=3600.0)
            if builds_products:
                if os.environ.get("EASYDICT_AGENT_DISABLE_CAS") == "1" or any(ch in f"{worktree}{derived_data}{cache_path}" for ch in ('=', '"', '\\', '$', '\n')):
                    options.append("COMPILATION_CACHE_ENABLE_CACHING=NO")
                    cache_summary = "disabled (explicit opt-out or unsupported prefix-map path)"
                else:
                    cache_path.parent.mkdir(parents=True, exist_ok=True)
                    maps = f'"{worktree}=/^wt" "{derived_data}=/^dd"'
                    options.extend([
                        "COMPILATION_CACHE_ENABLE_CACHING=YES", f"COMPILATION_CACHE_CAS_PATH={cache_path}",
                        "SWIFT_ENABLE_PREFIX_MAPPING=YES", "SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=YES",
                        "CLANG_ENABLE_PREFIX_MAPPING=YES", "CLANG_ENABLE_PROJECT_PREFIX_MAPPING=YES",
                        f"SWIFT_OTHER_PREFIX_MAPPINGS={maps}", f"CLANG_OTHER_PREFIX_MAPPINGS={maps}",
                        "COMPILER_INDEX_STORE_ENABLE=NO", "INDEX_ENABLE_DATA_STORE=NO",
                    ])
                    if not has_size_override:
                        options.append("COMPILATION_CACHE_LIMIT_SIZE=" if has_percent_override else f"COMPILATION_CACHE_LIMIT_SIZE={cas_limit}")
                    cache_summary = str(cache_path)

            metrics, project_warnings, seen_project, other_warnings, seen_other = None, [], set(), [], set()
            is_tty, out_buf = sys.stdout.isatty(), sys.stdout.buffer
            with subprocess.Popen(["xcodebuild", action, *options, *rest], cwd=worktree, pass_fds=(lock.fileno(),), stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as process:
                for line in process.stdout:
                    out_buf.write(line)
                    if is_tty:
                        out_buf.flush()
                    if b"cacheable task" in line and (match := CACHE_METRIC_RE.match(line)):
                        metrics = match[1].decode("ascii")
                    if builds_products and b"warning:" in line:
                        record_warning(line.decode("utf-8", errors="replace").rstrip("\r\n"), worktree_prefixes, project_warnings, seen_project, other_warnings, seen_other)
                out_buf.flush()
                status = process.wait()

            elapsed = int(time.monotonic() - started)
            print(f"Compilation cache: {metrics or 'no metrics reported'}", file=sys.stderr)
            if builds_products:
                print(f"Project warnings: {len(project_warnings)}", file=sys.stderr)
                for w in project_warnings:
                    print(f"  {w}", file=sys.stderr)
                if other_warnings:
                    print(f"Other warnings (toolchain/third-party): {len(other_warnings)}", file=sys.stderr)
            print(f"DerivedData: {derived_data}\nCAS: {cache_summary}\nxcodebuild {action}: {elapsed}s (total {elapsed}s), exit {status}", file=sys.stderr)
            if builds_products and status == 0 and project_warnings and os.environ.get("EASYDICT_AGENT_ALLOW_WARNINGS") != "1":
                return _fail(f"Failing build due to {len(project_warnings)} project warning(s). Set EASYDICT_AGENT_ALLOW_WARNINGS=1 to allow warnings.") & 1
            return status if status >= 0 else 128 - status
    except BlockingIOError:
        print(f"Another build or package prewarm is using {derived_data}. Retry after it finishes.", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
