#!/usr/bin/env python3
"""Build or test Easydict products with isolated DerivedData and shared CAS."""

from __future__ import annotations

import json, math, os, re, subprocess, sys, time
from contextlib import ExitStack
from pathlib import Path

import xcode_packages as packages
import xcode_slots
import xcode_verification as verification

ACTIONS = {"verify", "release-build", "build", "test", "build-for-testing", "test-without-building", "prune"}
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


def verify_settings(plan: str) -> list[str]:
    return ["CODE_SIGNING_ALLOWED=NO", "CODE_SIGN_IDENTITY=-", "DEVELOPMENT_TEAM=",
            "CODE_SIGN_STYLE=Manual", "-onlyUsePackageVersionsFromResolvedFile", "-testPlan", plan]


def sync_localizations(worktree: Path, derived_data: Path, configuration: str) -> None:
    build = derived_data / "Build"
    name = "Easydict-debug" if configuration == "Debug" else "Easydict"
    binary = build / "Products" / configuration / f"{name}.app/Contents/MacOS" / name
    architectures = subprocess.check_output(["xcrun", "lipo", "-archs", binary], text=True).split()
    inputs = []
    # Use the built architectures and current source map, not obsolete incremental outputs.
    for arch in architectures:
        objects = build / "Intermediates.noindex/Easydict.build" / configuration / "Easydict.build/Objects-normal" / arch
        sources = json.loads((objects / "Easydict-OutputFileMap.json").read_text())
        inputs.extend(objects / (Path(source).stem + ".stringsdata") for source in sources if source)
    if not inputs:
        raise ValueError("No Easydict localization inputs found.")
    # Swift compiler output alone does not cover legacy NSLocalizedString calls.
    subprocess.run(["xcrun", "xcstringstool", "sync", worktree / "Easydict/App/Localizable.xcstrings",
                    "--skip-marking-strings-stale", "--stringsdata", *inputs], check=True)


