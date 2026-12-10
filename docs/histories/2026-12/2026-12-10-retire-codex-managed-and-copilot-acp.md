## 2026-12-10 | 任务：CLI 服务极简架构重整、动态模型与统一设置界面

**Links:** Branch `refactor/extract-llm-cli-module`（`dev` 上游包含 `c690087d2`，当前分支包含本地重构提交及本轮极简重整与审查加固提交）

### 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Unknown`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

彻底精简与重构 `ClaudeCodeService`、`GitHubCopilotService`、`CodexService` 及其共享基础设施和设置界面：
1. 将文档规范提交 `469c361ea` 移至 `dev` 分支（`c690087d2`）并 rebase 当前分支；
2. 彻底清理内置 ChatGPT 托管登录残留、风险弹窗警告（`enable_risk_alert` / `risk_warning`）与 `config.toml` / 环境变量推理强度继承，推理等级统一由 Easydict 控制、默认最低支持档位、且彻底消除已废弃的 `minimal`；
3. 提取共享 CLI 内核与统一 `CLIService` / `CLIServiceConfigurationView`，打平过碎的三套服务目录，并统一模型与推理等级的 CLI 动态获取和本地缓存。

### 变更

- **共享 CLI 内核与基类（[Easydict/Swift/Service/LLMCLI/](../../../Easydict/Swift/Service/LLMCLI/)）**：
  - 合并原 `Utility/CLI/`、`Utility/Environment/CLI*` 与旧 `Service/LLMCLI/` 碎片文件为 6 个内聚模块：[CLIEnvironment.swift](../../../Easydict/Swift/Service/LLMCLI/CLIEnvironment.swift)、[CLIProcessRunner.swift](../../../Easydict/Swift/Service/LLMCLI/CLIProcessRunner.swift)、[CLIJSONRPC.swift](../../../Easydict/Swift/Service/LLMCLI/CLIJSONRPC.swift)、[CLIModelCatalog.swift](../../../Easydict/Swift/Service/LLMCLI/CLIModelCatalog.swift)、[CLIStreamSupport.swift](../../../Easydict/Swift/Service/LLMCLI/CLIStreamSupport.swift)、[CLIDebugTools.swift](../../../Easydict/Swift/Service/LLMCLI/CLIDebugTools.swift)。
  - 抽取持久化连接 `CLIJSONRPCConnection` 复用 JSONL 进程生命周期、请求超时、响应校验与退出同步清理；新增 `CLIModelCatalogStore`（本地原子 JSON 缓存 + 24 小时自动检查刷新 + 手动刷新 + `cliModelsDidChange` 通知，驱动 [EZResultView.m](../../../Easydict/objc/ViewController/View/ResultView/EZResultView.m) 快速选模型菜单）；提取公共基类 `@objc(EZCLIService) CLIService` 并由 [StreamService+Configuration.swift](../../../Easydict/Swift/Service/OpenAI/StreamService+Configuration.swift) 统一订阅。
- **三套 CLI 服务目录扁平化**：
  - `Codex`（13 文件 / 4 子目录 → 3 文件）：移除 `CodexRequestCoordinator`、`CodexConfigMigration`、`CodexAppServerRequest` 与 4 个子目录，收口至 [CodexCLI.swift](../../../Easydict/Swift/Service/Codex/CodexCLI.swift)（显式注入 `-c model_reasoning_effort="low"` 隔绝外部配置）、[CodexAppServer.swift](../../../Easydict/Swift/Service/Codex/CodexAppServer.swift)（含 `model/list` 与串行化冷启动）、[CodexService.swift](../../../Easydict/Swift/Service/Codex/CodexService.swift)。在 [EZBaseQueryViewController.m](../../../Easydict/objc/ViewController/Window/BaseQueryWindow/EZBaseQueryViewController.m) 与 [DetectManager.swift](../../../Easydict/Swift/Model/DetectManager.swift) 保留轻量化取消与过期结果保护。
  - `GitHubCopilot`（12 Swift 文件 → 4 文件）：合入 [GitHubCopilotService.swift](../../../Easydict/Swift/Service/GitHubCopilot/GitHubCopilotService.swift)、[GitHubCopilotRunner.swift](../../../Easydict/Swift/Service/GitHubCopilot/GitHubCopilotRunner.swift)、[GitHubCopilotACPClient.swift](../../../Easydict/Swift/Service/GitHubCopilot/GitHubCopilotACPClient.swift)、[GitHubCopilotCatalogClient.swift](../../../Easydict/Swift/Service/GitHubCopilot/GitHubCopilotCatalogClient.swift)。
  - `ClaudeCode`（5 文件 → 3 文件）：收口至 [ClaudeCodeService.swift](../../../Easydict/Swift/Service/ClaudeCode/ClaudeCodeService.swift)、[ClaudeCodeRunner.swift](../../../Easydict/Swift/Service/ClaudeCode/ClaudeCodeRunner.swift)（清理外部 `CLAUDE_CODE_EFFORT_LEVEL` 并实现 `stream-json` `initialize` 模型探测，内置预设兜底）、[ClaudeCodeParser.swift](../../../Easydict/Swift/Service/ClaudeCode/ClaudeCodeParser.swift)。
