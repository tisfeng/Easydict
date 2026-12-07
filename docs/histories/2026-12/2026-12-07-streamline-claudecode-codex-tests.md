## 2026-12-07 | 任务：精简 ClaudeCode 与 Codex 测试并修复 SwiftLint 警告

**Links:** [执行计划](../../exec-plans/completed/2026-12/2026-12-07-streamline-claudecode-codex-tests.md)

### 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Gemini 4 Neon (High)`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

修复 `ClaudeCodeCLIRunnerTests.swift:60` 的 SwiftLint `line_length` 警告，并全面梳理本项目 ClaudeCode 与 Codex 测试，清除过度防御规则与冗余复杂代码，在保证不破坏核心行为的前提下大幅精简体积。

### 变更

- 修复 `ClaudeCodeCLIRunnerTests.swift:60` 换行超长警告，并压缩 JSON/环境用例重复代码。
- 删除 3 个冗余测试文件并同步移除 `Easydict.xcodeproj/project.pbxproj` 中对应 12 处引用：
  - `CodexCLIRunnerTests.swift`（生产侧已全面切换至 `CodexAppServer`，仍在使用的 `parseCodexFailure`/`parseCodexTokenUsage` 边界迁入 `CodexConnectionCheckTests.swift`，`resolveLoginShellPath` 迁入 `CodexCLIRunnerEnvironmentTests.swift`）。
  - `CodexAccountRecoveryTests.swift`（将人工验证失活分类与成功刷新保留状态迁入 `CodexAccountTests.swift`，移除门控微竞态排列）。
  - `CodexRuntimeTests.swift`（将用户 skill 隔离与 `appServerArguments()` 检查并入 `CodexAccountTests.swift`）。
- 精简剩余 13 个测试文件与支持夹具（移除 1MB 慢速 HTTP 夹具、固定睡眠与自旋锁，合并 `CodexComponentStoreTests` 生命周期链路，精简 `CodexCommandProcessTests` 至 4 个进程组边界用例，合并 `CodexRequestCoordinatorTests` 配置读取用例至 `CodexServiceTests`），总行数由 3,510 降至 1,908 行（16 → 13 文件，净减 1,602 行 / -45.6%）。
- 补齐测试自身缺陷与交叉审查指出的 4 项 P2 / 4 项 P3 边界：同 UUID 非激活模式隔离断言、验证状态失效后还原配置确认不可复活、无睡眠 `AsyncStream` 安装取消验证、`managed` 模式变更无自动查询、队列错序错误保护与受锁结果检查、`ClaudeCodeServiceTests` 默认键无污染恢复，以及进程测试双就绪屏障。

### 设计意图

采用纯测试重构路线，不改动 `Easydict/Swift/` 与 `Easydict/objc/` 生产代码，确保零运行时回归风险；在压缩冗余样板与微竞态排列的同时保留全部公开契约与历史真实缺陷防线。

### 验证

- SwiftLint `--strict --no-cache --config .swiftlint.yml --use-script-input-files`（13 个文件）：0 警告、0 错误。
- `plutil -lint Easydict.xcodeproj/project.pbxproj` & `git diff --check`：通过。
- `.agents/scripts/agent-xcodebuild.sh test`（11 个 ClaudeCode/Codex 离线套件）：48/48 用例通过（6.351 秒）。
- `.agents/scripts/agent-xcodebuild.sh test-without-building -testPlan LocalEnvironment -only-testing:EasydictTests/CodexFormulaImageTests`：2/2 真实用例通过（26.943 秒）。

### 受影响文件

- `Easydict.xcodeproj/project.pbxproj`
- `EasydictTests/Service/ClaudeCode/ClaudeCodeCLIRunnerTests.swift`
- `EasydictTests/Service/ClaudeCode/ClaudeCodeServiceTests.swift`
- `EasydictTests/Service/Codex/AppServer/CodexFormulaImageTests.swift`
- `EasydictTests/Service/Codex/ChatGPTSignIn/CodexAccountRecoveryTests.swift`（已删除）
- `EasydictTests/Service/Codex/ChatGPTSignIn/CodexAccountTestSupport.swift`
- `EasydictTests/Service/Codex/ChatGPTSignIn/CodexAccountTests.swift`
- `EasydictTests/Service/Codex/ChatGPTSignIn/CodexCommandProcessTests.swift`
- `EasydictTests/Service/Codex/ChatGPTSignIn/CodexComponentStoreTests.swift`
- `EasydictTests/Service/Codex/ChatGPTSignIn/CodexConnectionCheckTests.swift`
- `EasydictTests/Service/Codex/ChatGPTSignIn/CodexRuntimeTests.swift`（已删除）
- `EasydictTests/Service/Codex/Configuration/CodexConfigMigrationTests.swift`
- `EasydictTests/Service/Codex/LocalCLI/CodexCLIRunnerEnvironmentTests.swift`
- `EasydictTests/Service/Codex/LocalCLI/CodexCLIRunnerTests.swift`（已删除）
- `EasydictTests/Service/Codex/Service/CodexRequestCoordinatorTests.swift`
- `EasydictTests/Service/Codex/Service/CodexServiceTests.swift`
- `EasydictTests/Service/Codex/Service/CodexStreamInvalidationTests.swift`
- `docs/exec-plans/completed/2026-12/2026-12-07-streamline-claudecode-codex-tests.md`
- `docs/histories/2026-12/2026-12-07-streamline-claudecode-codex-tests.md`

### 后续事项

- 生产代码中已无调用方的 `CodexCLIRunner.swift`（461 行）、仅由其调用的 `extractCodexText`/`parseCodexError` 以及 `ClaudeCodeRunner.runWhich`/`CodexCLIInstallation.runWhich` 本次按约定未清理，如需删减可另开独立重构任务。