def main(argv: list[str] | None = None) -> int:
    args = list(sys.argv[1:] if argv is None else argv)
    usage = "Usage: .agents/scripts/xcode-build.sh [--worktree PATH] {raw|verify|release-build|build|test|build-for-testing|test-without-building|prune} [xcodebuild options]"
    root = Path(__file__).resolve().parents[2]
    if args[:1] == ["--worktree"]:
        if len(args) < 3:
            return _fail(usage)
        root = Path(args[1]).absolute()
        if not (root / "Easydict.xcodeproj").is_dir():
            return _fail("Expected an Easydict worktree.")
        args = args[2:]
    if not args:
        return _fail(usage)
    action, rest = args[0], args[1:]
    if action in ("-h", "--help"):
        print(usage)
        return 0
    try:
        jobs = xcode_slots.job_options(rest)
    except ValueError as error:
        return _fail(str(error))
    if action == "raw":
        if not rest:
            return _fail(usage)
        os.chdir(root)
        with xcode_slots.acquire() as slot:
            status = subprocess.call(["xcodebuild", *jobs, *rest], pass_fds=(slot.fileno(),))
            return status if status >= 0 else 128 - status
    if action not in ACTIONS:
        return _fail(usage)

    release = action == "release-build"
    verify = action == "verify"
    if (release or verify) and os.getenv("XCODE_XCCONFIG_FILE"):
        return _fail("Unset XCODE_XCCONFIG_FILE for fixed verification and Release settings.")
    filters = []
    force = verify and rest[:1] == ["--force"]
    if force:
        rest = rest[1:]
    if release:
        if rest:
            return _fail("release-build only supports an isolated unsigned build.")
        action = "build"
        rest = ["CODE_SIGNING_ALLOWED=NO", "ONLY_ACTIVE_ARCH=YES", "SENTRY_DISABLE_AUTO_UPLOAD=true", "-onlyUsePackageVersionsFromResolvedFile"]
    if verify:
        if rest[:2] in (["-testPlan", "Default"], ["-testPlan", "LocalEnvironment"]):
            plan, rest = rest[1], rest[2:]
        else:
            plan = "Default"
        try:
            timeout = float(os.getenv("EASYDICT_VERIFY_WAIT_SECONDS", "600"))
            if not math.isfinite(timeout) or timeout < 0:
                raise ValueError
        except ValueError:
            return _fail("EASYDICT_VERIFY_WAIT_SECONDS must be finite and non-negative.")
        if any(not re.fullmatch(r"-only-testing:EasydictTests/[^\s/]+(?:/[^\s/]+)*", item) for item in rest):
            return _fail("verify accepts [--force] [-testPlan Default|LocalEnvironment] and -only-testing:EasydictTests/…")
        if os.getenv("EASYDICT_RELEASE_PACKAGING") == "YES":
            return _fail("Verification requires Format and Lint.")
        filters = rest
        action = "test" if filters else "build-for-testing"
        settings = verify_settings(plan)
        rest = settings + filters

    worktree_raw = root
    worktree = worktree_raw.resolve()
    worktree_prefixes = tuple(dict.fromkeys([f"{worktree}/", f"{worktree_raw}/", "/^wt/"]))
    os.chdir(worktree)

    agent_root = Path.home() / "Library/Developer/Xcode/DerivedData/Easydict-Agent"
    lockfile = worktree / "Easydict.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"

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
    if release:
        derived_data = derived_data.with_name("release-" + derived_data.name)
    cache_path = Path(os.environ.get("EASYDICT_AGENT_CAS_PATH") or (Path.home() / "Library/Caches/Easydict/CompilationCache.noindex"))
    if not derived_data.is_absolute() or not cache_path.is_absolute():
        return _fail("DerivedData and CAS overrides must be absolute paths.")
    if os.environ.get("ENABLE_PREVIEWS"):
        return _fail("Leave ENABLE_PREVIEWS managed by Xcode; do not set it via environment variables or arguments.")

    has_size_override = has_percent_override = False
    try:
        for arg in rest:
            if arg in FORBIDDEN_OPTIONS:
                return _fail(f"This entry point owns the Debug action, project, scheme and DerivedData. Unexpected: {arg}")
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

    configuration = "Release" if release else "Debug"
    options = ["-project", "Easydict.xcodeproj", "-scheme", "Easydict", "-configuration", configuration, "-derivedDataPath", str(derived_data)]
    builds_products, cache_summary, started = action != "test-without-building", "reusing test products", time.monotonic()
    try:
        with ExitStack() as stack:
            key = verification.fingerprint(worktree, settings) if verify else None
            shared = None
            if key:
                try:
                    shared = verification.receipt_path(worktree, key)
                    if not filters or force:
                        waited = stack.enter_context(verification.reserve(shared, timeout))
                        if waited and key != verification.fingerprint(worktree, settings):
                            return _fail("Build inputs changed while waiting. Rerun verify.")
                        if not force and verification.matches(shared, key):
                            print(f"Reused Debug build evidence {key[:12]} (no build or tests run).\n"
                                  f"Project warnings: 0\nVerification: {time.monotonic() - started:.2f}s", file=sys.stderr)
                            return 0
                except TimeoutError as error:
                    print(error, file=sys.stderr)
                    return 75
                except OSError as error:
                    print(f"Verification cache unavailable, building locally: {error}", file=sys.stderr)
                    shared = None

            # A cache hit above never waits. Do not hold a DerivedData lock while queued.
            slot = stack.enter_context(xcode_slots.acquire())
            if key and key != verification.fingerprint(worktree, settings):
                return _fail("Build inputs changed while waiting. Rerun verify.")
            derived_data.mkdir(parents=True, exist_ok=True)
            lock = stack.enter_context(packages.checkout_lock(derived_data))
            packages.record_checkout_metadata(derived_data, worktree)
            ui = derived_data / ".verified-ui"
            ui_key = verification.ui_key(worktree) if action == "build" and not rest else None
            local = derived_data / ".verified-products"
            spec = None
            if key and shared and not force and filters and local.is_file() and verification.matches(shared, key):
                stamp = verification.products_stamp(derived_data)
                receipt = key + str(worktree) + (stamp or "")
                # Plain test may leave an older xctestrun behind. Only build-for-testing owns it.
                direct = stamp and verification.matches(local, "direct:" + receipt)
                if direct or (stamp and verification.matches(local, receipt)):
                    action, builds_products = "test-without-building", False
                    cache_summary = "reusing verified test products"
                    if direct:
                        spec = verification.run_spec(derived_data, plan)
                    print(f"Reused Debug build evidence {key[:12]}. Project warnings: 0", file=sys.stderr)
            checked = time.monotonic()
            if builds_products:
                verification.discard(local)
                verification.discard(ui)
                if force and shared:
                    verification.discard(shared)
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
            if action in ("test", "test-without-building"):
                results = derived_data / "Logs/Test"
                previous = set(results.glob("*.xcresult"))
                if spec:
                    results.mkdir(parents=True, exist_ok=True)
                    result_bundle = results / f"verify-{time.time_ns()}.xcresult"
                    options = ["-xctestrun", str(spec), "-destination", "platform=macOS,arch=" + os.uname().machine,
                               "-resultBundlePath", str(result_bundle)]
                    rest = filters
                    print(f"Running verified test plan directly: {spec.name}", file=sys.stderr)
            prepared = time.monotonic()
            with subprocess.Popen(["xcodebuild", action, *jobs, *options, *rest], cwd=worktree, pass_fds=(lock.fileno(), slot.fileno()), stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as process:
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

            finished = time.monotonic()
            # A failed test assertion does not contradict a successful compile.
            test_failure = False
            if filters or (action == "test" and status):
                try:
                    nodes = verification.read_tests(set(results.glob("*.xcresult")) - previous)
                    cases = list(verification.test_cases(nodes))
                    test_failure = any(result == "Failed" for _, result in cases)
                    if filters:
                        print(f"Tests passed: {sum(r == 'Passed' for _, r in cases)}, "
                              f"skipped: {sum(r == 'Skipped' for _, r in cases)}", file=sys.stderr)
                        problems = verification.check_filters(cases, filters)
                        if problems:
                            print("\n".join(problems), file=sys.stderr)
                            status = status or 1
                except (ValueError, KeyError, TypeError, OSError, subprocess.CalledProcessError) as error:
                    print(f"Could not confirm test execution: {error}", file=sys.stderr)
                    status = status or 1
            if builds_products and not release and (project_warnings or (process.returncode and not test_failure)):
                if verify and key:
                    verification.discard(verification.receipt_path(worktree, key))
                elif not verify:
                    for failed_plan in ("Default", "LocalEnvironment"):
                        failed_key = verification.fingerprint(worktree, verify_settings(failed_plan))
                        if failed_key:
                            verification.discard(verification.receipt_path(worktree, failed_key))
            if builds_products and status == 0 and not project_warnings:
                try:
                    sync_localizations(worktree, derived_data, configuration)
                except subprocess.CalledProcessError as error:
                    return _fail(f"Localizable.xcstrings sync failed (exit {error.returncode}).")
                except (OSError, ValueError) as error:
                    return _fail(f"Cannot sync Localizable.xcstrings: {error}")
            if key and status == 0 and key != verification.fingerprint(worktree, settings):
                print("Build inputs changed during verification. Rerun verify.", file=sys.stderr)
                return 1
            if ui_key and status == 0 and not project_warnings:
                stamp = verification.products_stamp(derived_data, app_only=True)
                if ui_key != verification.ui_key(worktree):
                    return _fail("Debug inputs changed during build. Rerun build.")
                if stamp:
                    try:
                        verification.publish(ui, ui_key + stamp)
                    except OSError as error:
                        print(f"Cannot record UI build: {error}", file=sys.stderr)
            if key and shared and builds_products and status == 0 and not project_warnings:
                try:
                    verification.record_build(shared)
                    stamp = verification.products_stamp(derived_data)
                    if stamp:
                        prefix = "direct:" if action == "build-for-testing" else ""
                        verification.publish(local, prefix + key + str(worktree) + stamp)
                    print(f"Recorded Debug build evidence {key[:12]}.", file=sys.stderr)
                except OSError as error:
                    print(f"Could not cache verification: {error}", file=sys.stderr)
            elapsed = int(time.monotonic() - started)
            print(f"Lookup: {checked-started:.2f}s, preparation: {prepared-checked:.2f}s, "
                  f"xcodebuild: {finished-prepared:.2f}s, recording: {time.monotonic()-finished:.2f}s", file=sys.stderr)
            print(f"Compilation cache: {metrics or 'no metrics reported'}", file=sys.stderr)
            if builds_products:
                print(f"Project warnings: {len(project_warnings)}", file=sys.stderr)
                for w in project_warnings:
                    print(f"  {w}", file=sys.stderr)
                if other_warnings:
                    print(f"Other warnings (toolchain/third-party): {len(other_warnings)}", file=sys.stderr)
            print(f"DerivedData: {derived_data}\nCAS: {cache_summary}\nxcodebuild {action}: {elapsed}s, exit {status}", file=sys.stderr)
            if builds_products and status == 0 and project_warnings:
                print(f"Failing build due to {len(project_warnings)} project warning(s).", file=sys.stderr)
                return 1
            return status if status >= 0 else 128 - status
    except BlockingIOError:
        print(f"Another build or package prewarm is using {derived_data}. Retry after it finishes.", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
