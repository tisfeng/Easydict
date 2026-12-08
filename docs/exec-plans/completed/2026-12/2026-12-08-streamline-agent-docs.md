# 精简并优化 Agent 核心规则文档

<!-- 文件名：YYYY-MM-DD-<slug>.md（仅用于多步骤、跨模块、高风险或明确要求记录的任务；规则见 docs/histories/README.md#命名与-slug）。 -->

- 状态：completed
- 创建日期：2026-12-08
- 负责人：Agent
- 关联 Issue/PR：none

## 执行上下文

<!-- 如实填写当前运行上下文提供的名称、模型与环境（macOS / Xcode 版本）；无法取得时填 Unknown，不得猜测或编造。 -->

- **Agent Name:** `Antigravity`
- **Model:** `Unknown`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

## 背景

`AGENTS.md`、`docs/agents/`、`docs/exec-plans/`、`docs/histories/`、`docs/design-docs/application-architecture.md` 与 `.agents/scripts/README.md` 在多轮协作与规则演化后累积了跨文档重复条款、GPT 风格防御套话、长嵌套句与过时细节（如旧版 `tisfeng/skills` 版本说明、`docs/references/README.md` 空壳文档），并存在对纯文档改动强制要求 `xcodebuild` 的过度门禁以及模板重复长注释块。

## 目标与范围

- 目标结果：在不削弱安全红线、行为边界与锚点兼容性的前提下，消除跨文档重复、精简套话与过时内容，并落地 3 项已批准规则调整。
- 允许修改路径：`AGENTS.md`、`docs/agents/`、`docs/exec-plans/`、`docs/histories/`、`docs/references/`、`docs/design-docs/application-architecture.md`、`.agents/scripts/README.md`。
- 同任务 history：`docs/histories/2026-12/2026-12-08-streamline-agent-docs.md`
- 用户限制：不运行 `git push` 或创建 PR；不修改 `skills-lock.json` 与 `.agents/skills/` 下 6 个 `tisfeng/skills` 受管快照目录。
- 非目标：不改动代码、Xcode 工程文件、公共用户文档及外部 Skill 正文。
- 验收标准：保留全部安全红线与跨文件锚点，通过 `.agents/scripts/agent-preflight.py --base dev`、全量活跃 Markdown 链接/锚点校验及绝对路径泄漏检查。

## 工作计划

1. 记录修改前基线与文件行数/字节数，确认删除 `docs/references/README.md` 后无残留引用。
2. 按批准方案改写并精简 `AGENTS.md`、`docs/agents/`、`docs/exec-plans/`、`docs/histories/`、`docs/design-docs/application-architecture.md` 与 `.agents/scripts/README.md`，删除 `docs/references/README.md`。
3. 按更新后的模板记录已完成 plan 与 history。
4. 运行 `.agents/scripts/agent-preflight.py --base dev` 与全量非归档 Markdown 链接/锚点检查并测量精简对比，随后创建本地提交。

## 风险与决策

- **交付门禁分层**：源码、测试、工程配置、依赖或运行时资源变更（及 rebase/merge 后）保持 `.agents/scripts/agent-xcodebuild.sh build-for-testing`（`Project warnings: 0`）与 `agent-preflight.py` 双门禁；纯文档与构建图外脚本免除 `xcodebuild`，只须通过 `agent-preflight.py`。
- **测试编写约束放宽**：在 `docs/agents/build-and-test.md` 允许为缺陷修复或新功能补充紧凑、聚焦核心行为的测试；继续禁止凑数或琐碎常量测试，引入生产 hook 或重型 mock/fixture 前仍须用户确认。
- **模板执行上下文收敛**：保留 `Agent Name`、`Model`、`Environment` 三个字段，将两个模板各自 11 行重复 HTML 注释压成 1 行简洁说明。
- **锚点兼容**：保留 `#测试与验证原则`、`#应用实例与界面验证`、`## 界面验证与截图`、`## 语言与迁移` 与 `## 命名与 slug`。

## 进度

- [x] 基线统计与引用检查
- [x] 精简重写核心 Agent 文档并移除空壳 `docs/references/README.md`
- [x] 记录 plan 与 history
- [x] 通过 `agent-preflight.py --base dev` 与全量活跃 Markdown 链接/锚点检查

## 验证

- `.agents/scripts/agent-preflight.py --base dev`：通过（`whitespace_conflicts`、`markdown_links`、`swiftlint` 均 PASS）。
- 全量活跃 Markdown（82 个非归档 `.md` 文件）链接/锚点检查与本地绝对路径检查：通过（0 断链、0 本地绝对路径）。
- `xcodebuild`：本次均为纯 Markdown 文档改动，按更新后门禁规则免除。

## 完成条件

- 所有目标文件精简完成且无断链、无本地绝对路径，静态预检通过并完成本地提交。
