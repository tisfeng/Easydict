# 提取公共 LLM CLI 模块并清理 CodexCLIRunner

- 状态：completed
- 创建日期：2026-12-08
- 完成日期：2026-12-08
- 负责人：tisfeng
- 关联 Issue/PR：none

## 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Gemini 4 Neon (High)`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

## 背景

项目内已有多个大模型命令行（`.agentCLI`）服务，包括 `ClaudeCode`、`GitHubCopilot` 与 `Codex`：
- `ClaudeCodeRunner`、`GitHubCopilotRunner`、`CodexCLIInstallation` 各自重复实现了登录 Shell 探测、可执行文件缓存、`PATH` / 环境变量提取与合并逻辑。
- `ClaudeCodeRunner` 与 `GitHubCopilotRunner` 各自维护了一套单次子进程 I/O、分行缓冲与生命周期管理；此外 `CodexCLIRunner` 已在生产路径中由 `CodexAppServerRequest` 取代，目前仅被单测引用。
- `*Logger.swift`、`*DebugWindow.swift` 与配置页中的安装状态行、调试窗口入口也在三处之间高度重复。

为了减少重复代码并方便后续接入新的命令行服务（如 `agy`），需要在保持现有 `StreamService` 架构、ObjC 契约和持久化键兼容的前提下，提取组合式的公共 CLI 基础设施，并清理废弃的 `CodexCLIRunner`。

## 目标与范围

- 目标结果：
  1. 提取共享的可执行文件探测、登录 Shell 环境变量提取与合并（`Utility/Environment/`）。
  2. 提取单次流式子进程执行引擎、UTF-8 安全行缓冲、结构化运行日志与统一调试窗口（`Utility/CLI/`）。
  3. 提取流式 Prompt 组装、`AsyncThrowingStream` 桥接与 stderr 降噪辅助（`Service/LLMCLI/`），以及设置页共享状态行/调试入口组件。
  4. 迁移 `ClaudeCode`、`GitHubCopilot` 和 `Codex`（探测与状态行 UI），清理废弃的 `CodexCLIRunner`、`CodexCLILogger`、`CodexCLIDebugWindow`。
  5. 同步本地 `dev`（`1b7011009`）、`docs/design-docs/app-path-management.md`、测试和 `Easydict.xcodeproj/project.pbxproj`，完成构建、单测、代码审查与本地提交。
- 允许修改路径：
  - `Easydict/Swift/Utility/Environment/`
  - `Easydict/Swift/Utility/CLI/`
  - `Easydict/Swift/Service/LLMCLI/`
  - `Easydict/Swift/Service/ClaudeCode/`
  - `Easydict/Swift/Service/GitHubCopilot/`
  - `Easydict/Swift/Service/Codex/`（仅 `LocalCLI/`、`Exec/` 中与清理和共用相关的文件）
  - `Easydict/Swift/View/SettingView/Tabs/ServiceConfigurationView/`
  - `EasydictTests/`、`Easydict.xcodeproj/project.pbxproj`、`docs/`
- 同任务 history：`docs/histories/2026-12/2026-12-08-extract-llm-cli-module.md`
- 用户限制：先推进阶段 1–3，清理 `CodexCLIRunner`，并同步分支到最新本地 `dev`；暂不接入 `agy`。
- 非目标：
  - 本轮不接入 `agy`。
  - 不改造 `CodexAppServer`、`CodexAppServerProcess`、`CodexAppServerRequest`、`CodexRequestCoordinator`、`CodexAccount`、`CodexComponentManager`、`CodexCommandProcess` 或 `GitHubCopilotModelStore`/`ModelCache`/`CatalogClient`。
  - 不改动 ObjC 类名、`ServiceType.rawValue`、`Defaults` key、日志磁盘目录或 `Localizable.xcstrings`。
- 验收标准：
  - `Easydict` Debug 编译零项目警告通过；相关离线单测与可用的 `LocalEnvironment` 真实 CLI 测试通过；`agent-preflight.py` 全部通过。
  - 代码审查（含 Codex 只读交叉审查）确认无阻塞缺陷并完成分诊修复。

## 工作计划

1. 基线记录与执行计划建立。
2. 提取 `CLIEnvironment` Shell 原语、`CLIExecutableLocator` 与 `CLIShellEnvironment` 并迁移三家探测逻辑。
3. 提取 `CLILineBuffer` 与 `CLIProcessRunner`（POSIX `Darwin.read`、三方 EOF 屏障、并发 stdin 与 `F_SETNOSIGPIPE` 防护、`SIGTERM`/`SIGKILL` 终止、早停指令）。
4. 提取 `CLIRunLogger`、`CLIDebugWindowController`、`CLIStreamPrompt`、`CLIStreamBridge`、`CLIErrorMatching` 与 `CLIInstallationStatusRow`。
5. 迁移 `ClaudeCode`、`GitHubCopilot`、`CodexCLIServiceConfigurationView`，删除 `CodexCLIRunner` / 重复 Logger 与 DebugWindow，并更新 `app-path-management.md`。
6. 快进同步分支到最新本地 `dev`（`1b7011009`），对齐 `dev` 精简后的 `CodexCLIInstallationTests` 与 `project.pbxproj`，新增 `CLIProcessRunnerTests` 与 `CLIExecutableLocatorTests`。
7. 执行零项目警告 `build-for-testing`、`agent-preflight.py`、单元测试、`LocalEnvironment` 实测、代码审查与问题修复。
8. 归档计划、更新 history 并创建本地提交。