- **统一设置 UI、字符串、文档与单测精简**：
  - 将 4 个 CLI 设置视图合一为 [CLIServiceConfigurationView.swift](../../../Easydict/Swift/View/SettingView/Tabs/ServiceConfigurationView/CLIServiceConfigurationView.swift)；移除 [ServiceTabListViews.swift](../../../Easydict/Swift/View/SettingView/Tabs/TabView/ServiceTabListViews.swift) 中 3 个启用风险确认弹窗，同时保持 `.agentCLI` 新增服务默认关闭。
  - 清理 [Localizable.xcstrings](../../../Easydict/App/Localizable.xcstrings) 中 47 个废弃/重复键，整合共享 `service.cli.*` 键；更新中英文用户指南与 [Easydict.xcodeproj/project.pbxproj](../../../Easydict.xcodeproj/project.pbxproj)。
  - 删除 `CodexRequestCoordinatorTests.swift` 与 `CodexConfigMigrationTests.swift`，精简并更新其余 CLI 单测与 [AppPathManager+Cache.swift](../../../Easydict/Swift/Utility/AppPathManager/AppPathManager+Cache.swift)、[EasydictApp.swift](../../../Easydict/App/EasydictApp.swift)、[Configuration+UserData.swift](../../../Easydict/Swift/Feature/Configuration/Configuration+UserData.swift)。
- **Codex 只读交叉审查修复**：修复 Claude `response.response.models` 双层解包、Codex/ACP 冷启动 `startupTask` 并发竞态、Codex 进程级 `-c model_reasoning_effort="low"` 防继承、JSON-RPC 超时通知转接与缺少 `result` 判错、`CLIJSONLProcess` 退出与启动竞态、切换模型保留自动档位选择以及小时级过期检查定时器。
- **设置页服务切换 SwiftUI 视图标识修复**：实机 UI 核验发现内置服务 `service.uuid` 均为空字符串，导致切换服务时 `CLIInstallationStatusRow` 复用前序服务的检测路径状态；已将 [CLIServiceConfigurationView.swift](../../../Easydict/Swift/View/SettingView/Tabs/ServiceConfigurationView/CLIServiceConfigurationView.swift) 与 [ServiceTab.swift](../../../Easydict/Swift/View/SettingView/Tabs/TabView/ServiceTab.swift) 的详情视图 `.id(...)` 修正为 `service.serviceTypeWithUniqueIdentifier()`。
- **Agent 调试脚本多版本 Xcode 适配（[agent-debug-app.py](../../../.agents/scripts/agent-debug-app.py)）**：支持匹配带版本号的 `Xcode*.app` 进程路径，统一使用 `application id "com.apple.dt.Xcode"` 发送 AppleScript 指令，并允许在唯一打开的 Easydict 工作区且无 active `scheme action results` 时执行 `stop`。
- **PR #1449 复审修复与统一「CLI 默认模型」收口**：
  - 安装并实测本机 `claude-code 2.1.332`（`/opt/homebrew/bin/claude`），确认三套 CLI 均支持动态模型列表与默认模型；在 [CLIModelCatalog.swift](../../../Easydict/Swift/Service/LLMCLI/CLIModelCatalog.swift)、[CLIStreamSupport.swift](../../../Easydict/Swift/Service/LLMCLI/CLIStreamSupport.swift) 与 [CLIServiceConfigurationView.swift](../../../Easydict/Swift/View/SettingView/Tabs/ServiceConfigurationView/CLIServiceConfigurationView.swift) 统一以 `""` 作为「CLI 默认模型」Picker 首选项（不兼容旧版 `github-copilot/models.json`、不提供自定义文本框、彻底废弃 `minimal`），并补充共享本地化键 `service.cli.model.default` 与 `service.cli.model.default_value %@`。
  - 修复 [ClaudeCodeRunner.swift](../../../Easydict/Swift/Service/ClaudeCode/ClaudeCodeRunner.swift) 解析 `initialize` 时过滤 `"default"` 条目并按 `ANTHROPIC_MODEL` > `settings.json` `model` > `resolvedModel` 推导默认模型，修复缺省 `supportsEffort` 被误判为支持推理的问题（如 Haiku 4.5），并在服务侧同步计算有效默认模型的推理等级。
  - 修复 [GitHubCopilotACPClient.swift](../../../Easydict/Swift/Service/GitHubCopilot/GitHubCopilotACPClient.swift) 与 [CLIJSONRPC.swift](../../../Easydict/Swift/Service/LLMCLI/CLIJSONRPC.swift) 中 ACP `session/set_config_option` 协议失败回退、模型切换后的 `configOptions` 刷新、`GitHubCopilotACPFallbackError` 本地化描述与进程退出 `stderr` 透传（含 `.modelUnavailable`）、单会话超时不撕毁共享连接、`ensureDaemon` 并发竞态、`isPromptActive` 替代强制 `messageId` 校验。
  - 修复 [CLIProcessRunner.swift](../../../Easydict/Swift/Service/LLMCLI/CLIProcessRunner.swift) 与 `CLIJSONLProcess` 退出后管道排空边界（`poll` + 所有权隔离防止关句柄竞态）、[CodexAppServer.swift](../../../Easydict/Swift/Service/Codex/CodexAppServer.swift) 取消漏空闲计时、[DetectManager.swift](../../../Easydict/Swift/Model/DetectManager.swift) 独立 OCR 监听 `.serviceHasUpdated` 主动取消、移除 [CLIEnvironment.swift](../../../Easydict/Swift/Service/LLMCLI/CLIEnvironment.swift) / [CodexCLI.swift](../../../Easydict/Swift/Service/Codex/CodexCLI.swift) 测试专用注入入口与死包装、移除 [CLIProcessRunnerTests.swift](../../../EasydictTests/Utility/CLI/CLIProcessRunnerTests.swift) 中的脚本化 JSONL/JSON-RPC 替身并同步中英文 [GUIDE.md](../../../docs/user-docs/zh/GUIDE.md)（[英文版](../../../docs/user-docs/en/GUIDE.md)）。

