# 加固维护收件箱技能

- 状态：completed
- 创建日期：2026-12-04
- 负责人：Antigravity
- 关联 Issue/PR：none

## 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Unknown`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

## 背景

`maintainer-inbox` 在首版落地后经过双审与交叉审查，发现 `inbox.py` 在失联编号处理、周内旧缓存死循环、已关闭事项待办恢复、`evidence.members` 校验、服务端确定拒绝解锁、标签大小写规范化、Issue `state_reason`、评论回执恢复、`chat` 维护者显式迁移/解绑与 `list` 过滤上存在缺陷或缺口；同时需要把账号级拉黑改为人工一步确认、`close` 仅保留 `completed`/`not_planned`、补齐跨宿主提示、更新 `docs/agents/skills.md` 并沉淀常驻测试。

## 目标与范围

- 目标结果：按 P1→P2→P3 落地全部已确认改进，保留严格共享 `version`、主对话唯一性、结果不明禁止自动重试三条不变量。
- 允许修改路径：`.agents/skills/maintainer-inbox/`、`docs/agents/skills.md`、本计划与关联 history。
- 同任务 history：`docs/histories/2026-12/2026-12-04-harden-maintainer-inbox.md`
- 用户限制：账号屏蔽（#5）用人工一步确认；Issue `close`（#12）只保留 `completed` 和 `not_planned`；按 P1→P2→P3 修改；不修改 `/Users/isfeng/Code/GitHub/Easydict`，不 push。
- 非目标：不修改应用源码，不扩大 `gh` token 权限，不执行真实 GitHub 写操作。
- 验收标准：通过 `py_compile`、CLI `--help` 检查与常驻 `unittest` 套件，本地自审与 Codex 复核无遗留问题并完成本地提交。

## 工作计划

1. 对齐工作树到 `dev` (`4da2992a6`) 并创建计划。
2. 修改 `.agents/skills/maintainer-inbox/scripts/inbox.py` 落实 P1/P2 代码修复。
3. 更新 `SKILL.md`、`references/triage.md`、`references/chats.md` 与 `docs/agents/skills.md`。
4. 编写 `.agents/skills/maintainer-inbox/tests/test_inbox.py` 常驻单元测试与多进程并发测试。
5. 运行验证、完成与 Codex 的多轮复核修复、归档计划、写 history 并创建本地提交。

## 风险与决策

- 保留共享严格 `version` 指纹，预览时保存字段摘要与非机器人评论摘要以准确报告拒绝原因，并提供 `sync --numbers` 入口。
- 账号屏蔽改为人工一步确认，不引入自动化 `PUT /user/blocks`，允许先关闭时通过 `pending_manual: true` 保留跨轮恢复。
- 仅对 `gh api --include` 外层 HTTP 状态行确认为 4xx 的明确拒绝自动清除 `inflight` 并记为 `failed`，同时允许重新预览生成新尝试 token；超时、5xx 或状态未知继续保留 `uncertain` 占位。

## 进度

- [x] 对齐工作树并创建执行计划
- [x] 实现 `inbox.py` P1/P2 修复及 Codex 两轮审查反馈修复
- [x] 更新技能文档与 `docs/agents/skills.md`
- [x] 沉淀 3 项核心防线常驻测试（写入安全与回执恢复、`GONE` 同步与批准作废、角色互斥与 `flock` 并发）
- [x] 验证、Codex 最终只读复核、归档与提交

## 验证

- `python3 -m py_compile .agents/skills/maintainer-inbox/scripts/inbox.py`：通过。
- `python3 -m unittest discover -s .agents/skills/maintainer-inbox/tests -v`：3/3 全部通过（聚焦写入安全与恢复、`GONE` 同步与批准作废、角色互斥与磁盘 SQLite 多进程 `flock` 并发；其余一次性验收测试已按精简原则删除）。
- `git diff --check`：通过。
- CLI `--help` / `list --help` / `sync --help`：通过。
- Codex（`gpt-6.2-sol`）多轮交叉审查与最终只读复核：全部 finding 已关闭，无剩余 P0/P1/P2 阻塞项。
- 限制：未执行真实 GitHub 写操作和桌面端多对话 API 调用。

## 完成条件

- 全部 P1/P2/P3 修改完成，常驻测试与静态检查全绿，Codex 最终复核通过，plan 归档、history 落地并完成本地提交。
