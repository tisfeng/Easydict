## 2026-12-25 | 任务：精简 maintainer-inbox 过度防御机制并重构为双对话架构

- **Links:** None（本地 `inbox_skill_refactor` 分支，待合入 `dev` 后部署）
- **Context:** `Antigravity / Swarm / macOS`

### 目标

清理 `maintainer-inbox` 积累的过度防御性校验与多层状态机，退役独立的 03:00/15:00 定时主巡查（从 3 对话精简为「Webhook 自动维护 + 22:00 独立晚报」双对话架构），修复监听器 10 分钟高频唤醒风暴，并将 15 篇防御式文档合并为 7 篇正向工作流指南。

### 关键决策与变更

- **保留核心安全红线**：维持 `no bot` / `manualHold` 硬保护、`daily` 严格只读、`easydict-bot` 身份与幂等标记、外部 PR 无凭证隔离、`merge_gate` 与防提前关单（`merge-before`/`merge-after`）、以及 `conflict` 分支保护（`.github/`、`.agents/`）和推前 CAS 校验。
- **拆除卡死与高摩擦机制**：
  - 将严格全快照版本校验放宽为 `discussion_version` 语义匹配，移除多步强制解释/评估仪式与永久单次 `@tisfeng` 锁死（改为同日同版本去重）。
  - 为 `patrol` 锁与 `heavy` 任务槽增加 TTL 自动过期及显式 `reset` / `force-release`，支持从 `bind` 态取消；将 `owner-review`/`human-review` 降级为提示标志，允许 `manual` 触发默认全天 `normal` 模式并在本地解除 `hold`。
  - 精简 UI 验证微状态机为 `ui-pending` / `ui-done` / `ui-clear`；移除 `refactorPatrol`、`closure_check` 4 步仪式及历史 `introductions` 补录；简化 `conflict` 为标准 Git 合并校验，并允许非界面主动修复在静默时段执行。
- **双对话架构与唤醒治理**：由 `webhook_listener` 独立按 `relay.json` 授权调度事件、退避重试与每日一次晚报前完整扫描，修复空转导致的 10 分钟唤醒风暴，并在复核中补齐 `PATROL_TTL` 过期判定以防巡查崩溃后监听器永久阻塞。
- **跨技能兼容与文档收敛**：在 `direction` 中保留 `releaseVersion` 并在 `issue_refs` 中保持 `<details>` 提取兼容 `release-easydict`；保持 `agent-debug-app` 桌面 UI 队列与信任矩阵对齐 `docs/agents/build-and-test.md`。15 篇文档精简合并为 7 篇（总行数由 719 降至 340，禁止性语句占比由 19.1% 降至 3.5%）。

### 验证

- `maintainer-inbox` 单元测试全通过（145/145 OK）；`release-easydict` 单元测试全通过（27/27 OK）。
- `agent-preflight.py` 静态预检全通过（含 Markdown 相对链接与锚点校验、Python 语法、空白/冲突检查）。
- 独立只读 Review 核验全部安全红线无回退，发现并修复 `webhook_listener` 未校验 `PATROL_TTL` 的中危问题。

### 后续

- 按 `SKILL.md` 合入本地 `dev` 后执行 `deploy.py` 与 `health.py` 完成监听副本同步、晚报树 ID 更新与生效核验。
