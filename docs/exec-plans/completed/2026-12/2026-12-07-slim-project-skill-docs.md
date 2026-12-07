# 精简项目专属 Skill 与发布文档并扩展 Preflight 检查

- 状态：completed
- 创建日期：2026-12-07
- 完成日期：2026-12-07
- 负责人：tisfeng
- 关联 Issue/PR：none

## 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Unknown`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

## 背景

在将分支变基至最新 `dev`（`1e5418bb0`）后，`maintainer-inbox`（28.1 KB）与 `release-easydict` + `docs/releases/easydict.md`（合计 67.6 KB）新增了较多文档篇幅，且存在与 `inbox.py` / `release_pkg` 代码重复及双份维护的内容；同时 `dev` 上的 `ClaudeCodeCLIRunnerTests.swift:60` 存在超长行导致 `swiftlint lint --strict` 失败。需要完成第二轮精简并将项目专属 Skill 测试自动纳入 `agent-preflight.py`。

## 目标与范围

- 目标结果：
  1. 修复 `EasydictTests/Service/ClaudeCode/ClaudeCodeCLIRunnerTests.swift:60` 的 `line_length` 告警，使全仓 `swiftlint lint --strict` 恢复 0 违规。
  2. 审计并精简 `.agents/skills/maintainer-inbox/`（`SKILL.md` 及 3 篇 `references/*.md`）与 `.agents/skills/release-easydict/` + `docs/releases/easydict.md`，去除代码/脚本重复描述与跨文档双份维护，完整保留所有安全边界、授权门禁、锚点与行为契约。
  3. 扩展 `.agents/scripts/agent-preflight.py`（增加 `--skip-skill-tests`，并在命中 `maintainer-inbox` / `release-easydict` 变更时自动执行对应单测，兼容 `uv run --with Markdown==3.8.1`），同步更新 `.agents/scripts/README.md` 与 `docs/agents/build-and-test.md`。
- 允许修改路径：`EasydictTests/Service/ClaudeCode/ClaudeCodeCLIRunnerTests.swift`、`.agents/skills/maintainer-inbox/`（仅 Markdown）、`.agents/skills/release-easydict/`（仅 Markdown）、`docs/releases/easydict.md`、`.agents/scripts/agent-preflight.py`、`.agents/scripts/README.md`、`docs/agents/build-and-test.md`、`docs/exec-plans/`、`docs/histories/`
- 同任务 history：`docs/histories/2026-12/2026-12-07-slim-project-skill-docs.md`
- 用户限制：采用双提交方案；不改动 `v0.12.0` 的 6 个 `tisfeng/skills` 受管快照及 `skills-lock.json`；不 `push`。
- 非目标：不改动 `inbox.py` 或 `release_pkg/` 生产逻辑与契约；不全局安装 `Markdown==3.8.1` 污染宿主 Python 环境。
- 验收标准：`swiftlint lint --strict` 0 违规、`maintainer-inbox` 9 用例与 `release-easydict` 52 用例全通过、`agent-preflight.py --base dev` 通过、`agent-xcodebuild.sh` 构建与定向测试通过、`review` 无未解决有效 finding、完成归档并创建第 2 个本地提交。

## 工作计划

1. 创建并维护本执行计划。
2. 核查两个专属 Skill 测试对 Markdown 的断言依赖。
3. 修复 `ClaudeCodeCLIRunnerTests.swift:60` 并精简 `maintainer-inbox`、`release-easydict` 与 `docs/releases/easydict.md`。
4. 更新 `agent-preflight.py` 与脚本/构建文档。
5. 运行全量验证矩阵、`review` 审查、归档 plan/history 并创建第 2 个本地提交。

## 风险与决策

- `release-easydict` 测试依赖 `Markdown==3.8.1`，宿主默认 Python 未安装；`agent-preflight.py` 优先使用当前解释器，缺失时通过 `uv run --with Markdown==3.8.1` 运行，均不可用时输出明确提示并 `SKIP`。
- 修改 Skill 文档前先确认外部/内部锚点引用（如 `#关闭前说明`、`#内容决策`、`#发布收尾`、`#状态日志与恢复` 等）并全部保留。

## 进度

- [x] 创建第二轮执行计划
- [x] 修复 `ClaudeCodeCLIRunnerTests.swift` 行长并精简 Skill/发布文档
- [x] 增强 `agent-preflight.py` 自动联动专属 Skill 测试
- [x] 全量验证、Review、归档与提交

## 验证

- `.agents/scripts/agent-preflight.py --base dev`：`whitespace_conflicts`、`python_syntax`、`json_xcstrings`、`markdown_links`、`skill_tests`、`swiftlint` 全部 `PASS`。
- `python3 -m unittest discover -s .agents/skills/maintainer-inbox/tests`：9 个用例全部通过（exit 0）。
- `uv run --with Markdown==3.8.1 python3 .agents/skills/release-easydict/tests/run_fast.py`：52 个用例全部通过（exit 0）。
- `asc workflow validate --file .agents/skills/release-easydict/scripts/asc-workflow.json`：`{"valid":true}`。
- `.agents/scripts/agent-xcodebuild.sh build CODE_SIGNING_ALLOWED=NO`：构建成功（exit 0）。
- `.agents/scripts/agent-xcodebuild.sh test -only-testing:EasydictTests/UtilityFunctionsTests -only-testing:EasydictTests/ClaudeCodeCLIRunnerTests CODE_SIGNING_ALLOWED=NO`：2 个 suite 共 11 个用例全部通过（exit 0）。
- `review` 审查：无未解决的有效 finding，文档无本机绝对路径残留。

## 完成条件

- 所有验证通过，`review` 无未解决有效 finding，plan 归档至 `docs/exec-plans/completed/2026-12/`，写入 history 并创建第 2 个本地提交。
