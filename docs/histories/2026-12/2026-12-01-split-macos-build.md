## 2026-12-01 | 任务：拆分 PR 构建与 Swift 安全扫描

**Links:** [执行计划](../../exec-plans/completed/2026-12/2026-12-01-split-macos-build.md) · [GitHub 的工具链支持说明](https://github.blog/changelog/2026-10-19-codeql-changes-for-macos-27-xcode-27-and-swift-6-4/)

### 执行上下文

- **Agent Name:** `Codex`
- **Model:** `GPT-6`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

用 Xcode 27 构建每个 PR，按周或按需扫描 Swift，在新构建检查通过后迁移 dev 分支保护。

### 变更

- 面向 dev 和 main 的 PR 使用只读权限，在 xcode-27 runner 编译 Easydict 的 arm64 Debug scheme。
- CodeQL 每周五 10:37 UTC 执行，也支持手动运行。移除仅用于 push 和 PR 的变更路径判断。

### 设计意图

构建使用工程默认图标及正常的 SwiftPM 沙盒。CodeQL 跟踪构建所需的兼容设置仅用于扫描任务。

### 验证

- YAML 事件断言、构建任务及权限检查、两个工作流中的 shell 语法检查通过。
- 对照原工作流，CodeQL 从 checkout 到结果上传的步骤、参数和操作版本均保留。
- `git diff --check` 和本机 Xcode 27.2 无签名 arm64 Debug 构建通过。
- [PR #1427 的托管构建](https://github.com/tisfeng/Easydict/actions/runs/46616200947/job/142533833393) 于 2026-12-01 17:37（上海时间）成功，完整编译步骤通过。
- 17:38 切换 dev 的必需检查，随后读回 GitGuardian Security Checks（App 46505）和 Build (macOS)（GitHub Actions，App 15368），严格模式启用。

### 受影响文件

- `.github/workflows/build-macos.yml`
- `.github/workflows/codeql.yml`

### 后续事项

- GitHub 正式支持 Swift 免构建扫描后可重新评估 PR 安全扫描频率。此次验收覆盖 PR 构建，定时扫描等待下一个执行窗口。
