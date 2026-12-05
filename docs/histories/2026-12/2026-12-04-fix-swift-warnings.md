## 2026-12-04 | 任务：修复 Codex 与日志菜单的 Swift 警告

**Links:** None

### 执行上下文

- **Agent Name:** `Codex`
- **Model:** `GPT-6`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

修复 `CodexAppServer.swift` 的尾逗号和文件长度警告，以及 `MenuItemView.swift` 的 `MainActor.run` 返回值未使用警告。

### 变更

- 为 `config/read` 的多行参数字典补齐尾逗号，将 token 用量解析迁至 `CodexTokenUsage`，使 `CodexAppServer.swift` 从 908 行降至 896 行。
- 在主 actor 上调用 Finder 时显式忽略 `NSWorkspace.open` 返回的布尔值。

### 设计意图

让 token 用量模型负责从通知参数构造用量，并保留原有字段、默认值和耗时。日志归档和目录创建继续在后台完成，之后回到主 actor 打开目录。

### 验证

- SwiftLint：改动文件以 `--strict` 检查通过。Xcode 构建内的 SwiftLint 扫描了 457 个文件，报告 0 项违规。
- Debug 定向测试：`CodexServiceTests`、`CodexRequestCoordinatorTests` 和 `CrashReportArchiverTests` 共 27 项通过。本次编译未再出现所列 3 条警告。
- 手动检查：5 组 token 用量通知的解析结果与修改前一致，覆盖缺失、无效、空、完整和字段类型不符的输入。
- 代码审查：核对请求参数、通知解析和 Finder 调用的行为，未发现需要修复的问题。
- `git diff --check`：通过。

### 受影响文件

- `Easydict/Swift/Service/Codex/AppServer/CodexAppServer.swift`
- `Easydict/Swift/Service/Codex/Service/CodexTokenUsage.swift`
- `Easydict/Swift/View/MenuItemView.swift`

### 后续事项

- None
