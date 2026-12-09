#!/usr/bin/env python3
"""Run deterministic preflight checks for Easydict agent changes."""

from __future__ import annotations

import argparse, hashlib, importlib.metadata, json, os, re, shutil, subprocess, sys, unicodedata
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from urllib.parse import unquote

_PH = r"%(?:\d+\$)?(?:@|lld|ld|d|u|f|\.\d+f)"
NEW_KEY_RE = re.compile(rf"^[a-z0-9_]+(?:\.[a-z0-9_]+)*(?: +{_PH}(?: *{_PH})*)?$")
AGENT_AUTHOR_RE = re.compile(r"^//\s*Created by .*\b(Claude|Codex|ChatGPT|Copilot|Gemini|Antigravity|OpenAI|Anthropic|AI Agent)\b", re.IGNORECASE)
UPPER_CAMEL_RE = re.compile(r"^[A-Z][A-Za-z0-9+]*$")
CONFLICT_MARKER_RE = re.compile(r"^(<{7}(?: |$)|={7}$|>{7}(?: |$))")
MD_LINK_RE = re.compile(r"(?<!!)\[[^\]]*\]\(([^)]+)\)")
HTML_ANCHOR_RE = re.compile(r"""<a\s+(?:[^>]*?\s)?(?:id|name)=["']([^"']+)["']""", re.IGNORECASE)
HEADING_RE = re.compile(r"^\s{0,3}(#{1,6})\s+(.*)$")
FENCE_RE = re.compile(r"^\s*(`{3,}|~{3,})")
SWIFTLINT_REL_PATH = Path("SourcePackages/artifacts/swiftlintplugins/SwiftLintBinary/SwiftLintBinary.artifactbundle/macos/swiftlint")
ASC_WORKFLOW_REL_PATH = Path(".agents/skills/release-easydict/scripts/asc-workflow.json")
UV_OFFLINE_MARKERS = ("No solution found", "Failed to fetch", "network is disabled", "Could not connect")


def git_output(repo_root: Path, *args: str, check: bool = True) -> subprocess.CompletedProcess[str]:
    return subprocess.run(["git", "--no-optional-locks", "-C", str(repo_root), *args], text=True, capture_output=True, check=check)

def _collect_git_state(repo_root: Path, base_ref: str | None) -> tuple[list[Path], list[Path], set[Path], list[Path], bool, bool]:
    changed, added, touched, untracked = set(), set(), set(), []
    has_working = has_staged = False
    tokens = iter(git_output(repo_root, "status", "--porcelain=v1", "-z", "-uall").stdout.split("\0"))
    for entry in tokens:
        if not entry:
            continue
        xy, path = entry[:2], Path(entry[3:])
        touched.add(path)
        if xy == "??":
            untracked.append(path)
            changed.add(path)
            added.add(path)
            continue
        has_staged, has_working = has_staged or xy[0] != " ", has_working or xy[1] != " "
        if ("R" in xy or "C" in xy) and (orig := next(tokens, None)) is not None:
            touched.add(Path(orig))
        if "D" not in xy:
            changed.add(path)
        if xy[0] == "A":
            added.add(path)
    if base_ref:
        dt = iter(git_output(repo_root, "diff", "--name-status", "-z", f"{base_ref}..HEAD").stdout.split("\0"))
        for code in dt:
            if not code:
                continue
            if code.startswith(("R", "C")):
                if (old_p := next(dt, None)) is None or (new_p := next(dt, None)) is None:
                    break
                touched.update((Path(old_p), Path(new_p)))
                changed.add(Path(new_p))
            elif (rel := next(dt, None)) is not None:
                path = Path(rel)
                touched.add(path)
                if not code.startswith("D"):
                    changed.add(path)
                    if code.startswith("A"):
                        added.add(path)
    return sorted(p for p in changed if (repo_root / p).is_file()), sorted(p for p in added if (repo_root / p).is_file()), touched, untracked, has_working, has_staged


def collect_paths(repo_root: Path, base_ref: str | None) -> tuple[list[Path], list[Path], set[Path]]:
    return _collect_git_state(repo_root, base_ref)[:3]


