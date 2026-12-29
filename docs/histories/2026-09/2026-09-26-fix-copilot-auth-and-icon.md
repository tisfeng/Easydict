## 2026-09-26 | 任务：Copilot 登录与输出收尾的误判

- **Links:** [09-24 初次接入与更正](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-09/2026-09-24-github-copilot-service.md)、
  [09-26 登录复验](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-09/2026-09-26-fix-copilot-auth-and-icon.md)、
  [09-27 输出收尾](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-09/2026-09-27-fix-copilot-output-finalization.md)、
  [11-30 启动选项](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-11/2026-11-30-copilot-cli-launch-options.md)
- **Context:** `Codex / GPT-6 / macOS 27.0 / Xcode 27.2 (27B5019j)`

### 目标

终端已登录，图形应用仍报告未认证。早期把故障归因于测试宿主钥匙串权限，真实应用复现推翻了该判断。

### 关键决策与变更

- 空 COPILOT_HOME 会丢失账户元数据，GUI 的 PATH 还可能使 gh 回退不可用。隔离前先解析原配置，只传所需认证信息，禁止记录完整环境。
- 旧版进程退出回调与管道读取者竞争会丢失末尾译文。每条管道只设一个读取者，收到退出码并读完两条管道后再统一收尾。
- 11 月的启动失败还涉及新版 CLI 拒绝旧选项。检查已安装版本的参数支持，区分启动错误和认证失败。
- 12 月切至 [ACP](../2026-12/2026-12-10-retire-codex-managed-and-copilot-acp.md)，旧版一次性命令的启动参数仅用于回溯。

### 验证

登录问题由真实应用复现。旧读取者修复没有运行竞态压力测试，11 月的启动参数调整仅完成构建，未调用真实 Copilot。
