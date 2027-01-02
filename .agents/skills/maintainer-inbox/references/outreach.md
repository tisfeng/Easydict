# Easydict 自动回复

自动维护按帖合并进展。只有需要补充信息、实质结论改变、明确交付或必须告知的状态变化才公开回复。能原地更新评审表就复用，保留必要的关联通知、线程回复和发布说明。普通确认、等待、排队、CI 通过或重复事件不单独发言。

说明用户能观察到的变化，区分本地修复、已推送、已合并和已发布。比如“我们在本地修复了关闭按钮遮住译文的问题。窄窗口下已验证，改动还没推送。”只写已核实的结果。

所有自动评论仅从可信本地 `dev` 运行本技能入口，统一使用私有 GitHub App `easydict-bot`（配置保存在 `~/Library/Application Support/Easydict-Maintainer` 下的 `easydict-bot.id` 与权限 600 的 `easydict-bot.pem`，可用 `python3 -B scripts/check_bot.py` 校验权限）。普通主讨论首次实质回复由 `preview` 自动附带身份说明与人工介入方式，无需手动拼接或补录历史介绍。

- 日常维护评论走 `preview` / `apply`；新建 Issue/PR、标签、关闭、合并与 Release 发布沿用原维护者权限；人工直接发言保持原流程。
- 写前先核对最新讨论、人工协调状态与 `no bot` 保护；若遇网络中断或结果不明，先查 `flow status` 的 `outreachPending` 并对照远端评论，匹配则复用，不重复投递。

## 发布

按 [发布跟进契约](../../release-easydict/references/issue-followup.md) 在发布确认后立即调用：

- 仅按原计划通知关联 Issue（含已关闭）与已合并 PR（PR 只致谢不改状态）；仅确认包含在目标版本且无新回归反馈的完成态 Issue，在确认通知、标签与活动后关闭。
- 仅已合并 PR 的版本通知可在等待界面验证时发送，保留标签和待验证记录。普通评论、Issue 和未合并 PR 仍按原规则检查，人工保护与在途操作检查照常生效。
- 发布关单前复核最新反馈并在 `direction` 中记录与发布版本一致的 `releaseVersion`；若新反馈表明未解决，改判 `not_resolved` 并保持开放。

## 合并致谢

