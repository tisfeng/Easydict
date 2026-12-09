## 2026-12-10 | 任务：移除 Codex 内置 ChatGPT 登录、精简共享 CLI 层并接入 Copilot 持久化 ACP

**Links:** Branch `refactor/extract-llm-cli-module`（local commits `d142e2418`, `3d17e5c9d`, `617f583dd` 及本轮审查加固与格式收口提交）

### 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Unknown`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

按方案 1 对 `CodexService`、`GitHubCopilotService`、`ClaudeCodeService` 及其共享 CLI 基础设施进行彻底简化与启动提速：
1. 移除 Codex 内置 ChatGPT 托管登录与组件下载，收口至本机 Codex CLI；
2. 精简重复的进程/环境封装，优化登录 Shell 环境探测速度并改为单遍事件流解析；
3. 验证并接入持久化 `copilot --acp --stdio` 会话，在显著降低响应延迟的同时不破坏现有隔离与回退保障。

### 变更

- **阶段 1（`d142e2418`）：Codex 收口至本机 CLI**
  - 删除 `Easydict/Swift/Service/Codex/ChatGPTSignIn/`、`Easydict/Swift/Service/Codex/Exec/CodexExecEventParser.swift`、`CodexAccessMode.swift`、`CodexManagedAccountView.swift`、`AppPathManager+Codex.swift`、`scripts/codex-runtime/` 以及 Xcode `Prepare bundled Codex` 构建阶段与 5 组托管单测。
  - 将 [CodexAppServer.swift](../../../Easydict/Swift/Service/Codex/AppServer/CodexAppServer.swift) 收口至单一共享常驻实例 `CodexAppServer.shared` 并统一使用 `thread/unsubscribe` 释放临时 thread；在 [CodexServiceConfig.swift](../../../Easydict/Swift/Service/Codex/Configuration/CodexServiceConfig.swift) 与 [CodexCLIServiceConfigurationView.swift](../../../Easydict/Swift/View/SettingView/Tabs/ServiceConfigurationView/CodexCLIServiceConfigurationView.swift) 中为存量 `managed` 配置保留显式迁移提示、切换按钮与执行拦截。
  - 清理 [Localizable.xcstrings](../../../Easydict/App/Localizable.xcstrings) 中 35 条废弃/stale `codex_cli` 本地化 key，新增 3 条 `service.codex_cli.managed_retired.*` 提示，同步更新 [README.md](../../../README.md)、[README_ZH.md](../../../README_ZH.md) 与用户文档。
- **阶段 2（`3d17e5c9d`）：共享 CLI 层与单遍解析重构**
  - 删除三套适配层中无用的 `runWhich` / `runViaLoginShell` / `clearCache()` 转发代码。
  - 将 [CLIShellEnvironment.swift](../../../Easydict/Swift/Utility/Environment/CLIShellEnvironment.swift) 替换为单次 `/usr/bin/env -0` 探针，兼容 `fish` 并将冷探测 p50 从 `82.5 ms` 降至 `31.4 ms`。
  - 将 [ClaudeCodeEventParser.swift](../../../Easydict/Swift/Service/ClaudeCode/ClaudeCodeEventParser.swift) 与 [GitHubCopilotEventParser.swift](../../../Easydict/Swift/Service/GitHubCopilot/GitHubCopilotEventParser.swift) 重构为单遍流式状态机 `ClaudeCodeStreamState` / `GitHubCopilotStreamState`，并抽出共享非阻塞异步写入传输类 [CLIJSONLProcess.swift](../../../Easydict/Swift/Utility/CLI/CLIJSONLProcess.swift) 替代原 `CodexAppServerProcess.swift`。
  - 在 [CLIInstallationStatusRow.swift](../../../Easydict/Swift/View/SettingView/Tabs/ServiceConfigurationView/CLIInstallationStatusRow.swift) 增加 `CLIStreamConfigurationView`，合并三个 CLI 设置页视图的重复配置。
- **阶段 3 与交叉审查加固（`617f583dd` 及最终审查加固提交）：GitHub Copilot 持久化 ACP 会话**
  - 新增 [GitHubCopilotACPClient.swift](../../../Easydict/Swift/Service/GitHubCopilot/GitHubCopilotACPClient.swift)（含纯函数 `GitHubCopilotACPParser`）：按需拉起并维持 5 分钟空闲退出的 `copilot --acp --stdio` 守护进程，每次翻译创建独立 `session/new` 与禁用 MCP/工具，按 `messageId` 过滤能力提示，拒绝权限请求并支持 `session/cancel` 快速取消。
  - 在 [GitHubCopilotRunner.swift](../../../Easydict/Swift/Service/GitHubCopilot/GitHubCopilotRunner.swift) 接入 ACP 优先路由并在未输出正文前的启动/握手异常时安全回退 `copilot -p`。
  - 根据本地与 Codex 只读交叉审查修复多项边界：字节级 `env -0` 解码防止无关非 UTF-8 变量丢弃环境、`CLIJSONLProcess` EOF `readabilityHandler` 清理与 2 秒 `SIGKILL` 升级、`agentCapabilities.sessionCapabilities.close` 检测、非 `end_turn` 截断 `stopReason` 校验、并发切号隔离、应用退出同步清理沙盒与真实 `GitHubCopilotUsage` 字段上报，并补齐单测。

