"""Technical review requests for Easydict. Only the host decides whether to invite."""
from collections import Counter, defaultdict
from datetime import datetime, timezone
import json
from pathlib import PurePosixPath
import time

import inbox as core

ROOT = "repos/" + core.REPO


def pages(path):
    page = 1
    while True:
        rows = core.api(f"{ROOT}/{path}?per_page=100&page={page}")
        yield from rows
        if len(rows) < 100:
            break
        page += 1


def history(db, base, paths):
    """Cache bounded dev history by immutable base and path, without emails or commit text."""
    result = {}
    for path in paths:
        key = "expertise:" + core.digest([base, path])
        result[path] = core.kv_get(db, key)
    missing = [p for p in paths if result[p] is None]
    for start in range(0, len(missing), 6):
        batch = missing[start:start + 6]
        selections = " ".join(
            f"p{i}:history(first:80,path:{json.dumps(p, ensure_ascii=False)})"
            "{nodes{oid committedDate parents{totalCount} author{user{login}}}}"
            for i, p in enumerate(batch))
        data = core.query(f'object(oid:{json.dumps(base)}){{... on Commit{{{selections}}}}}')["object"]
        for i, path in enumerate(batch):
            rows = []
            for c in data[f"p{i}"]["nodes"]:
                user = (c.get("author") or {}).get("user")
                if user and c["parents"]["totalCount"] <= 1:
                    rows.append([user["login"], c["oid"], c["committedDate"]])
            result[path] = rows
            core.kv_put(db, "expertise:" + core.digest([base, path]), rows)
    return result


def rank(db, item, people, focus):
    files = {f["path"] for f in item["files"]}
    if focus:
        if not set(focus) <= files or len(focus) > 8:
            raise ValueError("Select up to eight actual changed files")
        files = set(focus)
    if not files or len(files) > 8:
        raise ValueError("Specify focus paths for this PR")
    modules = {str(PurePosixPath(p).parent) for p in files} - {"."}
    hits = defaultdict(lambda: defaultdict(set))
    latest = Counter()
    for path, rows in history(db, item["baseRefOid"], sorted(files | modules)).items():
        for login, sha, date in rows:
            age = (datetime.now(timezone.utc) - datetime.fromisoformat(date.replace("Z", "+00:00"))).days
            if login in people and age <= 365:
                hits[login]["files" if path in files else "modules"].add(path)
                hits[login]["commits"].add(sha)
                latest[login] = max(latest[login], 365 - age)
    for raw, in db.execute("SELECT item_json FROM items WHERE kind='pullRequest' AND state='MERGED'"):
        pr = json.loads(raw)
        if any(str(PurePosixPath(f["path"]).parent) in modules for f in pr.get("files", [])):
            for review in pr.get("reviews", []):
                login = (review.get("author") or {}).get("login")
                if login in people and review["state"] in ("APPROVED", "CHANGES_REQUESTED"):
                    hits[login]["reviews"].add(pr["number"])
    load = Counter(u["login"] for pr in pages("pulls") for u in pr["requested_reviewers"])
    ranked = []
    for login, h in hits.items():
        score = (40 * bool(h["files"]) + 30 * bool(h["modules"]) + 15 * bool(h["reviews"])
                 + 10 * latest[login] / 365 + 5 / (1 + load[login]))
        ranked.append(dict(login=login, score=round(score, 2), load=load[login],
                           files=sorted(h["files"]), modules=sorted(h["modules"]),
                           commits=sorted(h["commits"])[:5], reviews=sorted(h["reviews"])))
    return sorted(ranked, key=lambda r: (not r["files"], not r["modules"], -r["score"], r["login"]))


def gate(db, item):
    n = item["number"]
    review = core.kv_get(db, f"task:{n}", {})
    held = db.execute("SELECT pending_manual,inflight_token,decision_state FROM items WHERE number=?", (n,)).fetchone()
    commits = item.get("commits", {}).get("nodes", [])
    return (item["state"] == "OPEN" and not item["isDraft"] and item["baseRefName"] == "dev"
            and item.get("reviewDecision") != "CHANGES_REQUESTED"
            and not any(t for t in item["reviewThreads"] if not t["isResolved"])
            and not {"needs author", "needs redesign"}.intersection(l["name"] for l in item["labels"])
            and held[0] and not held[1] and held[2] == "shown"
            and review.get("step") == "finish" and review.get("result") == "pass"
            and bool(review.get("thread")) and review.get("stage") == "manual"
            and (review.get("head"), review.get("base")) == (item["headRefOid"], item["baseRefOid"])
            and not core.kv_get(db, f"follow:{n}") and n not in core.active_tasks(db)
            and bool(commits) and (commits[-1]["commit"].get("statusCheckRollup") or {}).get("state") == "SUCCESS")


def participants(n, item, people):
    requested = {u["login"] for u in core.api(f"{ROOT}/pulls/{n}/requested_reviewers")["users"]}
    reviewed = {(r.get("author") or {}).get("login") for r in item["reviews"]
                if r["state"] not in ("DISMISSED", "PENDING")}
    removed = {(e.get("requested_reviewer") or {}).get("login") for e in pages(f"issues/{n}/events")
               if e["event"] == "review_request_removed"}
    return requested & people, reviewed & people, removed & people


