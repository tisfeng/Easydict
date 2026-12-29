"""Shared GitHub branch policy and unattended dev synchronization."""
from datetime import datetime
import re
import time

import inbox as core
import coordination as coord
import policy
from maintenance_time import manual_trigger, trigger

FIELDS = ("number state isDraft baseRefName baseRef{target{oid}} headRefName headRefOid headRepository{nameWithOwner defaultBranchRef{name}} "
          "mergeStateStatus mergeable isCrossRepository maintainerCanModify "
          "viewerCanUpdateBranch autoMergeRequest{enabledAt} mergeQueueEntry{id}")


def base_tip(pr):
    # baseRefOid can still refer to the previous base used by the PR.
    return ((pr.get("baseRef") or {}).get("target") or {}).get("oid")


def cooldown_until(db, pr):
    last = core.kv_get(db, f"verifiedBranch:{pr['number']}:{pr['headRefOid']}")
    if not last:
        pending = core.kv_get(db, f"creditPending:{pr['headRefOid']}")
        if pending and pending["number"] == pr["number"]:
            last = pending
    if not last or last.get("repair"):
        return 0
    # Rate-limit consecutive syncs without escalating an unchanged PR to a maintainer.
    previous = core.kv_get(db, f"verifiedBranch:{pr['number']}:{last['head']}", {}) if last.get("head") else {}
    window = (datetime.fromisoformat(previous["verifiedAt"]).timestamp() + 86400
              if previous and not previous.get("repair") else 0)
    item = core.get_item(db, pr["number"]) or pr
    ordinary = (0 if any(v["name"] == "P0" for v in item.get("labels", []))
                else datetime.fromisoformat(last["verifiedAt"]).timestamp() + 7200)
    return max(window, ordinary)


def blocked(db, pr, *, repairing=False, operation=None):
    item = core.get_item(db, pr["number"]) or pr
    if core.hard_hold(db, item):
        return "no_bot"
    directed = manual_trigger()
    if directed and core.restriction(db, item, operation):
        return "paused"
    manual = not directed and core.manual_review(db, item)
    if manual and (repairing or pr["mergeable"] != "CONFLICTING" or not core.manual_label(item)
                   or not manual.get("labeled")):
        return "manual_review"
    if pr["state"] != "OPEN" or pr["baseRefName"] != "dev":
        return "out_of_scope"
    if pr["isDraft"] is not False:
        return "draft"
    if pr["autoMergeRequest"] or pr["mergeQueueEntry"]:
        return "queued"
    if not pr["headRefName"] or (not pr["isCrossRepository"] and pr["headRefName"] in ("main", "dev", "master")):
        return "protected"
    default = ((pr.get("headRepository") or {}).get("defaultBranchRef") or {}).get("name")
    if default and default == pr["headRefName"]:
        return "protected"
    hold = db.execute("SELECT inflight_token,decision_state,decision_until FROM items WHERE number=?",
                      (pr["number"],)).fetchone()
    if hold and hold[0]:
        policy.note(blockingRule="inflight")
        return "paused"
    if (hold and hold[1] == "deferred" and (not hold[2] or hold[2] > core.today())
            and policy.automation_delay("deferred")):
        return "paused"
    if not base_tip(pr) or pr["mergeable"] not in ("MERGEABLE", "CONFLICTING") or pr["mergeStateStatus"] == "UNKNOWN":
        return "unknown"
    n = pr["number"]
    issue = core.kv_get(db, f"task:{n}", {}).get("issue")
    # Conflict publication separately verifies ownership of its active binding.
    if (repairing or pr["mergeable"] != "CONFLICTING") and {n, issue}.intersection(core.active_tasks(db)):
        return "busy"
    if repairing:
        if pr["mergeable"] != "MERGEABLE" or pr["mergeStateStatus"] == "BEHIND":
            return "sync_first"
        if ((issue or core.kv_get(db, f"waiting:{n}", {}).get("progress") == "pending")
                and policy.automation_delay("issue-task" if issue else "waiting")):
            return "paused"
    elif pr["mergeable"] == "MERGEABLE" and pr["mergeStateStatus"] != "BEHIND":
        return "not_behind"
    # The native Update branch action is unavailable on an up-to-date PR.
    # Editing its source requires base write access and explicit fork consent.
    if (not repairing and pr["mergeable"] != "CONFLICTING" and pr["viewerCanUpdateBranch"] is not True) or (
            pr["isCrossRepository"] is not False and pr["maintainerCanModify"] is not True):
        return "no_permission"
    if not directed:
        if pr["mergeable"] == "CONFLICTING" and not repairing:
            if not core.conflict_allowed(db, item):
                return "paused"
        elif item and core.pause_reason(db, item):
            return "paused"
    previous = core.kv_get(db, f"branch:{pr['number']}", {})
    if (previous.get("status") == "rejected" and previous["at"][:10] == core.today()
            and (previous["head"], previous["base"]) == (pr["headRefOid"], base_tip(pr))
            and policy.automation_delay("rejected")):
        return "rejected"
    if pr["mergeable"] == "CONFLICTING":
        return "conflict"