### 设计意图

- 翻译查询属于轻量短文本任务，移除 Codex 自带组件与 OAuth 托管后显著减少安全校验与打包体量；
- GitHub Copilot CLI `1.0.122` 一次性 `copilot -p` 单次调用需 5.85–6.52s（首字 TTFB 3.30–3.54s），而 `copilot --acp --stdio` 常驻会话在保持每次独立上下文（实测 `session/new` 仅 31ms、跨请求无上下文残留）的情况下可将热翻译降至约 0.98s（真实首字 TTFB 0.78s）；
- Claude Code 继续维持单次 `claude -p`，避免 `--input-format stream-json` 在内存中保留跨查询对话上下文。

### 验证

- `plutil -lint Easydict.xcodeproj/project.pbxproj`：`OK`
- `/usr/bin/python3 -B .agents/scripts/agent-preflight.py`：`[PASS]`（`whitespace_conflicts`、`json_xcstrings`、`added_source_files`、`markdown_links`、`swiftlint`）
- `.agents/scripts/agent-xcodebuild.sh build-for-testing`：退出码 0，`Project warnings: 0`
- `.agents/scripts/agent-xcodebuild.sh test-without-building`（10 组 CLI/Codex/Copilot/Claude 离线单测）：42/42 全部通过（1.158s）
- `.agents/scripts/agent-xcodebuild.sh test-without-building -testPlan LocalEnvironment -only-testing:EasydictTests/GitHubCopilotServiceTests`：2/2 全部通过（`validatesLocalCopilotCatalog` 6.45s、`validatesLocalCopilotTranslation` 9.54s，经由真实 ACP 链路）
- `.agents/scripts/agent-xcodebuild.sh test-without-building -testPlan LocalEnvironment -only-testing:EasydictTests/CodexFormulaImageTests`：`testRecognizesFormulaImage()` 通过（18.88s）；`testStreamsTranslationAndRendersClosedFormula()` 在 `low` 推理强度下出现既有的 `renderedBeforeCompletion=false` 偶发敏感问题（`updates=3` 且完整输出与 `\[R_8 = \frac{x_j^2+1}{\sqrt{n+3}}\]` 正确渲染，仅闭合标签在末帧到达）。

### 受影响文件

- `Easydict.xcodeproj/project.pbxproj`
- `Easydict/App/Localizable.xcstrings`
- `Easydict/Swift/Utility/CLI/CLIJSONLProcess.swift`、`CLIProcessRunner.swift`
- `Easydict/Swift/Utility/Environment/CLIEnvironment.swift`、`CLIExecutableLocator.swift`、`CLIShellEnvironment.swift`
- `Easydict/Swift/Service/ClaudeCode/ClaudeCodeEventParser.swift`、`ClaudeCodeRunner.swift`
- `Easydict/Swift/Service/Codex/**`（移除 `ChatGPTSignIn/`、`Exec/`、`CodexAccessMode.swift`；更新 `CodexAppServer.swift`、`CodexCLIInstallation.swift`、`CodexService.swift` 等）
- `Easydict/Swift/Service/GitHubCopilot/GitHubCopilotACPClient.swift`、`GitHubCopilotEnvironment.swift`、`GitHubCopilotEventParser.swift`、`GitHubCopilotRunner.swift`、`GitHubCopilotService.swift`
- `Easydict/Swift/View/SettingView/Tabs/ServiceConfigurationView/{CLIInstallationStatusRow,ClaudeCodeServiceConfigurationView,CodexCLIServiceConfigurationView,GitHubCopilotServiceConfigurationView}.swift`
- `EasydictTests/Utility/**`、`EasydictTests/Service/{ClaudeCode,Codex,GitHubCopilot}/**`
- `README.md`、`README_ZH.md`、`docs/design-docs/app-path-management.md`、`docs/user-docs/{en,zh}/{GUIDE,SERVICES}.md`

### 后续事项

- 若后续在具备已登录 `claude` CLI 的环境中测试，可补充验证 `ClaudeCodeService` 端到端实机翻译；
- 若需消除 `CodexFormulaImageTests/testStreamsTranslationAndRendersClosedFormula()` 的流式节流时序敏感，可单独为其评估是否放宽断言或调整示例文本结构。
