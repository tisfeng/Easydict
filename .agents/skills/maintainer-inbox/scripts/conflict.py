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


def combine(left, original, right, path, *, mechanical=False):
    """Enumerate lossless candidates for one diff3 hunk, never whole-file preference."""
    if mechanical:
        if not left.strip() or not right.strip():
            raise ValueError("Manual review excludes delete/modify")
        if not original:
            if path.endswith((".strings", ".xcstrings")):
                keys = [re.findall(rb'^\s*"([^"]+)"\s*[:=]', side, re.M) for side in (left, right)]
                if not all(keys) or set(keys[0]).intersection(keys[1]):
                    raise ValueError("Expected distinct localization keys")
            else:
                declaration = rb'(?:import |#import |(?:public |private |static |final )*(?:let|var|case|typealias|struct|class|enum|func) )'
                if not all(re.match(declaration, line.strip()) for side in (left, right)
                           for line in side.splitlines() if line.strip()):
                    raise ValueError("Expected independent declarations")
            return (left + right, right + left)
        return adjacent(left, original, right)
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
    # Preserve a new enum case during the same literal-key localization migration.
    if path.endswith(".swift") and original and left.startswith(original):
        literal = rb' *String\(localized: "[a-z0-9_]+"\)\n'
        added = left[len(original):]
        if (re.fullmatch(literal, original) and re.fullmatch(rb' *case \.\w+:\n' + literal, added)
                and original.replace(b"String(localized: ", b"I18nHelper.localizedString(") == right):
            return (right + added.replace(b"String(localized: ", b"I18nHelper.localizedString("),)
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
    return adjacent(left, original, right)


def adjacent(left, original, right):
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


def check_additions(merged, resolved, path="", *, mechanical=False):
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
        for candidate in combine(left, original, right, path, mechanical=mechanical):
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


def automatic_merge(head, base):
    """Reproduce directory renames without touching the checkout or its index."""
    try:
        result = git("-c", "merge.directoryRenames=true", "merge-tree", "--write-tree",
                     "--name-only", "--no-messages", "-z", head, base)
    except subprocess.CalledProcessError as exc:
        if exc.returncode != 1 or not exc.stdout.endswith(b"\0"):
            raise
        _, *paths = exc.stdout[:-1].decode().split("\0")
        if not paths:
            raise ValueError("Missing conflict paths")
        return None, paths
    if not re.fullmatch(rb"[0-9a-f]{40}\x00", result):
        raise ValueError("Unexpected automatic merge output")
    return result[:40].decode(), []


def check_scope(before, after):
    """Never authorize a build setting, executable, deletion or hidden file by tree equality."""
    rows = git("diff-tree", "-r", "--no-renames", "-z", before, after).split(b"\0")
    if len(rows) < 3:
        raise ValueError("Empty automatic merge delta")
    for meta, name in zip(rows[::2], rows[1::2]):
        path = name.decode()
        if not (re.fullmatch(rb":(?:000000|100644) 100644 [0-9a-f]+ [0-9a-f]+ [AM]", meta)
                and "/." not in path and (
                    (path.startswith(("Easydict/", "EasydictTests/"))
                     and path.endswith((".swift", ".m", ".h", ".strings", ".xcstrings")))
                    or (path.startswith(("docs/user-docs/", "README")) and path.endswith(".md")))):
            raise ValueError(f"Unsupported automatic merge: {path}")


def catalog_tree(head, base, tree, ancestor):
    args = ("merge-tree", "--write-tree", "--name-only", "--no-messages", "-z", head, base)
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
    git("diff", "--check", "--no-ext-diff", base, tree)
    return dict(tree=tree, conflicts=paths, migrations=[], contextual=[], manualResolution="catalog")


def project_sources(blob):
    """Index Swift source memberships by target and relative group path."""
    raw = git("cat-file", "blob", blob)
    doc = json.loads(subprocess.run(["/usr/bin/plutil", "-convert", "json", "-o", "-", "--", "-"],
                                    input=raw, capture_output=True, check=True, timeout=15).stdout)
    objects = doc["objects"]
    root = objects[doc["rootObject"]]
    parents = {}
    for group, node in objects.items():
        if node["isa"] == "PBXGroup":
            for child in node["children"]:
                if child in parents:
                    raise ValueError("Ambiguous project membership")
                parents[child] = group
    sources = {}
    for target in root["targets"]:
        for phase in objects[target]["buildPhases"]:
            phase_obj = objects[phase]
            if phase_obj["isa"] != "PBXSourcesBuildPhase":
                continue
            for build in phase_obj["files"]:
                entry = objects[build]
                if "fileRef" not in entry:
                    continue
                ref = entry["fileRef"]
                file = objects[ref]
                if file.get("lastKnownFileType") != "sourcecode.swift":
                    continue
                parts, cursor, seen = [], ref, set()
                while cursor != root["mainGroup"]:
                    node = objects[cursor]
                    if (cursor in seen or node.get("sourceTree") != "<group>"
                            or not re.fullmatch(r"[\w +.-]+", node.get("path", "")) or node["path"] in (".", "..")):
                        break
                    seen.add(cursor)
                    parts.append(node["path"])
                    cursor = parents[cursor]
                else:
                    sources[build] = (objects[target]["name"], "/".join(reversed(parts)), phase, ref, parents[ref])
    return doc, sources


