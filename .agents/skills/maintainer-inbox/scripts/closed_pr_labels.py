"""Retire workflow labels on terminal PRs only. Never replace the whole label set."""
import json
import os

import inbox as core
import policy

WORKFLOW = {name.casefold() for name in core.PR | core.ISSUE | core.PRIORITY | {
    "P3", core.ADMITTED, core.INVITED, core.CONFLICT, core.UI_LABEL, core.OWNER_LABEL, core.coord.LABEL}}
FIELDS = "id number state headRefOid closedAt labels(first:100){totalCount nodes{id name}}"
TERMINAL = {"MERGED", "CLOSED"}
CHECK_ERRORS = (core.ApiError, ValueError, OSError, KeyError, TypeError, StopIteration)


def plan(db, pr):
    n = pr["number"]
    labels = pr["labels"]["nodes"]
    if len(labels) != pr["labels"]["totalCount"]:
        raise ValueError(f"Incomplete labels on PR #{n}")
    remove = sorted(label["name"] for label in labels if label["name"].casefold() in WORKFLOW)
    result = dict(number=n, state=pr["state"], remove=remove,
                  keep=sorted(label["name"] for label in labels if label["name"] not in remove))
    if pr["state"] not in TERMINAL or not remove:
        return dict(result, status="skip")
    item = dict(pr, kind="pullRequest", labels=labels)
    locked = db.execute("SELECT inflight_token FROM items WHERE number=?", (n,)).fetchone()
    # A reviewer takeover stops automation. Explicit manual cleanup leaves that protection intact.
    manual = core.manual_trigger()
    merge = core.kv_get(db, f"mergeIssues:{n}")
    if (core.hard_hold(db, item) or (core.manual_review(db, item) and not manual)
            or core.pause_reason(db, item, directed=manual, manual=manual) or n in core.active_tasks(db)
            or (merge and not merge.get("verifiedAt"))
            or (locked and locked[0]) or core.kv_get(db, f"prPending:{n}")):
        return dict(result, status="protected")
    return dict(result, status="ready", token=core.digest([core.REPO, policy.trigger(), pr]))


def history(db):
    cursor = None
    rows = []
    while True:
        page = core.query(f"pullRequests(states:[CLOSED,MERGED],first:100,after:{core.encode(cursor)},"
                          f"orderBy:{{field:CREATED_AT,direction:ASC}}){{{core.PAGE} nodes{{{FIELDS}}}}}")["pullRequests"]
        rows.extend(plan(db, pr) for pr in page["nodes"])
        if not page["pageInfo"]["hasNextPage"]:
            return dict(scanned=len(rows), plans=[r for r in rows if r["status"] != "skip"])
        cursor = page["pageInfo"]["endCursor"]


def collect(db, day):
    """Backfill absent snapshots independently of the main event cursor."""
    if core.kv_get(db, "closedLabelDay") == day:
        return dict(status="covered")
    try:
        return history(db)
    except CHECK_ERRORS as exc:
        return dict(status="recheck", error=type(exc).__name__)


def discover(db, day, observed=None):
    report = observed or collect(db, day)
    if "status" in report:
        return report
    for row in report["plans"]:
        if row["status"] == "ready":
            core.kv_put(db, f"closedLabels:{row['number']}", dict(status="recheck"))
    core.kv_put(db, "closedLabelDay", day)
    return dict(status="scanned", scanned=report["scanned"])


def retire(db, number, *, approved=None, automatic=False):
    if core.api("user")["login"] != "tisfeng":
        raise ValueError("Expected maintainer account")
    pr = core.query(f"pullRequest(number:{number}){{{FIELDS}}}")["pullRequest"]
    if not pr or pr["number"] != number:
        raise ValueError("Expected a repository PR")
    result = plan(db, pr)
    if result["status"] != "ready" or not (approved or automatic):
        return result
    if not automatic and approved != result["token"]:
        raise ValueError("Stale closed PR label plan")
    if policy.trigger() != "manual" and not (automatic and policy.trigger() in ("webhook", "auto")
                                              and os.getenv("EASYDICT_MAINTENANCE") == "1"):
        raise policy.Blocked("Missing label cleanup authority")
    ids = [label["id"] for label in pr["labels"]["nodes"] if label["name"] in result["remove"]]
    if not automatic:
        policy.note(removedLabels=result["remove"])
    core.graphql("mutation{removeLabelsFromLabelable(input:{labelableId:" + core.encode(pr["id"])
                 + ",labelIds:" + core.encode(ids) + "}){labelable{... on PullRequest{number}}}}")
    live = next(core.fetch("pullRequest", number))
    core._upsert_item(db, live, fetched=True)
    names = {label["name"] for label in live["labels"]}
    if (live["state"] != pr["state"] or live["headRefOid"] != pr["headRefOid"]
            or any(name.casefold() in WORKFLOW for name in names) or not set(result["keep"]) <= names):
        raise ValueError("PR changed during cleanup. Inspect fresh labels before continuing")
    return dict(result, status="verified")


def cached(db):
    pending = {int(key.split(":")[1]) for key, in db.execute(
        "SELECT key FROM kv WHERE key GLOB 'closedLabels:*' AND json_extract(value,'$.status')='recheck'")}
    pending.update(n for n, raw in db.execute(
        "SELECT number,labels_json FROM items WHERE kind='pullRequest' AND state IN ('CLOSED','MERGED')")
        if any(name.casefold() in WORKFLOW for name in json.loads(raw)))
    return sorted(pending)


def on_close(db, number):
    item = core.get_item(db, number)
    if item and item["kind"] == "pullRequest" and any(
            label["name"].casefold() in WORKFLOW for label in item["labels"]):
        return finish(db, number)


def finish(db, number):
    """Label failures must not invalidate a confirmed merge or closure."""
    try:
        result = retire(db, number, automatic=True)
        if result["status"] == "skip":
            core._upsert_item(db, next(core.fetch("pullRequest", number)), fetched=True)
    except CHECK_ERRORS as exc:
        result = dict(number=number, status="recheck", error=type(exc).__name__)
    core.kv_put(db, f"closedLabels:{number}", dict(result, at=core.now_iso()))
    return result
