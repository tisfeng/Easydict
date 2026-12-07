#!/usr/bin/env python3
"""Run deterministic preflight checks for Easydict agent changes."""

from __future__ import annotations

import argparse
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import unicodedata
from urllib.parse import unquote

_PLACEHOLDER = r"%(?:\d+\$)?(?:@|lld|ld|d|u|f|\.\d+f)"
NEW_KEY_RE = re.compile(
    rf"^[a-z0-9_]+(?:\.[a-z0-9_]+)*(?: +{_PLACEHOLDER}(?: *{_PLACEHOLDER})*)?$"
)
AGENT_AUTHOR_RE = re.compile(
    r"^//\s*Created by .*\b(Claude|Codex|ChatGPT|Copilot|Gemini|Antigravity|OpenAI|Anthropic|AI Agent)\b",
    re.IGNORECASE,
)
UPPER_CAMEL_RE = re.compile(r"^[A-Z][A-Za-z0-9+]*$")
CONFLICT_MARKER_RE = re.compile(r"^(<{7}(?: |$)|={7}$|>{7}(?: |$))")
SOURCE_EXTENSIONS = {".swift", ".m", ".mm", ".h"}
MD_LINK_RE = re.compile(r"(?<!!)\[[^\]]*\]\(([^)]+)\)")
HTML_ANCHOR_RE = re.compile(r"""<a\s+(?:[^>]*?\s)?(?:id|name)=["']([^"']+)["']""", re.IGNORECASE)
HEADING_RE = re.compile(r"^\s{0,3}(#{1,6})\s+(.*)$")
FENCE_RE = re.compile(r"^\s*(`{3,}|~{3,})")


def git_output(repo_root: Path, *args: str, check: bool = True) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["git", "--no-optional-locks", "-C", str(repo_root), *args],
        text=True,
        capture_output=True,
        check=check,
    )


def collect_paths(
    repo_root: Path, base_ref: str | None
) -> tuple[list[Path], list[Path], set[Path]]:
    """Return (changed_or_added_paths, newly_added_paths, all_touched_paths) relative to repo_root."""
    changed: set[Path] = set()
    added: set[Path] = set()
    touched: set[Path] = set()

    status_res = git_output(repo_root, "status", "--porcelain=v1", "-z", "-uall")
    tokens = status_res.stdout.split("\0")
    i = 0
    while i < len(tokens):
        entry = tokens[i]
        i += 1
        if not entry:
            continue
        xy = entry[:2]
        rel = entry[3:]
        if xy[0] in {"R", "C"} or xy[1] in {"R", "C"}:
            # porcelain -z places the original path in the next token for renames/copies.
            if i < len(tokens):
                touched.add(Path(tokens[i]))
                i += 1
        path = Path(rel)
        touched.add(path)
        if "D" not in xy:
            changed.add(path)
        if xy == "??" or xy[0] == "A":
            added.add(path)

    if base_ref:
        diff_res = git_output(repo_root, "diff", "--name-status", "-z", f"{base_ref}..HEAD")
        diff_tokens = diff_res.stdout.split("\0")
        j = 0
        while j < len(diff_tokens):
            code = diff_tokens[j]
            j += 1
            if not code:
                continue
            if code.startswith(("R", "C")):
                if j + 1 < len(diff_tokens):
                    touched.add(Path(diff_tokens[j]))
                    rel = diff_tokens[j + 1]
                    j += 2
                else:
                    break
                path = Path(rel)
                touched.add(path)
                changed.add(path)
            else:
                if j < len(diff_tokens):
                    rel = diff_tokens[j]
                    j += 1
                else:
                    break
                path = Path(rel)
                touched.add(path)
                if not code.startswith("D"):
                    changed.add(path)
                    if code.startswith("A"):
                        added.add(path)

    existing_changed = sorted(p for p in changed if (repo_root / p).is_file())
    existing_added = sorted(p for p in added if (repo_root / p).is_file())
    return existing_changed, existing_added, touched


