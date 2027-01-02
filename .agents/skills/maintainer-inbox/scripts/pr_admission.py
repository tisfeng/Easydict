"""Invitation decisions for the bound local patrol. Never execute fork content."""
from datetime import datetime, timezone
from html import unescape
from html.parser import HTMLParser
import json
import os
import re
from urllib.parse import quote

import inbox as core
from inbox import api, kv_get, kv_put, now_iso, comment_bot
from issue_refs import extract_text_references, mask_hidden

ROOT = "repos/" + core.REPO
LABEL = core.ADMITTED
COMMAND = re.compile(r"/(?:(invite|revoke)(?: @([A-Za-z0-9][A-Za-z0-9-]{0,38}))?|(accept))")


def policy():
    raw = None
    page = 1
    while True:
        data = api(f"{ROOT}/actions/variables?per_page=100&page={page}")
        variables = data.get("variables", [])
        raw = next((v["value"] for v in variables if v["name"] == "PR_INVITATIONS"), None)
        if raw is not None or len(variables) < 100:
            break
        page += 1
    if raw is None:
        return {"mode": "open"}
    p = json.loads(raw)
    if p["mode"] not in ("open", "paused", "invite-only"):
        raise ValueError("Invalid PR mode")
    if p["mode"] != "open":
        if type(p["from"]) != int or p["from"] <= 0 or not re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ", p["since"]):
            raise ValueError("Missing PR rollout boundary")
        datetime.strptime(p["since"], "%Y-%m-%dT%H:%M:%SZ")
        if not isinstance(p.get("allow", []), list) or any(type(x) != int or x <= 0 for x in p.get("allow", [])):
            raise ValueError("Expected GitHub numeric IDs")
    return p


class InvitationText(HTMLParser):
    """Read only plain paragraph lines and GitHub mentions outside quotes and code."""

    def __init__(self):
        super().__init__()
        self.parts = []
        self.stack = []

    def handle_starttag(self, tag, attrs):
        if tag in ("p", "br"):
            self.parts.append("\n")
        if tag == "br":
            return
        if tag == "a" and "user-mention" in (dict(attrs).get("class") or "").split():
            tag = "mention"
        if tag not in ("p", "mention"):
            self.parts.append("|")
        if tag not in ("area", "base", "col", "embed", "hr", "img", "input", "link",
                       "meta", "param", "source", "track", "wbr"):
            self.stack.append(tag)

    def handle_startendtag(self, tag, attrs):
        self.parts.append("\n" if tag == "br" else "|")

    def handle_endtag(self, tag):
        if self.stack:
            self.stack.pop()
        if tag == "p":
            self.parts.append("\n")

    def handle_data(self, data):
        if self.stack in (["p"], ["p", "mention"]):
            self.parts.append(data)


def comment_command(comment):
    body = (comment.get("body") or "").rstrip()
    whole = COMMAND.fullmatch(body)
    if whole or "/invite" not in body or not comment.get("bodyHTML"):
        return whole
    # Do not pair an example in hidden Markdown with an escaped command
    # elsewhere. Require one unambiguous literal invitation before rendering.
    source = mask_hidden(body.replace("\r\n", "\n"))
    if unescape(source).count("/invite") != 1:
        return None
    rendered = InvitationText()
    rendered.feed(comment["bodyHTML"])
    rendered.close()
    # Rendering can remove escapes and indentation. Check ambiguity on both
    # sides, then require an exact, unindented source line for the same grant.
    raw = [line.rstrip(" \t") for line in source.split("\n") if COMMAND.fullmatch(line.strip(" \t"))]
    visible = [line.strip(" \t") for line in "".join(rendered.parts).split("\n")
               if COMMAND.fullmatch(line.strip(" \t"))]
    if len(raw) == 1 and raw == visible and raw[0].startswith("/invite"):
        return COMMAND.fullmatch(raw[0])


def eligible_comments(item, since):
    for c in item["comments"]:
        if (c.get("createdAt", "") < since
                or (c.get("author") or {}).get("__typename") != "User"
                or c.get("authorAssociation") not in ("OWNER", "COLLABORATOR", "MEMBER")):
            continue
        yield c


