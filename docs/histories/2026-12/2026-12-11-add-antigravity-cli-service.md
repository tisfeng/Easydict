## 2026-12-11 | 任务：新增 Antigravity CLI 本地翻译服务

**Links:** Branch `add_agy_cli_service`（基于已合入 PR #1449 的 `02a444bff`）

### 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Gemini 4 Neon (High)`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)` / `agy 1.5.27`

### 用户请求

基于已合并的 PR #1449（极简 LLM CLI 内核、动态模型目录与统一设置 UI），为 Easydict 新增 `Antigravity`（`agy` CLI）本地翻译服务：先提出方案，按推荐方案实现、完成构建与测试、实机 UI 验证并截图、进行独立交叉审查，最终整理任务历史与本地提交（不 push）。

### 变更

- **服务注册与共享 CLI 基础设施接入**：
  - 在 [EZEnumTypes.h](../../../Easydict/objc/Service/Model/EZEnumTypes.h) 与 [EZEnumTypes.m](../../../Easydict/objc/Service/Model/EZEnumTypes.m) 新增 `EZServiceTypeAntigravityCLI = @"AntigravityCLI"`；在 [QueryServiceFactory.swift](../../../Easydict/Swift/Service/Model/QueryServiceFactory.swift) 注册 `.init(.antigravityCLI, AntigravityCLIService.self, "service.antigravity_cli.name", apiKeyRequirement: .agentCLI)`，复用 [CLIServiceConfigurationView.swift](../../../Easydict/Swift/View/SettingView/Tabs/ServiceConfigurationView/CLIServiceConfigurationView.swift) 与 [ServiceTabListViews.swift](../../../Easydict/Swift/View/SettingView/Tabs/TabView/ServiceTabListViews.swift) 的 `.agentCLI` 默认禁用策略。
  - 在 [CLIJSONRPC.swift](../../../Easydict/Swift/Service/LLMCLI/CLIJSONRPC.swift) 新增 `sendResultResponse(sessionID:id:result:)`，支持向 ACP 服务端回传客户端 JSON-RPC `result` 响应（如拒绝 `session/request_permission`）。
  - 在 [EasydictApp.swift](../../../Easydict/App/EasydictApp.swift) 接入 `AntigravityCLIService.catalogStore.startAutomaticRefresh()` / `stopAutomaticRefresh()` 与退出清理 `AntigravityACPClient.shared.shutdownSync()`；在 [Configuration+UserData.swift](../../../Easydict/Swift/Feature/Configuration/Configuration+UserData.swift) 接入重置清理；在 [AppPathManager+Logs.swift](../../../Easydict/Swift/Utility/AppPathManager/AppPathManager+Logs.swift) 新增 `antigravityCLILogDirectory`。
- **Antigravity CLI 服务与常驻 ACP 客户端（[Easydict/Swift/Service/Antigravity/](../../../Easydict/Swift/Service/Antigravity/)）**：
  - [AntigravityCLI.swift](../../../Easydict/Swift/Service/Antigravity/AntigravityCLI.swift)：实现 CLI 探测与解析软链接缓存后的 `acp` 支持检测、登录态环境变量透传（含 `GOOGLE_APPLICATION_CREDENTIALS` 与 `GOOGLE_CLOUD_QUOTA_PROJECT`）、`0o700` 空沙盒工作目录、ACP 通知与 `configOptions` 解析（含无 `messageId` 的 `agent_message_chunk` 与严格 `protocolVersion == 1` 校验）、仅 `reject_once`/`cancelled` 权限拒绝载荷构造、错误分类及 `AntigravitySessionCleanupTracker`。
  - [AntigravityACPClient.swift](../../../Easydict/Swift/Service/Antigravity/AntigravityACPClient.swift)：实现基于 `agy acp --stdio --include-default-customizations=false --sandbox --disable-telemetry` 的常驻 ACP daemon actor（空闲 1800s、请求 20s、单次翻译 120s），通过 `_meta.antigravity.systemPrompt.append` 注入 Easydict 系统提示词并按模型动态探测与同步 `thought_level`（默认优先 `low`）；禁止内置工具调用与 `mcpServers`；仅跟踪并在关闭/退出阶段按确切 UUID 清理 Easydict 自建的会话（`agy conversations clean --yes <ids>`），避免污染用户历史。
  - [AntigravityCLIService.swift](../../../Easydict/Swift/Service/Antigravity/AntigravityCLIService.swift)：实现 `@objc(EZAntigravityCLIService) final class AntigravityCLIService: CLIService`，文本模式复用 `StreamService`，v1 保持纯文本能力（`supportsOCR() == false`），配置动态模型目录存储 `CLIModelCatalogStore`（标识符 `antigravity-cli`，兜底 `gemini-4-hydrogen`）。
