# 贡献与署名

## 哪些贡献被采用

- 分诊与交接时记录贡献来源链接、作者、实际价值及拟采纳内容：详细复现或定位、采纳的需求与设计、原型及代码均可署名；笼统反馈、重复报告和未采纳方案仅致谢。多人逐一核对、按账号去重，保留原提交作者。
- **实际采纳真人审查建议即添加共同署名**：核对 PR Review、行内线程（含已解决/过时线程）及主讨论中的有效建议与最终改动，按维护者常设要求使用公开 GitHub noreply 地址署名，无需另等确认（仅批准、转述、翻译、机器人意见及未采纳建议不计入）。
- 其他社区贡献由 `easydict-bot` 结合进展致谢并询问是否愿意使用 noreply 署名（未回复仅链接致谢）。所有路径均尊重本人意愿，明确拒绝或撤回时不署名，不索取或使用私人邮箱。
- 若 PR 目标值得采纳但更适合重写，先给作者合理修改机会，再确保有可跟踪的 Issue 或接替 PR，说明原因与署名安排后再按授权关闭。

## 提交前准备

从可信 `dev` 的本技能目录运行 `python3 scripts/inbox.py sync --numbers …` 同步目标与来源，向 `flow` 传入准备请求：

```json
{"op":"prepare-credits","number":123,"members":{"123":"来源严格版本"},"credits":[{"source":123,"review":"审查建议原文 URL","reason":"采纳的具体改动"}]}
```

- 审查建议用 `review` 指向对应 Review、行内评论或讨论；其他贡献用 `consent` 指向原作者同意的主讨论评论。脚本通过 `GET /users/{login}` 核实数字 ID 与公开用户名，生成 `Name <ID+login@users.noreply.github.com>`（无公开姓名用 `login`）。确认无共同作者时传 `credits: []`。
- 在完整提交正文后空一行，逐行写入 `Co-authored-by: <author>`（署名间不留空行），在 PR 正文写明来源与采用内容（不写邮箱）。
- 手动提交/合并前调用 `flow` `check-credits` 附候选 `message` 校验；自动合并与分支修复/冲突推送将 `credits` 和 `members` 传入 `evidence`、`gate`、`preview-conflict` 或 `preview-repair`。squash 时通过 `--subject` 与 `--body-file` 保留致谢、引用与全部署名。

## 推送与合并后

每次推送、更新 PR 或合并后，确认目标分支已包含该提交，并对承载共同署名的远端提交运行 `flow` `verify-credits`（传入完整 40 位 `commit` SHA 及提交前保存的 `credits` 数组；squash 传 `dev` 上实际落地的提交 SHA）。

- 脚本通过 GitHub GraphQL 校验 `Commit.message`、trailer 与 `authors` 中的 `user.login` / `user.databaseId`，回传提交链接与已验证账号及 ID（不输出私人邮箱）。
- 原分支修复与冲突推送自动执行校验；若推送成功但署名查询未完成（回执 `credit-unverified` 或 `status.creditPending`），用 `check-branch` 或 `verify-credits` 重查对应 SHA。遗漏或错配时记入台账并私下汇报维护者，不擅自改写已发布历史。