def check_whitespace_and_conflicts(
    repo_root: Path, base_ref: str | None, *, untracked: list[Path] | None = None, has_working: bool = True, has_staged: bool = True,
) -> tuple[str, list[str]]:
    errors = [
        f"git {lbl} check failed:\n{(res.stdout + res.stderr).strip()}"
        for cond, lbl, args in ((has_working, "unstaged", ("diff", "--check")), (has_staged, "staged", ("diff", "--cached", "--check")), (bool(base_ref), f"diff --check {base_ref} HEAD", ("diff", "--check", base_ref or "", "HEAD")))
        if cond and (res := git_output(repo_root, *args, check=False)).returncode != 0
    ]
    if untracked is None:
        untracked = [Path(r) for r in git_output(repo_root, "ls-files", "--others", "--exclude-standard", "-z").stdout.split("\0") if r]
    for rel in untracked:
        if not (fp := repo_root / rel).is_file() or b"\x00" in (raw := fp.read_bytes())[:8192]:
            continue
        lines = raw.decode("utf-8", errors="replace").splitlines()
        has_angles, is_md = any(l.startswith(("<<<<<<<", ">>>>>>>")) for l in lines), fp.suffix.lower() == ".md"
        for lineno, line in enumerate(lines, 1):
            if CONFLICT_MARKER_RE.match(line) and (not is_md or not line.startswith("=") or has_angles):
                errors.append(f"{rel}:{lineno}: conflict marker detected")
            elif line.endswith((" ", "\t")):
                errors.append(f"{rel}:{lineno}: trailing whitespace in untracked file")
    return ("FAIL" if errors else "PASS"), errors


def check_shell_syntax(repo_root: Path, paths: list[Path]) -> tuple[str, list[str]]:
    if not (targets := [p for p in paths if p.suffix == ".sh"]):
        return "SKIP", []
    errors = [f"{r}: {(res.stderr or res.stdout).strip()}" for r in targets if (res := subprocess.run(["bash", "-n", str(repo_root / r)], text=True, capture_output=True)).returncode != 0]
    return ("FAIL" if errors else "PASS"), errors


def check_python_syntax(repo_root: Path, paths: list[Path]) -> tuple[str, list[str]]:
    if not (targets := [p for p in paths if p.suffix == ".py"]):
        return "SKIP", []
    errors = []
    for rel in targets:
        try:
            compile((repo_root / rel).read_text(encoding="utf-8"), str(rel), "exec")
        except (OSError, SyntaxError, UnicodeDecodeError) as exc:
            errors.append(f"{rel}: {exc}")
    return ("FAIL" if errors else "PASS"), errors


def check_json_and_xcstrings(repo_root: Path, paths: list[Path], base_ref: str | None) -> tuple[str, list[str]]:
    if not (targets := [p for p in paths if p.suffix in {".json", ".xcstrings"}]):
        return "SKIP", []
    errors, parsed_cache = [], {}
    for rel in targets:
        try:
            if not isinstance(parsed := json.loads((repo_root / rel).read_text(encoding="utf-8")), (dict, list)):
                errors.append(f"{rel}: expected JSON object or array")
            elif isinstance(parsed, dict):
                parsed_cache[rel] = parsed
        except (OSError, UnicodeDecodeError, json.JSONDecodeError) as exc:
            errors.append(f"{rel}: invalid JSON ({exc})")
    xcstrings_rel = Path("Easydict/App/Localizable.xcstrings")
    if xcstrings_rel in parsed_cache:
        base_res = git_output(repo_root, "show", f"{base_ref or 'HEAD'}:{xcstrings_rel.as_posix()}", check=False)
        try:
            bd = json.loads(base_res.stdout) if base_res.returncode == 0 and base_res.stdout else {}
            base_keys = set(bd.get("strings", {}).keys()) if isinstance(bd, dict) else set()
        except json.JSONDecodeError:
            base_keys = set()
        errors.extend(f"{xcstrings_rel}: new key {k!r} violates lowercase.snake_case format" for k in sorted(set(parsed_cache[xcstrings_rel].get("strings", {}).keys()) - base_keys) if not NEW_KEY_RE.fullmatch(k))
    return ("FAIL" if errors else "PASS"), errors


