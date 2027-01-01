"""Render public PR review Markdown. Internal evidence never supplies public prose."""
import html
import json
import re
import sys

import branch_sync
import inbox as core
import pr_review

DIMENSIONS = dict(need="需求价值", approach="处理方案", implementation="代码质量", verification="验证结果")
PRODUCT = ("用户价值", "产品定位", "交互复杂度", "维护成本")
ICONS = {"pass": "✅", "fail": "❌", "risk": "⚠️", "pending": "⏳", "optional": "⚪"}


def cell(value):
    if not isinstance(value, str) or not value.strip():
        raise ValueError("Expected nonempty public review text")
    text = html.escape(" ".join(value.split()), quote=False)
    return re.sub(r"([\\|`*_\[\]~@])", lambda m: f"&#{ord(m[1])};", text)


def row(label, check):
    status = check.get("status")
    if status not in ICONS:
        raise ValueError("Unknown review status")
    return f"| {cell(label)} | {ICONS[status]} | {cell(check.get('detail'))} |"


def technical_outcome(ev, result, statuses):
    scores = ev.get("scores") or {}
    for case in ev.get("scenarios") or []:
        if case.get("status") != "pass":
            statuses.add("fail" if case.get("status") == "fail" else "pending")
    if (ev.get("blockers") or result in ("improve", "reassess") or "fail" in statuses
            or any(pr_review.valid_score(v) and v < 4 for v in scores.values())):
        return "fail"
    elif result in ("validate", "complete_report") or "pending" in statuses or "pass" not in statuses:
        return "pending"
    elif "risk" in statuses or result == "manual":
        return "risk"
    return "pass"


def workflow_outcome(technical, route, approved):
    return "risk" if technical == "pass" and route == "approval" and not approved else technical


ADVICE = {"merge": "✅ 建议合并", "adjust": "🟡 建议调整后合并", "defer": "🔴 建议暂缓合并"}


def decision_summary(data, total, dispute):
    if not isinstance(data, dict) or data.get("advice") not in ADVICE:
        raise ValueError("Supply a decision summary and explicit merge, adjust or defer advice")
    points = data.get("points")
    if not isinstance(points, list) or (not points and (dispute or data["advice"] != "merge")):
        raise ValueError("Explain the trade-offs behind the decision")
    title = "⚖️ 产品决策摘要" if dispute else "🧭 维护者决策摘要"
    lines = ["### " + title, "", "**📦 这个 PR 做了什么**", "", cell(data.get("overview")), "",
             "**✅ 自动化审查结果**", "", f"技术评审通过，综合评分 **{total}**。{cell(data.get('checked'))}", "",
             "**⚖️ 需要关注的事项**", ""]
    if dispute:
        lines += ["**产品分歧** · " + cell(dispute), ""]
    if points:
        lines += ["| 事项 | 影响 | 评审建议 |", "|---|---|---|"]
        for point in points:
            if not isinstance(point, dict):
                raise ValueError("Expected a decision point")
            lines.append("| " + " | ".join(cell(point.get(k)) for k in ("name", "impact", "recommendation")) + " |")
    else:
        lines.append("未发现需要额外权衡的事项。")
    lines += ["", "**" + ADVICE[data["advice"]] + "**", "", cell(data.get("reason"))]
    if data.get("suggestion"):
        lines += ["", "**非阻塞建议** · " + cell(data["suggestion"])]
    return lines


def checks_clear(item):
    return (branch_sync.ci(item) == "SUCCESS"
            and item.get("reviewDecision") != "CHANGES_REQUESTED"
            and all(t["isResolved"] for t in item["reviewThreads"]))


def published_summary(item):
    """Reuse only the latest Bot report for unchanged code, checks and discussion."""
    if not checks_clear(item):
        return None
    for comment in reversed(item["comments"]):
        body = comment["body"]
        if core._sender(comment) != core.comment_bot.SLUG or "<!-- easydict-review:" not in body:
            continue
        if marker(item) not in body or "<!-- easydict-outcome:risk -->" not in body:
            return None
        _, start, rest = body.partition(f"<!-- easydict-decision:{core.pr_signal(item)} -->")
        summary, end, _ = rest.partition("<details>")
        if start and end and summary.strip() and comment.get("url"):
            return dict(url=comment["url"], markdown=summary.strip())
        return None


