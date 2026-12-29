"""GitHub's merge-style Update branch. Never merge a PR into its base."""
from datetime import datetime
from pathlib import Path
import os
import re
import time
import subprocess

import conflict
import contribution
import repair

import inbox as core
import policy
from maintenance_time import manual_trigger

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


def repair_sync(db, item, base, action):
    """A reviewed correction needs a synchronized tree before preview-repair can run."""
    n = item["number"]
    decision = core.latest_decision(db, n)
    if (decision.get("repairBase") != base or decision.get("state") != "test"
            or decision.get("pending_manual") or decision.get("progress") == "pending"
            or not core.version_matches(item, decision.get("version"))
            or core.ui_blocked(db, item) or core.kv_get(db, f"task:{n}", {}).get("issue")
            or core.classification(item)[0] != {"in progress"}
            or core.kv_get(db, f"waiting:{n}", {}).get("signal") != core.pr_signal(item)):
        return False
    commits = item.get("commits", {}).get("nodes", [])
    ci = commits and (commits[-1]["commit"].get("statusCheckRollup") or {}).get("state")
    return action in ("check_ci", "verify_threads") and ci in ("FAILURE", "ERROR", "SUCCESS")


def eligibility(db, pr, *, repairing=False, operation=None):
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
    if not directed and not repairing:
        # Import here because workflow uses this module for conflict routing.
        import workflow
        if item.get("headRefOid") != pr["headRefOid"] or not core.get_item(db, n):
            return "not_ready"
        action = workflow.next_action(db, item)[0]
        if action == "merge":
            if operation and workflow.merge_readiness(db, item, live=True) != "merge":
                return "not_ready"
        elif not repair_sync(db, item, base_tip(pr), action):
            return "not_ready"
    if not directed and not repairing and item and time.time() < cooldown_until(db, pr):
        return "cooldown"
    return "eligible"


def plan(db, rows):
    # Include unchanged PRs: advancing dev need not touch the PR's updatedAt.
    numbers = [pr["number"] for pr in rows]
    if len(set(numbers)) != len(numbers):
        return {"unknown": sorted(set(numbers))}
    result = {}
    for pr in rows:
        number = pr["number"]
        pending = core.kv_get(db, f"branch:{number}", {})
        state = "verify" if pending.get("status") == "pending" else eligibility(db, pr)
        if state in ("eligible", "conflict", "cooldown"):
            item = core.get_item(db, number)
            if not item or item.get("headRefOid") != pr["headRefOid"]:
                state = "changed"
        flags = {}
        if state == "conflict" and not manual_trigger() and core.mechanical_only(db, item):
            flags["mechanicalOnly"] = True
        result.setdefault(state, []).append(
            dict(number=number, head=pr["headRefOid"], base=base_tip(pr), version=core.summary(db, number)["version"], **flags)
            if state in ("eligible", "conflict") else number)

    def priority(row):
        n = row["number"]
        labels = {v["name"] for v in core.get_item(db, n)["labels"]}
        return (sorted(labels & core.PRIORITY) or ["P3"], not core.kv_get(db, f"uiPending:{n}"), n)

    for group in ("eligible", "conflict"):
        if group in result:
            result[group].sort(key=priority)
    return result


def schedule_retry(db, groups):
    numbers = sorted(groups.get("unknown", []))
    previous = core.kv_get(db, "branchRetry", {})
    if not numbers:
        if previous:
            core.kv_put(db, "branchRetry", {})
        return None
    now = int(time.time())
    attempt = 0
    if previous.get("numbers") == numbers:
        if previous["due"] > now:
            return previous
        if previous["attempt"] >= 2:
            core.kv_put(db, "branchRetry", {})
            return None
        attempt = previous["attempt"] + 1
    retry = dict(numbers=numbers, attempt=attempt, due=now + (30, 120, 300)[attempt])
    core.kv_put(db, "branchRetry", retry)
    return retry


