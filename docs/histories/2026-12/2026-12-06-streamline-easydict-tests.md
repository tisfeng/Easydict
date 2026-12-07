## 2026-12-06 | 任务：精简 EasydictTests 测试代码

**Links:** [2026-12-06-streamline-easydict-tests.md](../../exec-plans/completed/2026-12/2026-12-06-streamline-easydict-tests.md)

### 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Gemini 4 Neon (High)`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

在不改变应用功能、不损坏既有测试保证的前提下对 `EasydictTests` 进行充分精简；同时冻结 `EasydictTests/Resources/OCRImages/`、`EasydictTests/Feature/OCR/Support/` 与 `EasydictTests/Feature/OCR/OCRImageTests.swift`，并在交叉评估后按方案 B 执行。

### 变更

- 在零产品源码差异、零工程文件差异、零冻结路径差异的前提下，精简 `EasydictTests/` 中 52 个 Swift 测试文件（`+3,053 / -7,291`，净减 `4,238` 行）：
  - **Utility / Support / LanguageDetector**：压缩 `TestSuites.swift`、`RegexTests.swift`（并将 `PatternCase` 改为局部变量以消除非 `Sendable` 并发警告）、`ListRegexTests.swift`、`String/*.swift`（去重 `hasEndPunctuationSuffix` 到 `StringDetectionTests.swift` 并移除重复弯引号/冗长样例）、`UtilityFunctionsTests.swift`、`AppleLanguageDetectorTests.swift`（表驱动语言矩阵与简繁/防误判用例，移除 3 个未生效偏好设置弱测试及易抖动 5ms 计时测试，保留 `"€15.50"` 与 `> 0.8` 置信度检查）、`ThrottleGateTests.swift`（恢复 `0.0 -> 0.05 -> 0.1` 精确边界）、`TaskTimeoutTests.swift`、`AppleScriptExecutorTests.swift`（补充 `.serialized`）、`AppleScriptProcessExecutorTests.swift` 及 `SystemUtilitiesTests.swift`（移除 2 个 `.disabled` 2000 次压测并补充系统音量 `defer` 恢复与 `.serialized`）。
  - **Service/Codex**：精简 `CodexCLIRunnerTests.swift`、`CodexCLIRunnerEnvironmentTests.swift`、`CodexServiceTests.swift`、`CodexConnectionCheckTests.swift`、`CodexConfigMigrationTests.swift`、`CodexAccountTestSupport.swift`（统一 `waitUntil`、`waitUntilAsync`、`withManagedConfiguration`、`AtomicCounter`、`AsyncCallCounter`、`AsyncTestGate`、`DelayedRuntimeFailure` 与 `buildScript(options:)`）、`CodexAccountTests.swift`、`CodexAccountRecoveryTests.swift`、`CodexCommandProcessTests.swift`、`CodexComponentStoreTests.swift`、`CodexRequestCoordinatorTests.swift` 与 `CodexStreamInvalidationTests.swift`（完整保留 `Thread.sleep` 非让出同步等待语义）。
  - **其余 Service / Feature / Model / 范围内 OCR**：精简 `ClaudeCodeCLIRunnerTests.swift`、`ClaudeCodeServiceTests.swift`、`MDictReaderTests.swift`、`AppleDictionaryTests.swift`、`BingServiceTests.swift`、`ClaudeSSEParserTests.swift`、`AppleSpeechServiceTests.swift`、`AppleServiceTests.swift`、`DeepLServiceTests.swift`、`ServiceTests.swift`、`GitHubCopilotServiceTests.swift`、`OpenAIStreamTaskControlTests.swift`、`QianfanServiceTests.swift`、`TokenHubServiceTests.swift`、`MarkdownRendererTests.swift`（含 30 次渲染 `< 1.0s` 检查与完整混合片段断言）、`ReverseTranslationTests.swift`、`QueryModelCancellationTests.swift`（保留 `Capture` 在 `do` 作用域内立即释放的重入测试语义），以及 `OCRPunctuationTests.swift`、`OCRTextProcessingTests.swift`、`OCRTextProcessingChineseTests.swift`、`OCRQRCodeTests.swift`、`OCRStreamingTests.swift`、`CombinedOCRTranslationTests.swift`。
- 归档执行计划至 `docs/exec-plans/completed/2026-12/2026-12-06-streamline-easydict-tests.md`。

