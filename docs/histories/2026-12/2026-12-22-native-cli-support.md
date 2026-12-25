## 2026-12-22 | 任务：新增原生 easydict CLI 与共享 LocalAPI 架构

- **Links:** [PR #1488](https://github.com/tisfeng/Easydict/pull/1488)
- **Context:** `Antigravity / Gemini Neon / macOS 27.2.1 / Xcode 27.3`（根据同日本机环境补录）

### 目标

为 Easydict 提供原生命令行工具 `easydict`，支持外部程序与脚本通过 CLI 调用静默翻译（含流式输出）、静默 OCR、语言检测、取词以及触发 Easydict 查词窗口与全局动作。

### 关键决策与变更

- **独立 CLI Target**：主程序和工具同处 `Contents/MacOS`。Release 主程序名为 `Easydict`，
  在不区分大小写的文件系统上与 `easydict` 冲突。Target 保留 `EasydictCLI`，内嵌文件名为 `easydict-cli`，终端命令仍为 `easydict`。
- **本地 Unix Domain Socket + NDJSON**：使用每用户临时目录下的 `<bundle-id>.sock`，
  权限为 `0600`，通过 `getpeereid` 校验用户。只清理当前用户持有、连接被拒绝且身份未变的旧 socket。
- **取消与半关闭**：每条连接一个请求，首行之后的数据表示取消。Darwin 上读到 EOF 也可能只是半关闭，
  此时检查写端的挂断状态，保留响应通道。阻塞写不持有取消锁，允许 `shutdown` 中断写入。
  取消截图时核对会话 ID，避免关闭其他请求的截图。
- **共享业务门面**：抽取协议无关的 `LocalAPIService` 供 Vapor HTTP 路由与 `CLIServer` 共用，保持现有 HTTP 接口向后兼容，同时为 CLI 提供大小写不敏感服务 ID 匹配、默认服务/目标语言推断及默认不写入生词本（`--record` 可选）。
- **App 自动定位与设置页安装**：CLI 通过 `_NSGetExecutablePath` 反推所属 `.app` Bundle 与 `CFBundleIdentifier`，未运行时后台静默拉起；「设置 → 通用 → 应用集成」中的开关管理 `/usr/local/bin/easydict` 软链接，重新启用时可更新旧版链接。

### 2026-12-25 修复验证

- Debug 和免签名 Release 构建均无项目警告。Release 两个可执行文件独立，临时链接可运行 `easydict --version`。
- CLI 和语言偏好共 9 项测试通过。临时 socketpair 验证完整断连、半关闭后断连和阻塞写取消。
- 通过临时路径验证安装、重装、卸载、普通文件及其他链接保护。未执行管理员授权或发布公证。

### 初版验证

- `.agents/scripts/xcode-build.sh test -only-testing:EasydictTests/CLIServerTests CODE_SIGNING_ALLOWED=NO`：`Project warnings: 0`，5 项测试全部通过。
- `.agents/scripts/agent-preflight.py`：全部检查通过（含 `debug_signing`、`json_xcstrings`、`swiftlint`）。
- 实机启动 Debug 构建验证 `easydict status`、`services --enabled`、`detect`、`translate`（同步 + `BuiltInAI` 流式 + stdin）、`ocr`（本地图片）及 `query` 唤起窗口均符合预期。
