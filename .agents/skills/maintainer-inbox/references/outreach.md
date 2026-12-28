# Easydict 自动回复

所有自动评论仅从可信本地 `dev` 运行本技能入口，统一使用私有 GitHub App `easydict-bot`（配置保存在 `~/Library/Application Support/Easydict-Maintainer` 下的 `easydict-bot.id` 与权限 600 的 `easydict-bot.pem`，可用 `python3 -B scripts/check_bot.py` 校验权限）。普通主讨论首次实质回复由 `preview` 自动附带身份说明与人工介入方式，无需手动拼接或补录历史介绍。

- 日常维护评论走 `preview` / `apply`；新建 Issue/PR、标签、关闭、合并与 Release 发布沿用原维护者权限；人工直接发言保持原流程。
- 写前先核对最新讨论、人工协调状态与 `no bot` 保护；若遇网络中断或结果不明，先查 `flow status` 的 `outreachPending` 与远端评论对账，匹配则复用，不重复投递。

## 发布

按 [发布跟进契约](../../release-easydict/references/issue-followup.md) 在发布确认后立即调用：

- 仅按原计划通知关联 Issue（含已关闭）与已合并 PR（PR 只致谢不改状态）；仅确认包含在目标版本且无新回归反馈的完成态 Issue，在回读通知、标签与活动后关闭。
- 仅已合并 PR 的版本通知可在等待界面验证时发送，保留标签和待验证记录。普通评论、Issue 和未合并 PR 仍按原规则检查，人工保护与在途操作检查照常生效。
- 发布关单前复核最新反馈并在 `direction` 中记录与发布版本一致的 `releaseVersion`；若新反馈表明未解决，改判 `not_resolved` 并保持开放。

## 修复 PR 关联通知

维护收件箱交付修复 PR 时，手动及自动任务均须跟进所处理的 Issue。按 [submit-pr 关联核对](../../submit-pr/references/workflow.md#关联-issue-跟进) 核实开放 PR、最新 `head` 和同仓直接关联。原帖已有维护者或 Bot 等价说明时复用，其他关联帖沿用原授权范围。

- **自动任务或复用已有 PR**：保留原触发来源，走日常维护 `preview` / `apply`（`op:"comment"`、`purpose:"result"`），正文直链相关 PR，说明验证结果和下一步，回读确认。不要调用仅限手动新建的 `linked`。
- **手动新建 PR**：对已授权的直接关联 Issue（可含已关闭 Issue），使用下方 `linked` 入口。

从本技能目录将 JSON 通过 stdin 传给 `python3 scripts/outreach.py linked` 获取预览，核对后附 `approved` token 执行并回读（不改状态）：

```json
{"pr":123,"issue":100,"head":"远端完整提交 SHA","body":"关联 [PR #123](https://github.com/tisfeng/Easydict/pull/123)，已完成相关测试，等待评审。"}
```

## 审查线程处理

1. 已有 PR 推送并确认远端 `head` 后、手动审查或巡查复审作者更新时，按 [取证流程](../../review-pr/references/evidence-workflow.md) 执行 `collect`，检查全部开放线程（含过时线程）。只读任务仅报告不写入。
2. 主会话按 [线程规则](../../review-pr/references/thread-resolution.md) 结合最新远端代码与验证证据逐条判定：仅确认 `fixed` 或 `not_applicable` 且无未答追问时列入解决计划。保护禁令与未核清的在途操作始终保留待办。自动维护还需遵守暂停与整单 UI 等待。
   - 手动处理时由执行者逐条在 decision 中填写 `uiRequired`。无关 UI 的线程填 `false` 并在原有 `evidence` 中说明依据；依赖 UI 的线程填 `true` 并提供当前 head 的 `uiVerification`。缺少实测时只暂留该条，其余照常处理。不为解决线程取消、完成或清空整单 UI 任务。
3. 从可信 `dev` 本技能目录运行 `python3 scripts/thread_reply.py --plan PLAN --allow-reply --allow-resolve`（替代通用 `apply-threads`），在原线程简述依据、提交与验证边界，使用 `easydict-bot` 回复并解决线程。
4. 核实回复作者、链接、`isResolved` 与 `resolvedBy`；无论有无写入均执行 `refresh` 核对新增活动，报告初始、回复、解决、剩余数量及合并阻塞。
