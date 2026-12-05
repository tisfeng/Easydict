## 2026-12-04 | 任务：精简崩溃归档测试

**Links:** None

### 执行上下文

- **Agent Name:** `Codex`
- **Model:** `GPT-6`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

将崩溃归档测试从 10 项精简到 7 项，为坏文件用例加入有效对照，并运行整组测试。

### 变更

- 合并完整复制、bundle ID 过滤和接受不同 `bug_type` 的用例，移除零保留上限与空 bundle ID 用例。
- 在坏文件扫描用例中加入有效报告，对照归档数量、文件名和内容。
- 精简同名报告、路径链接和保留策略的样本。将文件名排序与修改时间排序错开，并保留旧日志字节比对和零字节归档替换断言。

### 设计意图

将共用的文件构造集中在一个测试辅助函数。保留能区分误归档、误删、跳过有效报告和重复复制的断言。

### 验证

- `.agents/scripts/agent-xcodebuild.sh test -only-testing:EasydictTests/CrashReportArchiverTests`：实际执行 7 项，全部通过。
- 定向 SwiftLint 和 `git diff --check`：通过。

### 受影响文件

- `EasydictTests/Utility/CrashReportArchiverTests.swift`

### 后续事项

- None