手动和自动合并后先执行 [merge-after](pr-workflow.md#防止提前关单)。核对实际合入的贡献、原文和 GitHub 返回的署名信息，缺失或错配则保留待办，私下报告，禁止声称已署名。保护、查重和已关闭 Issue 的权限不变。

1. 将 PR 和获准回复且确实解决的 Issue 一起起草。除必要的合并状态外不重复内容，省略内部验证过程。
   - PR 告知已合并及目标分支，感谢外部真人作者的具体贡献，有实质调整时简述。没有 Issue 要回复时补充实际发布或生效安排。自己的 PR 和依赖更新简述结果即可。
   - 每个 Issue 用 Markdown 直链 PR，说明本帖对应的效果、必要用法及发布安排。未发布的开放帖说明发布后关闭。
2. 每人仅在一帖点名致谢并用普通文本 @ 一次。作者在 PR，已核实的共同作者在主要贡献来源帖，来源不在本组时归 PR。说明采纳内容并用「共同作者」链接实际署名提交。普通反馈者按需集体致谢，不 @，不提机器人。旧帖已致谢的用户不再点名。
3. 向 `flow` 传 `{"op":"merge-after","number":123,"replies":{"123":"PR 正文","456":"Issue 正文"}}`。即使没有 Issue 也必须包含 PR。正文不含自动介绍和隐藏标记。人工核对语义去重，脚本检查提及分配、链接并保存摘要。改稿整组重验。
4. 重新查看原帖，复用已有的等价回复，只补遗漏。新发走 `preview` / `apply` 的 `comment`、`purpose:"result"`，已合并 PR 仅允许该合并提交预检过的正文。逐帖核对账号、正文、链接及状态，再提交 `fixed` 核实所有回复。失败时先检查哪些操作已成功，保留已发原文和提及分配。历史合并不批量补发。

PR 示例

> 已合并到 `dev`，感谢 @carol 实现常用语言置顶！

Issue 示例

> [PR #123](https://github.com/tisfeng/Easydict/pull/123) 已合并。下一版可在「常用语言」中拖动排序，发布后会关闭此帖。感谢 @alice 提出置顶建议，已将你列为[共同作者](https://github.com/tisfeng/Easydict/commit/COMMIT_SHA)。

## 修复 PR 关联通知

维护收件箱交付修复 PR 时，手动及自动任务均须跟进所处理的 Issue。按 [submit-pr 关联核对](../../submit-pr/references/workflow.md#关联-issue-跟进) 核实开放 PR、最新 `head` 和同仓直接关联。原帖已有维护者或 Bot 等价说明时复用，其他关联帖沿用原授权范围。

- **自动任务或复用已有 PR**：保留原触发来源，走日常维护 `preview` / `apply`（`op:"comment"`、`purpose:"result"`），正文直链相关 PR，说明验证结果和下一步，再次确认。不要调用仅限手动新建的 `linked`。
- **手动新建 PR**：对已授权的直接关联 Issue（可含已关闭 Issue），使用下方 `linked` 入口。

从本技能目录将 JSON 通过 stdin 传给 `python3 scripts/outreach.py linked` 获取预览，核对后附 `approved` token 执行并核对结果（不改状态）：

```json
{"pr":123,"issue":100,"head":"远端完整提交 SHA","body":"关联 [PR #123](https://github.com/tisfeng/Easydict/pull/123)，已完成相关测试，等待评审。"}
```

## 审查线程处理

1. 已有 PR 推送并确认远端 `head` 后、手动审查或巡查复审作者更新时，按 [取证流程](../../review-pr/references/evidence-workflow.md) 执行 `collect`，检查全部开放线程（含过时线程）。只读任务仅报告不写入。
2. 主会话按 [线程规则](../../review-pr/references/thread-resolution.md) 结合最新远端代码与验证证据逐条判定：仅确认 `fixed` 或 `not_applicable` 且无未答追问时列入解决计划。保护禁令与未核清的在途操作始终保留待办。自动维护还需遵守暂停与整个 PR 的 UI 等待。
   - 手动处理时由执行者逐条在 decision 中填写 `uiRequired`。无关 UI 的线程填 `false` 并在原有 `evidence` 中说明依据；依赖 UI 的线程填 `true` 并提供当前 head 的 `uiVerification`。缺少实测时只暂留该条，其余照常处理。不为解决线程取消、完成或清空整个 PR 的 UI 任务。
3. 按原评论的触发条件和当前需求逐条判定，不能仅凭过期标记关闭。明确哪些要求已取消、哪些已修复、哪些仍成立。能直接补验的先验证。独立的新问题另行记录，不追加为原问题的关闭条件。重复意见链接主线程，确认完全重复、无独立问题和未答追问时按 `not_applicable` 处理。
   - 已解决与待处理分开建计划。从可信 `dev` 本技能目录运行 `python3 scripts/thread_reply.py --plan PLAN --allow-reply --allow-resolve`，由 `easydict-bot` 在原线程简述修复或废弃依据、提交与验证边界后解决。禁止使用通用 `apply-threads`。
   - 仍开放且有实质进展或新的阻塞原因时，使用相同证据字段，`assessment` 填 `partial`、`pending_verification` 或 `open`，仅运行 `python3 scripts/thread_reply.py --plan PLAN --allow-reply`。在原线程说明剩余影响、缺少的验证或下一步，不解决线程。先查原文和已有回复，结论未变不重复发言，不因提交号变化重复提醒。只读、未获授权或被保护规则阻止时只在交付中逐条说明。
4. 核实回复作者、链接、`isResolved` 与 `resolvedBy`；无论有无写入均执行 `refresh` 核对新增活动，报告初始、回复、解决、剩余数量及合并阻塞。
