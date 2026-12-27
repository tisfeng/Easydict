# 发布后 Issue 与 PR 跟进契约

无论转正、显式运行 `issue-followup plan|apply|resume <version>`，还是 `publish` / `release` 在远程验证成功后自动进入收尾阶段，均通过本契约批量核对、规划并执行已发布版本对关联 Issue 和 PR 的通知与关闭动作。策略细则见 [issue-followup-policy.md](issue-followup-policy.md)。

每个版本和渠道由 release-easydict 唯一编排，交给 [maintainer-inbox](../../maintainer-inbox/references/outreach.md) 实际发送和关闭。按[人工意见与协调](../../maintainer-inbox/references/patrol-and-ops.md#人工意见与协调)逐帖同步并记录判断。对计划关闭的 Issue，复核所有反馈后写 direction.releaseVersion，值与本次 version 完全一致。新反馈先重新评估，仍未解决时更新决策、重新规划并保持开放。仅 easydict-bot 发送新评论，兼容旧维护者回执。排除其他机器人和翻译副本。no bot 和人工保护项跳过，其他阻塞保留待办。日常巡查核查遗漏并交回发布流程，
不并行补发。按原 run 或对应渠道的跟进入口恢复，核实受信账号与回读作者后才认定通知成功。

## 执行模式与输入输出

```text
.agents/skills/release-easydict/scripts/release-easydict.sh issue-followup <plan|apply|resume> <version> [options]
```

- **计划阶段（只读 GitHub）**：`issue-followup plan <version> [--input-json PATH]`
  从已发布 Release 正文与 tag ref 提取 PR 及引用 Issue（含正文关联小节与 Git ancestry 证据），并发拉取缺失 PR/Issue/评论数据并生成：
  - `release-content.json`：规范化的 Release 笔记 PR 项快照
  - `candidates.json`：Schema v3 候选集，带稳定 SHA-256 摘要 `source_sha256`
  - 若已有有效 `decisions.json`，同时生成待执行 `plan.json` 与四节中文 `summary.md`
- **决策审阅（Agent 人工确认语义）**：当 `decisions.json` 尚不存在且存在候选 Issue 时，`publish`/`release` 会中止并提示编写 `.tmp/release/<version>/state/issue-followup/decisions.json` 后运行 `resume <run-id>`；Agent 必须按 [决策策略](issue-followup-policy.md) 写出完整覆盖全部候选的 `decisions.json`。
- **执行与恢复**：
  - `issue-followup apply <version> [--decisions-json PATH] [--input-json PATH] [--dry-run]`：锁定 `source_sha256` + `decision_sha256`，逐项核对关闭状态，在收件箱锁内逐帖发送，独立失败不阻止其余通知。执行幂等检查（`<!-- easydict-release-notification:<version>:<channel>:<issue|pr>:<number> -->` marker 去重）、评论与完成态关闭（PR 只发评论绝不关闭）。
  - `issue-followup resume <version>`：按 `actions.json` 记录跳过已完成项目，断点续跑剩余通知或关闭动作。

## 状态目录与 Schema v3

状态统一落在 `.tmp/release/<version>/state/issue-followup/`（普通发布与单独跟进）：

- 执行前重新计算候选摘要，并核对仓库、版本、Release ID 和正文摘要。旧候选缺少来源或正文已变时，保留动作记录，重新采集候选并复核决策。
- 对重开的候选按[重开保护与发布前误关规则](issue-followup-policy.md#解决状态与关闭阈值)核实原因，符合条件时在原决策中记录 `premature_reopen_comment`。规划、执行和关单前均复核证据。
- 关闭前持久化 Issue 事件位置和待确认状态，关闭后回读状态及原因。恢复时如发现新的关闭或重开事件，保留人工处理结果。
- `decisions.json` 必须包含 `schema_version: 3`、`source_sha256` 与 `decisions` 数组；每条记录校验：
  - `issue_number` 与 `source_prs` 完全匹配候选
  - `associations` 全覆盖 `source_prs`，每项含 `relationship`（`fixes | related | rejected`）与非空 `evidence`
  - `resolution`（`resolved | not_resolved | not_applicable`）与 `outcome`（`fixed | implemented | not_applicable`）满足策略约束；`not_resolved` 必填 `negative_evidence`，否则必须为空
  - `language` 为 `en` 或 `zh-Hans`，且 `reason` 非空

## 转正跟进

- 手动转正和新 Beta 自动转正上一版共用 `.tmp/release/<被转正版本>/state/stable-followup/`。从双语日志中的首段署名、列表、Tag 和历史 Beta 通知恢复关联，历史搜索仅作补充。排除其他机器人、无关引用和未进入该 Tag 的变更。不把当前待发布标签套用到历史版本。
- 按同一 Schema v3 编写 `decisions.json`。仅凭历史 Beta 评论找回的 Issue 如判定已解决也必须填写 `release_evidence`。执行阶段缺少决策时补齐后恢复原运行；预览阶段重新运行同一预览，逐帖查看 `preview.json` 的 `body`、`comment_needed` 和 `close_needed`。
- 可在决策文件顶层添加 `public_notes`，以字符串形式的帖子编号映射到公开短句（单行、最多 180 字，不含链接或提及）。脚本另加版本链接、外部贡献者致谢和更新方式。逐条核对短句与实际改动，部分改善只描述相关变化，不能宣称修复。内部证据与判定理由不写入评论。
- 保留 Beta 原评论。正式版单独通知，执行前重新读帖，完成后核对评论链接和状态。不得根据仅含 Beta 字样的说明、翻译机器人复制的标记或旧动作文件判断已发正式版。无法判定旧标记的渠道时核对原帖再处理。

## 发布收尾

`publish`、`release` 及 `issue-followup apply|resume` 完成后的最终报告必须准确传达 `summary.md` 的四节中文分组及结果，不虚构未执行的动作：

1. `## 关闭 issue 并已通知`
2. `## 仅发通知`
3. `## 未关闭的相关 issue`
4. `## PR 通知`