def check_whitespace_and_conflicts(repo_root: Path, base_ref: str | None) -> tuple[str, list[str]]:
    errors: list[str] = []
    for label, args in (
        ("unstaged", ("diff", "--check")),
        ("staged", ("diff", "--cached", "--check")),
    ):
        res = git_output(repo_root, *args, check=False)
        if res.returncode != 0:
            detail = (res.stdout + res.stderr).strip()
            errors.append(f"git {label} check failed:\n{detail}")

    if base_ref:
        res = git_output(repo_root, "diff", "--check", base_ref, "HEAD", check=False)
        if res.returncode != 0:
            detail = (res.stdout + res.stderr).strip()
            errors.append(f"git diff --check {base_ref} HEAD failed:\n{detail}")

    untracked = git_output(repo_root, "ls-files", "--others", "--exclude-standard", "-z").stdout
    for rel in untracked.split("\0"):
        if not rel:
            continue
        file_path = repo_root / rel
        if not file_path.is_file():
            continue
        raw = file_path.read_bytes()
        if b"\x00" in raw[:8192]:
            continue
        text = raw.decode("utf-8", errors="replace")
        lines = text.splitlines()
        has_angle_markers = any(
            line.startswith(("<<<<<<<", ">>>>>>>")) for line in lines
        )
        is_markdown = file_path.suffix.lower() == ".md"
        for lineno, line in enumerate(lines, start=1):
            if CONFLICT_MARKER_RE.match(line) and (
                not is_markdown or not line.startswith("=") or has_angle_markers
            ):
                errors.append(f"{rel}:{lineno}: conflict marker detected")
            elif line.endswith((" ", "\t")):
                errors.append(f"{rel}:{lineno}: trailing whitespace in untracked file")

    return ("FAIL" if errors else "PASS"), errors


def check_shell_syntax(repo_root: Path, paths: list[Path]) -> tuple[str, list[str]]:
    targets = [p for p in paths if p.suffix == ".sh"]
    if not targets:
        return "SKIP", []
    errors: list[str] = []
    for rel in targets:
        res = subprocess.run(["bash", "-n", str(repo_root / rel)], text=True, capture_output=True)
        if res.returncode != 0:
            errors.append(f"{rel}: {(res.stderr or res.stdout).strip()}")
    return ("FAIL" if errors else "PASS"), errors


def check_python_syntax(repo_root: Path, paths: list[Path]) -> tuple[str, list[str]]:
    targets = [p for p in paths if p.suffix == ".py"]
    if not targets:
        return "SKIP", []
    errors: list[str] = []
    for rel in targets:
        full = repo_root / rel
        try:
            source = full.read_text(encoding="utf-8")
            compile(source, str(rel), "exec")
        except (OSError, SyntaxError, UnicodeDecodeError) as exc:
            errors.append(f"{rel}: {exc}")
    return ("FAIL" if errors else "PASS"), errors


def check_json_and_xcstrings(
    repo_root: Path, paths: list[Path], base_ref: str | None
) -> tuple[str, list[str]]:
    targets = [p for p in paths if p.suffix in {".json", ".xcstrings"}]
    if not targets:
        return "SKIP", []
    errors: list[str] = []
    parsed_cache: dict[Path, object] = {}

    for rel in targets:
        full = repo_root / rel
        try:
            parsed = json.loads(full.read_text(encoding="utf-8"))
            if not isinstance(parsed, (dict, list)):
                errors.append(f"{rel}: expected JSON object or array")
            else:
                parsed_cache[rel] = parsed
        except (OSError, UnicodeDecodeError, json.JSONDecodeError) as exc:
            errors.append(f"{rel}: invalid JSON ({exc})")

    xcstrings_rel = Path("Easydict/App/Localizable.xcstrings")
    if xcstrings_rel in parsed_cache and isinstance(parsed_cache[xcstrings_rel], dict):
        compare_ref = base_ref or "HEAD"
        base_res = git_output(repo_root, "show", f"{compare_ref}:{xcstrings_rel.as_posix()}", check=False)
        base_keys: set[str] = set()
        if base_res.returncode == 0:
            try:
                base_data = json.loads(base_res.stdout)
                if isinstance(base_data, dict):
                    base_keys = set(base_data.get("strings", {}).keys())
            except json.JSONDecodeError:
                base_keys = set()

        current_keys = set(parsed_cache[xcstrings_rel].get("strings", {}).keys())
        new_keys = sorted(current_keys - base_keys)
        for key in new_keys:
            if not NEW_KEY_RE.fullmatch(key):
                errors.append(
                    f"{xcstrings_rel}: new key {key!r} violates lowercase.snake_case format"
                )

    return ("FAIL" if errors else "PASS"), errors


