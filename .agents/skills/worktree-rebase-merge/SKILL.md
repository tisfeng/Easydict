---
name: worktree-rebase-merge
description: 将当前 worktree 的任务提交 rebase 到本地目标分支，并从目标 worktree 合并。用于明确要求本地集成；仅创建提交使用 git-commit。
---

# Worktree Rebase/Merge 工作流

将当前 checkout 作为源，必要时挂载并提交任务分支，rebase 到目标分支，再从目标 worktree 完成合并。源与目标相同时只提交，不 rebase 或 merge。

## 依赖与授权

完整交付依赖同级安装的 [`git-commit`](../git-commit/SKILL.md)（复用提交、[`branch-naming.md`](../git-commit/references/branch-naming.md) 与提交回执）。

依赖缺失时可报告已知事实，但须在任何 Git 写入前停止。

仅在用户明确要求本地集成时写入 Git；只读或预览请求不修改分支、worktree 或索引；未获明确要求不 fetch、pull 或 push。

## Git 状态保护

- 写前核对允许路径、提交范围、用户限制及源/目标 HEAD、索引、worktree 占用与进行中操作。
- 写操作串行执行并在写入前后复验状态；rebase 前冻结源范围与目标 OID，merge 前确认源干净、目标未偏离冻结 OID 且目标 worktree 未漂移。
- 不使用 `reset`、强制移动 ref、`stash`、`clean` 或切换其他 checkout 分支；发现非预期漂移、语义冲突、范围不符或权限拒绝时保留现场并停止。

## 主流程

1. 读取[集成协议](references/integration-workflow.md)，运行只读 `collect-integration-facts.py` 采集源/目标事实并按协议解析目标分支与处理 detached HEAD。
2. 源与目标相同时，仅调用 `git-commit` 完成提交并按[集成回执](references/reporting.md)输出。
3. 普通集成先用 `git-commit` 提交获准源变更至源 worktree 干净；目标仅存在脏 worktree 时完成源提交后暂停，待用户清理后继续。
4. 核对 `<target>..<source>` 提交与路径范围后执行 rebase 并复核补丁。
5. 在干净目标 worktree（或仓库外临时 worktree）执行 `git merge <source>`，随后清理临时 worktree。
6. 按[集成回执](references/reporting.md)基于真实 Git 状态交付。
