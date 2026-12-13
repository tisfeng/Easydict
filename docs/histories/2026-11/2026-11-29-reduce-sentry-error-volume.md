## 2026-11-29 | 任务：降低 Sentry 错误事件用量

**Links:** [Sentry macOS SDK 配置](https://docs.sentry.io/platforms/apple/guides/macos/configuration/options/)

### 执行上下文

- **Agent Name:** `Codex`
- **Model:** `GPT-6`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

关闭 Sentry 自动上报 HTTP 5xx，把 App Hang 阈值提高到 5 秒，继续全量采集崩溃，并验证 Release 构建。

### 变更

- 在 Sentry 初始化时关闭 `enableCaptureFailedRequests`，将 `appHangTimeoutInterval` 设为 `5.0`。
- 显式设置 `sampleRate` 为 `1.0`，保留启用崩溃报告时的全量采集。

### 设计意图

HTTP 5xx 和 App Hang 占近期周报里大部分已记录的 Errors。使用 SDK 配置减少这两类事件，保留崩溃报告、网络 breadcrumbs 和 10% 的性能追踪采样。

### 验证

- `xcodebuild build -workspace Easydict.xcworkspace -scheme Easydict -configuration Release` 通过。首次准备依赖时 SwiftProtobuf 子模块下载停滞，随后使用与锁文件一致的本机缓存重试成功。
- `lipo -archs` 确认产物包含 arm64 和 x86_64，`codesign --verify --deep --strict` 通过。检查 Release 的 `AnalyticsService.o`，确认三个配置值已编译。
- SwiftFormat 通过。构建脚本未找到 SwiftLint，随后用缓存的 SwiftLint 0.65.1 单独检查变更文件，0 violations。`git diff --check` 通过。
- 审查 Sentry 启动路径、用户崩溃上报开关及当前 SDK 的配置实现，未发现需要修复的问题。
- 通过临时构建参数跳过 dSYM 生成及上传。构建日志有 Defaults 链接器警告和 App Intents 元数据跳过提示。

### 受影响文件

- `Easydict/Swift/Utility/Logging/AnalyticsService.swift`

### 后续事项

- 本次验证覆盖本机构建与产物检查，Sentry 接收端尚未实测。新版发布后可按版本观察 Errors 用量。
