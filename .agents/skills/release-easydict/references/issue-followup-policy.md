# 发布后 Issue 关联与解决策略

PR 分类由 `release_pkg/notes_sync.py`（`release_content.py validate-pr-policy`）统一执行：忽略 GitHub bot、`app/github-actions`、`app/dependabot` PR，保留所有人工 PR（包括 `chore`/依赖更新）。
只从当前 Release Notes 列出的 merged PR 收集同仓库候选（优先 PR 模板 `## 关联 Issue / Linked Issues`，兼容 closing reference、issue URL、`owner/repo#123` 与裸 `#123`，排除 PR 编号与碰撞）；不要依赖合并时自动关单的 closing keyword。没有任何有效 `fixes`/`related` 关联的人工 PR 进入 PR 通知列表（只评论不关闭）。

## 逐 PR 关联

每个候选 Issue 为每个引用 PR 判定一种关系，并附至少一条 GitHub URL 与简短证据（禁止只凭标题相似度关联）：
- `fixes`：PR 目标或实际改动覆盖 Issue 核心请求（不要求出现 `Fixes`/`Closes` 关键字），且无明确反证。
- `related`：有真实关联，但仅作背景、相似问题、回归来源或未实现后续需求。
- `rejected`：编号碰撞、指向他物或无真实关联。

## 默认解决规则

只要至少一个本次 Release 的 PR 判为 `fixes`，该 Issue 默认为 `resolved`（open/closed/reopen 状态、防御性修复/workaround 措辞、reporter 未复测、缺自动化测试或一般不确定性均不能推翻默认值）。
仅在存在以下**可点击 GitHub URL 反证**时才可判 `not_resolved`（缺少 `negative_evidence` 校验失败）：
- 合入后评论或复现证明相同问题仍存在；
- PR 明确未实现某验收条件且本版本未补齐；
- 修复在发布前被 revert/禁用/移除；
- 实际改动未覆盖核心请求（应复核是否为 `related`）。

## 决策结构与动作

每个候选 Issue 只生成一条 schema-v3 决策：

```json
{
  "issue_number": 1201,
  "source_prs": [1212],
  "associations": [{"pr_number": 1212, "relationship": "fixes", "evidence": [{"url": "https://github.com/tisfeng/Easydict/pull/1212", "summary": "The merged PR restores input focus for the reported case."}]}],
  "resolution": "resolved",
  "outcome": "fixed",
  "language": "zh-Hans",
  "negative_evidence": [],
  "reason": "The released PR fixes the reported focus loss."
}
```

- 含 `fixes` 须用 `resolved` 或 `not_resolved`；只有 `related`/`rejected` 须用 `not_applicable`（`outcome`: `fixed`/`implemented`/`not_applicable`）。
- **动作**：`resolved` 且开放 → 关闭并通知；`resolved` 且已关闭 → 仅通知；`not_resolved` 或仅 `related` → 保留开放并说明原因；全 `rejected` → 仅留审计，不进入汇总。已有版本通知标记只防重复评论，不阻止关闭仍开放的已解决 Issue。
