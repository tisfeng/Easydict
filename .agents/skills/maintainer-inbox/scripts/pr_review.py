"""Pure assessment shared by triage, branch updates, invitations and final gate."""
import re
import subprocess

import inbox as core
from inbox import review_evidence as evidence

WEIGHTS = dict(need=2, approach=3, implementation=3, verification=2)
LOW = {"docs", "localization", "cleanup", "isolated-fix", "dependency"}
PRODUCT = "请判断是否值得加入、是否符合产品定位，入口、默认行为与长期维护成本能否接受。请明确同意产品与实现、要求简化或暂缓。"


def filled(obj, *keys):
    return all(isinstance(obj.get(k), str) and obj[k].strip() for k in keys)


def valid_score(value):
    return type(value) in (int, float) and 1 <= value <= 5 and (value * 2) % 1 == 0


def assess(ev):
    """No score, even perfect, is a write permit."""
    scores = ev.get("scores")
    risk = ev.get("risk")
    if (not isinstance(scores, dict) or set(scores) != set(WEIGHTS)
            or not all(map(valid_score, scores.values()))
            or not filled(ev, *WEIGHTS, "alternative", "risk", "reason")
            or not isinstance(ev.get("blockers"), list)):
        return dict(route="complete_report")
    total = sum(scores[k] * w for k, w in WEIGHTS.items()) / 10
    cases = ev.get("scenarios")
    if min(scores.values()) <= 2:
        route = "reassess"
    elif ev["blockers"] or min(scores.values()) < 4:
        route = "improve"
    elif (not isinstance(cases, list) or not cases
          or not all(isinstance(s, dict) and s.get("status") == "pass" and filled(s, "input", "expected", "actual")
                               for s in cases)):
        route = "validate"
    elif risk in ("isolated-fix", "complex-fix") and not filled(ev, "before", "after"):
        route = "validate"
    elif risk == "dependency" and not filled(ev, "dependency_tree_review"):
        route = "validate"
    elif risk == "feature" and not filled(ev, "tradeoff", "recommendation"):
        route = "complete_report"
    elif risk in LOW:
        route = "candidate"
    elif risk in ("complex-fix", "feature"):
        route = "approval"
    else:
        route = "manual"
    return dict(route=route, total=total)


def owner_review(item):
    """A review to verify, never permission to skip the evidence or the live gate."""
    if ((item.get("author") or {}).get("login", "").casefold() == "tisfeng"
            or item.get("reviewDecision") == "CHANGES_REQUESTED"):
        return None
    for review in reversed(item.get("reviews", [])):
        actor = review.get("author") or {}
        if (actor.get("__typename") != "User" or actor.get("login", "").casefold() != "tisfeng"
                or review.get("state") not in ("APPROVED", "CHANGES_REQUESTED", "DISMISSED")):
            continue
        if (review["state"] == "APPROVED" and review.get("url") and review.get("updatedAt")
                and (review.get("commit") or {}).get("oid") == item["headRefOid"]):
            return review
        break
    return None


def owner_order(item, proof, db):
    """Owner execution order, separate from GitHub review approval."""
    if db is None or not proof.get("orderHead"):
        return False
    goal = core.kv_get(db, f"ownerGoal:{item['number']}") or {}
    owners = [s for s in core.human_inputs(db, item) if s["kind"] == "owner"]
    if (not owners or goal.get("goal") != "merge" or goal.get("outcome")
            or goal.get("source") != owners[-1] or owners[-1]["url"] != proof["url"]
            or proof["orderHead"] != goal.get("head") or not goal.get("base")
            or proof.get("conditionsMet") is not True or not filled(proof, "impact")):
        return False
    return bool(incremental(goal["head"], goal["base"], item["headRefOid"], item["baseRefOid"]))


