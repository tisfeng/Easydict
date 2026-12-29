## 2026-12-25 | 任务：维护事件、桌面任务与故障恢复

- **Links:** [12-13 定时巡查](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-12/2026-12-13-maintainer-inbox.md)、
  [12-16 实测队列](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-12/2026-12-16-inbox-patrol-ui-queue.md)、
  [12-16 事件中转](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-12/2026-12-16-inbox-webhook.md)、
  [12-19 事件合并](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-12/2026-12-19-inbox-coordination.md)、
  [12-22 调度分离](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-12/2026-12-22-maintenance-schedules.md)、
  [12-25 撤销定时主巡查](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-12/2026-12-25-maintainer-inbox-over-defense-refactor.md)
- **Context:** `Antigravity / Swarm / macOS`

### 目标

减少空转巡查，同时保留离线补漏、前台验证互斥和可追踪的投递结果。

### 关键决策与变更

- 早期按小时查邮件会延迟新反馈。改由中转验签并保存事件元数据，Mac 主动连接。按编号合并短时编辑，回执仍对应原始投递。
- 后台事件对话被守护进程持有时，桌面可读但无法恢复。12 月 22 日曾分离定时巡查和晚报对话，恢复调度。没有取得调度器内部原因码。
- 12 月 25 日撤掉独立定时主巡查，改由监听器驱动事件、退避重试和晚报前补扫。检查巡查锁过期，防止崩溃后永久阻塞。
- 桌面实测另行排队。队列命令退出、事件确认、实测完成和晚报交付分别核对。当前操作见[维护流程](../../../.agents/skills/maintainer-inbox/references/patrol-and-ops.md)。

### 验证

真实 ping 获得响应并由 Mac 确认，隔离测试覆盖重复投递、签名、批处理和未知标识回滚。
分离绑定时先恢复晚报，随后恢复巡查。12 月 25 日重构后收件箱 145 项、发布工具 27 项通过。这些证据不代表每个业务事件都已处理。