- **图标、多语言、工程配置与文档**：
  - 从本机 Antigravity 应用图标提取 256×256 PNG 至 [AntigravityCLI.imageset](../../../Easydict/App/Assets.xcassets/service-icon/AntigravityCLI.imageset/Contents.json)。
  - 在 [Localizable.xcstrings](../../../Easydict/App/Localizable.xcstrings) 补齐 8 个 `service.antigravity_cli.*` 键的全部 7 种语言翻译。
  - 在 [Easydict.xcodeproj/project.pbxproj](../../../Easydict.xcodeproj/project.pbxproj) 注册新建源文件与单测文件，并更新 [app-path-management.md](../../../docs/design-docs/app-path-management.md) 与中英文用户文档（[zh GUIDE](../../../docs/user-docs/zh/GUIDE.md)、[zh SERVICES](../../../docs/user-docs/zh/SERVICES.md)、[en GUIDE](../../../docs/user-docs/en/GUIDE.md)、[en SERVICES](../../../docs/user-docs/en/SERVICES.md)）。
- **单测与交叉审查加固**：
  - 新增 [AntigravityCLIServiceTests.swift](../../../EasydictTests/Service/Antigravity/AntigravityCLIServiceTests.swift)（5 项离线确定性单元测试 + 2 项 `.requiresLocalEnvironment` 实机目录/翻译与零残留会话验证），并在 [ServiceTabAdditionTests.swift](../../../EasydictTests/Service/ServiceTabAdditionTests.swift) 增加 `.antigravityCLI` 默认禁用校验。
  - 结合 Codex 只读独立审查反馈完成分诊与加固：补全退出阶段 `shutdownSync()` 未清理会话兜底、消除 `shutdown()` 并发与 `completeSessionClose` 竞态、`cleanConversations` 返回状态与有限重试、用 `promptTag` 替代跨 actor `promptRequestID` 取消并发竞争、权限与工具中断时立即置位 `isPromptActive = false`、严格 `protocolVersion == 1` 校验及 GCP 登录环境变量透传。

### 设计意图

- **选用常驻 `agy acp --stdio` 而非一次性 `agy -p`**：实测 `agy 1.5.27` 一次 `-p` 冷启动耗时约 11.5s，而常驻 ACP 通道下 `session/new` 仅约 0.01s、全模型 `thought_level` 扫描仅 31ms，大幅降低交互翻译延迟并保持与 `GitHubCopilotACPClient` 对齐的进程模型。
- **保留真实 `HOME` 并按确切 UUID 清理会话**：实测 `agy 1.5.27` 覆盖 `HOME` 会导致 macOS Keychain OAuth 报 `-32000 Authentication required`；同时 `--agent` 模式下即使配置 `tools: []` 仍会向 `init.tools` 注入全套内置工具，因此采用“保留真实 `HOME` + 空 `0o700` `cwd` + `mcpServers: []` + 空 `clientCapabilities` + `session/request_permission` 拒绝/中断 + 跟踪并精确清理自建 `sessionId`”的隔离方案。

### 验证

