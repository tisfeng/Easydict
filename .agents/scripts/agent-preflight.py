#!/usr/bin/env python3
"""Run deterministic preflight checks for Easydict agent changes."""

from __future__ import annotations

import argparse, json, os, re, shutil, subprocess, sys, unicodedata
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from urllib.parse import unquote

_PH = r"%(?:\d+\$)?(?:@|lld|ld|d|u|f|\.\d+f)"
_KEY_SEGMENT = r"[a-z][a-z0-9]*(?:_[a-z0-9]+)*"
LOCALIZATION_KEY_RE = re.compile(rf"{_KEY_SEGMENT}(?:\.{_KEY_SEGMENT})+(?: {_PH}(?: ?{_PH})*)?")
UPPER_CAMEL_RE = re.compile(r"^[A-Z][A-Za-z0-9+]*$")
CONFLICT_MARKER_RE = re.compile(r"^(<{7}(?: |$)|={7}$|>{7}(?: |$))")
MD_LINK_RE = re.compile(r"(?<!!)\[[^\]]*\]\(([^)]+)\)")
HTML_ANCHOR_RE = re.compile(r"""<a\s+(?:[^>]*?\s)?(?:id|name)=["']([^"']+)["']""", re.IGNORECASE)
HEADING_RE = re.compile(r"^\s{0,3}(#{1,6})\s+(.*)$")
FENCE_RE = re.compile(r"^\s*(`{3,}|~{3,})")
HUNK_HEADER_RE = re.compile(r"^@@ -\d+(?:,\d+)? \+(\d+)(?:,\d+)? @@")
SOURCE_EXTS = {".swift", ".m", ".mm", ".h"}
TEMP_TEST_FILENAME_RE = re.compile(r"(?:Temp|Temporary)Tests\.swift$")
TEMP_TEST_MARKER_RE = re.compile(r"(?:Temp|Temporary)Tests\b|TEMPORARY TEST")
COMMENT_LINE_RE = re.compile(r"^\s*(?://|/\*|\*)")
PROD_TEST_IMPORT_RE = re.compile(
    r'^\s*(?:@testable\s+)?import\s+(?:XCTest|Testing)\b|^\s*#(?:import|include)\s+[<"](?:XCTest|Testing)/'
)
PROD_TEST_ENV_RE = re.compile(r"\bXCTestConfigurationFilePath\b")
TEST_SWIZZLE_RE = re.compile(
    r"\b(?:objc_allocateClassPair|object_setClass|method_exchangeImplementations|class_replaceMethod|imp_implementationWithBlock)\b"
)
TEST_URLPROTOCOL_RE = re.compile(r":\s*URLProtocol\b|\.protocolClasses\s*=")
TEST_LOCAL_SERVER_RE = re.compile(r"\b(?:http\.server|BaseHTTPRequestHandler|HTTPServer)\b")
PBXPROJ_TEST_ENTRY_RE = re.compile(r"[A-Za-z0-9_+]+Tests\.(?:swift|m|mm)\b")
SWIFTLINT_REL_PATH = Path("SourcePackages/artifacts/swiftlintplugins/SwiftLintBinary/SwiftLintBinary.artifactbundle/macos/swiftlint")
PBXPROJ_REL_PATH = Path("Easydict.xcodeproj/project.pbxproj")
DEBUG_XCCONFIG_REL_PATH = Path("Easydict-debug.xcconfig")
DEBUG_SIGNING_ALLOWED = {
    "DEVELOPMENT_TEAM": {"$(DEVELOPMENT_TEAM)"},
    "CODE_SIGN_STYLE": {"$CODE_SIGN_STYLE", "$(CODE_SIGN_STYLE)"},
    "CODE_SIGN_IDENTITY": {"$CODE_SIGN_IDENTITY", "$(CODE_SIGN_IDENTITY)"},
}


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


APP_CATALOGS = {Path("Easydict/App/Localizable.xcstrings"), Path("Easydict/App/InfoPlist.xcstrings")}
APP_INFO_PLISTS = (Path("Easydict/App/Info.plist"), Path("Easydict/App/Info-debug.plist"))


