---
name: release-easydict
description: 编排 Easydict macOS 的 draft、publish、release 和 resume，整理中英文双语 GitHub Release 与 Sparkle 更新日志，并处理发布后的 Issue 跟进及本地清理。不用于一般的发布流程设计讨论。
---

# 发布 Easydict

使用仓库脚本发布 Easydict，并整理中英文双语 GitHub Release 与 Sparkle 更新日志、跟进关联 Issue。
整理 Changelog 按[内容决策](references/release-workflow.md#内容决策)执行；生命周期细节见 [Release 生命周期](references/release-workflow.md)。

## 动作路由

- `draft <version>`：创建或恢复经过验证的 Draft，整理中英文双语 changelog（先英文后中文）并将重点变化写成各语种区块首标题；GitHub Release 标题只用 `<version>`，然后停止。加 `--replace-draft` 从最新本地 `dev` 重建最新且匹配的未发布 Draft。
- `publish <version>`：整理并发布已验证的 Draft、验证远程资产与 feed，再运行 Issue 跟进的 `apply`。
- `release <version>`：由本 Skill 依次编排 `draft` 和 `publish`（不直接调用脚本一次性 `release`）。
- `resume <run-id>`：按已保存的 `asc` 与 skill 状态接续未完成的生命周期阶段（含 Issue 收尾与清理；仅恢复独立 Issue 跟进用 `issue-followup resume <version>`）。
- 修订未发布 Draft 说明：按[未发布 Draft 的说明修订](references/release-workflow.md#未发布-draft-的说明修订)同步 canonical notes、候选 appcast 与冻结状态，保留 Tag 和安装包。
- `sync-notes <version> [--execute]`：读取人工修改后的 `changelog/<version>.md`，默认预览，显式 `--execute` 才同步已发布 Release 正文、远程 `main`/`dev` appcast 与本地分支；不重建产物。见[已发布日志的独立同步](references/release-workflow.md#已发布日志的独立同步)。
- 发布后独立操作：`issue-followup plan|apply|resume <version>` 与 `cleanup <version> [--execute]`，见 [references/issue-followup.md](references/issue-followup.md) 和 [references/issue-followup-policy.md](references/issue-followup-policy.md)。

## 授权边界

- 普通规划、解释或“先给方案”请求保持只读；`issue-followup plan` 会写入被忽略的 `.tmp/release/<version>/state/issue-followup/`，用户禁止写文件时不运行。
- 只有用户针对具体版本或运行明确请求 `draft`、`publish`、`release`、Release `resume`、`sync-notes <version> --execute`、`issue-followup apply|resume` 或明确要求修订 Draft 说明时，才执行远程修改。
- 明确请求 `publish` 或 `release` 且版本通过远程发布验证后，同时授权其内部 `issue-followup apply`（翻译、重点内容、评论或关闭已解决 Issue 不再另行确认）。
- Git 与资产推进边界：Draft 只推送隔离临时分支和版本 Tag，不改写 `dev`/`main`；Publish 在公开 Release 并完成 API 资产 digest 与匿名下载验证后才推进公开分支，保留当前 checkout 与未提交修改。见[Git 与状态边界](references/release-workflow.md#git-与状态边界)及[发布架构与 Git 模型](../../../docs/releases/easydict.md#发布架构与-git-模型)。
- 发布同步分支名由 `scripts/release_pkg/core.py` 复用 `git-commit` 的[统一命名规范与工具](../git-commit/references/branch-naming.md)生成与校验。

## 默认值与完成条件

- 除非明确要求 `stable`，默认 `beta` channel；分阶段执行保持同一 channel。
- `draft` 验证 Draft、Tag、临时分支、changelog 与哈希后停止，不发布也不处理 Issue。
- `publish` / `release` 以[发布收尾](references/issue-followup.md#发布收尾)为准；若因待补 Issue 决策退出，按决策策略写入后用同一 run ID 恢复。
- 最终报告 Release URL、标题、channel、notes 路径、Issue 摘要、run ID 与本地清理结果；未完成时给出可恢复状态路径与准确阶段。
