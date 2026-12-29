# 线程检查、回复与关闭

授权规则遵循[入口的模式与授权](../SKILL.md#模式与授权)；仅在原 review thread 回复依据后 resolve conversation（不关闭 PR 或 issue）。非 `OPEN` PR（`apply-threads` 亦会拒绝）及快速关闭路径仅只读核查线程，不执行回复或关闭。

## 收集与统一判定表

基于 `pr_review_api.py collect` 取得的完整 threads 与 `headRefOid`，逐条对照准确远程代码评估全部 `isResolved == false` 线程（含 outdated、bot 与回复），统一使用以下口径：

| 审查判断 | 计入代码问题 | 允许关闭线程 | `apply-threads` `assessment` |
| --- | --- | --- | --- |
| 成立 | 是（`C`） | 否 | — |
| 部分成立 | 有实际缺陷时（`C`） | 否 | — |
| 已修复 | 否 | 是 | `fixed`（当前远程代码已消除原问题） |
| 不再适用 | 否 | 是 | `not_applicable`（代码/需求实质变化且无未答复追问） |
| 不成立 | 否 | 否 | —（保留开放，避免因意见分歧误关） |
| 证据不足 | 否 | 否 | — |
| 需要产品决策 | 单独计入 `Q` | 否 | — |

禁止仅凭 `isOutdated`、CI 绿色、作者自称已修、主观不同意、本地未推送修复或 latest-base 本地合并关闭线程。

## 回复与批量应用

1. 回复使用当前请求语言，简明说明如何消除或为何不再适用，附修复提交或远程代码链接并区分已执行与未执行验证（不虚构验证或仅写“已解决”）。
2. 在仓库外临时目录（`<task-temp>`）按真实字段生成 JSON plan（`evidence_head` 必须等于远程 `headRefOid`，`expected_thread_fp` 取自 `collect` 线程的 `fingerprint`，`reply_body` 非空）：

```json
{
  "repo": "OWNER/REPO",
  "number": 123,
  "headRefOid": "REMOTE_HEAD_SHA",
  "decisions": [{
    "thread_id": "THREAD_ID",
    "assessment": "fixed",
    "evidence_head": "REMOTE_HEAD_SHA",
    "expected_thread_fp": "THREAD_FINGERPRINT_FROM_COLLECT",
    "evidence": "path:line 的实际远程代码如何消除原问题；相关验证结果",
    "permalink": "评论的实际 URL",
    "reply_body": "已在 <实际提交链接> 修复：<当前逻辑如何消除原问题>。验证：<实际结果或未执行情况>。"
  }]
}
```

3. 运行批量应用：

```bash
python3 "<review-pr-skill-dir>/scripts/pr_review_api.py" apply-threads --plan PLAN.json --allow-reply --allow-resolve
```

- `expected_thread_fp` 在 `apply-threads` 前置查询时校验线程评论总数与最近 20 条评论，期间出现新追问或编辑会返回 `stale_thread` 而不关闭（更早历史编辑及前置查询之后的并发变化由随后的最终刷新兜底）。
- 若 resolve 阶段发生部分失败或传输错误，脚本保留已成功的 `reply_id`/`reply_url`、已确认的 resolve 状态与未确认项（`isResolved: null`）并返回非零退出码。
- 遇部分失败、`stale_thread` 或 head 漂移时保留结果与报错细节，先重新 `collect` 核实状态再决定后续动作，不自动 unresolve。
- apply 后按[最终刷新](evidence-workflow.md#最终刷新)复验，并在报告统计本轮回复数、resolve 数与最终开放线程数。