def extract_info_plist_localizable_keys(plist: dict) -> set[str]:
    keys: set[str] = set()
    if not isinstance(plist, dict):
        return keys
    for key, value in plist.items():
        if (
            isinstance(key, str)
            and key.startswith("NS")
            and key.endswith("UsageDescription")
            and isinstance(value, str)
            and value.strip()
        ):
            keys.add(key)
    for doc_type in plist.get("CFBundleDocumentTypes") or ():
        if isinstance(doc_type, dict):
            name = doc_type.get("CFBundleTypeName")
            if isinstance(name, str) and name.strip():
                keys.add(name)
    for ut_key in ("UTImportedTypeDeclarations", "UTExportedTypeDeclarations"):
        for ut_decl in plist.get(ut_key) or ():
            if isinstance(ut_decl, dict):
                desc = ut_decl.get("UTTypeDescription")
                if isinstance(desc, str) and desc.strip():
                    keys.add(desc)
    return keys


def info_plist_xcstrings_errors(
    plist_rel: Path,
    plist: dict,
    catalog_rel: Path,
    catalog: dict,
) -> list[str]:
    strings = catalog.get("strings") if isinstance(catalog, dict) else None
    if not isinstance(strings, dict):
        return [f"{catalog_rel}: missing strings dictionary while verifying {plist_rel}"]
    errors: list[str] = []
    for key in sorted(extract_info_plist_localizable_keys(plist)):
        entry = strings.get(key)
        if not isinstance(entry, dict):
            errors.append(f"{catalog_rel}: missing key {key!r} required by {plist_rel}")
            continue
        localizations = entry.get("localizations")
        if not isinstance(localizations, dict) or not localizations:
            errors.append(f"{catalog_rel}: key {key!r} required by {plist_rel} has empty localizations")
    return errors


def catalog_errors(rel: Path, catalog: dict, regions: set[str]) -> list[str]:
    strings = catalog.get("strings") if isinstance(catalog, dict) else None
    if not isinstance(strings, dict) or not strings or catalog.get("sourceLanguage") not in regions:
        return [f"{rel}: expected nonempty strings and a project source language"]
    errors = []
    for key, entry in strings.items():
        label = f"{rel}: {key!r}"
        if rel.stem == "Localizable" and not LOCALIZATION_KEY_RE.fullmatch(key):
            errors.append(f"{label} must use dot-separated lower_snake_case, e.g. common.cancel")
        if not isinstance(entry, dict):
            errors.append(f"{label}: invalid entry")
            continue
        if entry.get("shouldTranslate") is False:
            continue
        localizations = entry.get("localizations")
        if not isinstance(localizations, dict):
            errors.append(f"{label}: missing localizations")
            continue
        for language in sorted(regions):
            translation = localizations.get(language)
            unit = translation.get("stringUnit") if isinstance(translation, dict) else None
            if not isinstance(unit, dict):
                errors.append(f"{label} [{language}]: missing stringUnit")
                continue
            value = unit.get("value")
            if not isinstance(value, str) or not value.strip():
                errors.append(f"{label} [{language}]: empty translation")
            # Xcode extracts the original Info.plist values with state "new".
            extracted = (rel.stem == "InfoPlist" and language == catalog["sourceLanguage"]
                         and entry.get("extractionState") == "extracted_with_value")
            state = unit.get("state")
            if state != "translated" and not (extracted and state == "new"):
                errors.append(f"{label} [{language}]: expected translated, got {state!r}")
    return errors


