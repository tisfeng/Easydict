---
name: release-easydict
description: 编排 Easydict macOS 的 draft、publish、release 和 resume，整理英文 GitHub Release 内容，并处理发布后的 Issue 跟进及本地清理。不用于一般的发布流程设计讨论。
---

# 发布 Easydict

使用仓库脚本发布 Easydict，并整理面向用户的英文 GitHub Release 内容、跟进关联 Issue。

整理 Changelog 时，按[内容决策](references/release-workflow.md#内容决策)筛选 PR 和直接提交。

## 动作路由

Release 生命周期：

- `draft <version>`：创建或恢复经过验证的 Draft，整理英文 changelog，并将重点变化写成
  changelog 首标题；GitHub Release 标题只使用版本号，然后停止。
- `draft <version> --replace-draft`：从已同步并提交的本地 `dev` 安全重建最新且匹配的
  未发布 Draft。
- `publish <version>`：整理已有且经过验证的 Draft，发布并验证，然后运行内部 Issue
  跟进的 `apply` 行为。
- `release <version>`：依次执行本 skill 的 `draft` 和 `publish` 行为。
- `resume <run-id>`：使用现有 `asc` 与 skill 状态继续未完成的 Release 生命周期阶段
  （包括后续的 Issue 收尾与清理；若仅恢复独立的发布后 Issue 跟进，使用
  `issue-followup resume <version>`）。

已有 Draft 的说明修订：

- 用户要求补全或修订未发布 Draft 的说明时，读取
  [未发布 Draft 的说明修订](references/release-workflow.md#未发布-draft-的说明修订)，
  按原冻结源码范围同步 canonical notes、候选 appcast 与冻结状态，保留 Tag 和安装包。

已发布版本的日志修订：

- `sync-notes <version> [--execute]`：读取人工修改后的 `changelog/<version>.md`，默认预览，
  显式传入 `--execute` 时同步已发布 GitHub Release 正文、远程 `main`/`dev` appcast 与
  本地分支；不重建产物，也不替代 `resume`。详细执行边界见
  [已发布日志的独立同步](references/release-workflow.md#已发布日志的独立同步)。

执行这些动作时读取 [Release 生命周期](references/release-workflow.md)。`release` 始终表示
由本 Skill 编排 `draft` 和 `publish`，不直接调用仓库脚本的一次性 `release` 动作。

已发布 Release 的 changelog 修改通过 `sync-notes` 同步。

发布后的 Issue 跟进：

- `issue-followup plan <version>`
- `issue-followup apply <version>`
- `issue-followup resume <version>`
- `cleanup <version>`：预览已完成版本的本地清理；`--execute` 才删除。

执行这些动作时阅读 [references/issue-followup.md](references/issue-followup.md)
和 [references/issue-followup-policy.md](references/issue-followup-policy.md)。
`resume <run-id>` 恢复完整发布生命周期，包括 Issue 跟进和清理。

## 授权边界

- 普通规划、解释、检查或“先给方案”请求保持只读，不因文中提到命令就运行它。
- 用户明确要求运行具体版本的 `issue-followup plan` 时，该命令会查询 GitHub 并写入
  `.tmp/release/<version>/state/issue-followup/` 下被忽略的本地状态，不评论或关闭 Issue。
  这属于获准的本地准备动作，不等于无副作用的 planning。用户禁止写文件时仅查询和
  分析，不运行该命令；必要时说明缺少可持久化的计划状态。
- 只有当用户针对具体版本或运行明确请求 `draft`、`publish`、`release`、Release
  `resume`、`sync-notes <version> --execute`、`issue-followup apply` 或 `issue-followup
  resume`，或明确要求修订具体版本的 Draft 说明时，才执行远程修改。`sync-notes` 不带 `--execute` 始终保持 preview。
- 用户明确请求 `publish` 或 `release` 后，同一版本通过远程发布验证时，也同时授权其
  内部 `issue-followup apply` 阶段。翻译、重点内容、评论或关闭已解决 Issue 不再另行
  请求确认。
- Git 与资产推进边界：Draft 只推送隔离的临时发布分支和版本 Tag，不改写本地或远程
  `dev`/`main`；Publish 在公开 GitHub Release 并完成 API 资产 digest 与匿名下载验证后，
  才推进公开分支；始终保留当前 checkout 与未提交修改，不 rebase 已发布提交。底层边界见
  [Git 与状态边界](references/release-workflow.md#git-与状态边界)与
  [发布架构与 Git 模型](../../../docs/releases/easydict.md#发布架构与-git-模型)。

发布同步分支名依赖同级 `git-commit` 的[统一命名规范与工具](../git-commit/references/branch-naming.md)（由 `scripts/release_pkg/core.py` 强制生成与校验）；不维护第二套放行逻辑。

## 默认值与完成条件

- 除非用户明确要求 `stable`，默认使用 `beta` channel，所有底层命令沿用同一 channel。
- `draft` 只有在 Draft、Tag、临时发布分支、changelog 和正文哈希全部验证后才完成；随后
  停止，不发布也不处理 Issue。
- `publish` 和 `release` 以[发布收尾](references/issue-followup.md#发布收尾)作为完成条件。
  脚本如因待补 Issue 决策退出，按决策策略写入指定文件，再使用同一 run ID 恢复。
- `resume` 只继续已有运行，按已保存的阶段接续。
- 最终报告 Release URL、标题、channel、notes 路径、Issue 摘要、底层 run ID 和本地清理
  结果；未完成时给出可恢复状态路径及准确阶段。
