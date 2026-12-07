---
name: worktree-rebase-merge
description: 将当前 worktree 的任务提交 rebase 到本地目标分支，并从目标 worktree 合并。用于明确要求本地集成；仅创建提交使用 git-commit。
---

# Worktree Rebase/Merge 工作流

将当前 checkout 作为源：必要时挂载并提交任务分支，rebase 到目标分支，再从目标 worktree 合并。源与目标相同时只提交，不 rebase 或 merge。

## 依赖与授权

完整交付依赖同级完整安装的 [`git-commit`](../git-commit/SKILL.md)（复用提交、[`branch-naming.md`](../git-commit/references/branch-naming.md) 和提交回执）；依赖缺失时可报告已知事实，但必须在任何 Git 写入前停止。

仅在用户明确要求本地集成时执行 Git 写入；只读或预览请求不改分支、worktree、索引或提交；除非明确要求，不 fetch、pull 或 push。

## Git 状态保护

- 开始前核对允许路径、提交范围、用户限制及源/目标 HEAD、索引、工作树、worktree 占用与进行中操作。
- 写操作串行执行并在每次写入前后复验状态：rebase 前冻结源范围与目标 OID 并验证改写结果；merge 前确认源干净、目标未偏离冻结 OID 且目标 worktree 未漂移。
- 不使用 `reset`、强制移动 ref、`stash`、`clean` 或切换其他 checkout 分支；发现非预期漂移、语义冲突、范围不符或权限拒绝时保留现场并停止。

## 主流程

1. 读取 [集成协议](references/integration-workflow.md)，先运行只读 helper 收集源/目标事实。
2. 按协议解析目标分支（显式指定或实时查询远程默认分支，歧义或缺失时停止请用户指定）及处理 detached HEAD（空工作树且无提交时不建空分支）。
3. 源与目标相同时，仅调用 `git-commit` 完成提交和回执。
4. 普通集成先用 `git-commit` 提交获准源变更至源 worktree 干净，检查 `<target>..<source>` 提交与路径范围后执行 rebase 并复核补丁。
5. 在干净目标 worktree（或仓库外新建的临时 worktree，合并后删除、失败保留）执行 `git merge <source>`。
6. 读取 [集成回执](references/reporting.md)，按实际 Git 状态和 `git-commit` 回执交付。

## 完成与停止条件

直接提交模式在 `git-commit` 完成时结束；普通集成须源已 rebase、目标从冻结 OID 按预期合并、双方状态已验证且回执完整。目标仅存在脏 worktree 时先完成源提交并暂停，待用户清理后继续。
