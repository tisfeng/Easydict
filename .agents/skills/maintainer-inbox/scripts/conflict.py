"""Validate a reviewed merge tree in an isolated Git repository before publishing."""
import difflib
import json
from pathlib import Path
import re
import subprocess
import tempfile

import inbox as core


def git(*args, **kwargs):
    return subprocess.run(["git", "--no-replace-objects", *args], capture_output=True,
                          timeout=120, check=True, **kwargs).stdout


def combine(left, original, right, path):
    """Enumerate lossless candidates for one diff3 hunk, never whole-file preference."""
    # dev removed adjacent context, while the PR only inserted a declaration or keys.
    if (not right and original.strip() and left.count(original) == 1
            and (left.startswith(original) or left.endswith(original))):
        addition = left.replace(original, b"", 1)
        if path.endswith(".xcstrings") and addition.startswith(b'    "'):
            return (addition,)
        if path.endswith(".swift") and re.fullmatch(
                rb'(?:[ \t]*//[^\n]*\n)*[ \t]*case \w+(?: = "\w+")?\n', addition):
            return (addition,)
    if not left.strip() or not right.strip():
        raise ValueError("Delete/modify conflict")
    if not original:
        return (left + right, right + left)
    if left == right:
        return (left,)
    if path.endswith((".swift", ".m", ".h")) and original.count(b"\n") == 1:
        # A direct receiver.method rename on dev with only argument changes on the PR.
        call = rb"(\s*\w+\.)(\w+)(\([^;{}()\n]*\);?\s*)"
        old, pr, dev = (re.fullmatch(call, x) for x in (original, left, right))
        if (old and pr and dev and old[1] == pr[1] == dev[1] and old[2] == pr[2]
                and old[2] != dev[2] and old[3] == dev[3]):
            return (pr[1] + dev[2] + pr[3],)
    # A rewritten guide can retain the PR's new sentences after the same topic.
    if path.startswith("docs/user-docs/") and path.endswith(".md"):
        delta = list(replacements(original, left))
        if len(delta) == 1 and len(delta[0][0]) == len(delta[0][1]) == 1:
            old_line, new_line = (side[0] for side in delta[0])
            if old_line.startswith(b"- ") and right.endswith(b"\n"):
                for sep in (b". ", "。".encode()):
                    first, _, extra = new_line.partition(sep)
                    if (extra.strip() and len(first) > 12 and old_line.startswith(first)
                            and extra not in right and right.splitlines()[-1].startswith(b"- ")):
                        return (right + b"- " + extra,)
    # Adjacent replacements can share a Git conflict even with disjoint ancestor lines.
    lines = original.splitlines(True)
    if len(lines) > 200 or max(len(left), len(right)) > 32000:
        raise ValueError("Context too large")
    edits = []
    for side in (left, right):
        target = side.splitlines(True)
        for tag, i, j, a, b in difflib.SequenceMatcher(None, lines, target, autojunk=False).get_opcodes():
            if tag == "delete":
                raise ValueError("Deleted context")
            if tag != "equal":
                edits.append((i, j, target[a:b]))
    edits.sort()
    result, cursor = [], 0
    for index, (i, j, added) in enumerate(edits):
        if i < cursor or (index and i == edits[index - 1][0]):
            raise ValueError("Overlapping changes")
        result.extend(lines[cursor:i] + added)
        cursor = j
    return (b"".join(result + lines[cursor:]),)


def check_additions(merged, resolved, path=""):
    marker = rb"^(?:<{7}|>{7}|={7}|\|{7})"
    if re.search(marker, resolved, re.M):
        raise ValueError("Unresolved markers")
    parts = re.split(rb"^<<<<<<< [^\n]+\n(.*?)^\|{7} [^\n]+\n(.*?)^=======\n(.*?)^>>>>>>> [^\n]+\n",
                     merged, flags=re.M | re.S)
    if len(parts) == 1 or any(re.search(marker, part, re.M) for part in parts):
        raise ValueError("Invalid diff3 conflict")
    contextual = False
    remaining = resolved
    for i in range(0, len(parts) - 1, 4):
        prefix, left, original, right = parts[i:i + 4]
        contextual |= bool(original)
        for candidate in combine(left, original, right, path):
            if remaining.startswith(prefix + candidate):
                remaining = remaining[len(prefix) + len(candidate):]
                break
        else:
            raise ValueError("Resolution does not preserve both changes")
    if remaining != parts[-1]:
        raise ValueError("Unexpected edits outside conflict")
    return contextual


def replacements(before, after):
    a, b = before.splitlines(True), after.splitlines(True)
    for tag, i, j, k, l in difflib.SequenceMatcher(None, a, b, autojunk=False).get_opcodes():
        if tag != "equal":
            yield a[i:j], b[k:l]


