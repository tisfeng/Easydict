---
name: git-commit
description: 起草、创建或汇报 Angular-style 本地 Git 提交。用于明确的提交交付；分支集成使用 worktree-rebase-merge，不 push。
---

# Git 提交流程

以经范围校验的 staged diff 创建本地提交（只读预览可用未暂存候选并标为草稿）。`<git-commit-skill-dir>` 指实际加载的本 Skill 目录。

## 任务与边界

| 任务 | 结果 |
| --- | --- |
| 起草或预览 | 根据 staged 内容或获准候选返回草稿，不改变 Git。 |
| 创建提交 | 在有效授权下完成范围判断、预览、暂存、提交与校验。 |
| 汇报已有提交 | 读取指定提交或范围的真实消息与统计，不启动新提交。 |
| 推导分支名 | 只返回合法候选，不暂存、提交或创建分支。 |

本 Skill 不运行 `git push`、rebase 或 merge。拟定、分类或校验分支名直接读取 [统一分支命名](references/branch-naming.md)。

## 选择模式

- **仅命名或汇报已有提交**：仅完成该任务；未指定对象时先澄清。
- **仅预览、起草或只读**：不暂存、不写消息文件、不提交；有 staged 内容只用其起草，否则使用获准候选。
- **确认模式**：展示完整预览并等待批准；未单独获准前不暂存。
- **默认模式**：明确调用本 Skill 或宿主已授权自动本地提交时，展示预览后直接提交。

用户的禁止、范围、确认和暂缓要求持续有效；“不提交”不自动授权暂存。

## 范围与 Git 状态保护

1. 记录调用目录，用 `git rev-parse --show-toplevel` 定位仓库根目录（相对路径先按调用目录解析）。
2. 读取 `HEAD`、分支、`status`、最近提交、staged/unstaged raw diff 与相关 untracked 内容，区分用户已有变更与本任务候选。
3. 写入前复验 `HEAD`、索引、候选路径与内容；遇冲突、归属不明或非预期漂移时停止，不覆盖、清理或自动 amend。
4. 获准后只执行一次选定暂存动作，核对 staged paths 与 raw patch 与候选完全一致；不一致时停止，不用第二次 `git add` 修正范围，不创建空提交。

| 情况 | 暂存动作 |
| --- | --- |
| 已有索引 | 不运行 `git add`，只提交既有 staged 内容；超出请求范围时停止。 |
| 显式交付、空索引、限定路径 | 一次 `git add -- <selected-paths>`。 |
| 显式交付、空索引、未限定路径 | 未禁止暂存且非 staged-only 时，在仓库根目录一次 `git add .`。 |
| 宿主授权自动提交 | 一次 `git add -- <expected-commit-paths>`，禁止 `git add .`。 |

宿主自动提交须具备首次写入前 `HEAD`、初始 Git 状态、允许路径与内容归属证据；若初始索引非空、暂存前出现非 Agent staged 内容、验证失败或仍有暂缓要求则停止（不限制用户明确授权的 staged-only 提交）。

## 提交主流程

1. 读取 [提交信息契约](references/commit-message.md) 起草消息，在主对话以 `text` 代码围栏展示完整待用消息（仅预览至此结束，确认模式等待批准）。
2. 完成唯一暂存并复验后，通过 stdin 用校验器验证消息（`validate-commit-message.py --file - --mode ...`）；候选或消息变化时重新审核展示（确认模式须重新批准）。
3. 记录 `BEFORE=$(git write-tree)` 后执行 `git commit -F - <<'EOF'`，并读取 `git rev-parse HEAD`、`git rev-parse 'HEAD^{tree}'`、`git show -s --format=%B HEAD` 与 `git show --shortstat --format= HEAD`。若提交后 tree 与 `BEFORE` 不同：允许路径内预期格式化改动需提示差异，hook 带入范围外文件则明确报告额外路径交由用户决定，不自动 amend；若 hook 改写提交信息导致与预览不一致，如实报告并停止，不自动 amend。
4. 读取 [统计与提交回执](references/reporting.md) 按真实 Git 结果交付。

## 完成与停止条件

只有范围与 staged raw patch 一致、必要验证通过、Git 真实消息与预览一致且最终状态与统计已核对时才算完成。遇范围不明、冲突漂移、校验失败、hook 改写或统计不一致时保留现场并报告阶段，不扩大暂存、重试写入或 amend。
