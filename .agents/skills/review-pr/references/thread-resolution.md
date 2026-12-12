# 线程检查、回复与关闭

授权规则遵循[入口的模式与授权](../SKILL.md#模式与授权)；仅在原 review thread 回复依据后 resolve conversation（不关闭 PR 或 issue）。

## 收集与判定

基于 `pr_review_api.py collect` 取得的完整 threads 与 `headRefOid`，逐条对照准确远程代码评估全部 `isResolved == false` 线程（含 outdated、bot 与回复）。只有两类可列入 apply plan：

- `fixed`：当前远程代码已消除原问题（附路径、逻辑/行号与实际验证情况）。
- `not_applicable`：代码或需求实质变化使原问题不再存在，且无未答复实质追问。

禁止仅凭 `isOutdated`、CI 绿色、作者自称已修、主观不同意、本地未推送修复或 latest-base 本地合并关闭线程；合理、部分合理、需产品决策或证据不足者保持开放并给出说明。

## 回复与批量应用

1. 回复使用当前请求语言，简明说明如何消除或为何不再适用，附修复提交或远程代码链接并区分已执行与未执行验证（不虚构验证或仅写“已解决”）。
2. 按真实字段生成 JSON plan（`evidence_head` 必须等于远程 `headRefOid`，`reply_body` 非空）：

```json
{
  "repo": "OWNER/REPO",
  "number": 123,
  "headRefOid": "REMOTE_HEAD_SHA",
  "decisions": [{
    "thread_id": "THREAD_ID",
    "assessment": "fixed",
    "evidence_head": "REMOTE_HEAD_SHA",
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

- 发生部分失败或 head 漂移时保留结果与报错细节，先重新 `collect` 核实状态再决定后续动作，不自动 unresolve。
- apply 后须执行最终刷新，并在报告统计本轮回复数、resolve 数与最终开放线程数。
