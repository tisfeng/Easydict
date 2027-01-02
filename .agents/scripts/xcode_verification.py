"""Short-lived build evidence for trusted, locked Debug verification only."""

from __future__ import annotations

import fcntl, hashlib, json, os, platform, plistlib, re, subprocess, sys, tempfile, time
from contextlib import contextmanager
from pathlib import Path

import xcode_packages as packages


# Keep unknown environment variables in the key. Ignore only session/UI state.
IGNORED_ENV = {
    "PWD", "OLDPWD", "_", "SHLVL", "EASYDICT_AGENT_DERIVED_DATA_PATH",
    "EASYDICT_MAINTENANCE", "EASYDICT_MAINTENANCE_TRIGGER", "EASYDICT_AGENT_DISABLE_PRUNE",
    "EASYDICT_AGENT_PRUNE_DAYS", "EASYDICT_VERIFY_WAIT_SECONDS", "TERM", "COLORTERM", "TERM_SESSION_ID", "LS_COLORS",
    "LSCOLORS", "SSH_AUTH_SOCK", "GIT_PAGER", "PAGER", "MANPAGER", "MANPATH", "ZSH_TMUX_AUTOSTARTED",
}
IGNORED_PREFIXES = ("CODEX_", "BROWSER_USE_", "ATUIN_", "GIT_CONFIG_")
LOCAL_CONFIG = "Easydict-debug.local.xcconfig"


def source_tree(root: Path) -> str:
    """Snapshot a trusted development checkout without touching the user's index."""
    with tempfile.TemporaryDirectory() as directory:
        env = dict(os.environ, GIT_INDEX_FILE=str(Path(directory) / "index"))

        def git(*args):
            return subprocess.check_output(["git", *args], cwd=root, env=env, text=True).strip()

        git("read-tree", "HEAD")
        git("add", "-A", "--", ".")
        return git("write-tree")


def signing_only(path: Path) -> bool:
    """Unsigned verify pins all three values on the command line."""
    return not path.is_symlink() and all(
        re.fullmatch(r"(DEVELOPMENT_TEAM|CODE_SIGN_IDENTITY|CODE_SIGN_STYLE)\s*=\s*[A-Za-z0-9 .()_-]*", line.strip())
        for line in path.read_text().splitlines() if line.strip()
    )


def fingerprint(root: Path, options: list[str], *, signed: bool = False) -> str | None:
    """Hash actual inputs (including untracked sources), independent of checkout location."""
    digest = hashlib.sha256()
    try:
        local = root / LOCAL_CONFIG
        if local.exists() and "#" in local.read_text():
            return None
        for command in (["xcodebuild", "-version"], ["xcrun", "--sdk", "macosx", "--show-sdk-path"]):
            digest.update(subprocess.check_output(command))
        environment = {k: v for k, v in os.environ.items()
                       if k not in IGNORED_ENV and not k.startswith(IGNORED_PREFIXES)}
        digest.update(json.dumps([platform.machine(), platform.release(), options, environment],
                                 sort_keys=True).encode())
        inputs = [root / name for name in (".swift-version", ".swiftformat", ".swiftlint.yml")]
        inputs.extend(path for path in root.glob("*.xcconfig")
                      if signed or path != local or not signing_only(path))
        inputs.extend((root / ".agents/scripts").glob("xcode*"))
        # Older PR checkouts may have different build scripts. Include the actual
        # driver as well, so neither verification nor UI launch reuses stale evidence.
        driver = Path(__file__).resolve().parent
        for script in sorted(driver.glob("xcode*")):
            digest.update(b"driver\0" + os.fsencode(script.name) + b"\0")
            digest.update(hashlib.sha256(script.read_bytes()).digest())
        for name in ("Easydict", "EasydictTests", "Easydict.xcodeproj", "BuildTools"):
            for directory, children, files in os.walk(root / name, onerror=_raise):
                base = Path(directory)
                if base == root / "BuildTools" and ".build" in children:
                    children.remove(".build")
                if name == "Easydict.xcodeproj" and "xcuserdata" in children:
                    children.remove("xcuserdata")
                if base.is_symlink() or any((base / child).is_symlink() for child in children):
                    return None
                inputs.extend(base / file for file in files if file != ".DS_Store"
                              and base / file != root / "Easydict/.cache_ggshield")
        for path in sorted(inputs):
            if path.is_symlink() or not path.is_file():
                return None
            digest.update(os.fsencode(path.relative_to(root)) + b"\0")
            digest.update(str(path.stat().st_mode).encode() + b"\0")
            digest.update(hashlib.sha256(path.read_bytes()).digest())
        return digest.hexdigest()
    except (OSError, UnicodeError, subprocess.CalledProcessError):
        return None


def _raise(error: OSError) -> None:
    raise error


def products_stamp(dd: Path, *, app_only: bool = False) -> str | None:
    """Detect replaced or incomplete products, even after a direct Xcode build."""
    products = dd / "Build/Products"
    digest = hashlib.sha256()
    try:
        if not (products / "Debug/Easydict-debug.app/Contents/MacOS/Easydict-debug").is_file():
            return None
        tests = products / "Debug/Easydict-debug.app/Contents/PlugIns/EasydictTests.xctest"
        if app_only:
            products = products / "Debug/Easydict-debug.app"
        elif not (tests / "Contents/MacOS/EasydictTests").is_file():
            return None
        for directory, children, files in os.walk(products, onerror=_raise):
            for name in sorted(children + files):
                path = Path(directory) / name
                stat = path.lstat()
                digest.update(os.fsencode(path))
                digest.update(f"{stat.st_ino}:{stat.st_size}:{stat.st_ctime_ns}".encode())
            children.sort()
        return digest.hexdigest()
    except OSError:
        return None