def catalog_merge(original, proposed, current):
    """Reapply a single new locale to surviving entries without changing dev metadata."""
    def unique(pairs):
        result = dict(pairs)
        if len(result) != len(pairs):
            raise ValueError("Duplicate catalog key")
        return result

    def encode(doc):
        return json.dumps(doc, ensure_ascii=False, indent=2, separators=(",", " : ")).encode()

    old, source, target = [json.loads(data, object_pairs_hook=unique)
                           for data in (original, proposed, current)]
    locales = set()
    count = 0
    for key, entry in source["strings"].items():
        previous = old["strings"][key].get("localizations", {})
        translations = entry.get("localizations", {})
        for language in translations.keys() - previous.keys():
            locales.add(language)
            value = translations.pop(language)
            if key not in target["strings"]:
                continue
            existing = target["strings"][key]["localizations"]
            if language in existing or existing.get("en") != previous.get("en"):
                raise ValueError(f"Translation needs review: {key}")
            existing[language] = value
            target["strings"][key]["localizations"] = dict(sorted(existing.items()))
            count += 1
    if len(locales) != 1 or not count or encode(source) != encode(old):
        raise ValueError("Expected only additional translations")
    return encode(target)


def manual_tree(head, base, tree, ancestor, method):
    """Explicit manual sync only. Never accept arbitrary edits to an auto-merge."""
    args = ("merge-tree", "--write-tree", "--name-only", "--no-messages", "-z", head, base)
    if method == "automatic":
        result = git("-c", "merge.directoryRenames=true", *args)
        if result != tree.encode() + b"\0":
            raise ValueError("Expected exact automatic merge")
        paths = []
    elif method == "catalog":
        path = "Easydict/App/Localizable.xcstrings"
        try:
            git(*args)
        except subprocess.CalledProcessError as exc:
            if exc.returncode != 1 or not re.fullmatch(rb"[0-9a-f]{40}\x00" + re.escape(path.encode()) + rb"\x00", exc.stdout):
                raise ValueError("Expected a single catalog conflict") from exc
            auto = exc.stdout[:40].decode()
        else:
            raise ValueError("No catalog conflict")
        delta = git("diff-tree", "--no-renames", "-r", "-z", auto, tree)
        if not re.fullmatch(rb":100644 100644 [a-f0-9]{40} [a-f0-9]{40} M\x00" + re.escape(path.encode()) + rb"\x00", delta):
            raise ValueError("Unexpected catalog merge delta")
        expected = catalog_merge(*(git("cat-file", "blob", f"{rev}:{path}") for rev in (ancestor, head, base)))
        if git("cat-file", "blob", f"{tree}:{path}") != expected:
            raise ValueError("Catalog differs from reviewed overlay")
        paths = [path]
    else:
        raise ValueError("Unknown manual resolution")
    git("diff", "--check", "--no-ext-diff", base, tree)
    return dict(tree=tree, conflicts=paths, migrations=[], contextual=[], manualResolution=method)


def port_delta(auto, base, tree, conflicts, manifest):
    """Check the reviewed port relative to Git's merge, not the entire upstream diff."""
    if not isinstance(manifest, list) or not manifest or not all(isinstance(p, str) for p in manifest):
        raise ValueError("Expected explicit port paths")
    delta = git("diff-tree", "--no-renames", "-r", "-z", auto, tree).split(b"\0")
    paths = [p.decode() for p in delta[1::2]]
    if sorted(manifest) != sorted(paths) or not set(conflicts).issubset(paths):
        raise ValueError("Port scope changed or conflicts remain")
    for meta, path in zip(delta[::2], paths):
        if not meta.startswith(b":100644 ") or "/." in path:
            raise ValueError(f"Unsafe port: {path}")
        current = git("--literal-pathspecs", "ls-tree", base, "--", path)
        if path == "Easydict.xcodeproj/project.pbxproj" and path in conflicts:
            if not current or git("diff-tree", "-r", base, tree, "--", path):
                raise ValueError("Project changes require separate review")
            continue
        if not path.startswith(("Easydict/", "EasydictTests/", "docs/user-docs/")):
            raise ValueError(f"Unsupported port: {path}")
        if meta.endswith(b" D") and path in conflicts and not current and path.endswith((".m", ".h", ".swift")):
            continue
        if (not meta.startswith(b":100644 100644 ") or not meta.endswith(b" M")
                or not current.startswith(b"100644 blob ")
                or not (path.endswith(".swift") or
                        (path in conflicts and path.endswith((".xcstrings", ".md"))))):
            raise ValueError(f"Unsupported port change: {path}")
        if re.search(rb"^(?:<{7}|>{7}|={7}|\|{7})", git("cat-file", "blob", f"{tree}:{path}"), re.M):
            raise ValueError("Unresolved port markers")
    git("diff", "--check", "--no-ext-diff", base, tree)
    if not git("diff-tree", "-r", "--name-only", base, tree):
        raise ValueError("Port drops the entire PR")
    return dict(tree=tree, conflicts=conflicts, portPaths=paths, contextual=paths, migrations=[])