def commands(item, since):
    for c in eligible_comments(item, since):
        match = comment_command(c)
        if not match:
            continue
        verb, name, accept = match.groups()
        if bool(accept) == (item["kind"] == "pullRequest"):
            yield c, verb or accept, name


def has_invitation_label(item):
    return item["kind"] == "issue" and any(label["name"] == core.INVITED for label in item["labels"])


def label_invitation(event, since):
    # Only the owner's direct action grants access. A label name alone proves nothing.
    actor = (event or {}).get("actor") or {}
    if (not event or event["event"] != "labeled" or event.get("performed_via_github_app")
            or (event.get("label") or {}).get("name") != core.INVITED
            or actor.get("type") != "User" or actor.get("id") != 25194972
            or actor.get("login") != "tisfeng" or event["created_at"] < since):
        return None
    return dict(id=f"label:{event['id']}", createdAt=event["created_at"], author=actor)


def issue_commands(issue, since):
    sources = list(commands(issue, since))
    if has_invitation_label(issue):
        event = core.latest_label_event(issue["number"], core.INVITED.casefold())
        if not event or event["event"] != "labeled":
            raise ValueError("Invitation label and timeline disagree. Refresh before deciding")
        invitation = label_invitation(event, since)
        if invitation:
            sources.append((invitation, "invite", None))
    return sorted(sources, key=lambda source: (source[0]["createdAt"], source[1] == "revoke"))


def writer(login):
    role = api(f"{ROOT}/collaborators/{quote(login, safe='')}/permission")
    return role["permission"] in ("admin", "write", "maintain")


def linked(item):
    refs = extract_text_references(item["body"] or "", core.REPO, "pr_body")
    numbers = list(dict.fromkeys(r["issue_number"] for r in refs if r["kind"] == "linked_issue"))
    if len(numbers) > 20:
        raise ValueError("Review unusually large Issue list manually")
    return numbers


def ready(db, item):
    return (not core.protected(db, item) and not core.manual_pause(db, item)
            and core.attention(db, item) != "taken-over" and not db.execute(
                "SELECT inflight_token FROM items WHERE number=?", (item["number"],)).fetchone()[0])


def fresh(db, n):
    core.sync_numbers(db, [n])
    item = core.get_item(db, n)
    if not item or item["state"] == "GONE" or not ready(db, item):
        raise ValueError(f"Missing, protected or unsettled item {n}")
    return item