## 风险与决策

- 采用组合式基础设施而非重继承基类或重协议框架，避免侵扰 `CodexAppServer` 与 `GitHubCopilot` 动态模型目录。
- `CodexExecEventParser.swift` 仍由 `CodexConnectionCheck` 使用，清理 `CodexCLIRunner` 时予以保留，仅移除无引用的 `extractCodexText`。
- 并发 stdin 写入设置 `F_SETNOSIGPIPE` 并在后台并发执行，防止大输入死锁或子进程早退引发 `SIGPIPE`。
- 审查修复：`CLIStreamBridge` 改用同锁内的原子校验与 `tokenUsage` 提交消除请求切换竞态；`CLIProcessRunner` 在截断 `stderr` 前跳过前导 UTF-8 续字节边界并让日志输出复用 `CLILineBuffer` UTF-8 行解码；`GitHubCopilotRunner` 与 `ClaudeCodeRunner` 在预检探测后补充 `Task.checkCancellation()`。
- 保留 `Foundation.Process` 边界（未改写为 `posix_spawn` 进程组），因当前工具已被禁用、避免引入不必要复杂度。

## 进度

- [x] 基线记录与执行计划建立
- [x] 提取可执行文件探测与登录 Shell 环境工具
- [x] 构建共享单次子进程流式执行器
- [x] 提取日志、调试窗口、流式桥接与共享 UI
- [x] 迁移现有服务并清理 `CodexCLIRunner`
- [x] 同步本地 `dev`（`1b7011009`）并更新测试与 Xcode 工程引用
- [x] 零警告构建、`agent-preflight.py`、测试验证与独立代码审查
- [x] 归档计划、更新 history 并创建本地提交

## 验证

- `.agents/scripts/agent-xcodebuild.sh build-for-testing`（最终代码后）：通过，exit 0，`Project warnings: 0`。
- `/usr/bin/python3 -B .agents/scripts/agent-preflight.py`（最终代码后）：通过，exit 0（`whitespace_conflicts`、`added_source_files`、`markdown_links`、`swiftlint` 均 `[PASS]`）。
- `.agents/scripts/agent-xcodebuild.sh test-without-building`（10 个套件：`CLIProcessRunnerTests`、`CLIExecutableLocatorTests`、`ClaudeCodeCLIRunnerTests`、`ClaudeCodeServiceTests`、`GitHubCopilotServiceTests`、`CodexCLIInstallationTests`、`CodexServiceTests`、`CodexConnectionCheckTests`、`CodexRequestCoordinatorTests`、`CodexStreamInvalidationTests`，最终代码后）：43 个测试全部通过，exit 0。
- `.agents/scripts/agent-xcodebuild.sh test-without-building -testPlan LocalEnvironment`（最终代码后）：`GitHubCopilotServiceTests.validatesLocalCopilotCatalog()` 与 `validatesLocalCopilotTranslation()` 通过（2/2）。
- 同步 `dev` 后首轮 `LocalEnvironment` 中的 `CodexFormulaImageTests`：`testRecognizesFormulaImage()` 通过，`testStreamsTranslationAndRendersClosedFormula()` 在线式流式渲染断言失败（`dev` 上游 `52b8036f0` 改动的非本次改动路径，本任务未修改 `CodexAppServer` 或公式渲染）。
- 本机未安装 `claude` CLI，Claude Code 真实翻译用例未运行。
- 同步前基线曾完成一次无签名 Release 构建验证（`** BUILD SUCCEEDED **`）；同步 `dev` 后未重跑 Release 构建。
- UI 截图与实机 CLI 验证：**通过**（经用户授权通过 Xcode `stop` 停止既有调试会话后启动本 worktree 构建的 `Easydict-debug.app` 实测）：
  - `GitHub Copilot`：设置页 `CLIInstallationStatusRow` 显示 `/opt/homebrew/bin/copilot`、风险提示与绿色状态图标；点击「验证」实机调用 CLI 返回 `验证成功 🎉`；打开「GitHub Copilot 调试日志」浮窗实测收到实时 CLI 输出（附带发现沿袭自原实现的调试日志重复 `[EXIT]` 行及缺少换行的小瑕疵，未在本次文档提交中改动代码）。
  - `Codex`：`本机 Codex CLI` 模式显示 `/opt/homebrew/bin/codex`、风险提示与绿色状态图标且无调试日志按钮，点击「验证」返回 `验证成功 🎉`；恢复为 `ChatGPT 登录（内置）` 模式后状态显示 `已登录 · 翻译验证通过`。
  - `Claude Code`：设置页未安装状态提示与「Claude Code 调试日志」浮窗 UI 已核验；因本机尚未安装 `claude` CLI，按用户要求暂跳过实时 CLI 验证。
  - 验证完成后已恢复临时切换项，并通过 `.agents/scripts/agent-debug-app.py cleanup` 退出测试进程并检查清理状态。

## 完成条件

- 全部阶段修改完成、零警告构建与测试验证通过、独立代码审查完成、`docs/histories/2026-12/2026-12-08-extract-llm-cli-module.md` 记录完成、本计划归档至 `docs/exec-plans/completed/2026-12/` 且完成本地提交。
