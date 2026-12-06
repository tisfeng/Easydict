## 2026-12-06 | 任务：修复本机 Codex CLI 思考程度兼容与 400 错误

**Links:** https://github.com/tisfeng/Easydict/issues/1230；[执行计划](../../exec-plans/completed/2026-12/2026-12-06-fix-codex-local-reasoning-effort.md)

### 执行上下文

- **Agent Name:** `Unknown`
- **Model:** `Unknown`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

为 Easydict Issue #1230 提供并实现本机 Codex CLI 思考程度兼容修复方案，解决保存 `minimal` 或选默认继承 `config.toml` 中的 `minimal` 时直接返回 HTTP 400 的问题，同步改进设置页（不静默改写保存值），并完成实测、界面截图验证、审查与本地提交。

### 变更

- 在 `CodexServiceConfig.swift` 新增 `CodexLocalConfigSummary`、`CodexLocalEffortResolution` 与纯函数 `resolveLocalEffort`，按「显式模型 → CLI 配置 `model` → 唯一 `isDefault`」解析本机模型，仅信任第一方 OpenAI 路由（无自定义 base URL）或当前会话生效的显式 `model_catalog_json` / `model_catalog_url`，能力未知时统一 fail-open 透传；`minimal` 不受支持时优先回退受支持的 `low`，其次受支持的 `defaultReasoningEffort`。
- 在 `CodexAppServerProcess.swift` 与 `CodexAppServer.swift` 扩展 `LocalModel`（含隐藏模型、原始 `supportedEfforts` 与 `defaultReasoningEffort`）和 `LocalModelContext`；在 `translate` 本机路径中复用 `config/read`、按需要执行带 10s 总预算的非致命 `model/list`（支持 300s 会话缓存、并发合并、失败退避与立即唤醒取消）、在目录等待后强制复核 MCP 隔离、通过 `thread/start.config` 预注入覆盖，并在 `thread/start` 回包后按实际模型与 provider 校准 `turn/start.effort`（含反向模型错配恢复与不支持预注入回退）。
- 更新 `CodexCLIServiceConfigurationView.swift` 与 `Localizable.xcstrings`（7 个 locale），移除打开设置页时对 `localEffort` 的静默写回，补充已保存值回退提示与 `.default` 继承失败提示，并在能力未知时保留 Picker 对已保存选项的展示。
- 在 `CodexServiceTests.swift` 补充信任边界、`resolveLocalEffort` 矩阵及基于本地 stdio fake App Server 的协议测试。

### 设计意图

将兼容裁决收敛在 `CodexAppServer` 本机请求执行边界内，既覆盖未打开设置页直接翻译/OCR 和 `.default` 继承 `config.toml` 两类 400，又不篡改用户 `UserDefaults` 或 `config.toml`，也不触发 `CodexRequestCoordinator` 误取消在途请求；同时对第三方网关/旧版 CLI 保持 fail-open，并防止慢速 `model/list` 终止共享进程或引入 MCP 隔离竞态。

### 验证

- `.agents/scripts/agent-xcodebuild.sh test -only-testing:EasydictTests/CodexServiceTests -only-testing:EasydictTests/CodexRequestCoordinatorTests -only-testing:EasydictTests/CodexStreamInvalidationTests -only-testing:EasydictTests/CodexCLIRunnerTests -only-testing:EasydictTests/CodexCLIRunnerEnvironmentTests`：5 个套件共 99 项测试全部通过。
- `LocalEnvironment` 真实 `codex 0.174.0` 验证：`CodexFormulaImageTests`（2 项）通过；临时隔离 `CODEX_HOME` 下 `gpt-6.2-sol` 显式 `minimal`、`.default` 继承 `minimal` 与 `.default` 继承 `high` 三个场景均返回预期译文（无 400）；`CombinedOCRTranslationTests/codexReturnsBothLanguages(repetition:)` 3 次均返回真实原文与译文，仅因图像 OCR 字符差异（`EDLUNA–4736`、`R_\delta`）未满足严格子串断言。
- Debug UI 实测：在最终构建的 `Easydict-debug.app` 中启用 `localCLI` + `minimal` 后不打开设置页直接翻译 `"Good morning, world!"` 成功返回「世界，早上好！」；打开设置页确认 `EZCodexCLIReasoningEffortKey` 仍为 `minimal` 并显示「已保存的思考程度不被当前模型支持，请求时将自动使用「低」，原保存值未修改。」（已刷新最终构建截图并恢复默认配置与 Xcode 调试会话）。
- `git diff --check -- Easydict/ EasydictTests/` 与 `jq -es 'length == 1' Easydict/App/Localizable.xcstrings >/dev/null`：通过。

### 受影响文件

- `Easydict/Swift/Service/Codex/Configuration/CodexServiceConfig.swift`
- `Easydict/Swift/Service/Codex/AppServer/CodexAppServerProcess.swift`
- `Easydict/Swift/Service/Codex/AppServer/CodexAppServer.swift`
- `Easydict/Swift/View/SettingView/Tabs/ServiceConfigurationView/CodexCLIServiceConfigurationView.swift`
- `Easydict/App/Localizable.xcstrings`
- `EasydictTests/Service/Codex/Service/CodexServiceTests.swift`
- `docs/exec-plans/completed/2026-12/2026-12-06-fix-codex-local-reasoning-effort.md`

### 后续事项

- None
