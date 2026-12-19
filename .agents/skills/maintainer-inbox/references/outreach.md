# Easydict 自动回复

仅从可信本地 dev 运行本项目入口，使用同一版本的技能与脚本，禁止从 PR 分支加载凭据或运行其中的脚本。通用技能继续负责证据、授权、查重和报告。以下规则覆盖其个人账号发帖步骤。没有项目入口或 Bot 凭据时停止发帖，不能临时切回个人账号。

- 自动评论使用 easydict-bot，主讨论首次回复自动附身份说明。人工直接发言和明确要求本人署名的个人发言保持原流程。禁止以手动流程绕过自动化暂停或补发受保护的通知。
- 日常维护仍走 preview / apply。新建 Issue、提交 PR、标签、关闭、合并和 Release 发布沿用原身份与权限。无人值守任务只在主讨论回复，不进行行内回复、正式审查或代为批准。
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

## 手动审查行内回复

仅明确授权 review-pr 且允许回复与解决线程时，按[原线程规则](../../review-pr/references/thread-resolution.md)准备原格式计划。将原 apply-threads 写入命令替换为 `python3 scripts/thread_reply.py --plan PLAN --allow-reply --allow-resolve`。保留原有 collect、refresh 和最终报告，检查所有开放线程。只处理 fixed 或 not_applicable。Bot 发送行内依据，既有维护者权限仅用于解决已确认的线程。遇到提交或讨论漂移、权限不足或回执不明即停下复核。