def approved(item, ev, *, live=False, db=None):
    """Bind an independently interpreted decision to the exact, still-visible source."""
    proof = ev.get("approval")
    if not isinstance(proof, dict) or proof.get("head") != item["headRefOid"]:
        return False
    if not filled(proof, "url", "basis"):
        return False
    for source in item["reviews"] + item["comments"]:
        if source.get("url") != proof["url"]:
            continue
        author = source.get("author") or {}
        login = author.get("login", "")
        if (author.get("__typename") != "User" or not re.fullmatch(r"[\w-]+", login)
                or proof.get("updatedAt") != source.get("updatedAt") or not source.get("updatedAt")):
            return False
        if proof.get("orderHead"):
            body = (source.get("body") or "").strip()
            return ("state" not in source and login == "tisfeng" and proof.get("quote") == body
                    and re.fullmatch(r"(?:同意[，, ]*)?(?:做最后检查[，, ]*)?(?:(?:CI|检查|测试)\s*通过后|没问题就|修复上述问题后|可以|同意)?(?:直接)?合并[。！!]*", body)
                    is not None and item.get("reviewDecision") != "CHANGES_REQUESTED"
                    and owner_order(item, proof, db))
        if login.casefold() == (item.get("author") or {}).get("login", "").casefold():
            return False
        owner = source.get("state") == "APPROVED" and login.casefold() == "tisfeng"
        if owner:
            quote = proof.get("quote", "")
            if (source is not owner_review(item) or not isinstance(quote, str)
                    or quote.strip() != (source.get("body") or "").strip()):
                return False
        if (proof.get("implementation", owner) is not True
                or (ev["risk"] == "feature" and proof.get("product", owner) is not True)):
            return False
        if not (source.get("state") == "APPROVED" and not (source.get("body") or "").strip()
                and (owner or ev["risk"] == "complex-fix")):
            if not filled(proof, "quote") or proof["quote"] not in (source.get("body") or ""):
                return False
        if "state" in source:
            if source["state"] != "APPROVED" or (source.get("commit") or {}).get("oid") != proof["head"]:
                return False
        elif proof["head"] not in proof["quote"]:
            return False
        return not live or core.api(f"repos/{core.REPO}/collaborators/{login}/permission").get(
            "permission") in ("admin", "write", "maintain")
    return False


def candidate(item, ev, *, live=False, db=None):
    route = assess(ev)["route"]
    return (ev.get("signal") == core.pr_signal(item)
            and (route == "candidate" or (route == "approval" and approved(item, ev, live=live, db=db))))


def git(*args):
    return subprocess.check_output(["git", "--no-replace-objects", *args],
                                   stderr=subprocess.PIPE, timeout=20)


def sync_parent(commit, base):
    """Prove an unedited merge from the target, not just a matching commit subject."""
    fields = git("show", "-s", "--format=%T %P", commit).decode().split()
    if len(fields) != 3:
        return None
    tree, parent, merged = fields
    git("merge-base", "--is-ancestor", merged, base)
    # Replay includes file modes, binary data and whitespace.
    if git("merge-tree", "--write-tree", parent, merged).strip() == tree.encode():
        return parent
    return None


def integration(head, tip):
    """Return the exact clean integration tree and both sides of the divergence."""
    if not all(re.fullmatch("[a-f0-9]{40}", oid) for oid in (head, tip)):
        raise ValueError("Expected full revisions")
    fork = git("merge-base", head, tip).decode().strip()
    if fork == tip:
        return None
    def changed(end):
        return set(git("diff", "--no-renames", "--name-only", "-z", fork, end).decode().split("\0")[:-1])
    upstream = changed(tip)
    return dict(head=head, tip=tip, tree=git("merge-tree", "--write-tree", tip, head).decode().strip(),
                upstream=sorted(upstream), overlap=sorted(upstream & changed(head)))


