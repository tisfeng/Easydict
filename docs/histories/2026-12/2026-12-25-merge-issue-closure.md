## 2026-12-25 | 任务：避免合并时提前关闭待发布 Issue

- **Links:** [PR #1431](https://github.com/tisfeng/Easydict/pull/1431)、[原提交](https://github.com/tisfeng/Easydict/commit/67c8834d5e56f5d3954725faccf5b703a7b53ef3)、[Issue #1424](https://github.com/tisfeng/Easydict/issues/1424)
- **Context:** `Codex / GPT-6 / macOS 27.2.1 / Xcode 27.3`

### 目标

代码进入默认分支时保留待发布 Issue，等正式版包含修复后再关闭。

### 关键决策与变更

- GitHub 的 PR 正文只有普通引用，合并前查询的 `closingIssuesReferences` 为空。
  原作者在提交说明第 23 行使用了关闭关键词。保留完整历史推到 dev 时，
  GitHub 自动关单，关闭事件记录了推送账号和原始提交 SHA。
- 手动和自动合并共同检查完整 Git 提交范围、候选消息和 GitHub 关联。
  不用 PR 页的关联列表推断提交说明，也不依赖 API 的提交分页上限。
- 合并后按事前记录复核 Issue、实际提交和 PR 正文。中断时从待办继续。
  保持原本已关闭的 Issue，不根据关键词或引用自动判断修复范围。

### 验证

- 回放原 PR 的 44 个提交及包含合并提交的 45 个提交，两次均只命中原提交。
- 用临时 Git 仓库验证普通引用、候选消息、合并后正文变化和意外关闭。
  发布前保留开放状态，核对待发布主标签后才完成维护记录。

### 后续

检查覆盖项目维护入口。绕开入口直接操作 GitHub 仍可能触发平台自动关闭。