def ui_key(root: Path) -> str | None:
    """Only a normal local Debug build may authorize a default UI launch."""
    if os.getenv("XCODE_XCCONFIG_FILE"):
        return None
    return fingerprint(root, ["Debug", "build", str(root)], signed=True)


def ui_current(root: Path, dd: Path) -> bool:
    receipt = dd / ".verified-ui"
    if not receipt.is_file():
        return False
    key = ui_key(root)
    stamp = products_stamp(dd, app_only=True)
    return bool(key and stamp and matches(receipt, key + stamp))


def receipt_path(root: Path, key: str) -> Path:
    """Linked worktrees may share evidence, never executable products."""
    repo = packages.git_common_dir(root) or str(root)
    namespace = hashlib.sha256(os.fsencode(repo)).hexdigest()
    return Path.home() / "Library/Caches/Easydict/Verification" / "v2" / namespace / key


@contextmanager
def reserve(path: Path, timeout: float):
    """Never bypass a busy lock. Only unrelated cache I/O failures may fall back."""
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with (path.parent / ".lock").open("a+b") as handle:
        offset = int(path.name[:15], 16)
        deadline = time.monotonic() + timeout
        waited = False
        while True:
            try:
                fcntl.lockf(handle, fcntl.LOCK_EX | fcntl.LOCK_NB, 1, offset)
                break
            except BlockingIOError:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise TimeoutError(f"Build {path.name[:12]} still busy after {timeout:g}s. Retry later.")
                if not waited:
                    print(f"Waiting up to {timeout:g}s for build {path.name[:12]}…", file=sys.stderr)
                    waited = True
                time.sleep(min(remaining, 0.5))
        yield waited


def discard(path: Path) -> None:
    try:
        path.unlink(missing_ok=True)
    except OSError as error:
        print(f"Could not invalidate {path}: {error}. Use verify --force.", file=sys.stderr)


def record_build(path: Path) -> None:
    publish(path, path.name)
    now = time.time()
    entries = []
    for entry in path.parent.iterdir():
        if re.fullmatch("[0-9a-f]{64}", entry.name):
            try:
                entries.append((entry.stat().st_mtime, entry))
            except FileNotFoundError:
                continue
    for index, (modified, entry) in enumerate(sorted(entries, reverse=True)):
        if index >= 100 or now - modified >= 86400:
            entry.unlink(missing_ok=True)


def run_spec(dd: Path, plan: str) -> Path | None:
    """Only use an unambiguous plan for this Mac and the verified host."""
    candidates = list((dd / "Build/Products").glob(f"Easydict_{plan}_macosx*-{platform.machine()}.xctestrun"))
    if len(candidates) != 1 or candidates[0].is_symlink():
        return None
    try:
        spec = plistlib.loads(candidates[0].read_bytes())
        if spec["TestPlan"]["Name"] != plan:
            return None
        config, = spec["TestConfigurations"]
        target, = config["TestTargets"]
        if (target["BlueprintName"] == "EasydictTests"
                and target["TestHostPath"] == "__TESTROOT__/Debug/Easydict-debug.app"
                and target["TestBundlePath"] == "__TESTHOST__/Contents/PlugIns/EasydictTests.xctest"):
            return candidates[0]
    except (OSError, KeyError, TypeError, ValueError, plistlib.InvalidFileException):
        pass
    return None


def matches(path: Path, key: str | None) -> bool:
    try:
        return bool(key and 0 <= time.time() - path.stat().st_mtime < 86400
                    and path.read_text() == key)
    except (OSError, UnicodeError):
        return False


def publish(path: Path, key: str) -> None:
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=path.parent) as temp:
        pending = Path(temp) / "receipt"
        pending.write_text(key)
        pending.replace(path)


def test_cases(nodes: list[dict]):
    """Swift Testing parameter rows belong to the enclosing method."""
    for node in nodes:
        children = node.get("children", [])
        if node["nodeType"] == "Test Case":
            identifier = node["nodeIdentifier"]
            result = node["result"]
            for child in children:
                if child["nodeType"] == "Arguments" and child["result"] != "Passed":
                    result = child["result"]
                    break
            yield identifier, result
        else:
            yield from test_cases(children)


def check_filters(cases: list[tuple[str, str]], filters: list[str]) -> list[str]:
    problems = []
    for item in filters:
        name = item.removeprefix("-only-testing:EasydictTests/").rstrip("/")
        selected = [(test, result) for test, result in cases
                    if test == name or test.startswith(name + "/") or test == name + "()"]
        if not selected:
            problems.append(f"No tests matched {name}")
        for test, result in selected:
            if result != "Passed":
                problems.append(f"{test}: {result}")
    return list(dict.fromkeys(problems))


def read_tests(results: set[Path]) -> list[dict]:
    """Read only the newly produced result, never an earlier passing report."""
    if len(results) != 1:
        raise ValueError(f"Expected one new test result, found {len(results)}")
    report = json.loads(subprocess.check_output([
        "xcrun", "xcresulttool", "get", "test-results", "tests", "--path", str(next(iter(results))),
    ]))
    return report["testNodes"]
