# 贡献与署名

## 哪些贡献被采用

- **采纳真人的实质贡献即将其列为共同作者，无需询问或等待回复。** 包括帮助定位问题的复现步骤、需求与设计、原型、代码和审查建议。明确拒绝或撤回时不署名，不索取或使用私人邮箱。
- 分类与交接时记录来源链接、作者和采纳内容。提交前对照最终改动核查 Issue、PR、主讨论、Review 和行内线程（含已解决或过时的线程）。保留原提交作者，按账号去重。笼统反馈、重复报告、仅批准、转述、机器翻译、机器人意见和未采纳方案不列为共同贡献。
- 若 PR 目标值得采纳但更适合重写，先给作者合理修改机会，再确保有可跟踪的 Issue 或接替 PR，说明原因与署名安排后再按授权关闭。

## 提交前准备

从可信 `dev` 的本技能目录运行 `python3 scripts/inbox.py sync --numbers …` 同步目标与来源，向 `flow` 传入准备请求：

```json
{"op":"prepare-credits","number":123,"members":{"123":"来源严格版本"},"credits":[{"source":123,"contribution":"贡献原文 URL","reason":"采纳的具体改动"}]}
```

- `contribution` 指向实际采纳的 Issue、PR、讨论评论、Review 或行内评论的原文 URL，按该条内容的作者署名。脚本通过 `GET /users/{login}` 核实数字 ID 与公开用户名，生成 `Name <ID+login@users.noreply.github.com>`（无公开姓名用 `login`）。确认无共同作者时传 `credits: []`。
- 在完整提交正文后空一行，逐行写入 `Co-authored-by: <author>`（署名间不留空行），在 PR 正文写明来源与采用内容（不写邮箱）。
- 手动提交前用 `check-credits` 校验候选消息。合并时用目标 PR 编号作为 `number`，`prepare-credits` 和 `check-credits` 会按该 PR 当前 head 保留已核实账号。手动合并必须把准备好的 `credits` 和 `members` 传入 [`merge-before`](pr-workflow.md#防止提前关单)，单独检查过消息或在评论中致谢不能替代该步骤。自动合并从 `evidence` 读取名单；分支修复和冲突推送沿用 `preview-repair`、`preview-conflict`。

## 推送与合并后

每次推送后确认目标分支包含该提交。合并时 `merge-after` 用合并前保存的名单核验落地提交；其他推送或更新 PR 时，对承载署名的远端提交运行 `flow` `verify-credits`，传完整 40 位 `commit` SHA 和提交前保存的 `credits` 数组。

- 脚本通过 GitHub GraphQL 校验 `Commit.message`、trailer 与 `authors` 中的 `user.login` / `user.databaseId`，回传提交链接与已验证账号及 ID（不输出私人邮箱）。
- 原分支修复与冲突推送自动执行校验；若推送成功但署名查询未完成（操作结果 `credit-unverified` 或 `status.creditPending`），用 `check-branch` 或 `verify-credits` 重查对应 SHA。遗漏或错配时记入任务记录并私下汇报维护者，不擅自改写已发布历史。
