## 2026-12-25 | 任务：区分人工接手、自动等待与禁止操作

- **Links:** [Issue #771](https://github.com/tisfeng/Easydict/issues/771)、
  [12-19 分诊](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-12/2026-12-19-maintainer-intake.md)、
  [12-20 人工输入](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-12/2026-12-20-agent-decisions.md)、
  [12-25 写入对账](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-12/2026-12-25-inbox-simplification.md)、
  [12-25 手动派工](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-12/2026-12-25-inbox-trigger-policy.md)、
  [12-25 分诊重构](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-12/2026-12-25-maintainer-inbox-refactor.md)
- **Context:** `Codex / GPT-6 / macOS 27.2.1 / Xcode 27.3`

### 目标

自动审查达到阈值后，明确派工也曾在第一条行内回复前被阻止。与此同时，过期授权不能随新反馈继续生效。

### 关键决策与变更

- 按原文和身份识别人工输入，保留输入快照。普通讨论不自动视为接手，内容变化后重新评估。
- 自动队列等待与明确禁止分开判断。手动授权只随可信调用传递，按入口、编号和动作核对，预览不能跨来源复用。
- 按投递确认处理范围，完整轮仍需扫描。延迟界面验收时保留场景，不提前邀审。
- 标签只写差量，每步回读。中断先核对现状，保留已完成的远端回执，再计算剩余动作。

### 验证

同一投稿对照手动、自动和事件来源。用内存中的台账副本核查分类，覆盖暂停、撤权、跨来源重放、部分成功和回滚。
没有为验证在 GitHub 创建测试事件。