def check_json_and_xcstrings(repo_root: Path, paths: list[Path]) -> tuple[str, list[str]]:
    targets = APP_CATALOGS.union(p for p in paths if p.suffix in {".json", ".xcstrings"})
    try:
        raw = subprocess.check_output(["plutil", "-convert", "json", "-o", "-", "--", repo_root / PBXPROJ_REL_PATH])
        project = json.loads(raw)
        regions = set(project["objects"][project["rootObject"]]["knownRegions"]) - {"Base"}
    except (OSError, subprocess.CalledProcessError, ValueError, KeyError, TypeError) as exc:
        return "FAIL", [f"{PBXPROJ_REL_PATH}: cannot read knownRegions ({exc})"]
    errors = []
    info_plist_catalog_rel = Path("Easydict/App/InfoPlist.xcstrings")
    parsed_info_plist_catalog: dict | None = None
    for rel in sorted(targets):
        try:
            parsed = json.loads((repo_root / rel).read_text(encoding="utf-8"))
        except (OSError, UnicodeDecodeError, json.JSONDecodeError) as exc:
            errors.append(f"{rel}: invalid JSON ({exc})")
            continue
        if rel in APP_CATALOGS:
            errors.extend(catalog_errors(rel, parsed, regions))
            if rel == info_plist_catalog_rel and isinstance(parsed, dict):
                parsed_info_plist_catalog = parsed
        elif not isinstance(parsed, (dict, list)):
            errors.append(f"{rel}: expected JSON object or array")
    should_check_plists = parsed_info_plist_catalog is not None and (
        info_plist_catalog_rel in targets or any(p in APP_INFO_PLISTS for p in paths)
    )
    if should_check_plists:
        for plist_rel in APP_INFO_PLISTS:
            plist_path = repo_root / plist_rel
            if not plist_path.is_file():
                continue
            try:
                raw_plist = subprocess.check_output(["plutil", "-convert", "json", "-o", "-", "--", plist_path])
                parsed_plist = json.loads(raw_plist)
            except (OSError, subprocess.CalledProcessError, ValueError) as exc:
                errors.append(f"{plist_rel}: cannot parse plist ({exc})")
                continue
            errors.extend(info_plist_xcstrings_errors(plist_rel, parsed_plist, info_plist_catalog_rel, parsed_info_plist_catalog))
    return ("FAIL" if errors else "PASS"), errors


def check_added_source_files(repo_root: Path, added_paths: list[Path]) -> tuple[str, list[str]]:
    if not (targets := [p for p in added_paths if p.suffix in {".swift", ".m", ".mm", ".h"} and p.parts and p.parts[0] in {"Easydict", "EasydictCLI", "EasydictTests"}]):
        return "SKIP", []
    errors = [f"{r}: new source/test filename must use UpperCamelCase" for r in targets if not UPPER_CAMEL_RE.match(r.stem)]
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


def check_pr_templates(repo_root: Path) -> tuple[str, list[str]]:
    def headings(path: Path) -> list[str]:
        text = "\n".join(line for _, line in _iter_markdown_lines(path))
        visible = re.sub(r"<!--.*?(?:-->|\Z)", "", text, flags=re.DOTALL)
        return [m[2].strip() for line in visible.splitlines()
                if (m := HEADING_RE.match(line)) and m[1] == "##"]

    try:
        expected = headings(repo_root / ".agents/skills/submit-pr/assets/pull_request_template.md")
        actual = headings(repo_root / ".github/pull_request_template.md")
    except OSError as error:
        return "FAIL", [str(error)]
    if not expected or actual != expected:
        return "FAIL", ["请同步 .github/pull_request_template.md 的二级标题及顺序。",
                        f"submit-pr: {expected}", f"GitHub: {actual}"]
    return "PASS", []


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
        # The optional importer resolves this template against the selected app revision.
        if rel == Path("website/scripts/contributing.en.md"):
            continue
        md_file = (repo_root / rel).resolve()
        for lineno, raw_line in _iter_markdown_lines(md_file):
            for match in MD_LINK_RE.finditer(re.sub(r"`[^`]*`", "", raw_line)):
                if not (target := match.group(1).strip()):
                    continue
                target = target[1:target.index(">")].strip() if target.startswith("<") and ">" in target else target.split()[0]
                if target.startswith(("http://", "https://", "mailto:", "conversation://", "file://")):
                    continue
                # Astro resolves site routes. check-links.py validates the built HTML and anchors.
                if rel.is_relative_to("website/src/docs-content") and target.startswith("/"):
                    continue
                path_part, _, fragment = target.partition("#")
                dest = (md_file.parent / unquote(path_part)).resolve() if path_part else md_file
                if path_part and not dest.is_relative_to(resolved_root):
                    errors.append(f"{rel}:{lineno}: link escapes repository root: {target}")
                    continue
                if path_part and not dest.exists():
                    errors.append(f"{rel}:{lineno}: broken relative link: {target}")
                    continue
                if not fragment or not dest.is_file() or dest.suffix.lower() != ".md":
                    continue
                if dest not in anchor_cache:
                    anchor_cache[dest] = {a.lower() for a in extract_markdown_anchors(dest)}
                if unquote(fragment).lower() not in anchor_cache[dest]:
                    errors.append(f"{rel}:{lineno}: missing anchor #{fragment} in {dest.relative_to(resolved_root)}")
    return ("FAIL" if errors else "PASS"), errors