def validate(head, base, tree, manual=None, *, port_paths=None):
    if not re.fullmatch("[a-f0-9]{40}", tree) or git("cat-file", "-t", tree) != b"tree\n":
        raise ValueError("Expected the reviewed tree SHA")
    ancestor = git("merge-base", "--all", head, base).decode().strip()
    if not re.fullmatch("[a-f0-9]{40}", ancestor):
        raise ValueError("Ambiguous merge base")
    if manual is not None:
        if port_paths is not None:
            raise ValueError("Choose one resolution method")
        return manual_tree(head, base, tree, ancestor, manual)
    try:
        git("-c", "merge.conflictStyle=diff3", "merge-tree", "--write-tree",
            "--name-only", "--no-messages", "-z", head, base)
    except subprocess.CalledProcessError as exc:
        if exc.returncode != 1 or not exc.stdout.endswith(b"\0"):
            raise
        auto, *paths = exc.stdout[:-1].decode().split("\0")
    else:
        raise ValueError("No conflict; use native Update branch")
    if not paths or not re.fullmatch("[a-f0-9]{40}", auto):
        raise ValueError("Missing conflict paths")
    if port_paths is not None:
        return port_delta(auto, base, tree, paths, port_paths)
    changed = git("diff-tree", "--no-renames", "-r", "-z", auto, tree).split(b"\0")
    migrations, contextual = [], []
    for meta, name in zip(changed[::2], changed[1::2]):
        path = name.decode()
        if (not meta.startswith(b":100644 100644 ") or not meta.endswith(b" M")
                or not path.endswith((".h", ".m", ".swift", ".md", ".strings", ".xcstrings"))
                or not path.startswith(("Easydict/", "EasydictTests/", "docs/user-docs/", "README"))
                or "/." in path):
            raise ValueError(f"Unsupported resolution: {path}")
        for rev in (ancestor, head, base):
            if not git("--literal-pathspecs", "ls-tree", rev, "--", path).startswith(b"100644 blob "):
                raise ValueError(f"Expected an existing regular file: {path}")
        before, after = (git("cat-file", "blob", f"{rev}:{path}") for rev in (auto, tree))
        if path in paths:
            if check_additions(before, after, path):
                contextual.append(path)
            continue
        # Permit one exact same-file API migration already made by dev.
        changes = list(replacements(before, after))
        old, new = (git("cat-file", "blob", f"{rev}:{path}") for rev in (ancestor, base))
        if (migrations or len(changes) != 1 or any(len(side) != 1 for side in changes[0])
                or not path.endswith((".swift", ".m"))
                or not all(re.fullmatch(rb"\s*\w+\.\w+\([^;{}]*\);?\s*", side[0]) for side in changes[0])
                or changes[0] not in replacements(old, new)
                or changes[0][0][0] in new.splitlines(True)):
            raise ValueError(f"Unrelated edit: {path}")
        migrations.append(path)
    if not set(paths).issubset({name.decode() for name in changed[1::2]}):
        raise ValueError("Unresolved file")
    git("diff", "--check", "--no-ext-diff", base, tree)
    return dict(tree=tree, conflicts=paths, migrations=migrations, contextual=contextual)


def destination(pr):
    repo = (pr.get("headRepository") or {}).get("nameWithOwner") or ""
    branch = pr["headRefName"]
    default = ((pr.get("headRepository") or {}).get("defaultBranchRef") or {}).get("name")
    if (not re.fullmatch(r"[\w-]+/[\w.-]+", repo, re.ASCII)
            or repo.split("/")[1] in (".", "..")
            or (repo.lower() == core.REPO.lower()) != (pr["isCrossRepository"] is False)
            or not default or branch == default
            or branch.lower() in ("main", "master", "dev")):
        raise ValueError("Unsafe source branch")
    git("check-ref-format", "refs/heads/" + branch)
    return dict(repository=repo, branch=branch)


class Rejected(Exception):
    """The push was definitely not applied."""


def publish(record):
    # Check the server-advertised old SHA even for deletion or rewind races.
    ref = "refs/heads/" + record["branch"]
    url = "git@github.com:" + record["repository"] + ".git"
    try:
        directory = tempfile.TemporaryDirectory()
    except OSError as exc:
        raise Rejected(str(exc)) from exc
    with directory as hooks:
        try:
            hook = Path(hooks) / "pre-push"
            started = Path(hooks) / "pre-push.ready"
            hook.write_text('#!/bin/sh\nread -r local sha remote old || exit 1\n'
                            f'test "$old" = "{record["head"]}" || exit 1\n'
                            'if read -r extra; then exit 1; fi\n: > "$0.ready" || exit 1\nexit 0\n')
            hook.chmod(0o700)
        except OSError as exc:
            raise Rejected(str(exc)) from exc
        try:
            git("-c", "core.hooksPath=" + hooks, "push", "--porcelain", "--no-follow-tags",
                "--recurse-submodules=no", url, record["commit"] + ":" + ref)
        except subprocess.CalledProcessError as exc:
            if not started.exists() or re.search(rb"^!\t[^\t]+\t\[(?:remote )?rejected\]", exc.stdout, re.M):
                raise Rejected(exc.stderr.decode(errors="replace")[-500:]) from exc
            raise
