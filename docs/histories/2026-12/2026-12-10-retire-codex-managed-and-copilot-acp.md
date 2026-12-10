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

### 验证

- `plutil -lint Easydict.xcodeproj/project.pbxproj`：`OK`
- `/usr/bin/python3 -B .agents/scripts/agent-preflight.py`：`[PASS]`（含 `json_xcstrings`、`added_source_files`、`markdown_links`、`swiftlint`）
- `.agents/scripts/agent-xcodebuild.sh build-for-testing`（隔离子工作区，含 `.id(...)` 修复后复测与 SwiftFormat 回同步检查）：退出码 0，`Project warnings: 0`
- `.agents/scripts/agent-xcodebuild.sh test-without-building`（9 个 CLI / Codex / Copilot / Claude / OCR / ServiceTabAddition 离线套件）：41/41 全部通过（14.046s）
- `.agents/scripts/agent-xcodebuild.sh test-without-building -testPlan LocalEnvironment`（`GitHubCopilotServiceTests` + `CodexFormulaImageTests/testRecognizesFormulaImage()`）：3/3 全部通过（16.012s）
- **实机 UI 截图与交互验证（通过）**：
  - 使用修复后的 [agent-debug-app.py](../../../.agents/scripts/agent-debug-app.py) 在 Xcode 27.2.0 环境下完成 `status` → `stop`（停止既有调试会话）→ `launch`（启动隔离子工作区构建的 `Easydict-debug.app`）→ `cleanup`（退出测试实例并恢复原 Xcode 调试会话）。
  - 实机核验「设置 → 服务」中 Codex（绿色对勾与 `/opt/homebrew/bin/codex`、`GPT-6.2-Sol`、思考程度 `低`）、GitHub Copilot（绿色对勾与 `/opt/homebrew/bin/copilot`、`GPT-6 Luna`、思考程度 `无`、`显示调试日志窗口`）与 Claude Code（红叉与 `未检测到 Claude Code，请先安装`、`Sonnet`、思考程度 `低`、`显示调试日志窗口`）三页统一极简布局，均无橙色风险提示与 ChatGPT 登录残留。
  - 实测开启 GitHub Copilot 开关无风险确认弹窗（`sheets=0`、`windows=1`），并在清理前恢复原开关状态。

### 后续事项

- 在具备已登录 `claude` CLI 的机器上按需补充 `ClaudeCodeService` 实机模型刷新与翻译验收。