def render(ev, public, *, approved=False, automatic=False, owner=False):
    assessment = pr_review.assess(ev)
    scores = ev.get("scores") or {}
    checks = public["checks"]
    if not isinstance(checks, list) or not checks:
        raise ValueError("Supply public verification results")
    statuses = {check.get("status") for check in checks}
    # The hidden outcome also gates merging. An outstanding approval only affects that workflow.
    route = assessment["route"]
    technical = technical_outcome(ev, route, statuses)
    status = workflow_outcome(technical, route, approved)
    deciding = technical == "pass" and status == "risk" and (automatic or "decision" in public)
    product = None
    if ev.get("risk") == "feature":
        product = public.get("product")
        if not isinstance(product, dict):
            raise ValueError("Supply a public product assessment for features")
    dispute = product and product.get("dispute")
    if dispute and (approved or not pr_review.filled(product, "dispute")):
        raise ValueError("Reconcile the product decision before publishing")
    verdict = {"fail": "需要修改后重新评审", "pending": "待补充证据或验证",
               "risk": "需要维护者判断", "pass": "技术评审通过"}[technical]
    if dispute and technical == "pass":
        technical, verdict = "risk", "存在产品分歧"
    lines = ["### 📊 评审结果", "",
             "| 评审项目 | 评分 | 结果 | 评审意见 |", "|---|:---:|:---:|---|"]
    for key, label in DIMENSIONS.items():
        score = scores.get(key)
        known = pr_review.valid_score(score)
        mark = ("pass" if score >= 4 else "fail") if known else "pending"
        if key == "verification" and mark != "fail":
            if "fail" in statuses:
                mark = "fail"
            elif not known or "pending" in statuses or "pass" not in statuses or assessment["route"] == "validate":
                mark = "pending"
            elif "risk" in statuses:
                mark = "risk"
        display = f"{score:g}/5" if known else "—"
        lines.append(f"| {label} | {display} | {ICONS[mark]} | {cell(public[key])} |")
    total = f"{assessment['total']:g}/5" if "total" in assessment else "—"
    lines += [f"| **综合评分** | **{total}** | {ICONS[technical]} | **{verdict}** |", ""]
    lines += ["### 🧪 验证结果", ""]
    fold_report = deciding or (automatic and status == "pass")
    fold_checks = len(checks) > 5 and not fold_report
    if fold_checks:
        lines += ["<details>", f"<summary>展开查看 {len(checks)} 项验证结果</summary>", ""]
    lines += ["| 验证项目 | 结果 | 说明 |", "|---|:---:|---|"]
    lines.extend(row(check["name"], check) for check in checks)
    if fold_checks:
        lines += ["", "</details>"]
    if product is not None:
        title = "产品评估" if owner else "产品决策"
        lines += ["", "### 🧭 " + title, "", "| 评估项目 | 状态 | 评审建议 |", "|---|:---:|---|"]
        lines.extend(row(name, product[name]) for name in PRODUCT)
        if approved and not owner:
            lines += ["| 维护者批准 | ✅ | 已确认产品范围与当前实现 |"]
        elif not deciding and product.get("recommendation"):
            lines += ["", cell(product["recommendation"])]
        if dispute and not deciding:
            lines += ["", "**产品分歧** · " + cell(dispute)]
    intro = ["## 🤖 自动化评审", ""]
    if deciding or technical == "fail":
        lines += ["", "### 💡 评审结论", "", cell(public["conclusion"])]
    if deciding:
        if automatic:
            signal = ev.get("signal", "")
            if not re.fullmatch("[0-9a-f]{64}", signal):
                raise ValueError("Missing current review signal")
            intro += [f"<!-- easydict-decision:{signal} -->", ""]
        intro += decision_summary(public.get("decision"), total, dispute)
    elif technical == "fail":
        intro += ["### 需要修改", "", cell(public["fix"])]
    elif technical == "pending":
        intro += ["### ⏳ 待补充验证", "", cell(public["conclusion"])]
    else:
        intro += ["### 💡 评审结论", "", cell(public["conclusion"])]
    if automatic:
        decision = "等待产品决策。" if dispute else "等待维护者判断。"
        if deciding and not dispute:
            decision = "等待合并授权。" if owner or not product else "等待确认产品方案与当前实现。"
            if public["decision"]["advice"] != "merge":
                decision = "等待维护者决定下一步。"
        action = {
            "fail": "需要修改，更新后重新评审。",
            "pending": "等待补充验证，完成后继续评审。",
            "risk": decision if owner else "@tisfeng " + decision,
            "pass": "评审通过。待必需检查、讨论线程和合并条件全部核实后自动合并。",
        }[status]
        intro += ["", "**当前状态** · " + action]
    if fold_report:
        title = "详细评分、验证结果" + ("与产品评估" if product else "")
        lines = ["<details>", f"<summary>展开查看{title}</summary>", ""] + lines + ["", "</details>"]
    if automatic:
        lines += ["", f"<!-- easydict-outcome:{status} -->"]
    return "\n".join(intro + [""] + lines)


def marker(item):
    return f"<!-- easydict-review:{item['headRefOid']} -->"


def published(item):
    return any(core._sender(c) == core.comment_bot.SLUG and marker(item) in c["body"]
               for c in item["comments"])


OUTCOME = re.compile(r"<!-- easydict-outcome:(pass|risk|pending|fail) -->")


def latest_outcome(item):
    for comment in reversed(item["comments"]):
        if core._sender(comment) != core.comment_bot.SLUG:
            continue
        body = comment["body"]
        match = OUTCOME.search(body)
        if marker(item) in body:
            return match[1] if match else None
        previous = re.search(r"<!-- easydict-review:([a-f0-9]{40}) -->", body)
        if previous:
            # Never reach past a newer negative or inconclusive report.
            if (match and match[1] == "pass" and item.get("baseRefOid")
                    and pr_review.incremental(previous[1], item["baseRefOid"],
                                              item["headRefOid"], item["baseRefOid"])):
                return "pass"
            return None
    return None


def check_publication(item, body, *, automatic):
    match = OUTCOME.search(body)
    if (marker(item) not in body or (published(item) and (not automatic or not match))
            or (automatic and match and latest_outcome(item) == match[1])):
        raise ValueError("Stale or already published review. Refresh the preview.")


def current(item, ev, public, *, automatic=False, db=None):
    if ((ev.get("head"), ev.get("base")) != (item["headRefOid"], item["baseRefOid"])
            or ev.get("signal") != core.pr_signal(item)):
        raise ValueError("Stale or already published review")
    route = pr_review.assess(ev)["route"]
    approved = route == "approval" and pr_review.approved(item, ev, db=db)
    body = render(ev, public, approved=approved, automatic=automatic, owner=core.owner_pr(item))
    if "<!-- easydict-decision:" in body and not checks_clear(item):
        raise ValueError("Resolve outstanding checks and review threads before requesting a decision")
    body += "\n\n" + marker(item)
    check_publication(item, body, automatic=automatic)
    return body


if __name__ == "__main__":
    data = json.load(sys.stdin)
    print(render(data["evidence"], data["public"], owner=data.get("author", "").casefold() == "tisfeng"))
