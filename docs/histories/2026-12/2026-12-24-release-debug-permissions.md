## 2026-12-24 | 任务：验证 Release 构建复用 Debug 的 macOS 权限

- **Links:** [复现规则](../../agents/build-and-test.md#release-复用-debug-权限)
- **Context:** Codex / GPT-6 / macOS 27.2.1 arm64 / Xcode 27.3 (27C47)

### 目标

在保留 Release 优化的前提下，验证可信的本机构建能否直接使用日常 Debug 已有的录屏和辅助功能授权。

### 关键决策与变更

- 一次性 Bundle ID 的 Release 实例此前未通过录屏权限预检。对照测试采用相同的 Debug 应用身份、开发证书、Info.plist 和 entitlements。
- 全局覆盖签名设置会让 SwiftPM 依赖查找应用的 entitlements，导致构建失败。改为仅在临时工程副本覆盖应用 target，保留日常工程与正式版设置。
- 两个应用通过同一个实例脚本依次启动，在进程内用 LLDB 调用只读检查，不申请权限。

### 验证

- 可信源码基线为 `4de29a7fd`。Release 编译参数含 `-O`，未定义 `DEBUG`。两份应用均通过签名校验，开发证书与指定要求一致。

| 实例 | CGPreflightScreenCaptureAccess | AXIsProcessTrusted |
| --- | --- | --- |
| 日常 Debug | true | true |
| Release 使用 Debug 身份 | true | true |

- 两次退出后的 Debug 偏好均与各自启动前一致，无原调试会话需要恢复。

### 后续

权限结果限本机当次检查。截图内容、划词结果、正式分发签名和重新授权行为均需单独验证。
