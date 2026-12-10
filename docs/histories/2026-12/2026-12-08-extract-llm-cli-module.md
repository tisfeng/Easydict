## 2026-12-08 | 任务：提取公共 LLM CLI 模块并清理 CodexCLIRunner

**Links:** [归档计划](../../exec-plans/completed/2026-12/2026-12-08-extract-llm-cli-module.md)

### 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Gemini 4 Neon (High)`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

提取项目内多个大模型命令行服务的公共功能模块，重构简化现有代码以便后续接入更多 CLI（如 `agy`）；先完成阶段 1–3，清理废弃的 `CodexCLIRunner`，并将工作分支同步到最新的本地 `dev`。

### 变更

- **可执行文件与登录 Shell 环境（`Easydict/Swift/Utility/Environment/`）**：扩展 `CLIEnvironment`（`resolveLoginShellPath`、`runWhich`、`loginShellRCSource`、`runViaLoginShell`），新增 `CLIExecutableLocator`（登录 Shell + 候选路径探测、带锁缓存与命中重验）与 `CLIShellEnvironment`（哨兵帧隔离提取与白名单变量合并），并迁移 `CodexCLIInstallation`、`GitHubCopilotEnvironment` 与 `ClaudeCodeRunner` 的探测逻辑。
- **单次流式子进程引擎、日志与调试窗（`Easydict/Swift/Utility/CLI/`）**：新增 `CLILineBuffer`（UTF-8 多字节安全按行切分与 EOF 余量冲刷）、`CLIProcessRunner`（POSIX `Darwin.read`、三方 EOF 屏障、带 `F_SETNOSIGPIPE` 的并发 stdin 写入、`SIGTERM`→`SIGKILL` 升级与 `.abort(Error)` 早停指令）、`CLIRunLogger` / `CLIDebugLogCenter` 与统一的 `CLIDebugWindowController`。
- **服务层桥接与共享 UI（`Easydict/Swift/Service/LLMCLI/`、`ServiceConfigurationView/`）**：新增 `CLIStreamPrompt`、`CLIStreamBridge`（后台脱离 `@MainActor` 执行、请求 token 原子性校验与 `tokenUsage` 回写、错误映射）与 `CLIErrorMatching`；新增 `CLIInstallationStatusRow` 与 `CLIDebugLogSection` 供 `ClaudeCode`、`GitHubCopilot` 与 `Codex` 配置页共用。
- **现有服务迁移与清理**：迁移 `ClaudeCode` 与 `GitHubCopilot` 至共享基础设施，删除重复的 `*Logger.swift`、`*DebugWindow.swift` 与废弃的 `CodexCLIRunner.swift`（保留仍被 `CodexConnectionCheck` 使用的 `CodexExecEventParser.swift` 并将 `CodexCLIServiceConfigurationView` 接入 `CLIInstallationStatusRow`、移除无效调试窗入口）；同步更新 `docs/design-docs/app-path-management.md` 补齐 `logs/github-copilot` 目录说明。
- **分支同步与测试工程**：将分支快进同步至本地 `dev`（`1b7011009`），对齐 `dev` 精简后的 `CodexCLIInstallationTests.swift`，新增 `CLIProcessRunnerTests.swift` 与 `CLIExecutableLocatorTests.swift`，同步更新 `Easydict.xcodeproj/project.pbxproj`。

### 设计意图

保留 `StreamService` 作为唯一服务基类，采用组合式公共组件而非重继承或全协议框架：让 `ClaudeCode`、`GitHubCopilot` 与未来新接入的 `agy` 共用探测、单次流式执行、日志和状态 UI，同时不侵扰 `CodexAppServer` 双模式长连接与 `GitHubCopilotModelStore` 异步模型目录。

### 验证

- `.agents/scripts/agent-xcodebuild.sh build-for-testing`：通过，`Project warnings: 0`。
- `/usr/bin/python3 -B .agents/scripts/agent-preflight.py`：通过（`whitespace_conflicts`、`added_source_files`、`markdown_links`、`swiftlint` 均 `[PASS]`）。
- `.agents/scripts/agent-xcodebuild.sh test-without-building`（`CLIProcessRunnerTests`、`CLIExecutableLocatorTests`、`ClaudeCodeCLIRunnerTests`、`ClaudeCodeServiceTests`、`GitHubCopilotServiceTests`、`CodexCLIInstallationTests`、`CodexServiceTests`、`CodexConnectionCheckTests`、`CodexRequestCoordinatorTests`、`CodexStreamInvalidationTests`）：10 个套件 43 个用例全部通过。
- `.agents/scripts/agent-xcodebuild.sh test-without-building -testPlan LocalEnvironment`（`GitHubCopilotServiceTests`）：`validatesLocalCopilotCatalog()` 与 `validatesLocalCopilotTranslation()` 通过（2/2）；本机未安装 `claude` CLI，未测 Claude Code 真实调用；同期复跑的 `CodexFormulaImageTests` 中 `testRecognizesFormulaImage()` 通过，而 `dev` 上游 `52b8036f0` 改动的 `testStreamsTranslationAndRendersClosedFormula()` 在线式公式流式渲染断言失败（未修改 `CodexAppServer` 或公式渲染）。
- Release 构建：同步 `dev` 前已验证无签名 Release 编译通过；同步后未单独重跑 Release。
- UI 截图与实机 CLI 验证：**通过**（经用户授权停止既有调试会话后启动本 worktree 构建的 `Easydict-debug.app` 实测）：`GitHub Copilot` 设置页状态行、点击「验证」（`验证成功 🎉`）及「GitHub Copilot 调试日志」窗口实时输出均通过；`Codex` 在 `本机 Codex CLI` 模式下状态行正常、无调试日志按钮且点击「验证」通过（`验证成功 🎉`），恢复 `ChatGPT 登录（内置）` 模式后显示 `已登录 · 翻译验证通过`；`Claude Code` 设置页未安装状态与调试日志窗口 UI 已核验，因未安装 `claude` CLI 按要求暂跳过实时 CLI 验证；验证后已恢复临时切换项并执行 `.agents/scripts/agent-debug-app.py cleanup` 清理测试进程。

### 受影响文件

- `Easydict/Swift/Utility/Environment/CLIEnvironment.swift`、`CLIExecutableLocator.swift`、`CLIShellEnvironment.swift`
- `Easydict/Swift/Utility/CLI/CLILineBuffer.swift`、`CLIProcessRunner.swift`、`CLIRunLogger.swift`、`CLIDebugWindowController.swift`
- `Easydict/Swift/Service/LLMCLI/CLIErrorMatching.swift`、`CLIStreamBridge.swift`、`CLIStreamPrompt.swift`
- `Easydict/Swift/Service/ClaudeCode/`、`Easydict/Swift/Service/GitHubCopilot/`、`Easydict/Swift/Service/Codex/`
- `Easydict/Swift/View/SettingView/Tabs/ServiceConfigurationView/`
- `EasydictTests/Utility/`、`EasydictTests/Service/Codex/LocalCLI/`、`Easydict.xcodeproj/project.pbxproj`
- `docs/design-docs/app-path-management.md`、`docs/exec-plans/completed/2026-12/2026-12-08-extract-llm-cli-module.md`、`docs/histories/2026-12/2026-12-08-extract-llm-cli-module.md`

### 后续事项

- 在清理或确认外部 `Easydict-debug` 调试实例后补跑设置页（Claude Code / GitHub Copilot / Codex CLI）实测与截图验收。
- 基于提取后的公共模块执行阶段 4（接入 `agy` CLI 服务）。