def check_added_source_files(repo_root: Path, added_paths: list[Path]) -> tuple[str, list[str]]:
    targets = [
        p
        for p in added_paths
        if p.suffix in SOURCE_EXTENSIONS and p.parts and p.parts[0] in {"Easydict", "EasydictTests"}
    ]
    if not targets:
        return "SKIP", []
    errors: list[str] = []
    for rel in targets:
        if not UPPER_CAMEL_RE.match(rel.stem):
            errors.append(f"{rel}: new source/test filename must use UpperCamelCase")
        full = repo_root / rel
        try:
            lines = full.read_text(encoding="utf-8", errors="replace").splitlines()[:15]
        except OSError as exc:
            errors.append(f"{rel}: {exc}")
            continue
        for lineno, line in enumerate(lines, start=1):
            if AGENT_AUTHOR_RE.match(line):
                errors.append(f"{rel}:{lineno}: file header must not use an AI/Agent name as author")
    return ("FAIL" if errors else "PASS"), errors


def github_slug(heading_text: str) -> str:
    # Strip basic inline markdown wrappers while keeping text.
    text = re.sub(r"`([^`]*)`", r"\1", heading_text)
    text = re.sub(r"!\[([^\]]*)\]\([^)]*\)", r"\1", text)
    text = re.sub(r"\[([^\]]*)\]\([^)]*\)", r"\1", text)
    text = re.sub(r"<[^>]+>", "", text).strip().lower()
    out: list[str] = []
    for ch in text:
        if ch == " ":
            out.append("-")
        elif ch in {"-", "_"}:
            out.append(ch)
        else:
            cat = unicodedata.category(ch)
            if cat[0] in {"L", "N"}:
                out.append(ch)
    return "".join(out)


def extract_markdown_anchors(md_path: Path) -> set[str]:
    anchors: set[str] = set()
    counts: dict[str, int] = {}
    in_fence = False
    fence_char = ""
    for line in md_path.read_text(encoding="utf-8", errors="replace").splitlines():
        fence_match = FENCE_RE.match(line)
        if fence_match:
            marker = fence_match.group(1)
            if not in_fence:
                in_fence = True
                fence_char = marker[0]
            elif marker[0] == fence_char:
                in_fence = False
            continue
        if in_fence:
            continue
        for anchor in HTML_ANCHOR_RE.findall(line):
            anchors.add(anchor)
        heading_match = HEADING_RE.match(line)
        if heading_match:
            slug = github_slug(heading_match.group(2))
            if slug:
                seen = counts.get(slug, 0)
                counts[slug] = seen + 1
                anchors.add(slug if seen == 0 else f"{slug}-{seen}")
    return anchors


def strip_inline_code(line: str) -> str:
    return re.sub(r"`[^`]*`", "", line)


def check_markdown_links(repo_root: Path, paths: list[Path]) -> tuple[str, list[str]]:
    targets = [p for p in paths if p.suffix.lower() == ".md"]
    if not targets:
        return "SKIP", []
    errors: list[str] = []
    anchor_cache: dict[Path, set[str]] = {}
    resolved_root = repo_root.resolve()

    for rel in targets:
        md_file = (repo_root / rel).resolve()
        in_fence = False
        fence_char = ""
        for lineno, raw_line in enumerate(
            md_file.read_text(encoding="utf-8", errors="replace").splitlines(), start=1
        ):
            fence_match = FENCE_RE.match(raw_line)
            if fence_match:
                marker = fence_match.group(1)
                if not in_fence:
                    in_fence = True
                    fence_char = marker[0]
                elif marker[0] == fence_char:
                    in_fence = False
                continue
            if in_fence:
                continue

            cleaned = strip_inline_code(raw_line)
            for match in MD_LINK_RE.finditer(cleaned):
                target_raw = match.group(1).strip()
                if not target_raw:
                    continue
                if target_raw.startswith("<") and ">" in target_raw:
                    target_raw = target_raw[1 : target_raw.index(">")].strip()
                else:
                    target_raw = target_raw.split()[0]

                if target_raw.startswith(("http://", "https://", "mailto:", "conversation://", "file://")):
                    continue

                if "#" in target_raw:
                    path_part, fragment = target_raw.split("#", 1)
                else:
                    path_part, fragment = target_raw, ""

                if path_part:
                    dest = (md_file.parent / unquote(path_part)).resolve()
                    try:
                        dest.relative_to(resolved_root)
                    except ValueError:
                        errors.append(f"{rel}:{lineno}: link escapes repository root: {target_raw}")
                        continue
                    if not dest.exists():
                        errors.append(f"{rel}:{lineno}: broken relative link: {target_raw}")
                        continue
                else:
                    dest = md_file

                if fragment and dest.is_file() and dest.suffix.lower() == ".md":
                    anchors = anchor_cache.get(dest)
                    if anchors is None:
                        anchors = extract_markdown_anchors(dest)
                        anchor_cache[dest] = anchors
                    decoded_fragment = unquote(fragment).lower()
                    anchors_lower = {a.lower() for a in anchors}
                    if decoded_fragment not in anchors_lower:
                        errors.append(f"{rel}:{lineno}: missing anchor #{fragment} in {dest.relative_to(resolved_root)}")

    return ("FAIL" if errors else "PASS"), errors


