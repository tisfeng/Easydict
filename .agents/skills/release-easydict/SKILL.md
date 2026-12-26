---
name: release-easydict
description: "编排 Easydict macOS 的 draft、publish、release、promote 和 resume，整理中英文双语 GitHub Release 与 Sparkle 更新日志，并处理发布后的 Issue 跟进及本地清理。不用于一般的发布流程设计讨论。"
---

# Release Easydict

使用仓库脚本执行 Easydict macOS 发布；不直接手改版本号、Tag、`appcast.xml` 或 GitHub Release。

```text
.agents/skills/release-easydict/scripts/release-easydict.sh <command>
```

## 何时使用与参考路由

- 编写或审阅 `docs/changelog/<version>.md` 之前，按[内容决策](references/release-workflow.md#内容决策)筛选 PR 和提交，并按[标题格式](references/release-workflow.md#标题格式)核对双语首标题。按[发布截图](references/release-workflow.md#发布截图)检查主功能实测图，草稿、发布与同步时均报告截图来源或豁免原因。
- 执行 `prepare`、`draft`、`publish`、`release`、`resume`、`sync-notes` 或 `cleanup` 时，阅读 [Release 生命周期](references/release-workflow.md)。
- 执行 `issue-followup plan|apply|resume <version>` 或处理发布的收尾阶段时，阅读 [references/issue-followup.md](references/issue-followup.md) 与 [references/issue-followup-policy.md](references/issue-followup-policy.md)。
- 已发布版本仅修订展示文案时，按[已发布日志的独立同步](references/release-workflow.md#已发布日志的独立同步)走 `sync-notes`，不重跑构建或归档。
- 运维排障、凭证初始化与本地状态目录详情见[发布架构与维护指南](references/release-architecture.md)。

## 授权边界

- **本地预检与只读规划**：`prepare`、`--dry-run` 预览以及显式请求的 `issue-followup plan <version>` 只在本地 `.tmp/release/` 写入或查询只读远端信息，不修改远端或发布分支。
- **需要明确发布授权**：`draft`、`publish`、`release`、`resume`、`sync-notes <version> --execute`、`issue-followup apply|resume` 会推送 Git 引用或修改 GitHub Release / Issue / PR；一旦用户明确授权发布，后续 `issue-followup apply`（含重点内容整理、通知与关闭已解决 Issue）一并执行，不二次停下确认。
- **显式清理授权**：`cleanup <version> --execute` 仅在用户明确要求清理或作为 `publish` / `release` 成功收尾的一部分执行。

## Beta 转正式版

- 用户要求将已公开的 Beta 转正时，使用 `promote <version>`，不要重新打包或新建 Release。先阅读[转正规则](references/release-workflow.md#同版本转正)与[发布跟进](references/issue-followup.md)。常规转正授权包括双方渠道验证和正式版通知，按[决策策略](references/issue-followup-policy.md)核实关联。
- 用户要求先看清单时仅运行 `promote <version> --dry-run`。根据提示完成本地决策并重跑预览，按帖给出链接、通知正文、跳过原因和拟关闭项，等待授权。禁止发送评论、改变状态或推送。
- 发布新 Beta 时如自动转正上一版，同样单独完成上一版正式版跟进。按版本分别汇报实际耗时、构件复用、GitHub Latest、公开更新源、跟进结果和未完成项。

## 草稿交付和计时

- 已完成 Draft 时使用 publish，原任务中断用 resume，明确替换才用 draft --replace-draft。普通 `draft` / `release` 输出 `GitHub Draft (artifacts pending)` 后立即把 GitHub 链接发给用户审阅，注明附件未齐，继续监控同一进程。草稿阶段不得用本地日志路径代替链接。用户只授权 Draft 时，在附件校验完成后停下。
- 未完成的草稿按原运行 ID 执行 `resume`，不得另建同名草稿。仅在身份、正文、渠道、Tag 及全部附件通过最终校验后报告完成。替换流程仍先验证新产物再替换旧稿。
- 交付时区分预览链接可用时间与附件就绪时间。详见[耗时与网络](references/release-architecture.md#耗时与网络)。

## 发布沟通

版本、渠道、关联证据和收尾由本技能负责。GitHub 自动评论与已授权的发布关闭委托同一可信版本的 [maintainer-inbox](../maintainer-inbox/references/outreach.md)。禁止个人账号补发。

## 核心不变量

- 仅在 `publish` 或 `release` 通过远程发布验证后，才允许向 Sentry 上传该版本的调试符号和源码上下文。恢复任务沿用原流程，普通构建、归档、`prepare`、`draft` 和预演均不上传。
- `release` 等价于先执行 `draft` 检查/创建后继续 `publish` 并自动完成 `issue-followup` 与清理。
- 严格遵守 [Git 与状态边界](references/release-workflow.md#git-与状态边界)与[发布架构与 Git 模型](references/release-architecture.md#发布架构与-git-模型)：所有构建、公证、Appcast 与发布集成提交均在 `.tmp/release/<version>/` 隔离 worktree 完成，绝不直接重写用户工作树 `dev` 或 `main`。
- 禁止用 `--admin`、force-push 或手动 `gh release edit` 绕过保护规则或覆盖规范日志。
- `publish` 与 `release` 只有在完成[发布收尾](references/issue-followup.md#发布收尾)并输出四节中文汇总后才算完成。
