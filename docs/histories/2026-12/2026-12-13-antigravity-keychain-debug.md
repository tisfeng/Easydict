## 2026-12-13 | 任务：排查 Xcode 调试时 Antigravity CLI 认证失败

- **Links:** [Antigravity CLI 接入记录](2026-12-11-add-antigravity-cli-service.md)
- **Context:** `Codex / GPT-6 / macOS 27.2.1 / Xcode 27.2 / agy 1.5.30`

### 目标

终端能正常使用 `agy`，从 Xcode 运行的 Easydict 却提示未登录。保留内存调试和 ACP 目录隔离，让模型列表和翻译都能复用钥匙串登录态。

### 关键决策与变更

- ACP 日志在 `session/new` 阶段报告读取钥匙串失败，解析错误为 `invalid character 's' looking for beginning of value`，静默登录失败后返回 `-32000`。
- Xcode 的 `MallocStackLogging=lite` 会让 macOS 的 `security` 在标准错误中额外输出以 `security(` 开头的诊断信息。对照实验确认该变量触发故障，未直接验证 CLI 内部如何合并输出。
- 在 `AntigravityCLI.resolveEnvironment()` 合并环境后只移除该变量。Easydict 事后过滤标准错误无法补救 CLI 内部已经失败的认证。

### 验证

保持相同 ACP 参数，每轮使用新的进程和独立的 `--gemini-dir`。

| MallocStackLogging | session/new |
| --- | --- |
| lite | -32000，未认证 |
| 未设置 | 钥匙串认证成功，创建会话 |
| lite | 再次返回 -32000 |

- Antigravity 的 5 项离线测试和 2 项本机真实测试通过，项目构建警告为 0。
- 恢复 Xcode 调试会话后，确认父进程仍保留 `lite`，ACP 子进程没有该变量。查询窗口中 Antigravity 将“曾经沧海难为水”译为“Once you have seen the great sea, no other water can compare.”
