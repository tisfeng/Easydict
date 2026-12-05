## 2026-12-02 | 任务：优化本机 Codex CLI OCR 与翻译启动耗时

**Links:** [执行计划](../../exec-plans/completed/2026-12/2026-12-02-optimize-codex-ocr-latency.md)

### 执行上下文

- **Agent Name:** `Unknown`
- **Model:** `Unknown`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

按照 P0 + P1（禁无关能力/评估直连）+ P2（免二次重启）方案优化本机 Codex CLI OCR 耗时，在本地完成实现、验证、审查与提交（不新增未授权测试，不 push）。

### 变更

- **P0（移除热路径同步 `model/list`）**：修改 `CodexAppServer.swift`，移除 `translate()` 在本机 CLI 图片请求前对 `localModelList()` 的同步阻塞调用，改为通过 `CodexReasoningEffort.validateLocalOverride(..., supportedEfforts: CodexReasoningEffort.allCases)` 做静态校验；留空模型配置时统一省略 `model` 参数以真正遵守 `~/.codex/config.toml`；并在 `translationError(_:)` 中将服务端明确的图片/多模态不支持错误映射为 `CodexServiceError.unavailableImageModel`。设置页与测试所需的 `availableLocalModels()` 保持不变。
- **P1（精简本机 CLI 启动参数并记录直连评估）**：修改 `CodexCLIInstallation.configureAppServer`，保持 `disabledToolFeatures` 不变以维持既有契约，追加 `-c` 配置关闭 `skills.bundled.enabled`、`skills.include_instructions`、`check_for_update_on_startup` 及 `features.memories`/`goals`/`skill_search`/`remote_plugin`；实测确认 `codex-cli 0.172.0` 禁止覆写保留的内置 `openai` provider 且全局 WebSocket 开关已移除，因此不强行覆盖 `supports_websockets` 或 `model_provider`。
- **P2（单次启动 MCP 隔离、首轮 `config/read` 去重与延长保活）**：在 `CodexMCPIsolation.swift` 与 `CodexCLIInstallation.swift` 增加 `config.toml` `[mcp_servers.<name>]` 表名预解析，让 `CodexAppServer.ensureSession` 在本机冷启动时首次即携带禁用参数并仍以 `config/read` 复核（若因过时/异常 TOML 提示导致启动失败则自动回退一次干净探测）；新初始化的会话首个线程跳过重复 `config/read`，并在 `localModelList()` / `requireLocalAccountIfNeeded()` 退出时恢复复核标记；将 `idleTimeout` 从 300 秒延长至 1800 秒。

### 设计意图

本地 CLI 耗时主要来自冷启动 MCP 二次重启、无缓存的同步 `model/list` 网络请求、以及 Agent 侧默认开启的 skills/memories/goals 开销。通过将能力预设下沉到向后兼容的 `-c` 参数与本地 `config.toml` 静态预读，同时保留 `config/read` 隔离复核、沙箱校验与异常回退兜底，在不削弱隔离安全边界的前提下消除多余往返。

### 验证

- `.agents/scripts/agent-xcodebuild.sh test`（Default 计划 10 个 Codex 测试套件，129 项）：9 个套件首次通过；`CodexComponentStoreTests.installsAndReusesVerifiedPackage()` 首次出现 1 次 `.waitTimedOut`，使用 `test-without-building` 复测 `CodexComponentStoreTests` 14/14 全部通过。
- `.agents/scripts/agent-xcodebuild.sh test-without-building -testPlan LocalEnvironment -only-testing:EasydictTests/CodexFormulaImageTests`：2 项全部通过（`OCR stream timing: first=7.73s total=9.41s deltas=89`，`Translation stream timing: first=5.71s total=7.52s updates=5`）。
- 核对 `~/.codex/logs_2.sqlite` 进程 `pid:34947`：确认首次启动即单次通过 MCP 隔离（`initialize` 为 `request_id=1`）、`service.ocr` 未在热路径触发 `model/list`、无 `shadow_selection_experiment`、无 `ERROR`/`WARN`，单次请求 token 用量由 17,527 降至 12,123。
- `git diff --check` 通过；未改动 UI，未单独进行图形界面截图验收。

### 受影响文件

- `Easydict/Swift/Service/Codex/AppServer/CodexAppServer.swift`
- `Easydict/Swift/Service/Codex/AppServer/CodexMCPIsolation.swift`
- `Easydict/Swift/Service/Codex/LocalCLI/CodexCLIInstallation.swift`
- `docs/exec-plans/completed/2026-12/2026-12-02-optimize-codex-ocr-latency.md`
- `docs/histories/2026-12/2026-12-02-optimize-codex-ocr-latency.md`

### 后续事项

- 可在后续单独授权后为 `CodexMCPIsolation.configuredServerNames(in:)`（含引号键、子表、注释与 `[[...]]` 忽略）、`CodexAppServer.ensureSession` 预解析失败回退路径，以及 `translationError` 图片不支持映射补充单元测试。
