# 使用原生 .ips 归档与 Sentry 替换 MMCrash

- 状态：completed
- 创建日期：2026-12-03
- 负责人：tisfeng
- 关联 Issue/PR：[调查背景 #1194](https://github.com/tisfeng/Easydict/issues/1194)

## 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Gemini 4 Neon (High)`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

## 背景

`MMCrash` 是一套老旧的 Objective-C 进程内崩溃处理器：它在信号处理器中调用 `NSString`、`NSThread` 与文件 API（非异步信号安全），并在记录日志后执行 `kill(getpid(), SIGKILL)`，导致 macOS `ReportCrash` 无法生成系统 `.ips` 崩溃报告，还会把 `SIGPIPE` 当作崩溃硬杀进程。同时，`EasydictApp` 启动时会无条件调用 `AnalyticsService.setupCrashService()`，与 `MyConfiguration` 对 `allowCrashLog` 的监听存在重复启动与启停衔接问题。

## 目标与范围

- 目标结果：
  - 移除 Objective-C `MMCrash` 子系统，完成 `swift-migration.md` 中第 17 项迁移收口。
  - 在应用入口早期忽略 `SIGPIPE`（先于 Sentry 初始化）。
  - 新增纯 Swift `CrashReportArchiver`，将系统 `DiagnosticReports/` 与 `Retired/` 中匹配当前 `bundleID` 的所有 `.ips` 报告归档到 `logs/app/Crash/`，纳入「日志目录」与「导出日志」。
  - 理顺 `AnalyticsService.setupCrashService()` 与 `setCrashEnabled(_:)` 对 `allowCrashLog` 的开关与去重，保持 Firebase 初始化不受 `allowCrashLog` 影响。
- 允许修改路径：
  - `Easydict/App/EasydictApp.swift`
  - `Easydict/App/Easydict-Bridging-Header.h`
  - `Easydict/Swift/Utility/AppPathManager/AppPathManager+Logs.swift`
  - `Easydict/Swift/Utility/Logging/AnalyticsService.swift`
  - `Easydict/Swift/Utility/Logging/CrashReportArchiver.swift`
  - `Easydict/Swift/View/MenuItemView.swift`
  - `Easydict/objc/MMKit/Crash/*`（删除）
  - `EasydictTests/Utility/CrashReportArchiverTests.swift`
  - `Easydict.xcodeproj/project.pbxproj`
  - `docs/exec-plans/active/swift-migration.md`
  - `docs/exec-plans/completed/2026-12/2026-12-03-replace-mmcrash-with-ips-archiver.md`
  - `docs/histories/2026-12/2026-12-03-replace-mmcrash-with-ips-archiver.md`
- 同任务 history：`docs/histories/2026-12/2026-12-03-replace-mmcrash-with-ips-archiver.md`
- 用户限制：按推荐方案执行（归档匹配当前 `bundleID` 的全部 `.ips`；顺带修正 Sentry 启动开关/去重；本地提交，不推送远程）。
- 非目标：不改动现有 `MMLog`、不清理用户历史 `.log` 文件、不在 Release 构建中触发模拟崩溃上报。
- 验收标准：
  - 代码中无任何 `MMCrash` 残留引用。
  - `CrashReportArchiverTests` 单元测试全部通过。
  - Debug 构建与实机隔离进程验证（`SIGPIPE` 忽略及 `.ips` 归档）通过。
  - 代码审查与提交校验通过。

## 工作计划

1. 在 `AppPathManager+Logs.swift` 增加 `crashLogDirectory`。
2. 实现 `CrashReportArchiver.swift` 并补充 `CrashReportArchiverTests.swift`。
3. 更新 `AnalyticsService.swift`、`EasydictApp.swift` 与 `MenuItemView.swift`。
4. 移除 `MMCrash` 源码及桥接头文件导入，同步更新 `Easydict.xcodeproj/project.pbxproj` 与 `docs/exec-plans/active/swift-migration.md`。
5. 运行 `plutil -lint`、定向单测、实机 Debug 验证与只读代码审查。
6. 归档执行计划、撰写 history 并按仓库规范创建本地 Git 提交。

## 风险与决策

- `ReportCrash` 写入 `.ips` 存在短暂异步延迟（本次实机触发 `SIGABRT` 后约 16 秒落盘）：采用“启动后立即扫描 + 延迟 5 秒补扫 + 打开日志目录/导出日志前同步补扫”三点触发，并用原子临时文件写入和文件锁保证并发安全。
- `CrashReportArchiver` 通过读取文件第一行 JSON 头的 `bundleID` 精确过滤，自动区分 `com.izual.Easydict` 与 `com.izual.Easydict-debug`，避免误收其他应用报告，也避免加载整份 `.ips` 大文件。
- `signal(SIGPIPE, SIG_IGN)` 必须在 `AnalyticsService.setupCrashService()` 之前调用，确保 Sentry 检测到 `SIG_IGN` 后自动保留而不是接管；关闭 `allowCrashLog` 时仅停用 Sentry，不阻断 Firebase 初始化。

## 进度

- [x] 创建活跃执行计划。
- [x] 完成源码实现与 `MMCrash` 清理。
- [x] 完成单元测试与实机 Debug 验证。
- [x] 完成审查、归档、history 记录与本地提交准备。

## 验证

- `plutil -lint Easydict.xcodeproj/project.pbxproj`：通过（`OK`）。
- `rg -n "MMCrash" Easydict/ EasydictTests/ Easydict.xcodeproj/project.pbxproj`：0 处匹配。
- `DEVELOPER_DIR=/Applications/Xcode-27.2.0.app/Contents/Developer .agents/scripts/agent-xcodebuild.sh test -only-testing:EasydictTests/CrashReportArchiverTests`：通过（6 项测试全部通过，耗时 0.016s；修改文件零编译与 SwiftLint 警告）。
- 实机 Debug 产物验证（`Easydict-debug.app`）：向运行中进程发送 `SIGPIPE` 后保持存活；发送 `SIGABRT` 后系统在 `~/Library/Logs/DiagnosticReports/` 生成 `Easydict-debug-2026-12-03-011028.ips`（21,377 字节，`bundleID: "com.izual.Easydict-debug"`）；重启后 `CrashReportArchiver` 自动将该 `.ips` 归档至 `~/Library/Application Support/com.izual.Easydict-debug/logs/app/Crash/` 且内容与源文件逐字节一致，历史 `.log` 文件保留未受影响；验证后已清理临时测试 `.ips` 并退出测试进程。
- 未运行项：未在 Release 构建触发模拟崩溃上报，避免向线上 Sentry 写入测试事件。
- `git diff --check`：通过，无空白或冲突标记错误。

## 完成条件

- 所有计划步骤完成，构建、单元测试、实机验证、代码审查及 `git diff --check` 均通过。
- 执行计划归档到 `docs/exec-plans/completed/2026-12/2026-12-03-replace-mmcrash-with-ips-archiver.md`，并创建同 slug history。
