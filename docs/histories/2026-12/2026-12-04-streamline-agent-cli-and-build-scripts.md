## 2026-12-04 | 任务：简化 Agent CLI 环境与构建脚本

**Links:** [执行计划](../../exec-plans/completed/2026-12/2026-12-04-streamline-agent-cli-and-build-scripts.md)

### 执行上下文

- **Agent Name:** `Codex`
- **Model:** `GPT-6`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

执行本轮代码维护检查列出的两项保行为重构及三处文档修正。

### 变更

- 合并 Xcode 脚本的自动清理调用，补充 DerivedData 锁冲突和自定义路径的清理规则。
- Codex 与 GitHub Copilot 共用 PATH 合并逻辑。现有空段用例通过 Codex 的进程环境入口验证。
- 修正中英文 Copilot 指南，说明 CLI 钥匙串登录、环境变量传递和登录 Shell 值的内存缓存。

### 设计意图

将清理保留在 DerivedData 锁内，编译入口先预热，复用测试产物时仍按原条件清理。PATH 继续按继承环境、登录 Shell 的顺序取值，去除空段，重复项保留第一次出现的位置。认证变量由各服务继续处理。

### 验证

- Shell 和 Python 语法、SwiftFormat、工程文件、文档相对链接和 `git diff --check` 均通过。
- 在临时目录重跑构建脚本曾有的 18 项单测，全部通过。以替身记录调用顺序和参数，对比 25 种入口和清理设置组合，结果与改动前一致。单独通过 Shell 入口验证目录锁冲突返回 `1`。
- 通过 `agent-xcodebuild.sh test` 运行两组定向测试。首次构建缺少签名描述文件，使用 `CODE_SIGNING_ALLOWED=NO` 重跑后共 20 项通过。
- 对照 `58b53d5a8` 审查代码差异，未发现需要修复的问题。

### 受影响文件

- `.agents/scripts/agent-xcodebuild.py` 与同目录 `README.md`
- `Easydict/Swift/Utility/Environment/CLIEnvironment.swift` 与 Xcode 工程
- Codex 和 GitHub Copilot 的 CLI 环境实现与 Codex 环境单测
- 中英文 `GUIDE.md`、执行计划与本记录

### 后续事项

- 本次未运行真实 Codex 或 Copilot 服务请求。
