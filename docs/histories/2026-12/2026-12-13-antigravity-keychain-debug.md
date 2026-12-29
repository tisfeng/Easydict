## 2026-12-13 | 任务：Antigravity 的目录隔离与钥匙串登录

- **Links:** [12-11 目录隔离](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-12/2026-12-11-add-antigravity-cli-service.md)、
  [12-13 登录对照](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-12/2026-12-13-antigravity-keychain-debug.md)
- **Context:** `Codex / GPT-6 / macOS 27.2.1 / Xcode 27.2 / agy 1.5.30`

### 目标

在终端能使用 agy，从 Xcode 启动应用后却无法建立已认证会话。需要区分目录隔离与调试环境的影响。

### 关键决策与变更

- 初次接入时沿用真实 HOME 会启动全局 MCP 子进程并写入用户历史。使用临时 gemini 目录隔离会话，保留系统钥匙串访问。
- ACP 在 session/new 读取钥匙串时报告 JSON 首字符异常，静默登录返回 -32000。对照发现 MallocStackLogging=lite 会使 security 在标准错误额外输出诊断。
- 只从合并后的 agy 子进程环境移除该变量。应用收到错误后再过滤日志已经太晚，不能据此推断 CLI 内部如何合并输出。

### 验证

初测全局配置拉起 6 个子进程，峰值 344 MB RSS。使用临时目录后只剩 1 个进程，约 203 MB RSS，未留下对话历史。另行验证模型列表和翻译。
早期固定空闲时限后由[统一会话设置](2026-12-16-cli-session-lifetime.md)取代。