def find_swiftlint_binary(repo_root: Path) -> Path | None:
    if (env_bin := os.environ.get("SWIFTLINT_BIN")) and (p := Path(env_bin)).is_file() and os.access(p, os.X_OK):
        return p
    if override := os.environ.get("EASYDICT_AGENT_DERIVED_DATA_PATH"):
        current_dd = Path(override)
    else:
        from xcode_packages import checkout_dir_name

        current_dd = Path.home() / "Library/Developer/Xcode/DerivedData/Easydict-Agent" / checkout_dir_name(repo_root)
    if (wt_bin := current_dd / SWIFTLINT_REL_PATH).is_file() and os.access(wt_bin, os.X_OK):
        return wt_bin
    if which_bin := shutil.which("swiftlint"):
        return Path(which_bin)
    derived = Path.home() / "Library/Developer/Xcode/DerivedData"
    candidates = [p for pat in (f"Easydict-Agent/*/{SWIFTLINT_REL_PATH}", f"Easydict*/{SWIFTLINT_REL_PATH}") for p in derived.glob(pat) if p.is_file() and os.access(p, os.X_OK)] if derived.is_dir() else []
    return max(candidates, key=lambda p: p.stat().st_mtime) if candidates else None


def _parse_diff_added_lines(diff_text: str) -> list[tuple[Path, int, str]]:
    items: list[tuple[Path, int, str]] = []
    current_path: Path | None = None
    next_lineno = 0
    for line in diff_text.splitlines():
        if line.startswith("+++ "):
            target = line[4:]
            current_path = Path(target[2:]) if target.startswith("b/") else None
            next_lineno = 0
            continue
        if line.startswith("@@ "):
            if match := HUNK_HEADER_RE.match(line):
                next_lineno = int(match.group(1))
            continue
        if current_path is None or next_lineno <= 0:
            continue
        if line.startswith("+") and not line.startswith("+++"):
            items.append((current_path, next_lineno, line[1:]))
            next_lineno += 1
        elif not line.startswith("-"):
            next_lineno += 1
    return items


def _collect_added_lines(
    repo_root: Path,
    base_ref: str | None,
    untracked: list[Path],
    has_staged: bool,
) -> list[tuple[Path, int, str]]:
    items: list[tuple[Path, int, str]] = []
    seen: set[tuple[Path, int, str]] = set()

    def extend_from_diff(args: tuple[str, ...]) -> None:
        res = git_output(repo_root, *args, check=False)
        if res.returncode != 0:
            return
        for entry in _parse_diff_added_lines(res.stdout):
            if entry not in seen:
                seen.add(entry)
                items.append(entry)

    has_head = git_output(repo_root, "rev-parse", "--verify", "HEAD", check=False).returncode == 0
    if base_ref:
        extend_from_diff(("diff", "--no-color", "--no-ext-diff", "-U0", base_ref))
    elif has_head:
        extend_from_diff(("diff", "--no-color", "--no-ext-diff", "-U0", "HEAD"))
    if has_staged:
        if base_ref:
            extend_from_diff(("diff", "--cached", "--no-color", "--no-ext-diff", "-U0", base_ref))
        else:
            extend_from_diff(("diff", "--cached", "--no-color", "--no-ext-diff", "-U0"))

    for rel in untracked:
        fp = repo_root / rel
        if not fp.is_file():
            continue
        raw = fp.read_bytes()
        if b"\x00" in raw[:8192]:
            continue
        for lineno, line in enumerate(raw.decode("utf-8", errors="replace").splitlines(), 1):
            entry = (rel, lineno, line)
            if entry not in seen:
                seen.add(entry)
                items.append(entry)
    return items


