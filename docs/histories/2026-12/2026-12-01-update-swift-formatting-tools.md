## 2026-12-01 | 任务：更新 SwiftLint 和 SwiftFormat

**Links:** [SwiftLint 0.65.1](https://github.com/realm/SwiftLint/releases/tag/0.65.1) · [SwiftFormat 0.64.7](https://github.com/nicklockwood/SwiftFormat/releases/tag/0.64.7)

### 执行上下文

- **Agent Name:** `Codex`
- **Model:** `GPT-6`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

将 Easydict 使用的 SwiftLint 和 SwiftFormat 更新到最新稳定版。

### 变更

- BuildTools 的 SwiftFormat 最低版本与锁定版本从 0.63.0 升至 0.64.7。
- Xcode 工程的 SwiftLintPlugins 最低版本从 0.62.2 升至 0.65.1，与工作区已锁定的版本一致。

### 设计意图

沿用项目的 SwiftPM 依赖与规则配置。Xcode 构建阶段使用 BuildTools 清单与锁文件计算缓存键，升级后会自动选用新版本的 SwiftFormat。

### 验证

- 使用构建阶段的 `--only-use-versions-from-resolved-file` 参数成功编译 SwiftFormat，二进制报告 0.64.7。
- SwiftLint 0.65.1 全量检查 455 个文件，零违规。
- 同一份源码用 SwiftFormat 0.63.0 检查全部通过。0.64.7 报告 50 个文件存在格式差异，其中 43 个为测试文件，涉及导入排序、缩进、换行及尾随空格。在临时副本执行格式化后，复查 455 个文件全部通过。
- 免签名 Debug 构建通过。构建使用 `EASYDICT_RELEASE_PACKAGING=YES` 跳过两个工具阶段，分别运行工具完成上述检查。默认签名构建受本机缺少开发描述文件限制。
- `plutil -lint Easydict.xcodeproj/project.pbxproj`、BuildTools 锁文件版本检查及 `git diff --check` 通过。

### 受影响文件

- `BuildTools/Package.swift`
- `BuildTools/Package.resolved`
- `Easydict.xcodeproj/project.pbxproj`
- 本记录

### 后续事项

- 普通 Xcode 构建会对工作树内存在格式差异的 Swift 文件自动执行格式化。