def check_added_source_files(repo_root: Path, added_paths: list[Path]) -> tuple[str, list[str]]:
    if not (targets := [p for p in added_paths if p.suffix in {".swift", ".m", ".mm", ".h"} and p.parts and p.parts[0] in {"Easydict", "EasydictTests"}]):
        return "SKIP", []
    errors = [f"{r}: new source/test filename must use UpperCamelCase" for r in targets if not UPPER_CAMEL_RE.match(r.stem)]
    for rel in targets:
        try:
            lines = (repo_root / rel).read_text(encoding="utf-8", errors="replace").splitlines()[:15]
            errors.extend(f"{rel}:{i}: file header must not use an AI/Agent name as author" for i, l in enumerate(lines, 1) if AGENT_AUTHOR_RE.match(l))
        except OSError as exc:
            errors.append(f"{rel}: {exc}")
    return ("FAIL" if errors else "PASS"), errors


def _iter_markdown_lines(md_path: Path):
    in_fence, fence_char = False, ""
    for lineno, line in enumerate(md_path.read_text(encoding="utf-8", errors="replace").splitlines(), 1):
        if m := FENCE_RE.match(line):
            ch = m.group(1)[0]
            if not in_fence:
                in_fence, fence_char = True, ch
            elif ch == fence_char:
                in_fence = False
            continue
        if not in_fence:
            yield lineno, line


def github_slug(heading_text: str) -> str:
    text = re.sub(r"<[^>]+>", "", re.sub(r"!?\[([^\]]*)\]\([^)]*\)", r"\1", re.sub(r"`([^`]*)`", r"\1", heading_text))).strip().lower()
    return "".join("-" if ch == " " else ch for ch in text if ch in {" ", "-", "_"} or unicodedata.category(ch)[0] in {"L", "N"})


def extract_markdown_anchors(md_path: Path) -> set[str]:
    anchors, counts = set(), {}
    for _, line in _iter_markdown_lines(md_path):
        anchors.update(HTML_ANCHOR_RE.findall(line))
        if (m := HEADING_RE.match(line)) and (slug := github_slug(m.group(2))):
            seen = counts.get(slug, 0)
            counts[slug] = seen + 1
            anchors.add(slug if seen == 0 else f"{slug}-{seen}")
    return anchors


def check_markdown_links(repo_root: Path, paths: list[Path]) -> tuple[str, list[str]]:
    if not (targets := [p for p in paths if p.suffix.lower() == ".md"]):
        return "SKIP", []
    errors, anchor_cache, resolved_root = [], {}, repo_root.resolve()
    for rel in targets:
        md_file = (repo_root / rel).resolve()
        for lineno, raw_line in _iter_markdown_lines(md_file):
            for match in MD_LINK_RE.finditer(re.sub(r"`[^`]*`", "", raw_line)):
                if not (target := match.group(1).strip()):
                    continue
                target = target[1:target.index(">")].strip() if target.startswith("<") and ">" in target else target.split()[0]
                if target.startswith(("http://", "https://", "mailto:", "conversation://", "file://")):
                    continue
                path_part, _, fragment = target.partition("#")
                dest = (md_file.parent / unquote(path_part)).resolve() if path_part else md_file
                if path_part and not dest.is_relative_to(resolved_root):
                    errors.append(f"{rel}:{lineno}: link escapes repository root: {target}")
                    continue
                if path_part and not dest.exists():
                    errors.append(f"{rel}:{lineno}: broken relative link: {target}")
                    continue
                if fragment and dest.is_file() and dest.suffix.lower() == ".md" and unquote(fragment).lower() not in anchor_cache.setdefault(dest, {a.lower() for a in extract_markdown_anchors(dest)}):
                    errors.append(f"{rel}:{lineno}: missing anchor #{fragment} in {dest.relative_to(resolved_root)}")
    return ("FAIL" if errors else "PASS"), errors


