# 精简 ClaudeCode 与 Codex 测试并修复 SwiftLint 警告

- 状态：completed
- 创建日期：2026-12-07
- 完成日期：2026-12-08
- 负责人：tisfeng
- 关联 Issue/PR：none

## 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Gemini 4 Neon (High)`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

## 背景

`EasydictTests/Service/ClaudeCode/` 与 `EasydictTests/Service/Codex/` 共 16 个文件（3,510 行）存在大量过度防御的微竞态排列、重型夹具（含 1MB 随机载荷慢速 HTTP 模拟、固定睡眠）以及对已退役 `CodexCLIRunner` 的重复测试；同时 `ClaudeCodeCLIRunnerTests.swift` 第 60 行存在 SwiftLint `line_length` 警告（141/140 字符）。

## 目标与范围

- 目标结果：修复 `line_length` 警告；删除 3 个冗余测试文件并精简其余 13 个文件（最终 3,510 → 1,908 行，净减 1,602 行 / -45.6%，16 → 13 个文件），保留全部核心契约与高价值回归边界，并修复现有测试中的覆盖缺陷。
- 允许修改路径：`EasydictTests/Service/ClaudeCode/`、`EasydictTests/Service/Codex/`、`Easydict.xcodeproj/project.pbxproj`、`docs/exec-plans/`、`docs/histories/`
- 同任务 history：`docs/histories/2026-12/2026-12-07-streamline-claudecode-codex-tests.md`
- 用户限制：不修改 `Easydict/Swift/` 与 `Easydict/objc/` 生产代码；仅本地提交，不 push。
- 非目标：不清理生产源码中的无调用方历史代码（如 `CodexCLIRunner`、`runWhich`）。

## 风险与决策

- 决策：采用纯测试瘦身方案，不动生产代码；在 Codex 交叉审查后补充了 4 项 P2 覆盖边界（流式错序入队错误、配置变更清除验证后还原校验、无睡眠安装取消验证、`managed` 模式单独编辑主线程无自动查询）与 4 项 P3 健壮性修复，因此最终净减幅度为 45.6%（1,908 行）而非硬压至 50% 以下，避免削弱有效回归保护。
- 顺带修复：修正 `CodexRequestCoordinatorTests` 同 UUID 非激活模式用例缺口、`CodexAccountTests` 级联属性变更掩盖失效断言的问题，以及 `ClaudeCodeServiceTests` 默认实例迁移键快照与恢复边界。

## 进度

- [x] 创建活跃执行计划
- [x] 删除 `CodexCLIRunnerTests.swift`、`CodexAccountRecoveryTests.swift`、`CodexRuntimeTests.swift` 并同步 `Easydict.xcodeproj/project.pbxproj`
- [x] 精简其余 13 个测试文件并修复 `ClaudeCodeCLIRunnerTests.swift:60` 警告
- [x] 完成 Codex 交叉审查并修复全部 P2/P3 发现
- [x] 完成定向单测、真机 `LocalEnvironment`、SwiftLint 与工程文件校验
- [x] 归档计划、撰写 history 并准备本地提交

## 验证

- SwiftLint `--strict --no-cache --config .swiftlint.yml --use-script-input-files`（13 个文件）：0 warning、0 error。
- `plutil -lint Easydict.xcodeproj/project.pbxproj`：通过（`OK`）。
- `git diff --check`：通过。
- `.agents/scripts/agent-xcodebuild.sh test`（11 个离线 ClaudeCode/Codex 测试套件）：48/48 用例全部通过（6.351 秒）。
- `.agents/scripts/agent-xcodebuild.sh test-without-building -testPlan LocalEnvironment -only-testing:EasydictTests/CodexFormulaImageTests`：2/2 真实公式 OCR 与流式渲染用例执行通过（26.943 秒）。
- 完整 `Default` 测试计划此前执行时，所有 ClaudeCode/Codex 套件均通过；非本任务范围内的 Vision OCR 测试在当前 macOS 27.2.1 环境下因 `e5rt` / Vision 超时失败，另有 `SystemUtilitiesTests.testAlertVolume` 与并发负载下 `TaskTimeoutTests.returnsAfterTimeoutWithoutWaitingForBlockingWork` 失败。

## 完成条件

- 所有验证与审查项已闭环，计划归档至 `docs/exec-plans/completed/2026-12/`，history 与本地提交完成。
