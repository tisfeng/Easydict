## 2026-12-04 | 任务：加固维护收件箱技能

**Links:** [执行计划](../../exec-plans/completed/2026-12/2026-12-04-harden-maintainer-inbox.md)

### 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Unknown`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

根据交叉审查达成共识的 17 项改进，按 P1→P2→P3 加固 `maintainer-inbox`（账号屏蔽改人工一步确认，Issue `close` 仅保留 `completed` 和 `not_planned`）。

### 变更

- 加固 `.agents/skills/maintainer-inbox/scripts/inbox.py`：修复精确 `NOT_FOUND` 标记 `GONE` 并作废 `pending` 批准、新增 `sync --numbers`/`--full` 与自动刷新已关闭 `evidence.members`、`list --queue`/`--states` 与已关闭 `shown`/`inflight`/`pending_manual` 跨轮恢复、统一正整数编号校验、通过 `gh api --include` 外层 HTTP 状态行识别确定 4xx 拒绝并解锁重试、`label` 预览规范化、Issue `close` `state_reason`（`completed`/`not_planned`）及 `MERGED` 防护、评论恢复回执 `url`、`group` 空名删键、`chat` `migrate-primary`/`unbind` 显式校验与角色互斥。
- 更新 `.agents/skills/maintainer-inbox/SKILL.md`、`references/triage.md`、`references/chats.md` 与 `docs/agents/skills.md`：拉黑改为人工一步确认并标明 `pending_manual` 恢复与当轮预授权边界，补齐非桌面宿主降级说明、最小 stdin JSON 样例及专属技能登记。
- 沉淀 3 项核心防线常驻测试 `.agents/skills/maintainer-inbox/tests/test_inbox.py`（写入安全与回执恢复、`GONE` 同步与旧批准作废、角色互斥与 `flock` 并发去重）。

### 设计意图

坚守严格共享 `version`、主对话唯一性、结果不明禁止自动重试三条核心防线；在避免扩大默认 `gh` 权限与破坏去重的前提下，用结构化状态码解析、统一编号校验和常驻测试消除队列卡死与误解锁风险。

### 验证

- `python3 -m py_compile .agents/skills/maintainer-inbox/scripts/inbox.py`：通过
- `python3 -m unittest discover -s .agents/skills/maintainer-inbox/tests -v`：3/3 核心防线用例通过（包含磁盘 SQLite 多进程 `flock` 并发测试；早期 13 项扩展验收测试已精简移除）
- `git diff --check` 与 CLI `--help`/`list --help`/`sync --help`：通过
- Codex 只读复核：经两轮复核关闭全部 P1/P2 finding 后最终通过（未执行真实 GitHub 写入与桌面多对话 API）

### 受影响文件

- `.agents/skills/maintainer-inbox/SKILL.md`
- `.agents/skills/maintainer-inbox/references/chats.md`
- `.agents/skills/maintainer-inbox/references/triage.md`
- `.agents/skills/maintainer-inbox/scripts/inbox.py`
- `.agents/skills/maintainer-inbox/tests/test_inbox.py`
- `docs/agents/skills.md`
- `docs/exec-plans/completed/2026-12/2026-12-04-harden-maintainer-inbox.md`
- `docs/histories/2026-12/2026-12-04-harden-maintainer-inbox.md`

### 后续事项

- 实际使用一次 `sync` 与 `list --queue` 验证本机已有 SQLite 历史索引兼容表现。