def project_port(head, base, tree, path):
    """Accept only original PR Swift references inserted into existing dev groups and source phases."""
    old, before = project_sources(f"{base}:{path}")
    new, after = project_sources(f"{tree}:{path}")
    original, proposed = project_sources(f"{head}:{path}")
    ancestor = git("merge-base", head, base).decode().strip()
    prior, _ = project_sources(f"{ancestor}:{path}")
    additions = after.keys() - before.keys()
    if additions != proposed.keys() - prior["objects"].keys():
        raise ValueError("Incomplete project source migration")
    objects = new["objects"]
    for build in additions:
        target, name, phase, ref, parent = after[build]
        old_name = proposed[build][1]
        if (proposed[build][0] != target or old_name not in (name, name.replace("Easydict/", "Easydict/Swift/", 1))
                or original["objects"][build] != objects[build]
                or target not in ("Easydict", "EasydictTests") or not name.startswith(target + "/")
                or not name.endswith(".swift") or build in old["objects"] or ref in old["objects"]
                or objects[build] != {"isa": "PBXBuildFile", "fileRef": ref}
                or proposed[build][3] != ref or objects[ref] != original["objects"][ref]
                or not git("--literal-pathspecs", "ls-tree", tree, "--", name).startswith(b"100644 blob ")
                or git("rev-parse", f"{head}:{old_name}") != git("rev-parse", f"{tree}:{name}")):
            raise ValueError(f"Unexpected project reference: {name}")
        for doc, membership in ((new, after[build]), (original, proposed[build])):
            entries = doc["objects"]
            entries[membership[2]]["files"].remove(build)
            entries[membership[4]]["children"].remove(ref)
            del entries[ref], entries[build]
    if original != prior or new != old:
        raise ValueError("Project changes require separate review")


def port_delta(auto, head, base, tree, conflicts, manifest):
    """Check the reviewed port relative to Git's merge, not the entire upstream diff."""
    if not isinstance(manifest, list) or not manifest or not all(isinstance(p, str) for p in manifest):
        raise ValueError("Expected explicit port paths")
    delta = git("diff-tree", "--no-renames", "-r", "-z", auto, tree).split(b"\0")
    paths = [p.decode() for p in delta[1::2]]
    # Git already places some new files at their renamed destination.
    for path in set(conflicts) - set(paths):
        source = path.replace("Easydict/", "Easydict/Swift/", 1)
        if (not path.startswith("Easydict/") or not path.endswith(".swift") or "/." in path
                or git("--literal-pathspecs", "ls-tree", base, "--", path)
                or not git("--literal-pathspecs", "ls-tree", head, "--", source).startswith(b"100644 blob ")
                or git("rev-parse", f"{head}:{source}") != git("rev-parse", f"{tree}:{path}")):
            raise ValueError("Unresolved port path")
    if sorted(manifest) != sorted(paths):
        raise ValueError("Port scope changed or conflicts remain")
    for meta, path in zip(delta[::2], paths):
        if not meta.startswith(b":100644 ") or "/." in path:
            raise ValueError(f"Unsafe port: {path}")
        current = git("--literal-pathspecs", "ls-tree", base, "--", path)
        if path == "Easydict.xcodeproj/project.pbxproj" and path in conflicts:
            if not meta.startswith(b":100644 100644 ") or not current:
                raise ValueError("Invalid project file")
            project_port(head, base, tree, path)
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


def moved_edit(ancestor, head, base, tree):
    """Prove that the entire PR is one edit carried intact to a unique new path."""
    def edit(before, after):
        raw = git("diff-tree", "-r", "--no-renames", "-z", "--no-abbrev", before, after).split(b"\0")
        if len(raw) != 3 or not raw[0].startswith(b":100644 100644 ") or not raw[0].endswith(b" M"):
            return None
        return raw[1].decode(), raw[0].split()[2:4]

    old, new = edit(ancestor, head), edit(base, tree)
    if not old or not new or old[1] != new[1] or old[0] == new[0]:
        return None
    source, target = old[0], new[0]
    if (not source.startswith(("Easydict/", "EasydictTests/"))
            or source.split("/")[0] != target.split("/")[0]
            or Path(source).suffix not in (".swift", ".m", ".h")
            or Path(source).suffix != Path(target).suffix):
        return None
    for ref, expected, absent in ((ancestor, source, target), (base, target, source)):
        rows = git("ls-tree", "-r", "-z", ref).split(b"\0")[:-1]
        names = [row.split(b"\t", 1)[1].decode() for row in rows if row.split(b"\t", 1)[0].endswith(old[1][0])]
        if names != [expected] or git("--literal-pathspecs", "ls-tree", ref, "--", absent):
            return None
    return dict(tree=tree, conflicts=[source, target], contextual=[], migrations=[], movedFrom=source)