def _checkout_dir_name(repo_root: Path) -> str:
    resolved = str(repo_root.resolve())
    home = (os.environ.get("HOME") or str(Path.home())).rstrip("/") + "/"
    slug = (resolved[len(home):] if resolved.startswith(home) else resolved.lstrip("/")).lstrip(".")
    return f"{re.sub(r'[^A-Za-z0-9._-]', '_', slug)[:64]}-{hashlib.sha256(os.fsencode(resolved)).hexdigest()[:12]}"


def find_swiftlint_binary(repo_root: Path) -> Path | None:
    if (env_bin := os.environ.get("SWIFTLINT_BIN")) and (p := Path(env_bin)).is_file() and os.access(p, os.X_OK):
        return p
    current_dd = Path(os.environ.get("EASYDICT_AGENT_DERIVED_DATA_PATH") or (Path.home() / "Library/Developer/Xcode/DerivedData/Easydict-Agent" / _checkout_dir_name(repo_root)))
    if (wt_bin := current_dd / SWIFTLINT_REL_PATH).is_file() and os.access(wt_bin, os.X_OK):
        return wt_bin
    if which_bin := shutil.which("swiftlint"):
        return Path(which_bin)
    derived = Path.home() / "Library/Developer/Xcode/DerivedData"
    candidates = [p for pat in (f"Easydict-Agent/*/{SWIFTLINT_REL_PATH}", f"Easydict*/{SWIFTLINT_REL_PATH}") for p in derived.glob(pat) if p.is_file() and os.access(p, os.X_OK)] if derived.is_dir() else []
    return max(candidates, key=lambda p: p.stat().st_mtime) if candidates else None


def check_swiftlint(repo_root: Path, skip_swiftlint: bool, changed_paths: list[Path] | None = None, touched_paths: set[Path] | None = None) -> tuple[str, list[str]]:
    if skip_swiftlint:
        return "SKIP", []
    if (binary := find_swiftlint_binary(repo_root)) is None:
        return "SKIP", ["swiftlint binary not found in PATH or Easydict DerivedData"]
    cmd = [str(binary), "lint", "--strict", "--quiet"]
    swift_targets = [p for p in (changed_paths or ()) if p.suffix == ".swift" and (p.parts[0] in {"Easydict", "EasydictTests"} or p.as_posix() in {"BuildTools/Package.swift", "BuildTools/Empty.swift"})]
    if swift_targets and Path(".swiftlint.yml") not in (touched_paths or ()):
        cmd.extend(["--", *(p.as_posix() for p in swift_targets)])
    res = subprocess.run(cmd, cwd=repo_root, text=True, capture_output=True)
    return ("PASS", []) if res.returncode == 0 else ("FAIL", [(res.stdout + res.stderr).strip()])