SWIFTLINT_REL_PATH = Path(
    "SourcePackages/artifacts/swiftlintplugins/SwiftLintBinary/SwiftLintBinary.artifactbundle/macos/swiftlint"
)
ASC_WORKFLOW_REL_PATH = Path(".agents/skills/release-easydict/scripts/asc-workflow.json")
UV_OFFLINE_MARKERS = (
    "No solution found",
    "Failed to fetch",
    "network is disabled",
    "Could not connect",
)


def _current_worktree_derived_data(repo_root: Path) -> Path | None:
    override = os.environ.get("EASYDICT_AGENT_DERIVED_DATA_PATH")
    if override:
        return Path(override)
    prewarm_script = repo_root / ".agents/scripts/prewarm-source-packages.py"
    if not prewarm_script.is_file():
        return None
    spec = importlib.util.spec_from_file_location("prewarm_source_packages", prewarm_script)
    if spec is None or spec.loader is None:
        return None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return (
        Path.home()
        / "Library/Developer/Xcode/DerivedData/Easydict-Agent"
        / module.checkout_dir_name(repo_root)
    )


def find_swiftlint_binary(repo_root: Path) -> Path | None:
    env_bin = os.environ.get("SWIFTLINT_BIN")
    if env_bin:
        candidate = Path(env_bin)
        if candidate.is_file() and os.access(candidate, os.X_OK):
            return candidate

    current_dd = _current_worktree_derived_data(repo_root)
    if current_dd is not None:
        worktree_bin = current_dd / SWIFTLINT_REL_PATH
        if worktree_bin.is_file() and os.access(worktree_bin, os.X_OK):
            return worktree_bin

    which_bin = shutil.which("swiftlint")
    if which_bin:
        return Path(which_bin)

    derived = Path.home() / "Library/Developer/Xcode/DerivedData"
    if not derived.is_dir():
        return None
    patterns = (
        f"Easydict-Agent/*/{SWIFTLINT_REL_PATH.as_posix()}",
        f"Easydict*/{SWIFTLINT_REL_PATH.as_posix()}",
    )
    candidates: list[Path] = []
    for pattern in patterns:
        for path in derived.glob(pattern):
            if path.is_file() and os.access(path, os.X_OK):
                candidates.append(path)
    if not candidates:
        return None
    candidates.sort(key=lambda p: p.stat().st_mtime, reverse=True)
    return candidates[0]


def check_swiftlint(repo_root: Path, skip_swiftlint: bool) -> tuple[str, list[str]]:
    if skip_swiftlint:
        return "SKIP", []
    binary = find_swiftlint_binary(repo_root)
    if binary is None:
        return "SKIP", ["swiftlint binary not found in PATH or Easydict DerivedData"]
    res = subprocess.run(
        [str(binary), "lint", "--strict", "--quiet"],
        cwd=repo_root,
        text=True,
        capture_output=True,
    )
    if res.returncode != 0:
        detail = (res.stdout + res.stderr).strip()
        return "FAIL", [detail]
    return "PASS", []


