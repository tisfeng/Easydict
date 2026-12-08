# 发布后 Issue 关联与解决策略

PR 分类由 `release_pkg/notes_sync.py`（`release_content.py validate-pr-policy`）统一执行：忽略 GitHub bot、`app/github-actions`、`app/dependabot` PR，保留所有人工 PR（包括 `chore`/依赖更新）。
从当前 Release Notes 列出的 merged PR 收集同仓库候选（优先 PR 模板 `## 关联 Issue / Linked Issues`，兼容 closing reference、issue URL、`owner/repo#123` 与裸 `#123`，排除 PR 编号与碰撞）。同时分页查询仓库内带 `fixed in next release` 标签的所有开放 Issue，按 Issue 编号去重。没有任何有效 `fixes`/`related` 关联的人工 PR 进入 PR 通知列表（只评论不关闭）。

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

### 手动标记的 Issue

候选中的 `fixed_in_next_release: true` 表示收集时 Issue 仍开放且带有该标签。即使修复未列在本次 Release Notes 中，也要查明目标版本是否包含修复，例如核对修复提交是否是发布 Tag 的祖先，或查找明确针对目标版本的复测结果。核查时考虑最近的复现或明确的延期决定。

- 没有本次发布的 `fixes` PR 时，确认修复已随目标版本交付才可设为 `resolved` 并填写 `release_evidence`。至少一条可点击的 GitHub URL 及简短说明，证据应能说明修复和目标版本的关系。无引用 PR 时，`source_prs` 和 `associations` 均为空数组。
- 修复尚未纳入或证据不足时用 `not_applicable` 并在 `reason` 写明原因，汇总到「未关闭的相关 issue」。依靠标签发现并确认的 Issue，执行前若已移除该标签且 Issue 仍开放，则保留开放。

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

- 含 `fixes` 须用 `resolved` 或 `not_resolved`。无 `fixes` 时，符合手动标记规则的 Issue 可用 `resolved`，其余用 `not_applicable`。`resolved` 的 `outcome` 为 `fixed` 或 `implemented`。
- **动作**：`resolved` 且开放时，先发版本通知，再按 GitHub **Done** 关闭（`--reason completed`），并确认 `state=closed` 和 `state_reason=completed`。`resolved` 且已关闭时仅通知。尚未解决的相关或带标签 Issue 保留现状并说明原因。无待发布标签且 PR 引用全被驳回的 Issue 仅留审计。已有版本通知标记只防重复评论，仍开放的已解决 Issue 继续执行关闭。