def validate(head, base, tree, manual=None, *, port_paths=None, mechanical=False):
    if manual not in (None, "automatic", "catalog"):
        raise ValueError("Unknown manual resolution")
    if manual is not None and port_paths is not None:
        raise ValueError("Choose one resolution method")
    if mechanical and (manual == "catalog" or port_paths is not None):
        raise ValueError("Manual review forbids ports and custom resolutions")
    if not re.fullmatch("[a-f0-9]{40}", tree) or git("cat-file", "-t", tree) != b"tree\n":
        raise ValueError("Expected the reviewed tree SHA")
    ancestor = git("merge-base", "--all", head, base).decode().strip()
    if not re.fullmatch("[a-f0-9]{40}", ancestor):
        raise ValueError("Ambiguous merge base")
    if manual == "catalog":
        return catalog_tree(head, base, tree, ancestor)
    exact, _ = automatic_merge(head, base)
    if exact:
        if tree != exact or port_paths is not None:
            raise ValueError("Expected exact automatic merge")
        check_scope(ancestor, head)
        check_scope(base, tree)
        try:
            git("diff", "--check", "--no-ext-diff", base, tree)
        except subprocess.CalledProcessError as exc:
            if exc.returncode != 2 or not exc.stdout:
                raise
            raise ValueError("Automatic diff check failed: " + exc.stdout.decode(errors="replace").splitlines()[0][:240]) from exc
        return dict(tree=tree, conflicts=[], migrations=[], contextual=[], resolution="automatic")
    if manual == "automatic":
        raise ValueError("Local merge requires conflict resolution")
    if port_paths is None and (move := moved_edit(ancestor, head, base, tree)):
        return move
    try:
        git("-c", "merge.conflictStyle=diff3", "merge-tree", "--write-tree",
            "--name-only", "--no-messages", "-z", head, base)
    except subprocess.CalledProcessError as exc:
        if exc.returncode != 1 or not exc.stdout.endswith(b"\0"):
            raise
        auto, *paths = exc.stdout[:-1].decode().split("\0")
    else:
        raise ValueError("Inconsistent local merge; refresh and inspect directory renames")
    if not paths or not re.fullmatch("[a-f0-9]{40}", auto):
        raise ValueError("Missing conflict paths")
    if port_paths is not None:
        return port_delta(auto, head, base, tree, paths, port_paths)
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
            if check_additions(before, after, path, mechanical=mechanical):
                contextual.append(path)
            continue
        if mechanical:
            raise ValueError("Manual review forbids compatibility edits")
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


def merge_workspace():
    return dict(worktree=str(Path(git("rev-parse", "--show-toplevel").decode().strip()).resolve()),
                gitDir=str(Path(git("rev-parse", "--absolute-git-dir").decode().strip()).resolve()))


def finalize_merge(record):
    """Advance only the reviewed local ref. Never replace files or discard the index."""
    if record.get("workspace") != merge_workspace():
        raise ValueError("Original merge workspace required")
    branch = "refs/heads/" + record["branch"]
    old, base, new = record["head"], record["base"], record["commit"]
    if (record["status"] != "updated" or record.get("newHead") != new
            or record.get("mergeable") != "MERGEABLE" or record.get("parents") != [old, base]
            or git("show", "-s", "--format=%T %P", new).decode().split() != [record["tree"], old, base]):
        raise ValueError("Unverified merge commit")
    if git("symbolic-ref", "HEAD").decode().strip() != branch:
        raise ValueError("Branch changed")
    head = git("rev-parse", "HEAD").decode().strip()
    directory = Path(record["workspace"]["gitDir"])
    merge = directory / "MERGE_HEAD"
    if (head not in (old, new) or any((directory / name).exists() for name in (
            "MERGE_AUTOSTASH", "CHERRY_PICK_HEAD", "REVERT_HEAD", "rebase-apply", "rebase-merge", "sequencer"))
            or (merge.exists() and merge.read_text().split() != [base])):
        raise ValueError("Unexpected checkout or operation")
    if (git("write-tree").decode().strip() != record["tree"]
            or git("diff-files", "--name-only", "-z")
            or git("ls-files", "--others", "--exclude-standard", "-z")):
        raise ValueError("Local work changed")
    if head != new:
        git("-c", "core.hooksPath=/dev/null", "update-ref", branch, new, old)
    if merge.exists():
        git("-c", "core.hooksPath=/dev/null", "merge", "--quit")
    if (git("rev-parse", "HEAD").decode().strip() != new or merge.exists()
            or git("status", "--porcelain", "--untracked-files=all")):
        raise ValueError("Check local merge state")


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