def _is_swiftlint_target(path: Path) -> bool:
    return path.suffix == ".swift" and bool(path.parts) and (
        path.parts[0] in {"Easydict", "EasydictCLI", "EasydictTests"}
        or path.as_posix() in {"BuildTools/Package.swift", "BuildTools/Empty.swift"}
    )


def check_swiftlint(repo_root: Path, skip_swiftlint: bool, changed_paths: list[Path] | None = None, touched_paths: set[Path] | None = None) -> tuple[str, list[str]]:
    touched = touched_paths or set()
    swift_targets = [p for p in (changed_paths or ()) if _is_swiftlint_target(p)]
    has_swiftlint_config = any(p.name == ".swiftlint.yml" for p in touched)
    needs_swiftlint = (
        bool(swift_targets)
        or any(_is_swiftlint_target(p) for p in touched)
        or has_swiftlint_config
        or Path("Easydict.xcodeproj/project.pbxproj") in touched
    )
    if not needs_swiftlint or skip_swiftlint:
        return "SKIP", []
    if (binary := find_swiftlint_binary(repo_root)) is None:
        return "FAIL", ["swiftlint binary not found in PATH or Easydict DerivedData (required for Swift/project changes)"]
    cmd = [str(binary), "lint", "--strict", "--quiet"]
    if swift_targets and not has_swiftlint_config:
        cmd.extend(["--", *(p.as_posix() for p in swift_targets)])
    res = subprocess.run(cmd, cwd=repo_root, text=True, capture_output=True)
    return ("PASS", []) if res.returncode == 0 else ("FAIL", [(res.stdout + res.stderr).strip()])


def check_test_policy(
    repo_root: Path,
    base_ref: str | None,
    added_paths: list[Path],
    touched_paths: set[Path],
    untracked: list[Path],
    has_staged: bool,
) -> tuple[str, list[str]]:
    added_lines = _collect_added_lines(repo_root, base_ref, untracked, has_staged)
    if not touched_paths and not added_paths and not added_lines:
        return "SKIP", []

    errors: list[str] = []
    seen_errors: set[str] = set()
    pbxproj_path = Path("Easydict.xcodeproj/project.pbxproj")

    def add_error(msg: str) -> None:
        if msg not in seen_errors:
            seen_errors.add(msg)
            errors.append(msg)

    for rel in sorted({*added_paths, *(p for p, _, _ in added_lines)}):
        if TEMP_TEST_FILENAME_RE.search(rel.name):
            add_error(f"{rel}: temporary test file must be removed before delivery")

    touched_test_files: set[str] = {
        p.as_posix()
        for p in touched_paths
        if p.parts and p.parts[0] == "EasydictTests" and p.suffix in SOURCE_EXTS and (repo_root / p).is_file()
    }

    for rel, lineno, line in added_lines:
        if not rel.parts:
            continue
        top = rel.parts[0]
        is_source = rel.suffix in SOURCE_EXTS
        is_temp_marker_scope = (
            top == "EasydictTests" or rel == pbxproj_path or rel.suffix == ".xctestplan"
        )
        if is_temp_marker_scope and TEMP_TEST_MARKER_RE.search(line):
            add_error(f"{rel}:{lineno}: temporary test marker or reference must be removed before delivery")
        if rel == pbxproj_path and PBXPROJ_TEST_ENTRY_RE.search(line):
            touched_test_files.add(rel.as_posix())
        if not is_source or COMMENT_LINE_RE.match(line):
            continue
        if top == "Easydict":
            if PROD_TEST_IMPORT_RE.search(line):
                add_error(f"{rel}:{lineno}: production code must not import test frameworks")
            if PROD_TEST_ENV_RE.search(line):
                add_error(f"{rel}:{lineno}: production code must not branch on XCTestConfigurationFilePath")
        elif top == "EasydictTests":
            if TEST_SWIZZLE_RE.search(line):
                add_error(f"{rel}:{lineno}: test code must not add Objective-C runtime swizzling or dynamic class replacement")
            if TEST_URLPROTOCOL_RE.search(line):
                add_error(f"{rel}:{lineno}: test code must not add custom URLProtocol network interceptors")
            if TEST_LOCAL_SERVER_RE.search(line):
                add_error(f"{rel}:{lineno}: test code must not add embedded local HTTP server fixtures")

    if errors:
        return "FAIL", errors
    if touched_test_files:
        files_list = ", ".join(sorted(touched_test_files))
        return "PASS", [f"review reminder: test changes detected ({files_list}) — verify long-term test admission"]
    return "PASS", []


