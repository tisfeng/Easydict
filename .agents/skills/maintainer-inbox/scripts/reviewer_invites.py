"""Technical review requests for Easydict. Only the host decides whether to invite."""
from collections import Counter, defaultdict
from datetime import datetime, timezone
import json
from pathlib import PurePosixPath
import time

import inbox as core
import pr_review
import review_report

ROOT = "repos/" + core.REPO


def pages(path):
    # Pull listings include full bodies even when counting reviewer load.
    size = 10 if path == "pulls" else 100
    page = 1
    while True:
        rows = core.api(f"{ROOT}/{path}?per_page={size}&page={page}")
        yield from rows
        if len(rows) < size:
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
    elif len(files) > 8:
        files = set(sorted(files)[:8])
    if not files:
        raise ValueError("No changed files to rank reviewers")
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


def reviewable(item):
    blocked = {"needs triage", "needs author", "needs maintainer", "needs redesign", core.CONFLICT}
    return (item["kind"] == "pullRequest" and item["state"] == "OPEN" and not item["isDraft"]
            and item["baseRefName"] == "dev" and item.get("reviewDecision") != "CHANGES_REQUESTED"
            and all(t["isResolved"] for t in item["reviewThreads"])
            and not blocked.intersection(l["name"] for l in item["labels"]))


def accepted(item, review, evidence):
    """Both invitation and merge need an independent pass on the exact revisions."""
    thread = review.get("thread")
    return (review.get("step") == "finish" and review.get("result") == "pass"
            and isinstance(thread, str) and thread.strip() and thread == evidence.get("independent_review")
            and all(r.get("head") == item["headRefOid"] and r.get("base") == item["baseRefOid"]
                    for r in (review, evidence))
            and bool(evidence.get("scenarios"))
            and all(s.get("status") == "pass" and all(isinstance(s.get(k), str) and s[k].strip()
                    for k in ("input", "expected", "actual")) for s in evidence["scenarios"]))


