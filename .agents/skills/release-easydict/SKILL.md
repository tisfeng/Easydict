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

- **本地构建与只读规划**：`prepare`、`--dry-run` 预览以及显式请求的 `issue-followup plan <version>` 只在本地 `.tmp/release/` 写入或查询只读远端信息，不修改远端或发布分支。
- **草稿审阅**：用户要求先看草稿时仅运行 `draft`，回读并交付 GitHub 链接后结束。即使同时提到发布，也须等下一次明确确认。
- **需要明确发布或对应操作授权**：`replace-draft`、`publish`、`release`、`resume`、`sync-notes <version> --execute`、`issue-followup apply|resume` 会推送 Git 引用或修改 GitHub Release / Issue / PR；一旦用户明确授权发布，后续 `issue-followup apply`（含重点内容整理、通知与关闭已解决 Issue）一并执行，不二次停下确认。
- **显式清理授权**：`cleanup <version> --execute` 仅在用户明确要求清理或作为 `publish` / `release` 成功收尾的一部分执行。

## Beta 转正式版

- 用户要求将已公开的 Beta 转正时，使用 `promote <version>`，不要重新打包或新建 Release。先阅读[转正规则](references/release-workflow.md#同版本转正)与[发布跟进](references/issue-followup.md)。常规转正授权包括双方渠道验证和正式版通知，按[决策策略](references/issue-followup-policy.md)核实关联。
- 用户要求先看清单时仅运行 `promote <version> --dry-run`。根据提示完成本地决策并重跑预览，按帖给出链接、通知正文、跳过原因和拟关闭项，等待授权。禁止发送评论、改变状态或推送。
- 发布新 Beta 时如自动转正上一版，同样单独完成上一版正式版跟进。按版本分别汇报实际耗时、构件复用、GitHub Latest、公开更新源、跟进结果和未完成项。

## 草稿交付和计时

- 先按[统一模板](../../../docs/changelog/README.md#正文结构)整理并提交双语日志。核对最近五个公开版本，筛选 90 天内值得回顾的变化。运行 `draft <version>`，只需 Git 和 GitHub 权限。报告链接、渠道、截图来源及无附件状态，禁止启动构建、后台续跑或推送引用。改文案后再次运行同一命令，保留草稿 ID。GitHub 的临时网址可能改变，始终回读并交付最新地址。

明确确认发布后才用 `publish`。源代码、远端分支或正文漂移须报告并重新审阅。只有明确要求直接全流程发布时才用 `release`。已启动的发布按原运行 ID 恢复，旧版草稿中断先走审阅流程。仅明确要求重建已有安装包草稿时用 `replace-draft`。发布任务分开记录审阅、构建和上传耗时。

## 发布沟通

版本、渠道、关联证据和收尾由本技能负责。GitHub 自动评论与已授权的发布关闭委托同一可信版本的 [maintainer-inbox](../maintainer-inbox/references/outreach.md)。禁止个人账号补发。

## 核心不变量

- 仅在 `publish` 或 `release` 通过远程发布验证后，才允许向 Sentry 上传该版本的调试符号和源码上下文。恢复任务沿用原流程，普通构建、归档、`prepare`、`draft` 和预演均不上传。
- `release` 包括构建、上传、公开发布并自动完成 `issue-followup` 与清理。
- 严格遵守 [Git 与状态边界](references/release-workflow.md#git-与状态边界)与[发布架构与 Git 模型](references/release-architecture.md#发布架构与-git-模型)：所有构建、公证、Appcast 与发布集成提交均在 `.tmp/release/<version>/` 隔离 worktree 完成，绝不直接重写用户工作树 `dev` 或 `main`。
- 禁止用 `--admin`、force-push 或手动 `gh release edit` 绕过保护规则或覆盖规范日志。
- `publish` 与 `release` 只有在完成[发布收尾](references/issue-followup.md#发布收尾)并输出四节中文汇总后才算完成。