def _validate_pbxproj_debug_signing(raw_bytes: bytes, label: str) -> list[str]:
    res = subprocess.run(["plutil", "-convert", "json", "-o", "-", "--", "-"], input=raw_bytes, capture_output=True)
    if res.returncode != 0:
        return [f"{label}: plutil failed ({(res.stderr or res.stdout).decode('utf-8', errors='replace').strip()})"]
    try:
        objects = json.loads(res.stdout).get("objects")
    except (UnicodeDecodeError, json.JSONDecodeError, AttributeError) as exc:
        return [f"{label}: invalid plist JSON ({exc})"]
    if not isinstance(objects, dict):
        return [f"{label}: missing objects dictionary"]
    errors: list[str] = []
    debug_count = 0
    for cfg_id, obj in sorted(objects.items()):
        if not isinstance(obj, dict) or obj.get("isa") != "XCBuildConfiguration" or obj.get("name") != "Debug":
            continue
        debug_count += 1
        settings = obj.get("buildSettings")
        if not isinstance(settings, dict):
            errors.append(f"{label}: Debug {cfg_id} missing buildSettings")
            continue
        for key, value in sorted(settings.items()):
            if key in DEBUG_SIGNING_ALLOWED and (not isinstance(value, str) or value not in DEBUG_SIGNING_ALLOWED[key]):
                errors.append(
                    f"{label}: Debug {cfg_id}: {key} = {value!r} forbidden (omit or use {' / '.join(sorted(DEBUG_SIGNING_ALLOWED[key]))})"
                )
            elif any(key.startswith(f"{base}[") for base in DEBUG_SIGNING_ALLOWED):
                errors.append(f"{label}: Debug {cfg_id}: conditional {key} = {value!r} forbidden")
    return errors if debug_count else [f"{label}: no Debug XCBuildConfiguration found"]


def _validate_debug_xcconfig(raw_bytes: bytes, label: str) -> list[str]:
    decls: list[tuple[str, str]] = []
    includes: list[str] = []
    after_include = False
    for raw_line in raw_bytes.decode("utf-8", errors="replace").splitlines():
        line = raw_line.split("//", 1)[0].strip()
        if not line:
            continue
        if line.startswith("#include"):
            includes.append(line)
        elif "=" in line:
            key, val = (part.strip() for part in line.split("=", 1))
            if key in DEBUG_SIGNING_ALLOWED or any(key.startswith(f"{base}[") for base in DEBUG_SIGNING_ALLOWED):
                decls.append((key, val))
                after_include = after_include or bool(includes)
    expected = [("CODE_SIGN_IDENTITY", "-"), ("CODE_SIGN_STYLE", "Manual"), ("DEVELOPMENT_TEAM", "")]
    errors: list[str] = []
    if sorted(decls) != expected:
        errors.append(f"{label}: Debug signing defaults must be {expected!r}, got {decls!r}")
    if includes != ['#include? "Easydict-debug.local.xcconfig"'] or after_include:
        errors.append(f'{label}: must end with \'#include? "Easydict-debug.local.xcconfig"\' after signing defaults')
    return errors


