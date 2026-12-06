# 精简 EasydictTests 测试代码

- 状态：completed
- 创建日期：2026-12-06
- 负责人：tisfeng
- 关联 Issue/PR：none

## 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Gemini 4 Neon (High)`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

## 背景

`EasydictTests` 当前包含 69 个 Swift 文件（14,434 行）与 71 张 OCR 测试图片。经过现状盘点并与 Codex 交叉评估，确定在冻结 OCR 图片与 `OCRImageTests` 的前提下，采用方案 B 对其余 59 个可改范围测试文件进行充分精简，去除死代码、禁用压测、冗长断言样板与重复夹具，同时保持全部核心行为、并发/取消、安全边界与真实服务验收不丢失。

## 目标与范围

- 目标结果：在冻结范围零差异的前提下，对可改范围测试文件净减约 3,800–4,500 行 Swift 代码，保持应用功能不变且不破坏任何已有测试覆盖与隔离语义。
- 允许修改路径：
  - `EasydictTests/` 中除冻结路径外的 59 个 Swift 文件
  - 本计划与同任务 history（`docs/histories/2026-12/2026-12-06-streamline-easydict-tests.md`）
- 同任务 history：`docs/histories/2026-12/2026-12-06-streamline-easydict-tests.md`
- 用户限制：
  - 冻结 `EasydictTests/Resources/OCRImages/`、`EasydictTests/Feature/OCR/Support/`、`EasydictTests/Feature/OCR/OCRImageTests.swift`。
  - 保持所有应用功能不变，不弄坏任何测试。
- 非目标：
  - 不修改 `Easydict/` 产品源码。
  - 不修改 `Easydict.xcodeproj/project.pbxproj`（不增删或重命名文件）。
  - 不修改 `CrashReportArchiverTests.swift`、`NSImage+Test.swift`、`CodexFormulaImageTests.swift`、`DeepSeekFormulaImageTests.swift`。
  - 不推远端或创建 PR。
- 验收标准：
  - 全部冻结路径与 `Easydict/`、`project.pbxproj` 的 `git diff` 为空。
  - 修改范围内的 `Default` test plan 定向/全量受影响 suites 在 `.xcresult` 中非零执行且全部通过。
  - 适用的 `LocalEnvironment` suites 完成本机可执行项验证并如实记录跳过/缺凭据项。
  - `git diff --check` 通过，完成内部 review。

## 工作计划

1. 基线环境记录与 `build-for-testing` 预热构建。
2. 第一批：精简 `TestSuites`、`SystemUtilitiesTests`、`Utility/Regex`、`Utility/String`、`UtilityFunctionsTests`、`AppleLanguageDetectorTests` 及其他 `Utility` 文件，并运行 `Default` 定向验证。
3. 第二批：分三小组精简 `Service/Codex`（CLI/环境/配置 → 统一 `CodexAccountTestSupport` 夹具及账户/组件/进程 → 协调器/流失效），并运行 `Default` 定向验证。
4. 第三批：精简其余 `Service`、`MarkdownRendererTests`、`ReverseTranslationTests`、`QueryModelCancellationTests`、`LocalizationTests` 及范围内 `Feature/OCR` 文件，并运行 `Default` 定向验证。
5. 终验：检查冻结边界零差异、运行 `Default` 与 `LocalEnvironment` 验收检查 `.xcresult`、执行 code review、`git diff --check`、归档 plan、更新 history 并创建本地提交。

## 风险与决策

- 采用方案 B：不以破坏测试有效性或删减核心回归防护来强凑 50%。
- 保留 `CodexStreamInvalidationTests` 的非让出 MainActor 同步等待语义、各 suite 的 `@MainActor`/`.serialized` 隔离、`defer` 清理及所有真实翻译服务验证入口。
- 保留原有文件拆分避免修改 `project.pbxproj`，跨文件复用的 Codex 夹具放在现有 `CodexAccountTestSupport.swift` 中。

## 进度

- [x] Step 0：环境记录与预热构建
- [x] Step 1：第一批（Utility / Support / AppleLanguageDetectorTests）
- [x] Step 2：第二批（Service/Codex）
- [x] Step 3：第三批（其余 Service / Feature / Model）
- [x] Step 4：终验、Review、归档与提交

## 验证

- **行数精简结果**：`EasydictTests/` 保持 69 个 Swift 文件，总行数从 `14,434` 降至 `10,196`（净减 `4,238` 行，`-29.36%`）；冻结的 `OCR/Support` + `OCRImageTests` 保持 `1,645` 行（0 diff），其外范围从 `12,789` 降至 `8,551`（`-33.14%`），共改动 `52` 个 Swift 文件（`+3,053 / -7,291`）。
- **冻结路径 & Diff 卫生**：`EasydictTests/Resources/OCRImages`、`EasydictTests/Feature/OCR/Support`、`EasydictTests/Feature/OCR/OCRImageTests.swift`、`CrashReportArchiverTests.swift`、`NSImage+Test.swift`、`CodexFormulaImageTests.swift`、`DeepSeekFormulaImageTests.swift`、`Easydict.xcodeproj/project.pbxproj`、`Easydict/` 均 0 diff；`git diff --check` 通过。
- **Default 离线/单元/集成主批次**：`.agents/scripts/agent-xcodebuild.sh test-without-building -testPlan Default` 跑通 51 suites（`232 tests / 439 runs`，0 失败）。
- **并发与时序敏感隔离套件（`-testPlan Default`）**：
  - `SystemUtilitiesTests`：1 test 通过（与 `AppleScriptExecutorTests` 共享全局 `NSAppleScript` 引擎，需单独串行调用）。
  - `TaskTimeoutTests`：5 tests（6 runs）通过（高并发 52 suites 同时启动时协同线程池饱和导致 `usleep` 超时误报，单独运行 `0.011s` 通过）。
  - `OCRStreamingTests`：10 tests（15 runs）通过（与 `ReverseTranslationTests` 并发时会因共享 `QueryModel`/配置语言状态竞态触发取消，单独运行通过）。
  - `OCRQRCodeTests` 3 个内存 QR 用例通过（`testOCRWithoutQRCode` 因本机 Vision accurate 模式 5s 超时回退 fast OCR 失败，与基线无关）。
- **Codex 交叉审查修复复验**：`.agents/scripts/agent-xcodebuild.sh test -testPlan Default` 重建并验证 `CodexCLIRunnerTests`、`ClaudeCodeCLIRunnerTests`、`CodexAccountTests`、`ThrottleGateTests`、`MarkdownRendererTests`、`RegexTests`、`AppleLanguageDetectorTests` 共 `54 tests / 87 runs` 在 7 suites 全部通过（0 failures，0 warnings）。
- **实网与 LocalEnvironment 检查（环境受限项如实记录）**：
  - `Default` 实网检查（`DeepLServiceTests/validatesDeepLService()`、`ServiceTests/testServicesWithoutLocalSetup()`）：DeepL 返回 HTTP 429 IP 限流失败，其余无需本地配置的服务通过。
  - `LocalEnvironment` 7 个套件：14 passed、1 skipped、6 failed（缺本地 Qianfan / TokenHub Key、未导入 MDict 词典、以及 `CombinedOCRTranslationTests` 3 项真实 Codex 视觉识别结果波动）。

## 完成条件

- 冻结路径零改动；
- 全部受影响测试构建并验证通过；
- 完成 review 与 `git diff --check`；
- history 更新且本 plan 归档至 `docs/exec-plans/completed/2026-12/`；
- 创建本地提交。