def check_project_skill_tests(repo_root: Path, touched_paths: set[Path], skip_skill_tests: bool) -> tuple[str, list[str]]:
    if skip_skill_tests:
        return "SKIP", []
    touch_inbox = any(p.parts[:3] == (".agents", "skills", "maintainer-inbox") for p in touched_paths)
    touch_release = any(p.parts[:3] == (".agents", "skills", "release-easydict") for p in touched_paths)
    touch_submit_issue = any(p.parts[:3] == (".agents", "skills", "submit-issue") for p in touched_paths)
    if not touch_inbox and not touch_release and not touch_submit_issue:
        return "SKIP", []
    errors, notes, ran_any = [], [], False
    if touch_inbox:
        ran_any = True
        if (res := subprocess.run([sys.executable, "-B", "-m", "unittest", "discover", "-s", ".agents/skills/maintainer-inbox/tests"], cwd=repo_root, text=True, capture_output=True)).returncode != 0:
            errors.append(f"maintainer-inbox tests failed:\n{(res.stdout + res.stderr).strip()}")
    if touch_submit_issue:
        ran_any = True
        if (res := subprocess.run([sys.executable, "-B", "-m", "unittest", "discover", "-s", ".agents/skills/submit-issue/tests"], cwd=repo_root, text=True, capture_output=True)).returncode != 0:
            errors.append(f"submit-issue tests failed:\n{(res.stdout + res.stderr).strip()}")
    if touch_release:
        if ASC_WORKFLOW_REL_PATH in touched_paths and (repo_root / ASC_WORKFLOW_REL_PATH).is_file():
            if asc_bin := shutil.which("asc"):
                ran_any = True
                if (ar := subprocess.run([asc_bin, "workflow", "validate", "--file", ASC_WORKFLOW_REL_PATH.as_posix()], cwd=repo_root, text=True, capture_output=True)).returncode != 0:
                    errors.append(f"asc workflow validate failed:\n{(ar.stdout + ar.stderr).strip()}")
            else:
                notes.append("asc workflow validate skipped: asc CLI not found in PATH")
        try:
            has_md = importlib.metadata.version("Markdown") == "3.8.1"
        except importlib.metadata.PackageNotFoundError:
            has_md = False
        uv_bin = None if has_md else shutil.which("uv")
        cmd = [sys.executable, "-B", ".agents/skills/release-easydict/tests/run_fast.py"] if has_md else ([uv_bin, "run", "--with", "Markdown==3.8.1", "python3", "-B", ".agents/skills/release-easydict/tests/run_fast.py"] if uv_bin else None)
        if not cmd:
            notes.append("release-easydict tests skipped: Markdown==3.8.1 and uv not found (install .agents/skills/release-easydict/scripts/requirements.txt)")
        else:
            res = subprocess.run(cmd, cwd=repo_root, text=True, capture_output=True)
            combined = (res.stdout + res.stderr).strip()
            if res.returncode == 0:
                ran_any = True
            elif uv_bin and "Ran " not in combined and any(m in combined for m in UV_OFFLINE_MARKERS):
                notes.append("release-easydict tests skipped: uv could not fetch Markdown==3.8.1 offline")
            else:
                ran_any = True
                errors.append(f"release-easydict tests failed:\n{combined}")
    return ("FAIL", errors + notes) if errors else (("SKIP", notes) if not ran_any and notes else ("PASS", notes))


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Run deterministic preflight checks for Easydict.")
    parser.add_argument("--base", help="Base Git ref to include committed changes (<base>..HEAD).")
    parser.add_argument("--skip-swiftlint", action="store_true", help="Skip SwiftLint strict check.")
    parser.add_argument("--skip-skill-tests", action="store_true", help="Skip project skill test suites.")
    args = parser.parse_args(argv)
    repo_root = Path(__file__).resolve().parents[2]
    changed, added, touched, untracked, has_working, has_staged = _collect_git_state(repo_root, args.base)
    specs = [
        ("whitespace_conflicts", check_whitespace_and_conflicts, (repo_root, args.base), {"untracked": untracked, "has_working": has_working, "has_staged": has_staged}),
        ("shell_syntax", check_shell_syntax, (repo_root, changed), {}),
        ("python_syntax", check_python_syntax, (repo_root, changed), {}),
        ("json_xcstrings", check_json_and_xcstrings, (repo_root, changed, args.base), {}),
        ("added_source_files", check_added_source_files, (repo_root, added), {}),
        ("markdown_links", check_markdown_links, (repo_root, changed), {}),
        ("skill_tests", check_project_skill_tests, (repo_root, touched, args.skip_skill_tests), {}),
        ("swiftlint", check_swiftlint, (repo_root, args.skip_swiftlint, changed, touched), {}),
    ]
    with ThreadPoolExecutor(max_workers=len(specs)) as pool:
        results = [(n, *f.result()) for n, f in [(n, pool.submit(fn, *fa, **fk)) for n, fn, fa, fk in specs]]
    for name, status, details in results:
        print(f"[{status}] {name}")
        for line in (l for item in details for l in item.splitlines()):
            print(f"  {line}")
    return 1 if any(s == "FAIL" for _, s, _ in results) else 0


if __name__ == "__main__":
    sys.exit(main())