def verify_integration(head, tip, proof):
    result = integration(head, tip)
    if not result:
        return
    if (not isinstance(proof, dict) or not filled(proof, "impact", "verification")
            or any(proof.get(k) != result[k] for k in ("tip", "tree", "head"))):
        raise ValueError("Review the current integration tree and record the impact")
    if result["overlap"] or any(p.endswith((".pbxproj", ".xcconfig", "Package.resolved"))
                                or p.startswith((".github/workflows/", "BuildTools/")) for p in result["upstream"]):
        raise ValueError("Update branch and rerun CI for overlapping or build changes")


def region_only(before, after):
    """Only insert language codes inside the single existing knownRegions array."""
    pattern = r"(?m)^\s*knownRegions = \(\n((?:[ \t]+[\w\"-]+,\n)+)[ \t]*\);"
    old, new = [list(re.finditer(pattern, body)) for body in (before, after)]
    if len(old) != 1 or len(new) != 1:
        return False
    a, b = old[0], new[0]
    if before != after[:b.start(1)] + a[1] + after[b.end(1):]:
        return False
    lines = a[1].splitlines()
    added = [line for line in b[1].splitlines() if line not in lines]
    return (bool(added) and len(set(added)) == len(added)
            and all(re.fullmatch(r'\s*(?:"[a-z]{2,3}(?:-[A-Za-z0-9]+)*"|[a-z]{2,3}),', line) for line in added)
            and [line for line in b[1].splitlines() if line not in added] == lines)


def localization_project(item, path):
    try:
        head = item["headRefOid"]
        fork = git("merge-base", head, item["baseRefOid"]).decode().strip()
        if any(not git("ls-tree", "--full-tree", ref, "--", path).startswith(b"100644 blob ") for ref in (fork, head)):
            return False
        return region_only(*(git("show", f"{ref}:{path}").decode() for ref in (fork, head)))
    except (OSError, subprocess.SubprocessError, UnicodeError):
        return False


def many_commits(head, base, total):
    """Discount only verified dev merges. Incomplete local history cannot relax the gate."""
    if total < 15:
        return False
    if not all(re.fullmatch("[a-f0-9]{40}", oid) for oid in (head, base)):
        return True
    try:
        history = git("rev-list", "--parents", f"{base}..{head}").decode().splitlines()
        if len(history) != total:
            return True
        merges = [line.split()[0] for line in history if len(line.split()) == 3]
        if total - len(merges) >= 15:
            return True
        for commit in merges:
            try:
                if sync_parent(commit, base):
                    total -= 1
                    if total < 15:
                        return False
            except subprocess.CalledProcessError:
                continue
    except (subprocess.SubprocessError, OSError):
        pass
    return True


def incremental(head, base, new_head, new_base):
    """Prove the author patch is unchanged before considering evidence reuse. Fail closed on unknown history."""

    if not all(re.fullmatch("[a-f0-9]{40}", s) for s in (head, base, new_head, new_base)):
        return False
    try:
        git("merge-base", "--is-ancestor", base, new_base)
        tip = new_head
        while tip != head:
            tip = sync_parent(tip, new_base)
            if not tip:
                return False
        diff = ("diff", "--no-ext-diff", "--no-textconv", "--no-renames", "--ignore-submodules=none")
        old = git("merge-base", head, base).decode().strip()
        new = git("merge-base", new_head, new_base).decode().strip()
        affected = git(*diff, "--name-only", "-z", old, head).split(b"\0")[:-1]
        current = git(*diff, "--name-only", "-z", new, new_head).split(b"\0")[:-1]
        if not affected or not current:
            return False
        paths = set()
        for start, end in ((base, new_base), (old, new)):
            paths.update(git(*diff, "--name-only", "-z", start, end).split(b"\0")[:-1])
        guides = (b"docs/histories/", b".agents/skills/", b".github/pull_request_template.md")
        if (current != affected or any(p.startswith(guides) for p in affected)
                or any(not p.startswith(guides) for p in paths)):
            return "impact_review"
        return "incremental"
    except (subprocess.SubprocessError, OSError):
        return False


if __name__ == "__main__":
    import sys
    print(incremental(*sys.argv[1:]) or "review")