def selection(candidates, requested, reviewed, removed):
    names = [r["login"] for r in candidates if r["login"] not in removed]
    involved = requested | reviewed
    missing = max(0, 2 - len(involved))
    targets = [u for u in names if u not in involved][:missing]
    return sorted(involved), targets if len(targets) == missing else []


def run(db, req, item):
    n = item["number"]
    if item["kind"] != "pullRequest" or not (item.get("author") or {}).get("login"):
        raise ValueError("PR with known author required")
    key = f"invitation:{n}"
    prior = core.kv_get(db, key)
    if req["op"] == "invite" and prior and prior["status"] in ("done", "failed"):
        return prior
    people = {u["login"] for u in pages("collaborators") if u["type"] == "User" and u["permissions"]["push"]}
    people -= {"tisfeng", item["author"]["login"]}
    requested, reviewed, removed = participants(n, item, people)
    candidates = rank(db, item, people - removed, req.get("focus"))
    involved, targets = selection(candidates, requested, reviewed, removed)
    ready = gate(db, item)
    plan = dict(number=n, version=core.fingerprint(item, True), sender=core.comment_bot.SLUG,
                ready=ready, candidates=candidates, involved=involved, targets=[] if prior else targets, prior=prior)
    if req["op"] == "reviewers":
        return plan
    if (not ready or req.get("version") != plan["version"] or req.get("approved") is not True
            or core.api("user")["login"] != "tisfeng"):
        raise ValueError("Missing current review, maintainer approval or matching version")
    if prior:
        targets = prior["targets"]
    else:
        question = req.get("question", "").strip()
        if not targets or len(involved) + len(targets) < 2 or targets != req.get("targets"):
            raise ValueError("Insufficient, duplicate or changed reviewers")
        if not question or len(question) > 200 or "@" in question or "\n" in question:
            raise ValueError("Provide one public technical question without mentions")
    live = next(core.fetch("pullRequest", n))
    info = core.api(f"{ROOT}/pulls/{n}")
    if (core.fingerprint(live, True) != plan["version"] or info["mergeable"] is not True
            or info["mergeable_state"] not in ("clean", "blocked")
            or info["head"]["sha"] != item["headRefOid"] or info["base"]["sha"] != item["baseRefOid"]
            or info.get("auto_merge") or info["draft"] or info["state"] != "open"):
        raise ValueError("PR changed or blocked")
    if not prior:
        # Confirm required checks separately from the aggregate rollup.
        checks = core.api(f"{ROOT}/commits/{item['headRefOid']}/check-runs?per_page=100")
        if (checks["total_count"] > len(checks["check_runs"])
                or not {"Build (macOS)", "GitGuardian Security Checks"} <= {
                    c["name"] for c in checks["check_runs"] if c["conclusion"] == "success"}):
            raise ValueError("Missing required check evidence")
        if core.api(f"{ROOT}/branches/dev")["commit"]["sha"] != item["baseRefOid"]:
            raise ValueError("Base advanced. Refresh review")
        if selection(candidates, *participants(n, live, people)) != (involved, targets):
            raise ValueError("Participants changed. Recheck invitations")
        token = core.comment_bot.installation_token(core.api, core.ROOT, "pullRequest")
        prior = dict(targets=targets, question=question, status="pending", at=int(time.time()),
                     head=item["headRefOid"], base=item["baseRefOid"])
        core.kv_put(db, key, prior)
        db.commit()
        try:
            core.api(f"{ROOT}/pulls/{n}/requested_reviewers", {"reviewers": targets}, bearer=token)
        except core.ApiError as exc:
            if core._is_definite_rejection(exc):
                prior.update(status="failed", http=exc.status)
                core.kv_put(db, key, prior)
                db.commit()
            raise
    # A lost response or partial acceptance must never resend a review request.
    current = next(core.fetch("pullRequest", n))
    pending, completed, withdrawn = participants(n, current, people)
    if not set(targets) <= pending | completed or set(targets) & withdrawn:
        raise ValueError("Unconfirmed or withdrawn invitation. Reconcile manually")
    mentions = [u for u in targets if u in pending and u not in completed]
    if mentions and not prior.get("receipt"):
        if (current["headRefOid"], current["baseRefOid"]) != (prior["head"], prior["base"]):
            raise ValueError("Review changed before comment")
        if "comment" not in prior:
            if not gate(db, current):
                raise ValueError("Recheck PR before mentioning reviewers")
            core._upsert_item(db, current)
            body = " ".join("@" + name for name in mentions) + " 麻烦有空帮忙看一下。" + prior["question"]
            action = core.preview(db, [dict(number=n, op="comment", value=body,
                                            version=core.fingerprint(current, True))])[0]["action"]
            prior.update(comment=action["token"], mentions=mentions)
            core.kv_put(db, key, prior)
            db.commit()
        if prior["mentions"] != mentions:
            raise ValueError("Participants changed. Reconcile comment")
        applied = core.apply_one(db, prior["comment"])
        prior["receipt"] = applied["receipt"]
        observed = next(core.fetch("pullRequest", n))
        if core._observed_comment(observed, prior["comment"], applied["action"]) != prior["receipt"]:
            raise ValueError("Cannot confirm invitation comment")
    prior["status"] = "done"
    core.kv_put(db, key, prior)
    return prior
