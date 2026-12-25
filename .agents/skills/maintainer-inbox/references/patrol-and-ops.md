# 自动维护、协调、邮件与运维

本技能采用**双对话架构**（不再设置独立的 03:00 / 15:00 定时主巡查任务）：

1. **Webhook 自动维护对话**（`EASYDICT_MAINTENANCE_TRIGGER=webhook`）：由本机监听器按 `relay.json` 独立授权唤醒，处理 GitHub 实时事件、到期队列（含指数退避重试）以及每日一次在普通时段（22:00 晚报前）执行的完整扫描。
2. **独立晚报对话**（`EASYDICT_MAINTENANCE_TRIGGER=daily`）：每日 22:00 运行，严格只读本地状态并输出晚报。

## 静默时段

自动任务（`webhook` / `auto`）全天遵守[无人值守无弹窗要求](../SKILL.md#硬性红线)，另按上海时间限制桌面操作；`manual` 触发全天为 `normal` 模式：

- **普通模式（`normal`）**：周一至周五 `[03:00, 19:00)`，周六至周日 `[03:00, 09:00)`。
- **静默模式（`quiet`）**：其余时段。静默模式**仅阻止**会打扰前台的桌面/UI/应用启动操作（Xcode、运行应用、模拟器、Computer Use、截屏、剪贴板/键鼠）；**不阻止**只读查询（`status`/`queue`/`cleanup`）、代码分析、轻量检查、GitHub 维护或非界面主动修复（`uiRequired:false`）。需界面验证的项用 `ui-pending` 登记，待普通时段推进。

## 自动维护流程

1. **领取与同步**：
   - 运行 `flow` `{"op":"begin","fullAfter":7200}`（附监听器传入的 `wake`；需完整扫描加 `full:true`）。若前轮异常卡死，确认无活跃进程后可用 `{"op":"reset"}` 释放锁。
   - 读取 `flow status`，恢复在途任务、`creditPending`、`pendingMergeChecks` 与失败邮件。轻量轮按事件编号与待办编号执行 `sync --numbers …`；每日完整扫描另执行 `{"op":"scan","id":"本轮 id"}`（`dev` 推送亦触发完整扫描以刷新所有开放 PR 分支状态）。
2. **逐项推进**：
   - 先核实[人工意见与协调](#人工意见与协调)及 [PR 准入](pr-workflow.md#1-pr-准入邀请制)。
   - 按 [Issue 流程](issues.md) 处理质量队列、待关闭宽限与 `backlogBatch` 历史分诊。
   - 按 [PR 流程](pr-workflow.md) 处理分支更新、冲突修复、主动修复、独立复审、审查线程（见 [outreach.md](outreach.md#审查线程处理)）、技术邀审与低风险合并。
   - 按[发布跟进](#发布跟进)核对已合并 PR 与 `fixed in next release` 状态，并按[邮件补漏](#gmail-邮件补漏)同步 Gmail。
3. **收尾与台账**：
   - 确认状态与回执后调用 `flow` `{"op":"end","id":"本轮 id","completed":true,"handled":[…]}`（仅全部处理完毕传 `true`，失败传 `false`）；事件批次完成后监听器才向中转确认 `/ack`。
   - 完整扫描期间按需原子更新本地台账供晚报汇总。

## 人工意见与协调

- **提示型人工复核标志**：`owner-review` / `human-review` 为提示信号（提醒阅读最新原文与上下文），不再硬性卡死日常推进。
- **协调记录（`flow direction`）**：支持简洁动作 `ack`（已评估/常规意见，兼容 `assessed`）、`hold`（暂停或人工介入，兼容 `human-hold`/`paused`/`taken-over`）、`release`（解除等待），以及 `accepted`（明确同意实现）。为兼容 `release-easydict`，发布关闭前继续在 `direction` 中保留 `releaseVersion` 字段。
  - 自动任务解除已有 `hold` 需依据维护者的新评论；**`manual` 触发可直接在本地解除 `hold`**。
- **PR 自动审查（Codex Bot）**：开放非草稿目标 `dev` 的 PR 等待当前 `head` 的 Codex 审查结果（满 10 分钟加辅助标签 `awaiting Codex review`，完成即撤标；超过 30 分钟或失败由 Agent 接手完整审查）。
- **人工评审（`manual review`）**：命中 `manual review` 标签、累计提交 ≥50、AI 审查覆盖 ≥10 个提交或 ≥30 条独立行内意见，或维护者明确接手（`owner-takeover`）时，自动维护停止常规推进，仅保留冲突标记同步、机械冲突与晚报只读汇总。手动指定任务按用户指令执行。
- **人工介入分级**：紧急、高风险、安全隐私、不可逆操作或无法自行恢复的阻塞，立即在绑定对话私下汇报维护者（不公开敏感细节）；普通且仅维护者可决定的问题在主讨论由 `easydict-bot` 提问一次并汇入晚报。

## 发布跟进

- 合并后核对实际进入 `dev` 的提交、关联 Issue 与最新稳定版：仅完整修复且稳定版尚未包含时，先在原帖说明已完成内容、关联 PR 与下版计划并提醒保持开放，再标 `fixed in next release`（`decide` 记 `release`）。
- 正式版发布后的版本通知与关闭由 [release-easydict](../../release-easydict/references/issue-followup.md) 统一编排并调用 [outreach.md](outreach.md) 执行；收件箱只做对账与遗漏提示，不并行补发。

## Gmail 邮件补漏

用于兜底晚于 GitHub Webhook 到达的邮件通知（使用维护者指定的 Primary 账号，账号不符或不可用时停止邮件操作）：

1. 轻量轮用 `mail-window`，完整轮用 `mail-window --full` 获取 `query` 与 `through`，按 `before:<through>` 分页搜全后以 JSON 数组传给 `mail-sync --through <through>`（不持久化正文，分页不全不提交游标）。
2. 逐封核对 `status.mail`：已完成处理、重复或确认属于 `github-actions[bot]` 翻译通知的，传 `flow` `{"op":"mail","number":123,"ids":["abc"],"status":"processed","reason":"…"}`；待人工决策留 `manual`。
3. 仅对 `processed` 中的精确单封消息移除 `UNREAD` 标签，回读确认后再将本地状态改为 `read`（不整线程标读、不发邮件）。

## 独立晚报

每日 22:00 以 `EASYDICT_MAINTENANCE_TRIGGER=daily` 运行，严格只读本地状态：

1. 读取 `flow` `{"op":"digest"}`、`status`、`list --queue`、`list --daily`、`list --all`；若当天（北京时间）已 `reported` 则跳过。
2. 汇总当日 Bot 已验证成果（去除预览、观察项与人工操作）、冲突积压与分类覆盖率、`autoClosedPRs` 邀请制关闭摘要、已修复待发布列表及任何未完成缺口。
3. 从待决人工项中按风险与影响精选最多 **3 项**需维护者亲自处理的事项（首项附证据、取舍与推荐；无待办时明确说明）。
4. 原子写入 `daily/YYYY-MM-DD.md` 后调用 `flow` `{"op":"reported","autoClosedReceipts":[…]}` 收尾。

## Webhook 与例行部署运维

- **中转与监听**：低权限环境运行 `scripts/webhook_relay.py`（`webhook_relay:application`，独立 `HOOK_SECRET` 与 `PULL_TOKEN`）；Mac 登录代理以 Python 3.11+ 运行已审查的受管副本 `webhook_listener.py`（依赖清单见 `scripts/webhook_listener.py` 的 `LISTENER_FILES`），配置保存在受限的 `relay.json`（含 `endpoint`、`token`、`cli`、`enabled`、事件会话 `thread` 及可选 `dailyAutomation`/`dailyThread`，不再绑定定时主巡查 `automation.toml`）。
- **只读诊断**：运行 `python3 -B scripts/health.py` 检查任务绑定、监听进程、副本摘要与 SQLite 快照，运行 `python3 -B scripts/check_bot.py` 联网校验 `easydict-bot` App 权限。
- **合入本地 `dev` 后部署**：在干净的本地 `dev` 技能目录运行 `python3 -B scripts/deploy.py <完整提交 SHA> --apply`（仅在有差异时同步受管文件并重启监听器）；若晚报提示词中的 `maintainer-inbox dev tree = <树 ID>` 有变化，通过 `automation_update` 原位同步并回读；确认新双对话监听器正常运行后，暂停/停用旧版 03:00/15:00 定时主巡查（保留历史对话）；最后重跑不带 `--apply` 的 `deploy.py` 与 `health.py` 确认 `eventBound`、`running`、`loaded`、`drift` 为空且 `legacyScheduledActive: []`。