def save(db, record):
    core.kv_put(db, "branch:" + str(record["number"]), record)
    if record["status"] == "updated":
        core.kv_put(db, f"verifiedBranch:{record['number']}:{record['newHead']}", record)
    db.commit()  # Persist the attempt before the PUT, including across interruption.
    return record


def update(head, number):
    core.api(f"repos/{core.REPO}/pulls/{number}/update-branch", {"expected_head_sha": head}, method="PUT")


def ci(item):
    nodes = item.get("commits", {}).get("nodes", [])
    return (nodes[-1]["commit"].get("statusCheckRollup") or {}).get("state") if nodes else None


def discussion(item, original):
    heads = (original, item["headRefOid"])
    comments = [c for c in item["comments"] if not coord.routine_summary(c, heads)]
    return core.discussion_version(dict(item, comments=comments, headRefOid=None, baseRefOid=None, commits=None))


def signed_update(commit):
    return ((commit.get("committer") or {}).get("login") == "web-flow"
            and (commit.get("author") or {}).get("login") == "tisfeng"
            and commit["commit"]["verification"]["verified"] is True)


def baseline(db, item):
    """Carry a prior decision only across consecutive verified updates, never an author edit."""
    n = item["number"]
    signal = core.pr_signal(item)
    origin = dict(head=item["headRefOid"], base=item["baseRefOid"], signal=signal)
    if echo(db, item):
        wait = core.kv_get(db, f"waiting:{n}") or {}
        if signal not in (wait.get("signal"), core.review_evidence(db, n).get("signal")):
            origin = core.kv_get(db, f"branch:{n}").get("origin", origin)
    return dict(discussion=discussion(item, item["headRefOid"]), origin=origin)


def sync_progress(db, item):
    if not echo(db, item) or core.ui_blocked(db, item):
        return None
    n = item["number"]
    origin = core.kv_get(db, f"branch:{n}").get("origin")
    if not origin:
        return None
    wait = core.kv_get(db, f"waiting:{n}") or {}
    if wait.get("state") == "shown" or wait.get("stage") == "manual":
        # A maintainer can reconfirm the same wait after the branch has synced.
        return "check_handoff" if wait.get("signal") in (origin["signal"], core.pr_signal(item)) else None
    if wait and wait.get("signal") != origin["signal"]:
        return None
    task = core.kv_get(db, f"task:{n}") or {}
    evidence = core.review_evidence(db, n)
    if (task.get("result") == "pass" and task.get("step") == "finish"
            and task.get("thread") and task["thread"] == evidence.get("independent_review")
            and (task.get("head"), task.get("base")) == (origin["head"], origin["base"])
            and all(evidence.get(k) == v for k, v in origin.items())):
        return "verify_sync"


def echo(db, item):
    record = core.kv_get(db, f"branch:{item['number']}") or {}
    return (record.get("status") == "updated" and bool(record.get("discussion")) and item["state"] == "OPEN"
            and record.get("newHead") == item["headRefOid"] and record.get("base") == item["baseRefOid"]
            and record["discussion"] == discussion(item, record["head"])
            and coord.codex_summary(item) not in ("findings", "failed", "inspect")
            and ci(item) in (None, "EXPECTED", "PENDING", "SUCCESS"))


def candidate(db, row, item):
    n = row["number"]
    labels = {label["name"] for label in item["labels"]}
    prior = core.kv_get(db, f"branch:{n}") or {}
    dev = core.kv_get(db, f"prDevelopment:{n}") or {}
    wait = core.kv_get(db, f"waiting:{n}") or {}
    return (item["headRefOid"] == row["headRefOid"] and ci(item) == "SUCCESS"
            and (core.ADMITTED in labels or (item.get("author") or {}).get("login") == "tisfeng")
            and not labels.intersection({core.UI_LABEL, "needs author", "needs redesign", core.CONFLICT})
            and wait.get("state") != "author" and wait.get("progress") != "pending"
            and not core.kv_get(db, f"uiPending:{n}")
            and (core.kv_get(db, f"follow:{n}") or {}).get("stage") in (None, "merge")
            and not core.development_active(dev) and "previousBinding" not in dev
            and prior.get("status") not in ("pending", "credit-unverified")
            and not core.restriction(db, item, "update-branch")
            and not blocked(db, row))


