"""Verify Dependabot updates against the reviewed Git objects, never PR text or labels."""
import json
import re
import subprocess

from pr_review import git

MANIFEST = "website/package.json"
LOCK = "website/package-lock.json"


def ci_passed(jobs):
    return [job["state"] for job in jobs
            if job.get("workflow") == "Website" and job["name"] == "Website CI"] == ["SUCCESS"]


def upgrade(old, new):
    versions = [re.fullmatch(r"([~^]?)([0-9]+)\.([0-9]+)\.([0-9]+)", v) for v in (old, new)]
    a, b = versions
    if not a or not b or a[1] != b[1]:
        return False
    before, after = (tuple(map(int, v.groups()[1:])) for v in versions)
    return before < after and before[0] == after[0] and (before[0] != 0 or before[1] == after[1])


def version_only(old, new):
    """Keep names, ranges, scripts, overrides and all other manifest fields intact."""
    sections = {"dependencies", "devDependencies"}
    if old.keys() != new.keys() or any(old[k] != new[k] for k in old.keys() - sections):
        return False
    for section in sections & old.keys():
        a, b = old[section], new[section]
        if a.keys() != b.keys() or any(not upgrade(a[k], b[k]) for k in a if a[k] != b[k]):
            return False
    return True


def safe_lock(old, new, manifest):
    if old.get("lockfileVersion") != 3 or old.keys() != new.keys() or any(
            old[k] != new[k] for k in old.keys() - {"packages"}):
        return False
    before, after = old["packages"], new["packages"]
    if not version_only(before[""], after[""]) or any(
            after[""].get(k) != manifest.get(k) for k in ("dependencies", "devDependencies")):
        return False
    updated = False
    for path, package in after.items():
        prior = before.get(path, {})
        if not path or package == prior:
            continue
        if (not re.fullmatch(r"(?:node_modules/(?:@[\w-][\w.-]*/)?[\w-][\w.-]*/)+", path + "/")
                or package.get("link") or (package.get("hasInstallScript") and not prior.get("hasInstallScript"))
                or not re.fullmatch(r"sha512-[A-Za-z0-9+/]{86}==", package["integrity"])):
            return False
        name = path.split("node_modules/")[-1]
        version = package["version"]
        if (not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version)
                or package["resolved"] != f"https://registry.npmjs.org/{name}/-/{name.split('/')[-1]}-{version}.tgz"):
            return False
        if not prior:
            continue
        if prior["version"] == version:
            if prior["integrity"] != package["integrity"]:
                return False
        elif upgrade(prior["version"], version):
            updated = True
        else:
            return False
    return updated


def in_scope(item, paths):
    author = item.get("author") or {}
    return (author.get("__typename") == "Bot" and author.get("login") == "dependabot"
            and paths in ({LOCK}, {MANIFEST, LOCK}))


def eligible(item, paths):
    head, base = item["headRefOid"], item["baseRefOid"]
    if (not in_scope(item, paths)
            or not all(re.fullmatch("[a-f0-9]{40}", oid) for oid in (head, base))):
        return False
    try:
        parent = git("merge-base", "--all", base, head).decode().strip()
        if not re.fullmatch("[a-f0-9]{40}", parent):
            return False
        raw = git("diff", "--raw", "--no-ext-diff", "--no-renames", "--ignore-submodules=none",
                  parent, head).decode().splitlines()
        if (len(raw) != len(paths) or any(not line.startswith(":100644 100644 ") for line in raw)
                or {line.split("\t", 1)[1] for line in raw} != paths):
            return False
        old, new, lock, updated = (json.loads(git("show", f"{ref}:{path}"))
                                   for path in (MANIFEST, LOCK) for ref in (parent, head))
        return version_only(old, new) and safe_lock(lock, updated, new)
    except (OSError, subprocess.SubprocessError, ValueError, TypeError, KeyError, IndexError, AttributeError, RecursionError):
        return False
