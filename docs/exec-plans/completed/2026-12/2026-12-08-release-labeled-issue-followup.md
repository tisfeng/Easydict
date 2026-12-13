# 发布收尾纳入手动标记待发布的 Issue

- 状态：completed
- 创建日期：2026-12-08
- 负责人：Codex
- 关联 Issue/PR：[Issue #1438](https://github.com/tisfeng/Easydict/issues/1438)、[Issue #1440](https://github.com/tisfeng/Easydict/issues/1440)

## 执行上下文

- **Agent Name:** `Codex`
- **Model:** `GPT-6`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

## 背景

2.28.1 的收尾从本版 Release Notes 的 PR 追踪 Issue。#1438 带有维护者添加的待发布标签，且修复已包含于 2.28.1，但 Issue 只在另一条 Issue 的讨论中被提及，未进入收尾候选。

## 目标与范围

- 目标结果：补发 #1438 的发布通知并按 Done 关闭。在收尾中检查所有带 `fixed in next release` 标签的开放 Issue。
- 允许修改路径：`release-easydict` 的 Issue 收尾脚本和规则，及本任务 plan/history。
- 同任务 history：`docs/histories/2026-12/2026-12-08-release-labeled-issue-followup.md`
- 用户限制：通知提及实际修复及版本，关闭时显式指定状态。
- 非目标：重新发布或修改 2.28.1，改动其他 Issue，推送流程变更。
- 验收标准：带标签的开放 Issue 能被纳入候选，证实已交付后先通知再按 Done 关闭，保留重试及去重能力。

## 工作计划

1. 对照 Issue 评论、PR 和发布 tag，补做 #1438 的收尾。
2. 扩展候选和决策，沿用现有通知、关闭与复查路径。
3. 验证实际采集入口及决策边界，通过交付门禁和本地审查后提交。

## 风险与决策

- 标签用于发现候选。缺少本次发布的修复 PR 关联时，需要独立的已发布证据，避免把尚未进入该版本的修复误关。
- 保持 schema v3 快照兼容，发布后恢复依旧复用冻结决策。

## 进度

- [x] 补做 #1438 收尾。
- [x] 扩展候选、决策和报告。
- [x] 运行验证与审查。

## 验证

- 核实 #1425 的合并提交包含于 2.28.1 Tag，核实 #1438 的发布通知及 `closed/completed`。
- 对公开 2.28.1 实际运行发布内容采集及 Issue 候选采集，验证已关闭的 #1438 未重新入列。
- 通过既有发布测试和临时回归验证。覆盖分页、来源去重、入版证据、先通知再关闭、恢复、标签移除。
- 通过零项目警告构建、严格静态预检和本地审查。

## 完成条件

- #1438 的通知与 `closed/completed` 已从 GitHub 核实，流程变更通过验证及审查。
