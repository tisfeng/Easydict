## 2026-12-07 | 任务：精简项目专属 Skill 与发布文档并扩展 Preflight 检查

**Links:** [执行计划](../../exec-plans/completed/2026-12/2026-12-07-slim-project-skill-docs.md)

### 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Unknown`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

将当前分支变基至最新本地 `dev`（`1e5418bb0`），在此基础上采用双提交方案对 `dev` 新增及膨胀的项目专属文档跑第二轮精简优化，并将专属 Skill 测试纳入自动化预检。

### 变更

- 将第一轮提交无冲突变基至最新 `dev`（`1e5418bb0`），保留 `dev` 上 `tisfeng/skills` 的 `v0.12.0` 锁哈希与来源基线，并保持 `fireworks-tech-graph` 移除状态。
- 换行修复 `EasydictTests/Service/ClaudeCode/ClaudeCodeCLIRunnerTests.swift:60` 的 `line_length` 告警，使全仓 `swiftlint lint --strict` 恢复 0 违规。
- 精简 `.agents/skills/maintainer-inbox/`（`SKILL.md` 及 `chats.md`、`daily.md`、`triage.md`）与 `.agents/skills/release-easydict/`（`SKILL.md` 及 `release-workflow.md`、`issue-followup.md`、`issue-followup-policy.md`）+ `docs/releases/easydict.md`，去除与脚本重复的校验/实现复述及跨文档双份维护，合计体积从 `95,691 B` 降至 `43,304 B`（`-52,387 B` / `-54.7%`），并保留全部安全边界与锚点。
- 在 `.agents/scripts/agent-preflight.py` 增加项目专属 Skill 测试联动（改动命中 `maintainer-inbox` 或 `release-easydict` 时自动运行对应单测，支持 `uv run --with Markdown==3.8.1` 与 `--skip-skill-tests`），同步更新 `.agents/scripts/README.md` 与 `docs/agents/build-and-test.md`。

### 设计意图

`docs/releases/easydict.md` 聚焦人类维护者的环境、凭据与高层速查，`release-easydict` 聚焦 Agent 执行契约、授权边界与内容决策，不再双份维护底层状态机和模块清单；Skill 文档精简不弱化任何外部写入批准、fail-closed 或隔离规则。

### 验证

- `.agents/scripts/agent-preflight.py --base dev`：全部已启用检查项（含自动触发的 `skill_tests` 与 `swiftlint --strict`）通过。
- `python3 -m unittest discover -s .agents/skills/maintainer-inbox/tests`：9 个用例通过（exit 0）。
- `uv run --with Markdown==3.8.1 python3 .agents/skills/release-easydict/tests/run_fast.py`：52 个用例通过（exit 0）。
- `.agents/scripts/agent-xcodebuild.sh build CODE_SIGNING_ALLOWED=NO`：构建成功（exit 0）。
- `.agents/scripts/agent-xcodebuild.sh test -only-testing:EasydictTests/UtilityFunctionsTests -only-testing:EasydictTests/ClaudeCodeCLIRunnerTests CODE_SIGNING_ALLOWED=NO`：2 个 suite 共 11 个用例通过（exit 0）。
- 手动检查：`asc workflow validate` 返回 `{"valid":true}`，确认 6 个 `tisfeng/skills` (`v0.12.0`) 目录及锁哈希未被修改。

### 受影响文件

- `.agents/scripts/README.md`
- `.agents/scripts/agent-preflight.py`
- `.agents/skills/maintainer-inbox/SKILL.md`
- `.agents/skills/maintainer-inbox/references/chats.md`
- `.agents/skills/maintainer-inbox/references/daily.md`
- `.agents/skills/maintainer-inbox/references/triage.md`
- `.agents/skills/release-easydict/SKILL.md`
- `.agents/skills/release-easydict/references/issue-followup-policy.md`
- `.agents/skills/release-easydict/references/issue-followup.md`
- `.agents/skills/release-easydict/references/release-workflow.md`
- `EasydictTests/Service/ClaudeCode/ClaudeCodeCLIRunnerTests.swift`
- `docs/agents/build-and-test.md`
- `docs/releases/easydict.md`
- `docs/exec-plans/completed/2026-12/2026-12-07-slim-project-skill-docs.md`
- `docs/histories/2026-12/2026-12-07-slim-project-skill-docs.md`

### 后续事项

- None