def save(db, record):
    core.kv_put(db, "branch:" + str(record["number"]), record)
    if record["status"] == "updated":
        core.kv_put(db, f"verifiedBranch:{record['number']}:{record['newHead']}", record)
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
    expected = [record["head"]] if record.get("repair") else [record["head"], record["base"]]
    exact = parents == expected and new == record.get("commit", new)
    if exact and "conflicts" in record:
        live = core.query(f"pullRequest(number:{n}){{{FIELDS}}}")["pullRequest"]
        if not live or live["headRefOid"] != new or base_tip(live) != record["base"]:
            return save(db, dict(record, status="changed", newHead=new, parents=parents))
        record.update(mergeable=live["mergeable"], newHead=new, parents=parents)
        if live["mergeable"] not in ("CONFLICTING", "MERGEABLE"):
            return save(db, record)
        if live["mergeable"] == "CONFLICTING":
            return save(db, dict(record, status="still-conflicting"))
    if exact and record.get("credits"):
        # Persist the push before querying attribution. A failed lookup must never replay it.
        record = dict(record, status="credit-unverified", newHead=new, parents=parents,
                      verifiedAt=core.now_iso())
        core.kv_put(db, "creditPending:" + new, record)
        save(db, record)
        return verify_credits(db, record)
    return save(db, dict(record, status="updated" if exact else "changed",
                         newHead=new, parents=parents, verifiedAt=core.now_iso()))


def verify_credits(db, record):
    receipt = contribution.verify(record["newHead"], record["credits"])
    db.execute("DELETE FROM kv WHERE key=?", ("creditPending:" + record["newHead"],))
    result = dict(record, status="updated", creditReceipt=receipt)
    if core.kv_get(db, f"branch:{record['number']}") == record:
        return save(db, result)
    # A later push owns the branch record. Reconcile only the older SHA.
    core.kv_put(db, f"verifiedBranch:{record['number']}:{record['newHead']}", result)
    return result


def _current_thread():
    return (os.getenv("ANTIGRAVITY_CONVERSATION_ID") or os.getenv("CODEX_THREAD_ID") or "").strip() or None


def owns_direct_task(dev):
    thread = _current_thread()
    return (manual_trigger() and dev["step"] == "bind"
            and (not thread or not dev.get("thread") or dev["thread"] == thread)
            and Path(dev["worktree"]) == Path.cwd())


def conflict_task(db, n, mechanical):
    dev = core.kv_get(db, f"prDevelopment:{n}", {})
    if "previousBinding" in dev:
        if not owns_direct_task(dev):
            raise ValueError("Manual PR task belongs to another workspace")
        return None, dev
    if dev.get("localConflict") and core.development_active(dev):
        return None, dev
    issue = None if mechanical else core.kv_get(db, f"task:{n}", {}).get("issue")
    return issue, core.kv_get(db, f"task:{issue}", {}) if issue else dev


def finish_local(db, record, thread):
    # Remote success was committed first. Local recovery must never retry the push.
    if not record or record.get("status") != "updated" or "conflicts" not in record:
        return record
    n = record["number"]
    issue, task = conflict_task(db, n, record.get("mechanicalOnly"))
    if (not thread or record.get("thread") != thread or task.get("thread") != thread
            or task.get("step") not in ("bind", "finish") or task.get("branch") != record["branch"]
            or (issue and task.get("pr") != n) or not task.get("worktree")
            or Path(task["worktree"]).resolve() != Path.cwd().resolve()
            or ("previousBinding" not in task and Path.cwd().resolve() == Path(__file__).resolve().parents[4])):
        raise ValueError("Run in the original bound conflict worktree")
    try:
        if (record.get("workspace") or {}).get("worktree") != str(Path.cwd().resolve()):
            raise ValueError("Original worktree required")
        conflict.finalize_merge(record)
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        return save(db, dict(record, localCleanup="pending", cleanupError=str(exc)[:240]))
    record.pop("cleanupError", None)
    return save(db, dict(record, localCleanup="clean"))


