## 2026-12-08 | 任务：修复待发布 Issue 遗漏

**Links:** [执行计划](../../exec-plans/completed/2026-12/2026-12-08-release-labeled-issue-followup.md)、[Issue #1438 发布通知](https://github.com/tisfeng/Easydict/issues/1438#issuecomment-7503989314)、[Issue #1440 的相关讨论](https://github.com/tisfeng/Easydict/issues/1440#issuecomment-7480751833)

### 执行上下文

- **Agent Name:** `Codex`
- **Model:** `GPT-6`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

补处理已修复的 #1438，将开放且带 `fixed in next release` 标签的 Issue 加入发布检查，并明确使用 GitHub 的 Done 关闭状态。

### 变更

- #1438 已通知用户更新到 2.28.1 正式版，并在 GitHub 关闭为 Done。划词图标修复由 [PR #1425](https://github.com/tisfeng/Easydict/pull/1425) 合入，2.28.1 的 Tag 包含该提交。
- 收尾在当前发布 PR 的引用之外分页采集开放、带待发布标签的 Issue，并按编号去重。发布批次完成后，汇总明确显示 Done。

### 设计意图

带标签的 Issue 即使缺少本版的修复 PR 引用，也能在收尾阶段接受检查。此类 Issue 通过发布证据确认已解决后才使用原有的通知、显式关闭原因和复查逻辑。既有 schema v3 冻结批次可继续恢复。

### 验证

- `python3 -m unittest discover -s .agents/skills/release-easydict/tests`：54 项通过。
- 临时用例覆盖标签分页、编号去重、缺少入版证据、先通知再关闭、断点恢复和标签移除。
- 实际运行 `release_content.py capture` 和 `release_issues.py collect` 读取已发布的 2.28.1。GitHub 复查 #1438 的通知及 `closed/completed`，候选采集排除了已关闭的 #1438。
- `.agents/scripts/agent-xcodebuild.sh build-for-testing CODE_SIGNING_ALLOWED=NO` 与 `.agents/scripts/agent-preflight.py --base origin/dev`：通过。

### 受影响文件

- `.agents/skills/release-easydict/scripts/release_pkg/issues.py`
- `.agents/skills/release-easydict/references/issue-followup-policy.md`
- `.agents/skills/release-easydict/references/issue-followup.md`

### 后续事项

None
