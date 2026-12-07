---
name: review-pr
description: 审查 GitHub PR 的准确 head/base diff、关联 issue、CI 和 review threads；明确调用时回复并关闭已解决线程，交付前刷新。创建 PR 使用 submit-pr；本地审查使用 review。
---

# GitHub PR 审查

本 Skill 编排 GitHub PR 的身份、问题背景、本地准备、CI、线程和最终刷新；语义与正确性审查使用配套 [`review`](../review/SKILL.md)（审查本地工作树、提交、range、文件或模块直接使用 `review`）。`<review-pr-skill-dir>` 指实际加载的本 Skill 目录。

优先从当前 Skill 清单定位 `review`，未提供时检查同级安装位置；Git 准备依赖同级完整安装的 `git-commit`（仅用其 [统一分支命名](../git-commit/references/branch-naming.md)）。依赖缺失时可继续获准的只读远程证据收集，但不得执行本地 Git 准备或声称完整代码审查已完成。

## 模式与授权

- **默认本地审查**：明确请求审查 PR 时，包含必要的 remote 添加、fetch、安全分支创建或 fast-forward、upstream 设置和 checkout。
- **隔离 worktree**：仅在用户明确要求 worktree、并行或并发 review 时新建；已关联 PR 同名分支已在其他干净 worktree 打开时可复用其 `checkout.path`。
- **latest-base 集成审查**：仅在用户明确要求更新最新 base、解决冲突或审查集成结果时使用。
- **不改变 Git 状态**：遵守只读或不切分支限制，改用准确远程 diff、源码与评论；证据不足时报告限制。

明确调用本 Skill 审查 PR 时，默认检查全部开放线程并对确认已修复或不再适用的线程回复依据后 resolve（不需要逐条重复确认）；隐式选用、只读、仅方案或禁止评论时仅检查报告。产品修复、合并、push、发布独立评论、approve、删除评论、创建替代 PR 或关闭 PR 均不在授权内；报告处置建议仅辅助决策，仅方案或解释不执行 Git 准备。

## 核心安全边界

- 默认本地模式先查 `git status --short --branch`：当前 checkout 脏时在切分支前停止（显式 worktree 模式可从脏源继续且不得改动原 checkout）。
- 多阶段 review 须把首次回执 `checkout.branch` 传给 helper `--reuse-branch`，失败即停止而不静默切换分支。
- 不覆盖、删除、重命名、rebase、reset、强制更新、stash 或丢弃本地分支/worktree/变更；不 detached checkout 或以 fetch ref 绕过 PR 身份验证。
- 普通审查须绑定 PR 元数据准确 `headRefOid` 与真实 base/merge-base diff：本地同名分支按 actual upstream 仓库与分支确认关联（不受 PR 作者或 remote 别名限制），落后则 fast-forward，干净且领先则保留本地提交以 `git_objects` 模式审查冻结远程对象，分叉时停止。
- `mergeable: CONFLICTING`、`mergeStateStatus: DIRTY` 或 base 领先不构成 latest-base 授权；除非明确要求，全程不 push，审查后保留准备好的分支或 worktree。

## 审查流程

1. 读取 [证据收集与刷新](references/evidence-workflow.md) 与 [问题背景与功能核对](references/problem-review.md)，冻结 PR 身份、head/base、问题背景、checks 与完整 threads/replies，核查关键主张并判断问题价值。
2. 允许 Git 准备时读取 [本地准备与 latest-base](references/local-preparation.md)；只读模式直接用准确远程证据。
3. 将核实后的目标、验收条件、冻结 base/head 与完整 raw diff 交给 `review`，非琐碎改动先构思最小参考方案再评估需求覆盖、实现方式与代码正确性。
4. 评估全部开放 thread（含 outdated、bot 与回复；已有评论归入对应条目不重复列为 finding），读取 [线程维护](references/thread-resolution.md) 后在授权范围内先回复依据并确认成功后 resolve。
5. 若任务包含获准的冲突处理、验证或本地提交，先完成这些操作，再在结论前立即执行最终刷新并处理所有新活动。
6. 生成最终回复前重新读取 [PR 审查报告](references/reporting.md)（此前已读或摘要提及不替代此次读取），按契约组织正文并通过 [交付检查](references/reporting.md#交付检查) 后再输出。

大 PR 或需复用快照文件时给 `pr_review_api.py` 传 `--out <task-temp>/snapshot.json`（用内置读文件工具分片读取）；复杂复审可按需读取 [完整示例](references/report-example.md)。

## 完成与停止条件

只有准确 remote head/base 与 merge-base、完整 diff、目标/问题证据、CI 状态、全部开放 threads 及回复均已审查，最终刷新无未检查活动且报告通过交付检查时才算完成（即使早期判断问题价值偏低，明确请求的完整 PR 审查仍须走完 diff、线程与刷新）。刷新发现 head/base、需求或线程变化时须更新并复刷。

遇引用歧义、可能覆盖本地状态、依赖或必需证据缺失、持续漂移、需产品判断的冲突或最终刷新失败时，保留快照与现场并停止，按报告协议说明已审查 SHA 与未覆盖缺口（不编造字段，不将格式完整当作审查完成）。