def run(db, n, req):
    prior = core.kv_get(db, f"branch:{n}")
    if req["op"] == "check-branch" or (prior and prior["status"] == "pending"):
        if prior and prior["status"] == "pending":
            prior = verify(db, prior)
        elif prior and prior["status"] == "credit-unverified":
            prior = verify_credits(db, prior)
        if req["op"] == "check-branch" and req.get("finishLocal") is True:
            if not prior or prior.get("commit") != req.get("commit") or not prior.get("commit"):
                raise ValueError("Expected exact published commit")
            live = core.query(f"pullRequest(number:{n}){{{FIELDS}}}")["pullRequest"]
            if (not live or live["headRefOid"] != prior["commit"] or live["headRefName"] != prior["branch"]
                    or (live.get("headRepository") or {}).get("nameWithOwner") != prior["repository"]):
                raise ValueError("Remote branch changed")
            return finish_local(db, prior, req.get("thread"))
        return prior
    dev = core.kv_get(db, f"prDevelopment:{n}", {})
    if "previousBinding" in dev and not owns_direct_task(dev):
        return dict(number=n, status="busy", reason="Manual PR task in progress")
    if core.development_active(dev) and (dev.get("localConflict") or dev.get("manualTask")) and not (
            manual_trigger()
            and (not _current_thread() or not dev.get("thread") or dev.get("thread") == _current_thread())
            and req["op"] in ("conflict-plan", "preview-conflict", "resolve-conflict")):
        return dict(number=n, status="busy", reason="Manual conflict task is local only")
    repairing = req["op"] in ("preview-repair", "apply-repair")
    planning = req["op"] == "conflict-plan"
    preview = planning or req["op"] in ("preview-conflict", "preview-repair")
    if (not preview and req.get("approved") is not True) or core.api("user")["login"] != "tisfeng":
        raise ValueError("Branch update requires maintainer authorization")
    core.sync_numbers(db, [n])
    if not core.version_matches(core.get_item(db, n), req.get("version")):
        # Commit the new snapshot for triage, not an update based on stale consent.
        db.commit()
        if planning:
            return dict(number=n, status="stale")
        raise ValueError("PR activity changed, check for holds and rescan")
    selection = f"pullRequest(number:{n}){{{FIELDS}}}"
    resolving = planning or req["op"] in ("preview-conflict", "resolve-conflict")
    data = core.query(("viewerPermission " if repairing or resolving else "") + selection)
    if (repairing or resolving) and data.get("viewerPermission") not in ("ADMIN", "MAINTAIN", "WRITE"):
        return dict(number=n, status="no_permission")
    pr = data["pullRequest"]
    if not pr or pr["number"] != n:
        raise ValueError("Missing pull request")
    operation = "conflict" if resolving else "repair" if repairing else "update-branch"
    directed = manual_trigger()
    mechanical = not directed and core.mechanical_only(db, core.get_item(db, n))
    if not mechanical or not resolving:
        core.guard(db, core.get_item(db, n), {}, operation=operation)
    state = eligibility(db, pr, repairing=repairing, operation=operation)
    if state != ("conflict" if resolving else "eligible"):
        policy.note(reason=state)
        return dict(number=n, status=state)
    head, base = pr["headRefOid"], base_tip(pr)
    if (not all(re.fullmatch("[0-9a-f]{40}", sha or "") for sha in (head, base))
            or (head, base) != (req.get("head"), req.get("base"))):
        if planning:
            return dict(number=n, status="stale")
        raise ValueError("Stale branch update, rescan")
    if dev.get("localConflict") and core.development_active(dev) and dev["localConflict"] != dict(head=head, base=base):
        raise ValueError("Manual conflict revisions changed")
    if not repairing and prior and prior["status"] == "updated" and prior["newHead"] == head and prior["base"] == base:
        return prior
    record = dict(number=n, head=head, base=base, at=core.now_iso(), status="pending")
    if resolving or repairing:
        target = conflict.destination(pr)
        method = req.get("manualResolution")
        if resolving:
            issue, task = conflict_task(db, n, mechanical)
        if planning:
            if (issue or n) in core.active_tasks(db) and (not task.get("thread") or task["thread"] != req.get("thread")):
                return dict(number=n, status="busy")
            tree, paths = conflict.automatic_merge(head, base)
            if tree:
                try:
                    conflict.validate(head, base, tree, mechanical=mechanical)
                except ValueError as exc:
                    return dict(number=n, status="blocked", reason=str(exc))
            elif mechanical:
                return dict(number=n, status="needs_decision", paths=paths)
            elif any(path.endswith(".pbxproj") or not conflict.git("--literal-pathspecs", "ls-tree", base, "--", path)
                     for path in paths):
                return dict(number=n, status="port_required", paths=paths)
            return dict(number=n, status="automatic" if tree else "mechanical", tree=tree,
                        paths=paths, mechanicalOnly=mechanical)
        if repairing:
            if core.get_item(db, n)["headRefOid"] != head:
                raise ValueError("Refresh PR before repair")
            details = repair.candidate(head, base, req.get("tree", ""))
        else:
            port = req.get("portPaths")
            if ((mechanical and not task.get("mechanicalOnly"))
                    or (issue or n) not in core.active_tasks(db) or task.get("step") != "bind"
                    or not task.get("thread") or task["thread"] != req.get("thread")
                    or task.get("branch") != target["branch"]
                    or Path(task["worktree"]).resolve() != Path.cwd().resolve()
                    or Path(task["worktree"]).resolve() != Path(conflict.git("rev-parse", "--show-toplevel").decode().strip()).resolve()
                    or conflict.git("write-tree").decode().strip() != req.get("tree")
                    or conflict.git("rev-parse", "HEAD").decode().strip() != head):
                raise ValueError("Expected the bound conflict development task at the PR head")
            details = conflict.validate(head, base, req.get("tree", ""), method, port_paths=port,
                                        mechanical=mechanical)
            if mechanical:
                details["mechanicalOnly"] = True
            details["thread"] = task["thread"]
            details["workspace"] = conflict.merge_workspace()
        credits = contribution.prepare(db, req)
        if credits and (not core.members_current(db, req) or not core.members_current(db, req, live=True)):
            raise ValueError("Contribution source changed, refresh before publishing")
        snapshot = dict(number=n, version=req["version"], head=head, base=base, **target, **details,
                        credits=credits, members=req.get("members", {}))
        if directed:
            snapshot["manualScope"] = operation
        if preview:
            return dict(snapshot, token=core.digest(snapshot))
        if req.get("token") != core.digest(snapshot) or any(req.get(k) != v for k, v in snapshot.items()):
            raise ValueError("Branch preview changed")
        if repairing or "portPaths" in details:
            record.update(repair.require_evidence(req, core.ui_blocked(db, core.get_item(db, n))))
        else:
            for key in ("riskReason", "validation", "independentReview"):
                if not isinstance(req.get(key), str) or not req[key].strip():
                    raise ValueError(f"Missing {key}")
                record[key] = req[key]
        subject = (f"fix: address verified findings in PR #{n}" if repairing
                   else f"Merge dev into PR #{n} and resolve conflicts")
        message = subject
        if credits:
            message += "\n\n" + "\n".join("Co-authored-by: " + c["author"] for c in credits)
            contribution.check_trailers(credits, message)
        parents = ["-p", head] if repairing else ["-p", head, "-p", base]
        commit = conflict.git("commit-tree", details["tree"], *parents, "-m", message).decode().strip()
        record.update(target, **details, commit=commit, credits=credits)
    if resolving or repairing:
        live = next(core.fetch("pullRequest", n))
        source = core.query(selection)["pullRequest"]
        if (not source or source != pr or not core.version_matches(live, req.get("version")) or core.hard_hold(db, live)
                or (directed and core.restriction(db, live, operation))
                or (not directed and core.mechanical_only(db, live) != mechanical)):
            raise ValueError("PR changed before push")
    save(db, record)
    try:
        if resolving or repairing:
            conflict.publish(record)
        else:
            core.api(f"repos/{core.REPO}/pulls/{n}/update-branch", {"expected_head_sha": head}, method="PUT")
    except conflict.Rejected as exc:
        return save(db, dict(record, status="rejected", error=str(exc)))
    except (OSError, subprocess.SubprocessError) as exc:
        record = save(db, dict(record, error=str(exc)))
    except core.ApiError as exc:
        if exc.status in core.DEFINITE_HTTP_REJECTIONS:
            return save(db, dict(record, status="rejected", error=str(exc), http=exc.status))
        record = save(db, dict(record, error=str(exc)))
    # HTTP 202 is only an acknowledgement. Never resend an uncertain request.
    for delay in (0, 1, 2):
        if delay:
            time.sleep(delay)
        record = verify(db, record)
        if record["status"] != "pending":
            break
    return finish_local(db, record, req["thread"]) if resolving else record
