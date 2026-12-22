## 2026-12-22 | 任务：新增原生 easydict CLI 与共享 LocalAPI 架构

- **Links:** Branch `add_native_cli_support`
- **Context:** `Antigravity / Gemini Neon / macOS / Xcode`

### 目标

为 Easydict 提供原生命令行工具 `easydict`，支持外部程序与脚本通过 CLI 调用静默翻译（含流式输出）、静默 OCR、语言检测、取词以及触发 Easydict 查词窗口与全局动作。

### 关键决策与变更

- **独立轻量 CLI Target + 嵌入式分发**：新增 `EasydictCLI` Target（产物名 `easydict`，`PRODUCT_MODULE_NAME = EasydictCLI` 以避免在大小写不敏感 APFS 上与主 App `Easydict.swiftmodule` 冲突），仅依赖 `swift-argument-parser` 与系统基础库，嵌入 `Easydict.app/Contents/MacOS/easydict` 随主 App 统一签名和更新。
- **本地 Unix Domain Socket + NDJSON 协议**：`CLIServer` 随主 App 默认启动并监听在 `confstr(_CS_DARWIN_USER_TEMP_DIR)` 下的 `<bundle-id>.sock`（严格低于 macOS 104 字节 `sun_path` 上限、权限 `0600`、`getpeereid` 校验同用户、自动隔离 Release 与 Debug）；客户端断连（如 `Ctrl+C`）时通过 `DispatchSourceRead` 触发服务端任务取消与截图遮罩关闭。
- **共享业务门面**：抽取协议无关的 `LocalAPIService` 供 Vapor HTTP 路由与 `CLIServer` 共用，保持现有 HTTP 接口向后兼容，同时为 CLI 提供大小写不敏感服务 ID 匹配、默认服务/目标语言推断及默认不写入生词本（`--record` 可选）。
- **App 自动定位与设置页安装**：CLI 通过 `_NSGetExecutablePath` 反推所属 `.app` Bundle 与 `CFBundleIdentifier`，未运行时后台静默拉起；在「设置 → 通用 → 集成」中提供一键安装/卸载 `/usr/local/bin/easydict` 软链接与命令复制入口。

### 验证

- `.agents/scripts/xcode-build.sh test -only-testing:EasydictTests/CLIServerTests CODE_SIGNING_ALLOWED=NO`：`Project warnings: 0`，5 项测试全部通过。
- `.agents/scripts/agent-preflight.py`：全部检查通过（含 `debug_signing`、`json_xcstrings`、`swiftlint`）。
- 实机启动 Debug 构建验证 `easydict status`、`services --enabled`、`detect`、`translate`（同步 + `BuiltInAI` 流式 + stdin）、`ocr`（本地图片）及 `query` 唤起窗口均符合预期。
