## 2026-12-10 | 任务：统一 CLI 翻译服务与模型选择

- **Links:** [PR #1449](https://github.com/tisfeng/Easydict/pull/1449)、
  [08-30 Claude 模型与推理等级](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-08/2026-08-30-claude-code-model-effort-switch.md)、
  [12-06 推理设置迁移](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-12/2026-12-06-fix-codex-local-reasoning-effort.md)、
  [12-08 公共模块](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-12/2026-12-08-extract-llm-cli-module.md)、
  [12-10 统一服务](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-12/2026-12-10-retire-codex-managed-and-copilot-acp.md)
- **Context:** `Antigravity / Unknown / macOS 27.2.1 / Xcode 27.2 (27B52)`

### 目标

三套服务分别管理进程、模型、推理等级和设置，容易把某个 CLI 的默认行为误用到另一个服务。

### 关键决策与变更

- 提取公共进程管理、JSON-RPC、模型目录和设置视图。按协议保留不同执行器，Copilot 改用 ACP 长连接，移除一次性命令回退。
- 移除应用托管的 Codex 登录，沿用本机 CLI 登录态。早期将 minimal 迁到 low，后续改用模型支持的档位，不能只删掉设置里的选项。
- 模型列表缓存与实际请求分开。选择 CLI 默认时不固定缓存中的旧模型，显式选择时按实际模型解析可用的推理等级。
- 并发冷启动共享启动任务。Copilot 的消息分片需检查 messageId，防止诊断文本进入译文。内置服务的空 UUID 也会让设置视图错误复用上个服务的状态。

### 验证

当时 9 个离线套件 38 项通过，恢复消息校验后复跑 Copilot 5 项离线和 2 项本机测试。
实测 Codex、Copilot、Claude 的模型刷新、验证与并发查询，译文没有夹带诊断前缀。
后续的[会话复用](2026-12-16-cli-session-lifetime.md)和[子进程退出](2026-12-23-claude-worker-shutdown.md)分别验证。
