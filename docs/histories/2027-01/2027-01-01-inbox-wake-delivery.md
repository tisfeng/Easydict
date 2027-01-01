## 2027-01-01 | 任务：区分 Webhook 消息入队和实际领取

- **Links:** [原监听器](https://github.com/tisfeng/Easydict/blob/becf6650c2ae31c9ab630dbf0524918717b5d4dd/.agents/skills/maintainer-inbox/scripts/webhook_listener.py)
- **Context:** `Codex / GPT-6 / macOS 27.3.1 / Xcode 27.3`

### 目标

定位本地 Webhook 唤醒等待 76 分钟和同批重复派发的原因。

### 关键决策与变更

- 上海时间 12:30:51 记录派发，桌面日志 13:47:28 才恢复对话。
  13:47:37 再次派发，13:47:56 首轮才领取。两次消息携带同一 wake。
- 主机重启前的 daemon PID 已失效，诊断时控制 socket 不存在。
  旧脚本丢弃 stderr，无法恢复首次命令的原始警告。
- 派发前检查本机 daemon，缺失时启动。对已入队消息只尝试恢复，不重复提交。
  观察出队与最近一轮启动时间，给领取留出有限等待时间。
- 仅靠独立 app-server 返回的轮次状态判断活跃会误判。实测桌面仍在执行时，
  独立进程已返回 interrupted，因此以领取记录和启动时间为准。

### 验证

- Codex CLI 0.180.0 在无 daemon 的隔离环境下，queue --resume 返回 0，
  同时明确警告消息已入队但无法恢复对话。
- 临时 Unix socket 上的真实 app-server 恢复原队列，消息数由 1 变为 0，有新轮次启动时间。
- 回归覆盖领取间隙与混合 CI 摘要。未在真实维护会话强制中断工作或模拟重启。