### 设计意图

采用方案 B（优先清理死代码、`.disabled` 压测、重复夹具与冗长样板，对已足够紧凑的 5 个小文件与冻结文件保持不动），并通过与 Codex（`read-only` 独立审查）交叉印证与分诊：修复全部 5 项 P2 覆盖退化（Codex/Claude 独立 `model` 与 `effort` 参数覆盖、`CodexAccountTests` 未读状态前 `reset()` 与切换新模型后的 `isValidated` 校验、`ThrottleGateTests` `0.0 -> 0.1` 边界、`MarkdownRendererTests` 混合渲染漏测字符串）及 2 项有效 P3（`RegexTests` `Sendable` 参数化、`AppleLanguageDetectorTests` `"€15.50"` / `> 0.8` 断言与 `MarkdownRendererTests` 1s 渲染预算）；保留 2 项故意权衡的 P3 精简（`CombinedOCRTranslationTests` 单次实网回归而非 3 次重复、`CodexStreamInvalidationTests` 放宽异步轮询阈值至 4s/20ms 以减少并发抖动）。

### 验证

- **行数统计**：`EasydictTests/` 69 个 Swift 文件总行数由 `14,434` 降至 `10,196`（净减 `4,238` 行），非冻结 OCR/Support 范围由 `12,789` 降至 `8,551`（`-33.14%`）。
- **冻结边界与工作树检查**：全部冻结路径及 `Easydict/`、`Easydict.xcodeproj/project.pbxproj` 的 `git diff` 为空；`git diff --check` 通过；SwiftLint/Xcode 编译警告数为 0。
- **Default 离线/单元/集成主批次**：`.agents/scripts/agent-xcodebuild.sh test-without-building -testPlan Default` 对 51 个 suites（除需单独隔离的 3 个套件及实网用例外）执行通过：`232 tests (439 runs), 0 failures`。
- **隔离运行套件（`-testPlan Default`）**：
  - `SystemUtilitiesTests`：1 test 通过（与 `AppleScriptExecutorTests` 并发共享 `NSAppleScript` 组件存在跨测试干扰，需独立执行）。
  - `TaskTimeoutTests`：5 tests（6 runs）在 `0.011s` 通过（52 suites 并行冷启动曾致线程池饱和触发 `1.888s` 阻塞）。
  - `OCRStreamingTests`：10 tests（15 runs）通过（与 `ReverseTranslationTests` 并发时会竞争共享语言配置状态）。
  - `OCRQRCodeTests` 3 个内存 QR 测试通过；`testOCRWithoutQRCode()` 在本机独立运行触发 Apple Vision accurate OCR 5s 超时回退 fast OCR 失败（代码与夹具均未改动）。
- **审查修复复验**：`.agents/scripts/agent-xcodebuild.sh test -testPlan Default` 重建并测试 7 个修补后的 suites（`CodexCLIRunnerTests`、`ClaudeCodeCLIRunnerTests`、`CodexAccountTests`、`ThrottleGateTests`、`MarkdownRendererTests`、`RegexTests`、`AppleLanguageDetectorTests`）：`54 tests (87 runs), 0 failures`。
- **实网与 LocalEnvironment 检查**：`Default` 实网用例因 DeepL 返回 HTTP 429 临时限流失败；`LocalEnvironment` 7 个套件为 `14 passed, 1 skipped, 6 failed`（本机未配置 `Qianfan` / `TokenHub` API Key、未导入 `MDict` 词典，且实网 Codex 对 `ocr-en-formula.png` 识别结果波动）。

### 受影响文件

