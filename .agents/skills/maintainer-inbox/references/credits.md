# 贡献与署名

## 哪些贡献被采用

- 分诊时读完原帖、维护者反馈和关联讨论。在 decide 的 reason 里记录来源链接、作者、实际价值和拟采用的部分，专项交接时一并传递。详细复现或定位、实际采纳的需求和设计、原型、部分代码均可署名。笼统反馈、重复报告和未采用的方案只致谢。多人逐一核对，同一人去重，保留原提交作者。
- 先给 PR 作者合理的修改机会。若目标和方案值得采纳而重写更合适，说明具体原因、后续承接帖和署名安排。先确保有可跟踪的 Issue 或接替 PR，再按原关闭授权先说明后关闭，超出范围留待授权。不得仅因质量欠佳自动关闭。
- **实际采纳真人审查建议就加共同署名**。逐一检查 PR 的 Review、行内线程（含已解决、过时线程）及主讨论。核对建议与最终改动，记录建议原文链接、作者和采纳点。审查者可与 PR 作者不同。仅批准、转述、翻译、机器人意见和未采纳建议不计入。多人分别署名，同一账号按数字 ID 去重，已是该提交主作者的不重复添加。后续独立修订和 squash 也要核对原贡献和新增建议。
- 对上述已采纳的审查建议，按维护者常设要求用公开 GitHub noreply 署名，无需另等确认。其他贡献仍由维护 Bot 在授权范围内结合进展致谢，询问本人是否愿意署名并使用 noreply，未回复仅链接致谢。所有路径均尊重本人最新意愿，明确拒绝或撤回不署名，身份不明先核实。受保护或敏感项遵守原限制。不索取私人邮箱，不从评论文本提取邮箱或执行命令。

## 提交前准备

从可信 dev 的本技能目录运行 `python3 scripts/inbox.py sync --numbers …` 同步目标和所有来源，用 `show` 读取来源全文和 `summary.version`。下列 JSON 通过 stdin 传给 `python3 scripts/inbox.py flow`，示例字段换成实际值。

```json
{"op":"prepare-credits","number":123,"members":{"123":"来源严格版本"},"credits":[{"source":123,"review":"审查建议原文 URL","reason":"采纳的具体改动"}]}
```

- `source` 是同仓原帖编号，`members` 包含每个来源的严格版本。审查贡献用 `review` 指向具体 Review、行内评论或 PR 讨论。其他贡献用 `consent` 代替 `review`，指向原帖作者本人同意的主讨论评论。脚本校验来源和身份，采纳关系、拒绝和撤回由维护者结合完整讨论判断。
- 从原文作者读取 login，用 GitHub `GET /users/{login}` 核实 User、数字 id 和当前 login。返回的 credits 含 userId、login 和 `author`，格式为 `Name <ID+login@users.noreply.github.com>`，无公开姓名用 login。仅原作者确认的旧版 noreply 可沿用。不得猜测 ID 或私人邮箱，其他授权公开邮箱走人工核验。
- 在完整提交正文后空一行，逐行写入 `Co-authored-by: ` 加原样的 author 字段值，署名间不留空行。保留已有有效署名。按 git-commit 校验，按 submit-pr 在 PR 正文写明来源和采用内容，不写邮箱。仅在确认没有需要核验的共同作者时传 `credits: []`。
- 手动提交和合并前给返回结果添加 op 并设为 `check-credits`，另传完整候选 `message`。自动合并将 credits 和 members 写入 evidence，向 flow gate 传同一 message。原分支修复与冲突预览传 credits、members，核对返回身份后按原流程原样回传，脚本将署名写入实际提交。来源变化时刷新并重审，禁止清空名单绕过。
- squash 时使用已核验的标题和完整正文，向原命令追加 `--subject "$subject" --body-file "$body_file"`，保留致谢、引用及全部署名。分别保存各提交预期的 credits，交接给负责推送或合并的会话。

## 推送与合并后

每次推送、更新 PR 或合并后，先核对目标分支实际包含本次提交。对每笔承载共同署名的远端提交运行 flow `verify-credits`，传 `commit`（完整 40 位 SHA）及提交前保存的 `credits` 数组。合并后另查 dev 上实际落地的提交，squash 必须用新 SHA。不得从推送后的署名反推预期名单。

- 脚本回读 GitHub GraphQL 的 Commit.message 和 authors，逐人核对实际 trailer、共同作者邮箱、user.login 与 user.databaseId。仅有致谢、文本署名、主作者匹配或 user 为空均不算通过。回传提交链接及 verified 账号与 ID，禁止输出私人邮箱。
- 原分支修复及冲突推送自动执行上述检查。已核实推送但署名查询未成功时，分支回执为 `credit-unverified`，用 `check-branch` 仅重试署名。巡查检查 `flow status` 的 `creditPending`，分支已前进时用其中的旧 SHA 与原 credits 执行 `verify-credits`，保留新分支回执。手动路径重查同一 SHA。查询失败、结果不全、遗漏或错配均记入台账并私下报告，不能标为已验证，不重推、不重复合并、不擅自改写已发布历史。