def check_debug_signing(repo_root: Path) -> tuple[str, list[str]]:
    errors: list[str] = []
    for rel, validator in ((PBXPROJ_REL_PATH, _validate_pbxproj_debug_signing), (DEBUG_XCCONFIG_REL_PATH, _validate_debug_xcconfig)):
        rel_str = rel.as_posix()
        fp = repo_root / rel
        wt_bytes = fp.read_bytes() if fp.is_file() else None
        if wt_bytes is None:
            errors.append(f"{rel_str}: missing file")
        else:
            errors.extend(validator(wt_bytes, rel_str))
        staged = subprocess.run(["git", "--no-optional-locks", "-C", str(repo_root), "cat-file", "-p", f":{rel_str}"], capture_output=True)
        if staged.returncode != 0:
            errors.append(f"{rel_str} (staged): missing or unreadable in Git index")
        elif staged.stdout != wt_bytes:
            errors.extend(validator(staged.stdout, f"{rel_str} (staged)"))
    return ("FAIL" if errors else "PASS"), errors


def check_project_skill_tests(repo_root: Path, touched_paths: set[Path], skip_skill_tests: bool) -> tuple[str, list[str]]:
    if skip_skill_tests:
        return "SKIP", []

    skills_root = Path(".agents/skills")
    selected = [
        name for name in ("maintainer-inbox", "submit-issue", "release-easydict")
        if any(path.is_relative_to(skills_root / name) for path in touched_paths)
    ]
    if not selected:
        return "SKIP", []

    errors = []
    for name in selected:
        suite = skills_root / name / "tests"
        res = subprocess.run(
            [sys.executable, "-B", "-m", "unittest", "discover", "-s", suite.as_posix()],
            cwd=repo_root, text=True, capture_output=True,
        )
        if res.returncode != 0:
            errors.append(f"{name} tests failed:\n{(res.stdout + res.stderr).strip()}")
    return ("FAIL", errors) if errors else ("PASS", [])


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Run deterministic preflight checks for Easydict.")
    parser.add_argument("--base", help="Base Git ref to include committed changes (<base>..HEAD).")
    parser.add_argument("--skip-swiftlint", action="store_true", help="Skip SwiftLint strict check.")
    parser.add_argument("--skip-skill-tests", action="store_true", help="Skip project skill test suites.")
    parser.add_argument("--only", choices=("debug_signing", "json_xcstrings"), help="Run only the specified check.")
    args = parser.parse_args(argv)
    repo_root = Path(__file__).resolve().parents[2]
    if args.only == "json_xcstrings":
        specs = [("json_xcstrings", check_json_and_xcstrings, (repo_root, []), {})]
    elif args.only == "debug_signing":
        specs = [("debug_signing", check_debug_signing, (repo_root,), {})]
    else:
        changed, added, touched, untracked, has_working, has_staged = _collect_git_state(repo_root, args.base)
        specs = [
            ("whitespace_conflicts", check_whitespace_and_conflicts, (repo_root, args.base), {"untracked": untracked, "has_working": has_working, "has_staged": has_staged}),
            ("shell_syntax", check_shell_syntax, (repo_root, changed), {}),
            ("python_syntax", check_python_syntax, (repo_root, changed), {}),
            ("json_xcstrings", check_json_and_xcstrings, (repo_root, changed), {}),
            ("added_source_files", check_added_source_files, (repo_root, added), {}),
            ("markdown_links", check_markdown_links, (repo_root, changed), {}),
            ("pr_templates", check_pr_templates, (repo_root,), {}),
            ("debug_signing", check_debug_signing, (repo_root,), {}),
            ("test_policy", check_test_policy, (repo_root, args.base, added, touched, untracked, has_staged), {}),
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
