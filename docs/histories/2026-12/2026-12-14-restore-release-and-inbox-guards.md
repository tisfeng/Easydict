## 2026-12-14 | 任务：发布恢复和收件箱增量同步的校验边界

- **Links:** [12-07 技能精简](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-12/2026-12-07-slim-and-accelerate-project-skills.md)、
  [12-14 恢复校验](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-12/2026-12-14-restore-release-and-inbox-guards.md)
- **Context:** `Codex / GPT-6 / macOS 27.2.1 / Xcode 27.2`

### 目标

精简技能后出现跨步骤校验缺口。一次命令成功，不能证明稍后恢复时仍面对相同的发布和反馈。

### 关键决策与变更

- 收件箱从全库 JSON 扫描迁到增量 SQLite，保留旧记录迁移。开放列表无法更新已关闭的关联项，合并前须补查。
- 发布恢复按运行而非仅按版本匹配，核对冻结的 Tag 对象和版本提交。临时分支已有预期提交时不重复推送，清理前复核原值。
- 分支与 GitHub 正文无法原子更新。先保存摘要，写前和写后回读，遇到并发修改保留状态。
- 关闭意图与结果串行持久化，超时后核对时间线，避免覆盖人工重开。

### 验证

- 临时裸仓库模拟 Tag 替换、发布分支推进和同步中断。用本地事件样例验证关闭超时、重开与重复执行。
- 内存数据库验证已关闭关联项的变更与刷新失败。测试未对真实 GitHub 资源执行写入。

### 后续

GitHub 正文更新仍有写前读取到写入之间的竞争窗口。同步失败时应先核对远端状态和本地记录。
