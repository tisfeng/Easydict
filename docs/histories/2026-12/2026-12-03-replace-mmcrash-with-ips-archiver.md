## 2026-12-03 | 任务：使用原生 .ips 归档与 Sentry 替换 MMCrash

**Links:** [调查背景 #1194](https://github.com/tisfeng/Easydict/issues/1194) · [执行计划](../../exec-plans/completed/2026-12/2026-12-03-replace-mmcrash-with-ips-archiver.md)

### 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Gemini 4 Neon (High)`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

将老旧的 Objective-C `MMCrash` 崩溃处理器替换为现代 Swift 方案，确保离线/关闭上报时仍可在本地留存并随「导出日志」提供崩溃报告；按推荐策略归档匹配当前 `bundleID` 的全部 `.ips` 报告，并顺带理顺 Sentry 的启停与去重逻辑。

### 变更

- 移除 `Easydict/objc/MMKit/Crash/` 全部 8 个文件、桥接头文件中的 `#import "MMCrash.h"` 及工程引用，并更新 `docs/exec-plans/active/swift-migration.md` 第 17 项状态。
- 在 `EasydictApp.swift` 入口早期（先于 `AnalyticsService.setupCrashService()`）调用 `signal(SIGPIPE, SIG_IGN)`，并在启动后立即及延迟 20 秒触发后台 `.ips` 归档。
- 在 `AppPathManager+Logs.swift` 新增 `crashLogDirectory`（保持 `logs/app/Crash/` 路径不变，保留历史 `.log`）；新增 `CrashReportArchiver.swift` 扫描系统 `DiagnosticReports/` 与 `Retired/`，仅读取第一行 JSON 头的 `bundleID` 精确过滤，结合可信根下的父级符号链接检查与目标合并排序取最近 30 份 `.ips` 后通过 `.itemReplacementDirectory` 同卷暂存原子归档，并在复制失败时记录 `NSLog`。
- 在 `MenuItemView.swift` 的「日志目录」与「导出日志」动作中改为后台队列异步归档与打包 ZIP，完成后回 `MainActor` 呼起 Finder。
- 更新 `AnalyticsService.swift`，使 `setupCrashService()` 仅在 `Defaults[.allowCrashLog]` 开启时启动 Sentry（保持 Firebase 初始化独立执行），将启停固定在主线程并以 `SentrySDK.isEnabled` 判重，启动失败时调用 `SentrySDK.close()` 清理残留状态以便后续重试。
- 新增并扩展 `EasydictTests/Utility/CrashReportArchiverTests.swift`（10 项单测），覆盖 bundle ID 过滤、主目录与 `Retired/` 去重及较新时间优先、非 `.ips`/畸形头/空文件/直连及父级符号链接拒绝、正向与反向数量裁剪、`maxRetainedReports == 0`、空 `bundleIdentifier`、零字节残留目标替换及历史 `.log` 逐字节保留。

### 设计意图

Sentry Cocoa 8.44.0 底层已包含 KSCrash 能力，移除阻塞系统 `.ips` 生成且在信号上下文中调用非异步信号安全 API 的 `MMCrash` 后，由 macOS 原生 `ReportCrash` 承担底层崩溃落盘、`SIG_IGN` 隔离 `SIGPIPE`、`CrashReportArchiver` 负责本地归档与离线导出，既消除二次崩溃和 `SIGKILL` 截断风险，又无需引入第二套进程内崩溃捕获器。

### 验证

- `plutil -lint Easydict.xcodeproj/project.pbxproj`：`OK`。
- `rg -n "MMCrash" Easydict/ EasydictTests/ Easydict.xcodeproj/project.pbxproj`：0 处匹配。
- `.agents/scripts/agent-xcodebuild.sh test -only-testing:EasydictTests/CrashReportArchiverTests`（设置本机对应 `DEVELOPER_DIR`）：审查修复后 10 项测试全部通过（0.022s），修改文件无编译与 SwiftLint 警告。
- 实机 Debug 产物（`Easydict-debug.app`，初版提交 `c8d43fb03` 前执行）探针：向进程发送 `SIGPIPE` 后保持存活；发送 `SIGABRT` 后系统生成 `Easydict-debug-2026-12-03-011028.ips`（21,377 字节）；重启应用后 `CrashReportArchiver` 自动归档至 `logs/app/Crash/` 且逐字节一致，未影响原有 `.log` 文件（验证后已清理临时 `.ips` 并退出测试实例）。
- `git diff --check`：通过。
- 未运行项：未在 Release 构建触发真实崩溃以向线上 Sentry 上报测试事件。

### 受影响文件

- `Easydict/App/EasydictApp.swift`
- `Easydict/App/Easydict-Bridging-Header.h`
- `Easydict/Swift/Utility/AppPathManager/AppPathManager+Logs.swift`
- `Easydict/Swift/Utility/Logging/AnalyticsService.swift`
- `Easydict/Swift/Utility/Logging/CrashReportArchiver.swift`
- `Easydict/Swift/View/MenuItemView.swift`
- `Easydict/objc/MMKit/Crash/*`（已删除）
- `EasydictTests/Utility/CrashReportArchiverTests.swift`
- `Easydict.xcodeproj/project.pbxproj`
- `docs/exec-plans/active/swift-migration.md`
- `docs/exec-plans/completed/2026-12/2026-12-03-replace-mmcrash-with-ips-archiver.md`
- `docs/histories/2026-12/2026-12-03-replace-mmcrash-with-ips-archiver.md`

### 后续事项

- 若日后需要为 Release `.ips` 排查具体源码行号，需确保发版归档保留对应版本的 `.dSYM`。
