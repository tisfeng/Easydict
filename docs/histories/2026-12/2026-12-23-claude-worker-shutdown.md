## 2026-12-23 | 任务：确保 Claude Code 子进程随应用退出

- **Links:** [原提交](https://github.com/tisfeng/Easydict/commit/6e1c0f242c6bb170b69dc9ba9c57cfe308f286f3)
- **Context:** `Codex / GPT-6 / macOS 27.2.1 / Xcode 27.3`

### 目标

应用退出时回收翻译中、闲置和正在启动的 Claude 子进程。发送请求时取消应保留取消语义。

### 关键决策与变更

- 仅记录闲置 worker 会遗漏已经取出的翻译进程。退出前禁用服务还会先释放闲置引用。
  现由同一入口登记翻译、预热和模型探测进程，退出时阻止新启动，等待已获准的启动完成。
- 取消会清空传输层的进程引用。进程池弱引用底层 Process，退出时统一发信号并共享等待期限，
  避免按请求数累加超时。若取消发生在取得 PID 前，启动返回后补做清理。
- Debug 和 Release 均开启 NSSupportsSuddenTermination。仅在 willTerminate 通知中清理仍可能漏掉进程。
  通过 NSRunningApplication.terminate 退出 Debug 应用时，曾测得翻译进程比应用晚退出约 3.5 秒。
  仅在 Claude 进程生命周期内禁用快速终止，保护对象由进程终止回调持有。
- 发送大段文本时，取消可能先于序列化完成。发送失败时优先检查任务取消，避免将 notRunning 报为 API 错误。

### 验证

- 仓库外使用忽略 SIGTERM 的子进程，对照验证退出后 PID 消失及发送期间取消返回 CancellationError。
- 90 次启动取消测试中有 76 次命中已获得 PID 且启动返回前取消的路径，抛错时子进程均已停止。
- 用 kqueue 观察真实翻译进程和 Debug 应用的退出顺序，启用保护后确认子进程先退出。