def current_command(at, now, closed):
    age = now - datetime.strptime(at, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
    return 0 <= age.days < 30 and (not closed or closed < at)


def last_boundary(issue, command):
    # Label invitations must originate in the current open interval.
    types = "CLOSED_EVENT,REOPENED_EVENT" if command.startswith("label:") else "CLOSED_EVENT"
    timeline = core.query("issue(number:%d){timelineItems(last:1,itemTypes:[%s])"
                          "{nodes{... on ClosedEvent{createdAt} ... on ReopenedEvent{createdAt}}}}"
                          % (issue["number"], types))["issue"]
    events = timeline["timelineItems"]["nodes"]
    return events[0]["createdAt"] if events else None


def command_handled(db, comment):
    record = kv_get(db, "prCommand:" + comment["id"])
    # A corrected typo is eligible again, a successful grant is never replayed.
    if isinstance(record, dict):
        return record.get("invalidTarget") == comment.get("body", "")
    return bool(record)


def collaboration_source(db, issue, grant):
    """Only the exact, unedited instruction can pair an invitation with owner delivery."""
    goal = kv_get(db, f"ownerGoal:{issue['number']}", {})
    source = grant.get("collaboration")
    if not source and goal.get("goal") == "deliver-pr" and not goal.get("outcome"):
        source = goal.get("source")
    if (source and source.get("kind") == "owner"
            and any(c["id"] == grant["command"] and c.get("url") == source["url"] for c in issue["comments"])
            and source in core.human_inputs(db, issue)):
        return source


def issue_plan(db, issue, p):
    if issue["state"] != "OPEN" or p["mode"] != "invite-only":
        return
    for c, verb, name in issue_commands(issue, p["since"]):
        key = "prCommand:" + c["id"]
        if command_handled(db, c):
            continue
        if (not writer(c["author"]["login"]) or
                not current_command(c["createdAt"], datetime.now(timezone.utc), last_boundary(issue, c["id"]))):
            kv_put(db, key, "inactive")
            continue
        try:
            user = api("users/" + name) if name else api(f"{ROOT}/issues/{issue['number']}")["user"]
        except core.ApiError as err:
            if not name or err.status != 404:
                raise
            user = None
        if not user or user["type"] != "User":
            kv_put(db, key, dict(invalidTarget=c.get("body", "")))
            continue
        plan = dict(op=verb, uid=user["id"], login=user["login"], command=c["id"], at=c["createdAt"])
        if verb == "invite" and (source := collaboration_source(db, issue, plan)):
            plan["collaboration"] = source
        return plan


def grant(db, issue, uid, now):
    record = kv_get(db, f"prGrant:{issue['number']}:{uid}")
    if not record or record["op"] != "invite" or issue["state"] != "OPEN":
        return
    if not any(c["id"] == record["command"] and verb == "invite"
               for c, verb, _ in issue_commands(issue, record["at"])):
        return
    if kv_get(db, "prUsed:" + record["command"]) or not current_command(record["at"], now, None):
        return
    if current_command(record["at"], now, last_boundary(issue, record["command"])):
        return record


def check_reservation(db, number, reason):
    for key, in db.execute("SELECT key FROM kv WHERE key GLOB 'prPending:*' AND json_extract(value,'$.plan.reason')=?",
                           (reason,)):
        if key != f"prPending:{number}":
            raise ValueError("Another PR has an unconfirmed claim on this invitation")


def decide(db, item, p):
    n = item["number"]
    if p["mode"] == "open":
        return
    if item["kind"] == "issue":
        return issue_plan(db, item, p)
    closed = kv_get(db, f"prClosed:{n}")
    if n < p["from"] or item["state"] == "MERGED":
        return
    if item["state"] == "CLOSED" and (not closed or closed.get("restored")):
        return
    admitted = kv_get(db, f"prAdmitted:{n}")
    if item["state"] == "OPEN" and any(l["name"] == LABEL for l in item["labels"]):
        return
    pr = api(f"{ROOT}/pulls/{n}")
    if pr["state"].upper() != item["state"] or pr["head"]["sha"] != item["headRefOid"] or (pr["body"] or "") != (item["body"] or ""):
        raise ValueError("PR changed during admission")
    user = pr["user"]
    if (not user or user["login"].removesuffix("[bot]") !=
            (item.get("author") or {}).get("login", "").removesuffix("[bot]")):
        raise ValueError("Missing PR author")
    explicit = next((c for c, _, _ in commands(item, p["since"]) if writer(c["author"]["login"])), None)
    reason = None
    if admitted or explicit or user["id"] in p.get("allow", []) or (user["type"] == "User" and writer(user["login"])):
        reason = "accepted" if explicit else "trusted"
    if not reason and p["mode"] == "invite-only":
        for i in linked(item):
            if i == n:
                continue
            issue = fresh(db, i)
            if issue["kind"] != "issue":
                continue
            if kv_get(db, f"prPending:{i}") or issue_plan(db, issue, p):
                raise ValueError(f"Process Issue {i} commands first")
            ticket = grant(db, issue, user["id"], datetime.now(timezone.utc))
            if ticket and ticket["at"] >= p["since"]:
                reason = ticket["command"]
                check_reservation(db, n, reason)
                break
    if item["state"] == "CLOSED":
        if not reason or closed["closedAt"] != pr["closed_at"] or admitted:
            return
        return dict(op="restore", reason=reason)
    if reason:
        return dict(op="admit", reason=reason)
    linked(item)  # Validate archive inputs before any remote write.
    return dict(op="close", reason=p["mode"], uid=user["id"], additions=pr["additions"], deletions=pr["deletions"])


def message(plan):
    op = plan["op"]
    if op == "invite":
        if plan.get("collaboration"):
            return (f"@{plan['login']} 维护侧会先提交 PR，届时欢迎审阅和提出修改。"
                    "如需另行提交修改，你也可以在 30 天内为这个 Issue 提交一个 PR。")
        if plan["command"].startswith("label:"):
            return (f"@{plan['login']} 欢迎提交 PR！请在 30 天内为这个 Issue 提交一个 PR，"
                    "在「关联 Issue」中填写本帖编号。提交前请阅读[贡献指南]"
                    "(https://github.com/tisfeng/Easydict/blob/dev/CONTRIBUTING.md)，并验证改动。")
        return f"已邀请 @{plan['login']} 在 30 天内为这个 Issue 提交一个 PR。感谢参与！请在「关联 Issue」中填写本帖编号并完成验证。提交后我们会继续审查。"
    if op == "revoke":
        return f"已撤销 @{plan['login']} 在这个 Issue 下尚未使用的邀请。"
    if op == "restore":
        return "已确认提交资格，重新打开这个 PR，接下来按正常流程审查。"
    if op == "admit":
        return "已确认提交资格，接下来按正常流程检查和审查。"
    if plan["reason"] == "paused":
        return "目前暂停接收新的外部 PR，先关闭这条。欢迎通过 Issue 分享问题和解决思路。"
    return ("感谢你的贡献！目前实行 PR 邀请制，暂未找到有效邀请，先关闭这条。请先在 Issue 下讨论。"
            "已有邀请时，请在 PR 的「关联 Issue」中补充编号，确认后会重新打开。")


def revisit(db, item):
    record = kv_get(db, f"prClosed:{item['number']}")
    if not record or record.get("restored"):
        return False
    if record["body"] != item["body"] or any(commands(item, record["closedAt"])):
        return True
    return any((kv_get(db, f"prGrant:{i}:{record['uid']}") or {}).get("at", "") >= record["closedAt"]
               for i in record["issues"])


def needs_invitation(db, item, p):
    if p["mode"] != "invite-only" or item["state"] != "OPEN" or item["updatedAt"] < p["since"]:
        return False
    # Legacy snapshots need a fresh rendering before any multiline command can be trusted.
    if any("bodyHTML" not in c and "/invite" in (c.get("body") or "") and not comment_command(c)
           for c in eligible_comments(item, p["since"])):
        return True
    return ((has_invitation_label(item) and kv_get(db, f"prLabelChecked:{item['number']}") != item["updatedAt"])
            or any(not command_handled(db, c) for c, _, _ in commands(item, p["since"])))


def discovery_items(db, since, scope, *, issues=False):
    query = "SELECT item_json FROM items WHERE updated_at>=? AND " + (
        "state='OPEN' AND kind='issue'" if issues else "state IN ('OPEN','CLOSED')")
    params = [since]
    if scope is not None:
        query += " AND number IN (SELECT value FROM json_each(?))"
        params.append(core.encode(list(scope)))
    for raw, in db.execute(query, params):
        yield json.loads(raw)


def invitations(db, scope=None):
    # Local discovery only. Preview and execution always fetch the live policy.
    p = kv_get(db, "prDiscovery", {"mode": "invite-only", "since": ""})
    pending = []
    for item in discovery_items(db, p.get("since", ""), scope, issues=True):
        n = item["number"]
        if (kv_get(db, f"prPending:{n}") or needs_invitation(db, item, p)) and ready(db, item):
            pending.append(n)
    return sorted(pending)


def refresh_invitations(db):
    import invitation_state
    scope = core.realtime_scope(db)
    batch = scope
    # A PR can close or drop a reference without an Issue event. Refresh the
    # local invitation cache without dispatching anything outside this wake.
    if scope is not None and any((core.get_item(db, n) or {}).get("kind") == "pullRequest" for n in scope):
        scope = sorted(set(scope).union(invitation_state.tracked(db)))
    handoffs = list(invitation_state.candidates(db, scope))
    pending = sorted(set(invitations(db, scope)).union(handoffs))
    for key, values in (("prHandoffPending", handoffs), ("prInvitationPending", pending)):
        if scope is not None:
            values = sorted(set(kv_get(db, key, [])).difference(scope).union(values))
        kv_put(db, key, values)
    return pending if batch is None else sorted(set(pending).intersection(batch))


def queue(db, p, scope=None):
    handoffs = kv_get(db, "prHandoffPending", [])
    if scope is not None:
        handoffs = sorted(set(handoffs).intersection(scope))
    if p["mode"] == "open":
        return handoffs
    pending = []
    for item in discovery_items(db, p["since"], scope):
        n = item["number"]
        if item["kind"] == "issue":
            if needs_invitation(db, item, p):
                pending.append((0, n))
        elif n >= p["from"] and not any(l["name"] == LABEL for l in item["labels"]) and (
                item["state"] == "OPEN" or revisit(db, item)):
            pending.append((1, n))
    interrupted = [n for n, _ in core.numbered(db, "prPending", scope)]
    return list(dict.fromkeys(interrupted + [n for _, n in sorted(pending)] + handoffs))


def archive(db, item, plan, result, receipt):
    n = item["number"]
    record = dict(number=n, title=item["title"], url=item["url"], author=item["author"]["login"],
                  body=item["body"], head=item["headRefOid"], files=[f["path"] for f in item["files"]],
                  issues=linked(item), receipt=receipt, closedAt=result["closed_at"], at=now_iso(), **plan)
    kv_put(db, f"prClosed:{n}", record)


def pending_report(db, scope=None):
    rows = []
    for n, record in core.numbered(db, "prClosed", scope):
        item = core.get_item(db, n)
        if (record.get("reported") or not item or item["state"] != "CLOSED"
                or core.protected(db, item) or record.get("restored")):
            continue
        rows.append({k: v for k, v in record.items() if k not in ("body", "files")})
    return rows


def report(db, receipts):
    for row in pending_report(db):
        if row["receipt"] in receipts:
            key = f"prClosed:{row['number']}"
            kv_put(db, key, dict(kv_get(db, key), reported=now_iso()))


def assess(db, req):
    n = core._parse_positive_number(req["number"])
    key = f"prClosed:{n}"
    row = kv_get(db, key)
    if (not row or row.get("reported") or row["receipt"] != req["receipt"]
            or row.get("restored") or not ready(db, core.get_item(db, n))
            or core.get_item(db, n)["state"] != "CLOSED"
            or req["value"] not in ("ordinary", "review", "urgent")
            or not isinstance(req.get("summary"), str) or not req["summary"].strip()):
        raise ValueError("Missing assessment or stale PR receipt")
    kv_put(db, key, dict(row, summary=req["summary"], value=req["value"]))
    return dict(assessed=n)


def discovery(db, p, scope):
    return dict(policy=p, pending=queue(db, p, scope),
                uncertain={n if scope is not None else str(n): row["token"] for n, row in core.numbered(db, "prPending", scope)},
                assess=[r for r in pending_report(db, scope) if not r.get("summary")])


def run(db, req):
    current = kv_get(db, "patrol")
    if (not current or current["id"] != req.get("id") or os.getenv("EASYDICT_MAINTENANCE") != "1"):
        raise ValueError("Requires the authorized active patrol")
    scope = current["numbers"] if current.get("realtime") else None
    if scope is not None and "number" in req and req["number"] not in scope:
        raise ValueError("Outside realtime batch")
    if req["op"] == "pr-assess":
        return assess(db, req)
    p = policy()
    kv_put(db, "prDiscovery", p)
    if "number" not in req:
        return discovery(db, p, scope)
    n = core._parse_positive_number(req["number"])
    item = fresh(db, n)
    key = f"prPending:{n}"
    pending = kv_get(db, key)
    if pending:
        if req.get("confirmedUnsent") == pending["token"]:
            kv_put(db, "prUnsent:" + pending["token"], pending)
            db.execute("DELETE FROM kv WHERE key=?", (key,))
            return dict(released=n)
        return reconcile(db, item, pending)
    plan = decide(db, item, p)
    invalid = [c["id"] for c in item["comments"]
               if kv_get(db, "prCommand:" + c["id"]) == dict(invalidTarget=c.get("body", ""))]
    if not plan:
        if p["mode"] == "invite-only" and item["state"] == "OPEN" and has_invitation_label(item):
            kv_put(db, f"prLabelChecked:{n}", item["updatedAt"])
        if req.get("decline") or n in kv_get(db, "prHandoffPending", []):
            import invitation_state
            return invitation_state.run(db, req)
        return dict(skipped=n, invalidTargets=invalid)
    body = core.discussion_body(db, item, message(plan))
    token = core.digest([p, plan, core.fingerprint(item, True), body])
    if not req.get("approved"):
        return dict(number=n, plan=plan, body=body, token=token, invalidTargets=invalid)
    if req["approved"] != token:
        raise ValueError("Stale admission preview")
    credential = comment_bot.installation_token(api, core.ROOT, item["kind"])
    pending = dict(plan=plan, token=token, body=body, item=item)
    kv_put(db, key, pending)
    db.commit()
    path = f"{ROOT}/issues/{n}"
    try:
        receipt = comment_bot.post(api, path, f"{body}\n\n<!-- pr-admission:{token} -->", credential)
        pending["receipt"] = receipt
        kv_put(db, key, pending)
        db.commit()
        live = fresh(db, n)
        if (live["state"] != item["state"] or live["body"] != item["body"]
                or live.get("headRefOid") != item.get("headRefOid") or p != policy()
                or decide(db, live, p) != plan):
            raise ValueError("Admission changed after comment. Reconcile before continuing")
        if plan["op"] == "admit":
            api(path + "/labels", {"labels": [LABEL]}, bearer=credential)
        if plan["op"] in ("close", "restore"):
            state = "closed" if plan["op"] == "close" else "open"
            result = api(f"{ROOT}/pulls/{n}", {"state": state}, "PATCH", bearer=credential)
            if result["state"] != state or result["merged"] or result["head"]["sha"] != item["headRefOid"]:
                raise ValueError("Unexpected PR result")
    except core.ApiError as exc:
        if exc.status in (400, 401, 403, 404, 422) and "receipt" not in pending:
            db.execute("DELETE FROM kv WHERE key=?", (key,))
            db.commit()
        raise
    return reconcile(db, fresh(db, n), pending)


def reconcile(db, live, pending):
    """An interrupted write can only be confirmed by its original GitHub evidence."""
    n = live["number"]
    plan, item = pending["plan"], pending["item"]
    marker = f"<!-- pr-admission:{pending['token']} -->"
    comment = next((c for c in live["comments"] if core._sender(c) == comment_bot.SLUG
                    and c["body"].strip() == pending["body"] + "\n\n" + marker), None)
    if not comment:
        raise ValueError("Unconfirmed bot receipt. Do not retry automatically")
    receipt = comment["url"]
    op = plan["op"]
    if op in ("invite", "revoke"):
        current = any(c["id"] == plan["command"] for c, _, _ in issue_commands(live, plan["at"]))
        if not current and not plan["command"].startswith("label:"):
            raise ValueError("Source command changed")
        kv_put(db, "prCommand:" + plan["command"], receipt)
        if current:
            if plan["command"].startswith("label:"):
                kv_put(db, f"prLabelChecked:{n}", live["updatedAt"])
            kv_put(db, f"prGrant:{n}:{plan['uid']}", plan)
        else:
            # The notification landed, but the owner has since removed/replaced the label.
            op = "superseded"
    else:
        if op == "admit" and not any(l["name"] == LABEL for l in live["labels"]):
            raise ValueError("Unconfirmed admission label")
        if op in ("close", "restore"):
            event = "ClosedEvent" if op == "close" else "ReopenedEvent"
            timeline = core.query(f"pullRequest(number:{n}){{timelineItems(last:1,itemTypes:[CLOSED_EVENT,REOPENED_EVENT])"
                                  "{nodes{__typename ... on " + event + "{createdAt actor{login __typename}}}}}")["pullRequest"]
            last = timeline["timelineItems"]["nodes"][-1]
            if (last["__typename"] != event or last["createdAt"] < comment["createdAt"]
                    or core._sender({"author": last["actor"]}) != comment_bot.SLUG
                    or live["state"] != ("CLOSED" if op == "close" else "OPEN")):
                raise ValueError("Unconfirmed bot state transition")
            if op == "close":
                archive(db, item, plan, {"closed_at": last["createdAt"]}, receipt)
            else:
                key = f"prClosed:{n}"
                kv_put(db, key, dict(kv_get(db, key), restored=receipt))
        if op != "close":
            reason = plan["reason"]
            if reason not in ("trusted", "accepted"):
                kv_put(db, "prUsed:" + reason, n)
            kv_put(db, f"prAdmitted:{n}", dict(reason=reason, receipt=receipt))
    db.execute("DELETE FROM kv WHERE key=?", (f"prPending:{n}",))
    result = dict(number=n, op=op, receipt=receipt, prInvitations=refresh_invitations(db))
    if op == "close":
        import closed_pr_labels
        result["closedPRLabels"] = closed_pr_labels.on_close(db, n)
    return result
