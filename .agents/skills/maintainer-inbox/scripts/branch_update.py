"""GitHub's merge-style Update branch. Never merge a PR into its base."""
import re
import time

import inbox as core

FIELDS = ("number state isDraft baseRefName baseRef{target{oid}} headRefName headRefOid "
          "mergeStateStatus mergeable isCrossRepository maintainerCanModify "
          "viewerCanUpdateBranch autoMergeRequest{enabledAt} mergeQueueEntry{id}")


def base_tip(pr):
    # baseRefOid can still refer to the previous base used by the PR.
    return ((pr.get("baseRef") or {}).get("target") or {}).get("oid")


def eligibility(db, pr):
    if pr["state"] != "OPEN" or pr["baseRefName"] != "dev":
        return "out_of_scope"
    if pr["isDraft"] is not False:
        return "draft"
    if pr["autoMergeRequest"] or pr["mergeQueueEntry"]:
        return "queued"
    if pr["mergeable"] == "CONFLICTING":
        return "conflict"
    if not pr["headRefName"] or (not pr["isCrossRepository"] and pr["headRefName"] in ("main", "dev", "master")):
        return "protected"
    hold = db.execute("SELECT inflight_token,decision_state,decision_until FROM items WHERE number=?",
                      (pr["number"],)).fetchone()
    if hold and (hold[0] or (hold[1] == "deferred" and (not hold[2] or hold[2] > core.today()))):
        return "paused"
    if not base_tip(pr) or pr["mergeable"] != "MERGEABLE" or pr["mergeStateStatus"] == "UNKNOWN":
        return "unknown"
    if pr["mergeStateStatus"] != "BEHIND":
        return "not_behind"
    if pr["viewerCanUpdateBranch"] is not True or (
            pr["isCrossRepository"] is not False and pr["maintainerCanModify"] is not True):
        return "no_permission"
    previous = core.kv_get(db, f"branch:{pr['number']}", {})
    if (previous.get("status") == "rejected" and previous["at"][:10] == core.today()
            and (previous["head"], previous["base"]) == (pr["headRefOid"], base_tip(pr))):
        return "rejected"
    return "eligible"


def plan(db, rows):
    # Include unchanged PRs: advancing dev need not touch the PR's updatedAt.
    result = {}
    for pr in rows:
        number = pr["number"]
        pending = core.kv_get(db, f"branch:{number}", {})
        state = "verify" if pending.get("status") == "pending" else eligibility(db, pr)
        result.setdefault(state, []).append(
            dict(number=number, head=pr["headRefOid"], base=base_tip(pr), version=core.summary(db, number)["version"])
            if state == "eligible" else number)
    return result


def save(db, record):
    core.kv_put(db, "branch:" + str(record["number"]), record)
    db.commit()  # Persist the attempt before the PUT, including across interruption.
    return record


def verify(db, record):
    n = record["number"]
    core.sync_numbers(db, [n])
    item = core.get_item(db, n)
    if not item or item["state"] != "OPEN":
        return save(db, dict(record, status="closed"))
    new = item["headRefOid"]
    if new == record["head"]:
        return record
    try:
        commit = core.api(f"repos/{core.REPO}/commits/{new}")
    except core.ApiError as exc:
        if exc.status != 404:
            raise
        # A fork's head may be visible before the commit endpoint catches up.
        return save(db, dict(record, verificationError=f"HTTP 404 reading {new}"))
    record.pop("verificationError", None)
    parents = [p["sha"] for p in commit["parents"]]
    exact = parents == [record["head"], record["base"]]
    return save(db, dict(record, status="updated" if exact else "changed",
                         newHead=new, parents=parents, verifiedAt=core.now_iso()))


def run(db, n, req):
    prior = core.kv_get(db, f"branch:{n}")
    if req["op"] == "check-branch" or (prior and prior["status"] == "pending"):
        return verify(db, prior) if prior and prior["status"] == "pending" else prior
    if req.get("approved") is not True or core.api("user")["login"] != "tisfeng":
        raise ValueError("Branch update requires maintainer authorization")
    core.sync_numbers(db, [n])
    if core.summary(db, n)["version"] != req.get("version"):
        # Commit the new snapshot for triage, not an update based on stale consent.
        db.commit()
        raise ValueError("PR activity changed, check for holds and rescan")
    pr = core.query(f"pullRequest(number:{n}){{{FIELDS}}}")["pullRequest"]
    if not pr or pr["number"] != n:
        raise ValueError("Missing pull request")
    state = eligibility(db, pr)
    if state != "eligible":
        return dict(number=n, status=state)
    head, base = pr["headRefOid"], base_tip(pr)
    if (not all(re.fullmatch("[0-9a-f]{40}", sha or "") for sha in (head, base))
            or (head, base) != (req.get("head"), req.get("base"))):
        raise ValueError("Stale branch update, rescan")
    if prior and prior["status"] == "updated" and prior["newHead"] == head and prior["base"] == base:
        return prior
    record = save(db, dict(number=n, head=head, base=base, at=core.now_iso(), status="pending"))
    try:
        core.api(f"repos/{core.REPO}/pulls/{n}/update-branch", {"expected_head_sha": head}, method="PUT")
    except core.ApiError as exc:
        if exc.status in core.DEFINITE_HTTP_REJECTIONS:
            return save(db, dict(record, status="rejected", error=str(exc), http=exc.status))
        record = save(db, dict(record, error=str(exc)))
    # HTTP 202 is only an acknowledgement. Never resend an uncertain request.
    for delay in (0, 2, 4):
        if delay:
            time.sleep(delay)
        record = verify(db, record)
        if record["status"] != "pending":
            break
    return record