### 验证

- `plutil -lint Easydict.xcodeproj/project.pbxproj`：`OK`
- `/usr/bin/python3 -B .agents/scripts/agent-preflight.py --base 659ba47114c536e7a386740eed3bda9024371a17`：`[PASS]`（含 `whitespace_conflicts`、`python_syntax`、`json_xcstrings`、`added_source_files`、`markdown_links`、`test_policy`、`swiftlint`）
- `.agents/scripts/agent-xcodebuild.sh build-for-testing CODE_SIGNING_ALLOWED=NO`（含 PR #1449 复审修复后最终构建）：退出码 0，`Project warnings: 0`
- `.agents/scripts/agent-xcodebuild.sh test-without-building CODE_SIGNING_ALLOWED=NO`（9 个 CLI / Codex / Copilot / Claude / OCR / ServiceTabAddition 离线套件）：38/38 全部通过（2.976s）
- `.agents/scripts/agent-xcodebuild.sh test-without-building CODE_SIGNING_ALLOWED=NO -testPlan LocalEnvironment`（`GitHubCopilotServiceTests` + `CodexFormulaImageTests/testRecognizesFormulaImage()`）：3/3 全部通过（17.890s）
- **实机 UI 交互、三项 CLI 并发查询与清理验证（通过）**：
  - 使用 [agent-debug-app.py](../../../.agents/scripts/agent-debug-app.py) 完成 `stop` → `launch`（最终构建 `Easydict-debug.app`）→ UI 验证与截图 → 恢复原有服务开关与移除临时服务项 → `cleanup`（退出测试实例并按原环境状态交还控制权）。
  - 实测「设置 → 服务」三项 CLI 面板并逐一截图核验：
    - **Codex**（`/opt/homebrew/bin/codex`）：模型 Picker 首项显示「CLI 默认：GPT-6.2-Sol」（共 9 项，无自定义输入框），思考程度「低」，点击「验证」弹出「验证成功 🎉」。
    - **GitHub Copilot**（`/opt/homebrew/bin/copilot`）：模型 Picker 首项显示「CLI 默认模型」（共 18 项，无自定义输入框），思考程度支持「低/中/高/极高/最大」，点击「验证」弹出「验证成功 🎉」。
    - **Claude Code**（`/opt/homebrew/bin/claude`，本机安装 `claude-code 2.1.332` 且 `claude auth status` 为 `loggedIn: false`）：点击刷新从真实 `claude` CLI 拉取模型目录（「CLI 默认：Opus」、Opus、Fable、Sonnet、Haiku）与思考程度（「低/中/高/极高/最大」，已彻底移除 `minimal`），点击「验证」按预期显示本地化未登录提示「验证失败 💔 / 💥 失败, API 错误: Claude Code 未登录，请运行 `claude` 完成登录」。
  - 通过 AppleEvent `easydictd://query?text=Good%20morning%2C%20Easydict%21` 拉起 `Easydict-debug.app` 侧悬浮查询窗口并发查询三项 CLI 并截图核验：`Codex` 输出「早上好，Easydict!」，`GitHub Copilot`（`GPT-6.1 Terra`）输出中文译文（前置夹带一条本地 `copilot-cli 1.0.123` 关于 `/login` 权限与 `"easydict_tools_disabled"` allowlist 的提示文本），`Claude Code` 显示上述未登录提示错误卡。

### 后续事项

- 在本机执行 `claude` 完成账号登录后，可按需补充 `ClaudeCodeService` 真机查询窗口成功译文截图复核。
- 若后续需要过滤新版 `copilot-cli` 在 ACP agent 文本流中前置输出的环境 `Warning:/Info:` 提示，可另行作为独立改进评估处理。