- **构建（最终修改后）**：`xcodebuild build-for-testing CODE_SIGNING_ALLOWED=NO` 通过（`** TEST BUILD SUCCEEDED **`，`Project warnings: 0`，第三方工具链警告 3）。
- **单元测试（最终修改后）**：
  - `Default` 测试计划串行跳过预存 Vision 快照差异项：`xcodebuild test-without-building ... -parallel-testing-enabled NO -skip-testing:EasydictTests/OCRImageTests` 通过，49 个 suite 共 190 项测试全部通过（耗时 23.313s）。注：更早一次未过滤的 `Default` 串行全量运行中 49/50 suite 通过，仅 `OCRImageTests` 因 macOS 27.2.1 Vision OCR 文本识别与既有快照存在差异失败（7 个 `@Test` / 55 项）。
  - `LocalEnvironment` 实机集成：`xcodebuild test-without-building ... -testPlan LocalEnvironment -only-testing:EasydictTests/AntigravityCLIServiceTests` 通过，2/2 测试通过（13.588s）；测试前后对照 `agy conversations list` 确认维持 9 条既有会话，无残留测试会话。
- **Debug UI 实机核验**：通过 `agent-debug-app.py` 在 worktree Debug 构建中实测确认：添加服务列表正确展示 `Antigravity` 图标与 `.agentCLI` 分组、设置页正确显示 `/opt/homebrew/bin/agy` 检测与 `CLI 默认：gemini-4-neon` / `思考程度: 低` 与 `验证` 成功、主查词窗口实测完成翻译输出，随后清理测试设置并执行 `agent-debug-app.py cleanup` 恢复原 Xcode 工作区（注：UI 实机截图早于最后一次 `completeSessionClose` 并发清理微调完成，该微调未涉及 UI 渲染路径）。
- **静态检查**：提交前通过 `.agents/scripts/agent-preflight.py --base 02a444bff` 验证（`markdown_links`、`swiftlint`、`test_policy`、`json_xcstrings` 等全部通过）。

### 受影响文件

- [EZEnumTypes.h](../../../Easydict/objc/Service/Model/EZEnumTypes.h) / [EZEnumTypes.m](../../../Easydict/objc/Service/Model/EZEnumTypes.m)
- [QueryServiceFactory.swift](../../../Easydict/Swift/Service/Model/QueryServiceFactory.swift)
- [CLIJSONRPC.swift](../../../Easydict/Swift/Service/LLMCLI/CLIJSONRPC.swift)
- [AntigravityCLI.swift](../../../Easydict/Swift/Service/Antigravity/AntigravityCLI.swift) / [AntigravityACPClient.swift](../../../Easydict/Swift/Service/Antigravity/AntigravityACPClient.swift) / [AntigravityCLIService.swift](../../../Easydict/Swift/Service/Antigravity/AntigravityCLIService.swift)
- [EasydictApp.swift](../../../Easydict/App/EasydictApp.swift) / [Configuration+UserData.swift](../../../Easydict/Swift/Feature/Configuration/Configuration+UserData.swift) / [AppPathManager+Logs.swift](../../../Easydict/Swift/Utility/AppPathManager/AppPathManager+Logs.swift)
- [AntigravityCLI.imageset](../../../Easydict/App/Assets.xcassets/service-icon/AntigravityCLI.imageset/Contents.json) / [Localizable.xcstrings](../../../Easydict/App/Localizable.xcstrings) / [Easydict.xcodeproj/project.pbxproj](../../../Easydict.xcodeproj/project.pbxproj)
- [AntigravityCLIServiceTests.swift](../../../EasydictTests/Service/Antigravity/AntigravityCLIServiceTests.swift) / [ServiceTabAdditionTests.swift](../../../EasydictTests/Service/ServiceTabAdditionTests.swift)
- [app-path-management.md](../../../docs/design-docs/app-path-management.md) 与 [zh](../../../docs/user-docs/zh/GUIDE.md) / [en](../../../docs/user-docs/en/GUIDE.md) 用户文档

### 后续事项

- 后续如开放 Antigravity 图片输入或 OCR 支持，需在验证 `session/prompt` 图像负载隔离边界后另行扩展 `AntigravityCLIService` 的 `supportsOCR()` 与附件编码路径。