def check_project_skill_tests(
    repo_root: Path, touched_paths: set[Path], skip_skill_tests: bool
) -> tuple[str, list[str]]:
    if skip_skill_tests:
        return "SKIP", []

    touch_inbox = any(p.parts[:3] == (".agents", "skills", "maintainer-inbox") for p in touched_paths)
    touch_release = any(p.parts[:3] == (".agents", "skills", "release-easydict") for p in touched_paths)
    if not touch_inbox and not touch_release:
        return "SKIP", []

    errors: list[str] = []
    notes: list[str] = []
    ran_any = False

    if touch_inbox:
        ran_any = True
        res = subprocess.run(
            [sys.executable, "-B", "-m", "unittest", "discover", "-s", ".agents/skills/maintainer-inbox/tests"],
            cwd=repo_root,
            text=True,
            capture_output=True,
        )
        if res.returncode != 0:
            errors.append(f"maintainer-inbox tests failed:\n{(res.stdout + res.stderr).strip()}")

    if touch_release:
        if ASC_WORKFLOW_REL_PATH in touched_paths and (repo_root / ASC_WORKFLOW_REL_PATH).is_file():
            if asc_bin := shutil.which("asc"):
                ran_any = True
                asc_res = subprocess.run(
                    [asc_bin, "workflow", "validate", "--file", ASC_WORKFLOW_REL_PATH.as_posix()],
                    cwd=repo_root,
                    text=True,
                    capture_output=True,
                )
                if asc_res.returncode != 0:
                    errors.append(f"asc workflow validate failed:\n{(asc_res.stdout + asc_res.stderr).strip()}")
            else:
                notes.append("asc workflow validate skipped: asc CLI not found in PATH")

        probe = subprocess.run(
            [sys.executable, "-c", "import markdown; assert markdown.__version__ == '3.8.1'"],
            capture_output=True,
            check=False,
        )
        cmd: list[str] | None = None
        used_uv = False
        if probe.returncode == 0:
            cmd = [sys.executable, "-B", ".agents/skills/release-easydict/tests/run_fast.py"]
        elif uv_bin := shutil.which("uv"):
            used_uv = True
            cmd = [
                uv_bin,
                "run",
                "--with",
                "Markdown==3.8.1",
                "python3",
                "-B",
                ".agents/skills/release-easydict/tests/run_fast.py",
            ]

        if cmd is None:
            notes.append(
                "release-easydict tests skipped: Markdown==3.8.1 and uv not found "
                "(install .agents/skills/release-easydict/scripts/requirements.txt)"
            )
        else:
            res = subprocess.run(cmd, cwd=repo_root, text=True, capture_output=True)
            combined = (res.stdout + res.stderr).strip()
            if res.returncode != 0:
                is_uv_offline = (
                    used_uv
                    and any(marker in combined for marker in UV_OFFLINE_MARKERS)
                    and "Ran " not in combined
                )
                if is_uv_offline:
                    notes.append(
                        "release-easydict tests skipped: uv could not fetch Markdown==3.8.1 offline"
                    )
                else:
                    ran_any = True
                    errors.append(f"release-easydict tests failed:\n{combined}")
            else:
                ran_any = True

    if errors:
        return "FAIL", errors + notes
    if not ran_any and notes:
        return "SKIP", notes
    return "PASS", notes


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Run deterministic preflight checks for Easydict.")
    parser.add_argument("--base", help="Base Git ref to include committed changes (<base>..HEAD).")
    parser.add_argument("--skip-swiftlint", action="store_true", help="Skip SwiftLint strict check.")
    parser.add_argument("--skip-skill-tests", action="store_true", help="Skip project skill test suites.")
    args = parser.parse_args(argv)

    script_dir = Path(__file__).resolve().parent
    repo_root = script_dir.parents[1].resolve()

    changed_paths, added_paths, touched_paths = collect_paths(repo_root, args.base)
    results = [
        ("whitespace_conflicts", *check_whitespace_and_conflicts(repo_root, args.base)),
        ("shell_syntax", *check_shell_syntax(repo_root, changed_paths)),
        ("python_syntax", *check_python_syntax(repo_root, changed_paths)),
        ("json_xcstrings", *check_json_and_xcstrings(repo_root, changed_paths, args.base)),
        ("added_source_files", *check_added_source_files(repo_root, added_paths)),
        ("markdown_links", *check_markdown_links(repo_root, changed_paths)),
        ("skill_tests", *check_project_skill_tests(repo_root, touched_paths, args.skip_skill_tests)),
        ("swiftlint", *check_swiftlint(repo_root, args.skip_swiftlint)),
    ]

    failed = False
    for name, status, details in results:
        print(f"[{status}] {name}")
        if status == "FAIL":
            failed = True
        for item in details:
            for line in item.splitlines():
                print(f"  {line}")

    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
