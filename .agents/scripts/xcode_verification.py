"""Short-lived build evidence for trusted, locked Debug verification only."""

from __future__ import annotations

import hashlib, json, os, platform, subprocess, tempfile, time
from pathlib import Path

import xcode_packages as packages


def fingerprint(root: Path, options: list[str]) -> str | None:
    """Hash actual inputs (including untracked sources), independent of checkout location."""
    digest = hashlib.sha256()
    try:
        local = root / "Easydict-debug.local.xcconfig"
        if local.exists() and "#" in local.read_text():
            return None
        for command in (["xcodebuild", "-version"], ["xcrun", "--sdk", "macosx", "--show-sdk-path"]):
            digest.update(subprocess.check_output(command))
        environment = {k: v for k, v in os.environ.items() if not k.startswith(("CODEX_", "BROWSER_USE_", "ATUIN_", "GIT_CONFIG_")) and k not in {
            "PWD", "OLDPWD", "_", "SHLVL", "EASYDICT_AGENT_DERIVED_DATA_PATH",
            "EASYDICT_MAINTENANCE", "EASYDICT_MAINTENANCE_TRIGGER",
        }}
        digest.update(json.dumps([platform.machine(), platform.release(), options, environment],
                                 sort_keys=True).encode())
        inputs = [root / name for name in (".swift-version", ".swiftformat", ".swiftlint.yml")]
        inputs.extend(root.glob("*.xcconfig"))
        inputs.extend((root / ".agents/scripts").glob("xcode*"))
        for name in ("Easydict", "EasydictTests", "Easydict.xcodeproj", "BuildTools"):
            for directory, children, files in os.walk(root / name, onerror=_raise):
                base = Path(directory)
                if base == root / "BuildTools" and ".build" in children:
                    children.remove(".build")
                if base.is_symlink() or any((base / child).is_symlink() for child in children):
                    return None
                inputs.extend(base / file for file in files)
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


def products_stamp(dd: Path) -> str | None:
    """Detect replaced or incomplete products, even after a direct Xcode build."""
    products = dd / "Build/Products"
    digest = hashlib.sha256()
    try:
        if not (products / "Debug/Easydict-debug.app/Contents/MacOS/Easydict-debug").is_file():
            return None
        tests = products / "Debug/Easydict-debug.app/Contents/PlugIns/EasydictTests.xctest"
        if not list(products.glob("*.xctestrun")) or not (tests / "Contents/MacOS/EasydictTests").is_file():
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


def receipt_path(root: Path) -> Path:
    """Linked worktrees may share evidence, never executable products."""
    repo = packages.git_common_dir(root) or str(root)
    namespace = hashlib.sha256(os.fsencode(repo)).hexdigest()
    return Path.home() / "Library/Caches/Easydict/Verification" / namespace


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


def test_counts(results: set[Path]) -> tuple[int, int]:
    """Only accept a fresh result from this invocation, including Swift Testing."""
    if len(results) != 1:
        raise ValueError(f"Expected one new test result, found {len(results)}")
    report = json.loads(subprocess.check_output([
        "xcrun", "xcresulttool", "get", "test-results", "summary", "--path", str(next(iter(results))),
    ]))
    return int(report["passedTests"]), int(report["skippedTests"])
