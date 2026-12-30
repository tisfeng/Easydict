---
name: git-commit
description: 起草、创建（含大改动多提交拆分）或汇报 Angular-style 本地 Git 提交。用于明确的提交交付；分支集成使用 worktree-rebase-merge，不 push。
---

# Git 提交流程

以经范围校验的 staged diff 创建单个或按职责拆分的多个本地提交（只读预览可用未暂存候选并标为草稿）。`<git-commit-skill-dir>` 指实际加载的本 Skill 目录。

不运行 `git push`、rebase、merge、`git reset` 或 `--no-verify`。

## 任务与模式

| 任务 | 行为边界 |
| --- | --- |
| 起草或预览 | 基于 staged 内容或获准候选返回单条或多批消息草稿，不修改 Git。 |
| 创建提交 | 完成范围校验、确定单提交或多提交拆分、预览、暂存、提交与校验。 |
| 汇报已有提交 | 读取指定提交或范围的真实消息与 `--shortstat`，不新建提交。 |
| 推导分支名 | 只返回合规名称（按[统一分支命名](references/branch-naming.md)），不切换或创建分支。 |

- **仅命名/汇报**：只完成对应查询，未指定对象时先澄清。
- **仅预览/只读**：不暂存、不提交；有 staged 内容仅用其起草，否则用获准候选。
- **确认模式**：展示单条预览或完整拆分计划并等待批准；未获准前不暂存。
- **默认模式**：明确调用本 Skill 或宿主已授权自动本地提交时，展示预览或完整拆分计划后执行。
- **权限限制**：用户禁止提交、要求暂缓，或候选内容超出用户限制路径且无法隔离时立即停止，不自动暂存；明确限定路径且候选在授权范围内时，按限定路径暂存提交。

## 范围与 Git 状态保护

1. 记录调用目录，用 `git rev-parse --show-toplevel` 定位仓库根目录（相对路径按调用目录解析）。
2. 读取 `HEAD`、分支、`git status --short --untracked-files=all`、最近提交、staged/unstaged raw diff 与相关 untracked 文件，区分用户已有改动与本任务候选。
3. 写入前复验 `HEAD`、索引与候选内容；遇冲突、归属不明或非预期漂移时停止，不覆盖、清理、`git reset` 或自动 amend。
4. 获准后按选定范围暂存，并在提交前核对最终 staged paths 与本任务候选完全一致（不混入用户未提交改动，不创建空提交）：

| 场景 | 暂存动作 |
| --- | --- |
| 已有 staged 内容 | 不运行 `git add`，仅提交既有 staged 内容；超出请求范围时停止。 |
| 显式交付、空索引、限定路径 | 执行 `git add -- <selected-paths>`。 |
| 显式交付、空索引、未限定路径 | 未禁止暂存且非 staged-only 时，在根目录执行 `git add .`。 |
| 宿主授权自动提交 | 执行 `git add -- <expected-commit-paths>`，禁止 `git add .`。 |

**多提交拆分模式的暂存要求**

- 须在**初始索引为空**时执行（已有 staged 内容或局部暂存时停止保护，不混入也不 `git reset`）。
- **禁用 `git add .`**，改为**每批在根目录执行 `git add -- <group-paths>`**（宿主自动提交下各批并集须落在 `<expected-commit-paths>` 内）。

宿主自动提交前须已具备初始 `HEAD`、初始状态、允许路径与归属证据；若初始索引非空、出现非 Agent staged 内容或验证未通过，停止交付。

## 提交主流程

### 单提交模式（默认）

1. 读取[提交信息契约](references/commit-message.md)起草消息，并在回复中以 `text` 代码围栏展示完整待用消息（仅预览至此结束，确认模式等待批准）。
2. 完成暂存与范围复验后，用 `validate-commit-message.py --file - --mode <bilingual|english>` 校验三段或四段正文。仅无需上下文的琐碎修改可显式加 `--short` 只写标题。候选或内容变更时重新展示。
3. 运行 `git commit -F - <<'EOF'`，随后读取以下信息：
   - `git rev-parse HEAD`
   - `git show -s --format=%B HEAD`
   - `git show --name-only --no-renames --format= HEAD`
   - `git show --shortstat --format= HEAD`
   - `git status --short`
4. 核对 Git hook 的影响：
   - 若 Git hook 改写提交信息导致与预览不一致，如实报告并停止，不自动 amend。
   - 若 `git status --short` 或提交文件清单出现 hook 引入的范围外改动，明确报告额外路径，不自动 amend。
5. 读取[统计与提交回执](references/reporting.md)按真实 Git 结果交付。

### 多提交拆分模式（仅大改动且多独立职责）

- **宁合勿碎**：服务于同一目标的改动（含顺手小范围整理、源码、对应测试与直接配套文档/配置），只要一条提交信息能准确概括就保持 **1 个提交**，不按文件或按 `refactor`/`feat`/`test`/`docs` 类型机械切碎。
  - 仅当体量较大且包含 **2 个及以上彼此独立、有单独审查或回滚价值的职责块**（如大范围独立前置重构 + 核心功能、多个独立模块/问题、或与功能无关的独立文档/配置改造），或用户明确要求时才拆分。
- **粒度与顺序**：按文件级粗粒度聚合（通常 **2–4 个**高内聚提交，不拆 hunk），各批路径严格互斥。
  - 同功能代码与对应测试、重命名新旧路径归入同组。
  - 按依赖从上游到下游排序，确保每个中间提交语义完整。
  - 若单文件混入范围外改动无法文件级隔离，停止说明。

**预览与逐批执行**

1. 按[提交信息契约](references/commit-message.md)展示完整拆分计划（提交顺序、每组文件清单、每组完整消息草稿；只读至此结束，确认模式等待一次批准）。
2. 记录初始 `HEAD`，按序对第 `i` 批执行：
   1. 核对索引为空。
   2. 执行 `git add -- <group-paths>`。
   3. 用 `git diff --cached --name-only --no-renames` 核对索引与该组完全一致。
   4. 按单提交模式校验本批消息，逐批判断是否适用 `--short`。
   5. `git commit -F - <<'EOF'`。
   6. 核对实际消息、文件清单与 `git status --short`。
3. 任一批遇漂移、冲突、索引不符或 hook 改写/引入额外改动时立即停止后续批次，不自动 amend，按[统计与提交回执](references/reporting.md)汇总汇报。