def gate(db, item, operation=None):
    if core.restriction(db, item, operation) or core.ui_blocked(db, item) or pr_review.owner_review(item):
        return False
    n = item["number"]
    prior = core.kv_get(db, f"invitation:{n}", {})
    if prior.get("status") == "done" and prior.get("head") != item["headRefOid"]:
        return False
    review = core.kv_get(db, f"task:{n}", {})
    held = db.execute("SELECT pending_manual,inflight_token,decision_state,evidence_json FROM items WHERE number=?", (n,)).fetchone()
    commits = item.get("commits", {}).get("nodes", [])
    waiting = core.kv_get(db, f"waiting:{n}")
    ev = json.loads(held[3] or "{}")
    return (reviewable(item) and held[0] and not held[1] and held[2] == "shown"
            and waiting is not None and waiting.get("progress") in ("public", "unchanged")
            and waiting["signal"] == ev.get("signal") == core.pr_signal(item)
            and review.get("stage") == "manual" and accepted(item, review, ev)
            and pr_review.assess(ev)["route"] == "approval"
            and all(isinstance(ev.get(k), str) and ev[k].strip()
                    for k in ("need", "approach", "implementation", "verification"))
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
    return sorted(involved), targets if not removed or len(targets) == missing else []


def followup_targets(prior, candidates, requested, reviewed, removed, now, *, purpose="review", responders=()):
    if (not prior or prior["status"] != "done" or not prior.get("receipt")
            or ("reminder" in prior and not prior["reminder"].get("receipt"))):
        return [], []
    original = set(prior["targets"])
    if (prior.get("purpose", "review") != purpose or responders or not original <= requested
            or original & (removed | reviewed)):
        return [], []
    elapsed = now - prior["at"]
    if elapsed >= 72 * 3600:
        return [], [c["login"] for c in candidates if c["login"] not in requested | removed | reviewed][:1]
    if elapsed >= 48 * 3600 and not prior.get("reminder"):
        return sorted(original), []
    return [], []


def invitation_body(mentions, prior, current):
    body = " ".join("@" + name for name in mentions) + " 麻烦有空帮忙看一下。" + prior["question"]
    if prior.get("report") and not review_report.published(current):
        body += "\n\n" + prior["report"]
    return body


def run(db, req, item):
    n = item["number"]
    if item["kind"] != "pullRequest" or not (item.get("author") or {}).get("login"):
        raise ValueError("PR with known author required")
    key = f"invitation:{n}"
    prior = core.kv_get(db, key)
    op = req["op"]
    original = prior
    backup = core.kv_get(db, f"backup:{n}")
    if op == "backup":
        key, prior = f"backup:{n}", backup
    if op in ("invite", "backup") and prior and prior["status"] in ("done", "failed"):
        return prior
    if not gate(db, item, op):
        if op != "reviewers":
            raise ValueError("Complete independent review and validation before inviting")
        return dict(number=n, version=core.fingerprint(item, True), sender=core.comment_bot.SLUG,
                    ready=False, purpose="review", remind=[], backup=backup, extra=[], candidates=[],
                    involved=[], targets=[], prior=prior)
    people = {u["login"] for u in pages("collaborators") if u["type"] == "User" and u["permissions"]["push"]}
    people -= {"tisfeng", item["author"]["login"]}
    requested, reviewed, removed = participants(n, item, people)
    candidates = rank(db, item, people - removed, req.get("focus"))
    involved, targets = selection(candidates, requested, reviewed, removed)
    purpose = "review"
    responders = {(c.get("author") or {}).get("login")
                  for c in item["comments"] + item["reviews"] + [c for t in item["reviewThreads"] for c in t["comments"]]
                  if original and c.get("updatedAt") and datetime.fromisoformat(
                      c["updatedAt"].replace("Z", "+00:00")).timestamp() >= original["at"]}
    remind, extra = followup_targets(original, candidates, requested, reviewed, removed, time.time(),
                                     purpose=purpose, responders=people & responders)
    if op == "backup":
        targets = extra
    plan = dict(number=n, version=core.fingerprint(item, True), sender=core.comment_bot.SLUG,
                ready=True, purpose=purpose, remind=remind, backup=backup, extra=[] if backup else extra,
                candidates=candidates, involved=involved, targets=[] if prior else targets, prior=prior)
    if req["op"] == "reviewers":
        return plan
    if (req.get("version") != plan["version"] or req.get("approved") is not True
            or core.api("user")["login"] != "tisfeng"):
        raise ValueError("Missing current review, maintainer approval or matching version")
    if req.get("purpose") != purpose:
        raise ValueError("Confirm current invitation purpose")
    if op == "remind":
        if not remind or remind != req.get("targets") or backup:
            raise ValueError("No outstanding reminder")
    elif prior:
        if prior.get("purpose", "review") != purpose:
            raise ValueError("Invitation purpose changed")
        targets = prior["targets"]
    else:
        question = req.get("question", "").strip()
        if not targets or targets != req.get("targets"):
            raise ValueError("Insufficient, duplicate or changed reviewers")
        if not question:
            raise ValueError("Provide a public technical question for reviewers")
        ev = pr_review.evidence(db, n)
        report = None
        if op == "invite" and not review_report.published(item):
            if not isinstance(req.get("report"), dict):
                raise ValueError("Preview the public review report before inviting")
            report = review_report.current(item, ev, req["report"], db=db, automatic=not core.manual_trigger())
        elif ev["risk"] == "feature" and not core.owner_pr(item):
            question += " " + pr_review.PRODUCT + " " + ev["tradeoff"] + " " + ev["recommendation"]
        if core.owner_pr(item) and core.OWNER_MENTION.search(question):
            raise ValueError("Omit the owner mention from the review question")
    live = next(core.fetch("pullRequest", n))
    core.guard(db, live, {}, operation=op)
    info = core.api(f"{ROOT}/pulls/{n}")
    if (core.fingerprint(live, True) != plan["version"] or info["mergeable"] is not True
            or info["mergeable_state"] not in ("clean", "blocked", "behind")
            or info["head"]["sha"] != item["headRefOid"]
            or (info["mergeable_state"] != "behind" and info["base"]["sha"] != item["baseRefOid"])
            or info.get("auto_merge") or info["draft"] or info["state"] != "open"):
        raise ValueError("PR changed or blocked")
    if not prior or op == "remind":
        current_people = participants(n, live, people)
        if current_people != (requested, reviewed, removed):
            raise ValueError("Participants changed. Recheck invitations")
        if op == "remind":
            body = " ".join("@" + u for u in remind) + " 有空时麻烦帮忙看一下上面的评审请求，谢谢。"
            action = core.preview(db, [dict(number=n, op="comment", purpose="request", value=body, version=plan["version"])])[0]["action"]
            prior["reminder"] = dict(token=action["token"], at=int(time.time()))
            core.kv_put(db, key, prior)
            db.commit()
            sent = core.apply_one(db, action["token"])
            if not sent.get("receipt"):
                raise ValueError("Reminder not verified. Reconcile token")
            prior["reminder"]["receipt"] = sent["receipt"]
            core.kv_put(db, key, prior)
            return prior
        token = core.comment_bot.installation_token(core.api, core.ROOT, "pullRequest")
        prior = dict(targets=targets, purpose=purpose, question=question, report=report, status="pending", at=int(time.time()),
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
            if not gate(db, current, op):
                raise ValueError("Recheck PR before mentioning reviewers")
            core._upsert_item(db, current)
            body = invitation_body(mentions, prior, current)
            action = core.preview(db, [dict(number=n, op="comment", purpose="request", value=body,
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