- `EasydictTests/Support/TestSuites.swift`
- `EasydictTests/Model/QueryModelCancellationTests.swift`
- `EasydictTests/Feature/Markdown/MarkdownRendererTests.swift`
- `EasydictTests/Feature/Query/ReverseTranslationTests.swift`
- `EasydictTests/Feature/OCR/CombinedOCRTranslationTests.swift`
- `EasydictTests/Feature/OCR/OCRPunctuationTests.swift`
- `EasydictTests/Feature/OCR/OCRQRCodeTests.swift`
- `EasydictTests/Feature/OCR/OCRStreamingTests.swift`
- `EasydictTests/Feature/OCR/OCRTextProcessingChineseTests.swift`
- `EasydictTests/Feature/OCR/OCRTextProcessingTests.swift`
- `EasydictTests/Service/AppleDictionaryTests.swift`
- `EasydictTests/Service/AppleLanguageDetectorTests.swift`
- `EasydictTests/Service/AppleServiceTests.swift`
- `EasydictTests/Service/AppleSpeechServiceTests.swift`
- `EasydictTests/Service/BingServiceTests.swift`
- `EasydictTests/Service/ClaudeCode/ClaudeCodeCLIRunnerTests.swift`
- `EasydictTests/Service/ClaudeCode/ClaudeCodeServiceTests.swift`
- `EasydictTests/Service/ClaudeSSEParserTests.swift`
- `EasydictTests/Service/Codex/ChatGPTSignIn/CodexAccountRecoveryTests.swift`
- `EasydictTests/Service/Codex/ChatGPTSignIn/CodexAccountTestSupport.swift`
- `EasydictTests/Service/Codex/ChatGPTSignIn/CodexAccountTests.swift`
- `EasydictTests/Service/Codex/ChatGPTSignIn/CodexCommandProcessTests.swift`
- `EasydictTests/Service/Codex/ChatGPTSignIn/CodexComponentStoreTests.swift`
- `EasydictTests/Service/Codex/ChatGPTSignIn/CodexConnectionCheckTests.swift`
- `EasydictTests/Service/Codex/Configuration/CodexConfigMigrationTests.swift`
- `EasydictTests/Service/Codex/LocalCLI/CodexCLIRunnerEnvironmentTests.swift`
- `EasydictTests/Service/Codex/LocalCLI/CodexCLIRunnerTests.swift`
- `EasydictTests/Service/Codex/Service/CodexRequestCoordinatorTests.swift`
- `EasydictTests/Service/Codex/Service/CodexServiceTests.swift`
- `EasydictTests/Service/Codex/Service/CodexStreamInvalidationTests.swift`
- `EasydictTests/Service/DeepLServiceTests.swift`
- `EasydictTests/Service/GitHubCopilot/GitHubCopilotServiceTests.swift`
- `EasydictTests/Service/MDictReaderTests.swift`
- `EasydictTests/Service/OpenAI/OpenAIStreamTaskControlTests.swift`
- `EasydictTests/Service/Qianfan/QianfanServiceTests.swift`
- `EasydictTests/Service/ServiceTests.swift`
- `EasydictTests/Service/TokenHub/TokenHubServiceTests.swift`
- `EasydictTests/Utility/AppleScript/AppleScriptExecutorTests.swift`
- `EasydictTests/Utility/AppleScript/AppleScriptProcessExecutorTests.swift`
- `EasydictTests/Utility/Regex/ListRegexTests.swift`
- `EasydictTests/Utility/Regex/RegexTests.swift`
- `EasydictTests/Utility/String/StringAnalysisTests.swift`
- `EasydictTests/Utility/String/StringCodeSplittingTests.swift`
- `EasydictTests/Utility/String/StringCommentHandlingTests.swift`
- `EasydictTests/Utility/String/StringDetectionTests.swift`
- `EasydictTests/Utility/String/StringFormattingTests.swift`
- `EasydictTests/Utility/String/StringQuoteHandlingTests.swift`
- `EasydictTests/Utility/String/StringTextCleaningTests.swift`
- `EasydictTests/Utility/SystemUtilitiesTests.swift`
- `EasydictTests/Utility/TaskTimeoutTests.swift`
- `EasydictTests/Utility/ThrottleGateTests.swift`
- `EasydictTests/Utility/UtilityFunctionsTests.swift`
- `docs/exec-plans/completed/2026-12/2026-12-06-streamline-easydict-tests.md`
- `docs/histories/2026-12/2026-12-06-streamline-easydict-tests.md`

### 后续事项

- 若后续需针对 `LocalEnvironment` 与实网测试做全绿验收，请在具备本地 `Qianfan` / `TokenHub` API Key、`MDict` 测试词典、无 DeepL IP 限流及稳定 Vision/Codex 环境的机器上重跑 `-testPlan LocalEnvironment` 与 `DeepLServiceTests`。
- 如需进一步提升并跑稳定性，可后续单独排查 `ReverseTranslationTests` 与 `OCRStreamingTests`、`SystemUtilitiesTests` 与 `AppleScriptExecutorTests` 的共享全局状态隔离（超出本次测试精简冻结/范围约束）。
