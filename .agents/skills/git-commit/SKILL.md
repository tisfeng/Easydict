---
name: git-commit
description: 起草、创建或汇报 Angular-style 本地 Git 提交。用于明确的提交交付；分支集成使用 worktree-rebase-merge，不 push。
---

# Git 提交流程

以经范围校验的 staged diff 创建本地提交（只读预览可用未暂存候选并标为草稿）。`<git-commit-skill-dir>` 指实际加载的本 Skill 目录。不运行 `git push`、rebase 或 merge。

## 任务与模式

| 任务 | 行为边界 |
| --- | --- |
| 起草或预览 | 基于 staged 内容或获准候选返回消息草稿，不修改 Git。 |
| 创建提交 | 完成范围校验、预览、唯一暂存、提交与校验。 |
| 汇报已有提交 | 读取指定提交或范围的真实消息与 `--shortstat`，不新建提交。 |
| 推导分支名 | 只返回合规名称（按[统一分支命名](references/branch-naming.md)），不切换或创建分支。 |

- **仅命名/汇报**：只完成对应查询，未指定对象时先澄清。
- **仅预览/只读**：不暂存、不提交；有 staged 内容仅用其起草，否则用获准候选。
- **确认模式**：展示预览并等待批准；未获准前不暂存。
- **默认模式**：明确调用本 Skill 或宿主已授权自动本地提交时，展示预览后直接提交。
- **权限限制**：用户禁止提交、限制路径或要求暂缓时立即停止，不自动暂存。

## 范围与 Git 状态保护

1. 记录调用目录，用 `git rev-parse --show-toplevel` 定位仓库根目录（相对路径按调用目录解析）。
2. 读取 `HEAD`、分支、`status`、最近提交、staged/unstaged raw diff 与相关 untracked 文件，区分用户已有改动与本任务候选。
3. 写入前复验 `HEAD`、索引与候选内容；遇冲突、归属不明或非预期漂移时停止，不覆盖、清理或自动 amend。
4. 获准后只执行一次选定暂存动作，核对 staged paths 与候选完全一致（不一致时停止，不用第二次 `git add` 补救，不创建空提交）：

| 场景 | 暂存动作 |
| --- | --- |
| 已有 staged 内容 | 不运行 `git add`，仅提交既有 staged 内容；超出请求范围时停止。 |
| 显式交付、空索引、限定路径 | 一次 `git add -- <selected-paths>`。 |
| 显式交付、空索引、未限定路径 | 未禁止暂存且非 staged-only 时，在根目录一次 `git add .`。 |
| 宿主授权自动提交 | 一次 `git add -- <expected-commit-paths>`，禁止 `git add .`。 |

宿主自动提交前须已具备初始 `HEAD`、初始状态、允许路径与归属证据；若初始索引非空、出现非 Agent staged 内容或验证未通过，停止交付。

## 提交主流程

1. 读取[提交信息契约](references/commit-message.md)起草消息，并在回复中以 `text` 代码围栏展示完整待用消息（仅预览至此结束，确认模式等待批准）。
2. 完成唯一暂存与范围复验后，用 `validate-commit-message.py --file - --mode ...` 校验消息（候选或内容变更时重新展示）。
3. 运行 `git commit -F - <<'EOF'`，随后读取 `git rev-parse HEAD`、`git show -s --format=%B HEAD`、`git show --name-only --format= HEAD`、`git show --shortstat --format= HEAD` 与 `git status --short`：
   - 若 git hook 改写提交信息导致与预览不一致，如实报告并停止，不自动 amend。
   - 若 `git status --short` 或提交文件清单出现 hook 引入的范围外改动，明确报告额外路径，不自动 amend。
4. 读取[统计与提交回执](references/reporting.md)按真实 Git 结果交付。
