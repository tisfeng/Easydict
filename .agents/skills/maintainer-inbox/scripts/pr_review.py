"""Pure assessment shared by triage, branch updates, invitations and final gate."""
import json
import re
import subprocess

import inbox as core

WEIGHTS = dict(need=2, approach=3, implementation=3, verification=2)
LOW = {"docs", "localization", "cleanup", "isolated-fix"}
PRODUCT = "请判断是否值得加入、是否符合产品定位，入口、默认行为与长期维护成本能否接受。请明确同意产品与实现、要求简化或暂缓。"


def evidence(db, n):
    row = db.execute("SELECT evidence_json FROM items WHERE number=?", (n,)).fetchone()
    return json.loads(row[0]) if row and row[0] else {}


def filled(obj, *keys):
    return all(isinstance(obj.get(k), str) and obj[k].strip() for k in keys)


def assess(ev):
    """No score, even perfect, is a write permit."""
    scores = ev.get("scores")
    risk = ev.get("risk")
    if (not isinstance(scores, dict) or set(scores) != set(WEIGHTS)
            or any(type(v) is not int or not 1 <= v <= 5 for v in scores.values())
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
    elif risk == "feature" and not filled(ev, "tradeoff", "recommendation"):
        route = "complete_report"
    elif risk in LOW:
        route = "candidate"
    elif risk in ("complex-fix", "feature"):
        route = "approval"
    else:
        route = "manual"
    return dict(route=route, total=total)


def approved(item, ev, *, live=False):
    """Bind an independently interpreted decision to the exact, still-visible source."""
    proof = ev.get("approval")
    if not isinstance(proof, dict) or proof.get("head") != item["headRefOid"]:
        return False
    if (not filled(proof, "url", "basis") or proof.get("implementation") is not True
            or (ev["risk"] == "feature" and proof.get("product") is not True)):
        return False
    for source in item["reviews"] + item["comments"]:
        if source.get("url") != proof["url"]:
            continue
        author = source.get("author") or {}
        login = author.get("login", "")
        if (author.get("__typename") != "User" or not re.fullmatch(r"[\w-]+", login)
                or login == (item.get("author") or {}).get("login")
                or proof.get("updatedAt") != source.get("updatedAt") or not source.get("updatedAt")):
            return False
        if not (source.get("state") == "APPROVED" and not source.get("body") and ev["risk"] == "complex-fix"):
            if not filled(proof, "quote") or proof["quote"] not in source.get("body", ""):
                return False
        if "state" in source:
            if source["state"] != "APPROVED" or (source.get("commit") or {}).get("oid") != proof["head"]:
                return False
        elif proof["head"] not in proof["quote"]:
            return False
        return not live or core.api(f"repos/{core.REPO}/collaborators/{login}/permission").get(
            "permission") in ("admin", "write", "maintain")
    return False


def candidate(item, ev, *, live=False):
    route = assess(ev)["route"]
    return (ev.get("signal") == core.pr_signal(item)
            and (route == "candidate" or (route == "approval" and approved(item, ev, live=live))))


def incremental(head, base, new_head, new_base):
    """Only reuse scenario observations, never authorization. Fail closed on unknown history."""
    def git(*args):
        return subprocess.check_output(["git", "--no-replace-objects", *args], timeout=20)

    if not all(re.fullmatch("[a-f0-9]{40}", s) for s in (head, base, new_head, new_base)):
        return False
    try:
        git("merge-base", "--is-ancestor", base, new_base)
        tip = new_head
        while tip != head:
            parents = git("show", "-s", "--format=%P", tip).decode().split()
            if len(parents) != 2:
                return False
            tip, merged = parents
            git("merge-base", "--is-ancestor", merged, new_base)
        diff = ("diff", "--no-ext-diff", "--no-textconv", "--no-renames", "--ignore-submodules=none")
        old = git("merge-base", head, base).decode().strip()
        new = git("merge-base", new_head, new_base).decode().strip()
        patch = git(*diff, "--binary", old, head)
        if not patch or patch != git(*diff, "--binary", new, new_head):
            return False
        paths = set()
        for start, end in ((base, new_base), (old, new)):
            paths.update(git(*diff, "--name-only", "-z", start, end).split(b"\0")[:-1])
        guides = (b"docs/histories/", b".agents/skills/", b".github/pull_request_template.md")
        affected = git(*diff, "--name-only", "-z", old, head).split(b"\0")[:-1]
        if any(p.startswith(guides) for p in affected) or any(not p.startswith(guides) for p in paths):
            return "impact_review"
        return "incremental"
    except (subprocess.SubprocessError, OSError):
        return False


if __name__ == "__main__":
    import sys
    print(incremental(*sys.argv[1:]) or "review")
