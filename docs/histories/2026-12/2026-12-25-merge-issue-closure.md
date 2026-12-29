## 2026-12-25 | 任务：防止合并提交提前关闭待发布问题

- **Links:** [PR #1431](https://github.com/tisfeng/Easydict/pull/1431)、[Issue #1424](https://github.com/tisfeng/Easydict/issues/1424)、
  [12-08 标签补漏](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-12/2026-12-08-release-labeled-issue-followup.md)、
  [12-25 合并回放](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-12/2026-12-25-merge-issue-closure.md)、
  [12-25 审查复核](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-12/2026-12-25-pr-closure-review.md)
- **Context:** `Codex / GPT-6 / macOS 27.2.1 / Xcode 27.3`

### 目标

投稿正文只有普通引用，closingIssuesReferences 为空，保留提交历史合并到 dev 后问题仍被自动关闭。

### 关键决策与变更

- 时间线记录了推送账号和触发提交。回放 44 条提交，只有一条正文第 23 行包含关闭关键词，单看投稿正文无法发现。
- 审查时检查标题、正文、完整提交说明和平台关联。合并前核对最终候选消息，合并后根据事前快照核查实际提交和问题状态。
- 发布跟进同时查找仍开放且标记 fixed in next release 的问题，覆盖缺少修复引用的情况。标签只提供候选，关闭仍需版本证据。
- 保留原已关闭状态，无法确认的写操作先对账。直接绕过维护入口操作仍可能触发平台自动关闭。

### 验证

- 原投稿的关联查询、刷新和本地历史回放一致，确认遗漏发生在提交说明中。
- 以临时台账验证正文单独变化、混合仓库、重复提醒、修正后复发、人工评审保护和缺失信息。
- 仅生成本地预览，未向 GitHub 发布测试消息。