def sync_one(db, row, authorize):
    n = row["number"]
    old = core.get_item(db, n)
    if not old or old["headRefOid"] != row["headRefOid"]:
        return False
    until = cooldown_until(db, row)
    if until > time.time() and not blocked(db, row):
        core.kv_put(db, "syncAfter", min(until, core.kv_get(db, "syncAfter") or until))
        return True
    if not candidate(db, row, old):
        return True
    # Do not consume an intervening label, discussion or author change.
    live = next(core.fetch("pullRequest", n))
    if core.fingerprint(old, True) != core.fingerprint(live, True):
        return False
    fresh = core.query(f"pullRequest(number:{n}){{{FIELDS}}}")["pullRequest"]
    if fresh != row or not candidate(db, fresh, live):
        return False
    head, base = row["headRefOid"], base_tip(row)
    if not all(re.fullmatch("[a-f0-9]{40}", oid or "") for oid in (head, base)) or not authorize():
        return False
    record = save(db, dict(number=n, head=head, base=base, at=core.now_iso(), status="pending",
                           **baseline(db, old)))
    try:
        update(head, n)
    except core.ApiError as exc:
        if exc.status in core.DEFINITE_HTTP_REJECTIONS:
            save(db, dict(record, status="rejected", http=exc.status))
        return False
    for delay in (0, 1, 2):
        if delay:
            time.sleep(delay)
        current = next(core.fetch("pullRequest", n))
        new = current["headRefOid"]
        if new != head:
            break
    else:
        return False  # Leave the pending receipt for reconciliation, never retry the PUT.
    commit = core.api(f"repos/{core.REPO}/commits/{new}")
    parents = [p["sha"] for p in commit["parents"]]
    if parents != [head, base] or not signed_update(commit):
        save(db, dict(record, status="changed", newHead=new, parents=parents))
        return False
    save(db, dict(record, status="updated", newHead=new, parents=parents, verifiedAt=core.now_iso()))
    return accept_echo(db, current)


def accept_echo(db, item):
    if not echo(db, item) or core.kv_get(db, f"uiPending:{item['number']}"):
        return False
    # Refresh the cached snapshot without waking the review queue or changing approvals.
    core.store_item(db, item, core.now_iso())
    key = f"codex:{item['number']}"
    clock = coord.clock_for(item, core.kv_get(db, key), time.time())
    if clock:
        core.kv_put(db, key, dict(clock, waiting=False))
    return True


def scan(db, authorize, exclude=()):
    quiet = True
    core.kv_put(db, "syncAfter", None)
    previous = core.kv_get(db, "branchSnapshot", {}).get("rows", {})
    for page in core.open_pages("pullRequest", FIELDS, 50):
        for row in page:
            if row["baseRefName"] != "dev" or row["isDraft"]:
                continue
            before = previous.get(str(row["number"]), {})
            if (row["mergeable"] not in ("MERGEABLE", "CONFLICTING")
                    or row["mergeStateStatus"] == "UNKNOWN"
                    or (before.get("mergeable") == "CONFLICTING") != (row["mergeable"] == "CONFLICTING")):
                quiet = False
            elif (row["mergeStateStatus"] == "BEHIND" and row["number"] not in exclude
                  and not sync_one(db, row, authorize)):
                quiet = False
    return quiet


def handle(db, event, authorize):
    if trigger() != "webhook" or event.get("wake"):
        return False
    events = event.get("events", {})
    exclude = set(event["numbers"])
    for n in event["numbers"]:
        kinds = set(events.get(str(n), []))
        # A suite can list pull requests in forks using this branch. A known
        # Issue number in this repository cannot be a local PR.
        if kinds == {"check_suite"} and (core.get_item(db, n) or {}).get("kind") == "issue":
            exclude.remove(n)
        elif (kinds and kinds <= {"pull_request", "check_suite", "issue_comment"}
              and (core.kv_get(db, f"branch:{n}") or {}).get("discussion")
              and accept_echo(db, next(core.fetch("pullRequest", n)))):
            exclude.remove(n)
    quiet = not exclude and (not event.get("scan") or events.get("0") == ["push"])
    if event.get("pushes"):
        if core.api("user")["login"] != "tisfeng":
            return False
        quiet = scan(db, authorize, exclude) and quiet
    # Keep every delivery ID for the final acknowledgement, but only dispatch
    # the numbers that still need attention in a mixed batch.
    event["numbers"] = sorted(exclude)
    return quiet
