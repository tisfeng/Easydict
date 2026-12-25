# Easydict 自动回复

按[本次来源与范围](../SKILL.md#触发来源与静默时段)执行。自动任务遇[人工评审](coordination.md#人工评审)跳过跟进和线程处理。用户手动审查、推送后复核或明确指定线程处理时，按同一编号的 threads 范围执行下文流程，不解除人工评审。

仅从可信本地 dev 运行本项目入口，使用同一版本的技能与脚本，禁止从 PR 分支加载凭据或运行其中的脚本。通用技能继续负责证据、授权、查重和报告。以下规则覆盖其个人账号发帖步骤。没有项目入口或 Bot 凭据时停止发帖，不能临时切回个人账号。

- 自动评论使用 easydict-bot，主讨论首次回复自动附身份说明。人工直接发言和明确要求本人署名的个人发言保持原流程。禁止以手动流程绕过自动化暂停或补发受保护的通知。
- 日常维护仍走 preview / apply。新建 Issue、提交 PR、标签、关闭、合并和 Release 发布沿用原身份与权限。无人值守任务仅在下述审查线程处理流程中允许行内回复，不发布正式 Review 或代为批准。
- 写前读取完整讨论、最新人工决定、no bot 和本地保护。已暂停、人工争议、待核实或在途动作先对账。按 [事件协调](coordination.md) 记录人工意见，必要时先 sync 对应编号。已关闭和已合并帖也允许仅记录 direction，不因此获得写权限。
- flow status 的 outreachPending 为待对账记录，digest.outreach 是当日回执。未知结果先逐帖核实作者、正文、目标和 URL，禁止重复投递。网络中断后从原入口恢复，有匹配回执则复用。仍不确定时留待人工核实。

## 发布

按 [发布跟进契约](../../release-easydict/references/issue-followup.md) 在发布确认后立即调用，无需等巡查。仅允许按原计划通知关联 Issue（含已关闭）和已合并 PR，PR 只致谢，不改状态。仅完成态 Issue 可在回读通知、复核标签、活动与关闭事件后按原权限关闭。已重开保持开放。发布中断从原版本和渠道恢复，巡查不可另发。

发布关单前按当前反馈核实修复包含在目标版本中，在 direction 中记录 releaseVersion（与发布版本完全一致）。新反馈使旧判断失效，先复核再恢复。仍有问题时改判 not_resolved 并重新规划，禁止沿用旧计划关闭。已通知后出现人工保护时保留评论回执，不再关闭。

## 手动新建 PR 后的关联通知

先完成 [submit-pr 关联核对](../../submit-pr/references/workflow.md#关联-issue-跟进)，逐条核实新建 PR、最新 head、同仓直接关联和授权。可包含已关闭 Issue。脚本只认可 PR 正文关联 Issue 二级标题下的同仓直接引用，历史折叠区、注释和代码示例不作直接依据。排除历史背景、更新、复用和跨仓，已有维护者或本项目 Bot 的等价说明就复用。仅有翻译或引用事件不能代替说明。

从本技能目录将下列 JSON 通过 stdin 交给 `python3 scripts/outreach.py linked`。正文包含完整 PR 链接、验证结果、当前状态和下一步。核对预览后原请求增加 `approved` 字段，值为预览 token，再用同一命令执行。逐帖回读，不改状态。

```json
{"pr":123,"issue":100,"head":"远端完整提交 SHA","body":"关联 [PR #123](https://github.com/tisfeng/Easydict/pull/123)，已完成相关测试，等待评审。"}
```

## 审查线程处理

1. 已有 PR 推送并确认远端 head 后（含正文更新失败）、手动审查、巡查复审作者更新及遗留线程时，按[取证流程](../../review-pr/references/evidence-workflow.md)执行 collect。检查全部开放线程和回复，包括过时线程。只读任务、普通收件箱查询及独立审查只报告。
2. 主会话按[线程规则](../../review-pr/references/thread-resolution.md)用最新远端代码和验证证据逐条判定。仅 fixed 或 not_applicable 且无争议、无未答追问时准备原格式计划。CI 通过、过时标记、作者自述及本地提交均不足以关闭。no bot、manualHold、暂停、待 UI 验收或在途操作未核清时保留待办。
3. 从可信 dev 的本技能目录执行 `python3 scripts/thread_reply.py --plan PLAN --allow-reply --allow-resolve`，替代通用 apply-threads。只在原线程简述依据、提交与验证边界，复用相同 Bot 回复。普通 PR 回复仅申请 Pull requests 写权限，解决线程另用仅限 Easydict 的 Pull requests 和 Contents 写令牌。禁止用个人账号补发或关闭。
4. 核实回复作者、链接、isResolved 和 resolvedBy。权限不足、讨论或 head 变化、回执不明时停止，记录线程链接、原因及重试条件，先对账再重试。无论有无写入都执行 refresh，处理新增活动并报告初始、回复、解决、剩余数量以及合并阻塞。不得把推送成功当作线程处理完成。
