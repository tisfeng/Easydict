# 事件与人工意见

巡查取得 begin.id 后对账在途任务，按 begin.codexDue 逐号 sync，再读 flow status。手动查询和独立晚报不启动巡查。所有入口（含邮件、全量、分支更新、晚报）都要遵守 settling 和人工保护。等待中的编号只入账，不回复、不改状态、不派工。到期再读 GitHub，已删除的内容不处理，修改以最新版本为准。保护、权限、时段和紧急风险规则始终优先。

## 人工反馈

先处理 directions 中 owner-review，再处理 human-review，按原文、作者身份、上下文和最新编辑逐条复核，含 review 和行内意见。历史库存分批复核。优先采用 tisfeng 最新有效明确结论，其他维护者意见结合项目职责核实。引用、翻译、建议、反问或关键词不构成授权。遇到请求人工介入，暂停争议操作，在绑定对话私下提醒一次，等待人工回应。撤回、编辑或新意见后重审，未解决的人工请求不可清除。

human-review 表示有待 Agent 判断的输入。先 sync，再用 flow 的 `{"op":"context","number":123}` 取 prior、signals 和 version，按链接读完整原文与前后文。区分技术讨论、明确请求人工、反馈未解决、同意、暂缓与接管。逐项核对是否值得做、方案是否合适、实现与验证是否充分。不得用关键词、正则或另一个 API 代判。优先当轮变化，历史按原巡查预算分批处理，单纯补录不对外发言。

用 flow 记录判断，例如
```json
{"op":"direction","number":123,"version":"最新版本","action":"accepted","intent":"同意实现","responsible":"bot","source":"原评论链接","reason":"明确同意支持此功能","next":"核对已有 PR 与验收标准"}
```
responsible 限 bot、author、maintainer。以原帖或原评论 URL 为 source。保留已有暂停，解除或切换须有新维护者证据并写 releaseReason。更改正文、编辑或删除反馈后重新评估。只有 URL、正文和本地回执吻合的历史个人自动回复可排除，单独出现标记不算回执。

明确同意用 accepted，查关联 PR 和在途任务，有实现则 in progress 并跟进现有工作，否则 awaiting implementation 并按原授权排期。advance 优先纠正旧分诊，补同帖说明与 decide，不再询问是否值得做。仍须检查方案、实现、独立审查和验证。暂缓用 paused，已接管用 taken-over，人工请求用 human-hold。普通意见已评估或人工明确解除等待用 assessed，原意见全部删除时省略 source。决定只影响推进顺序，不增加权限。

## PR 自动审查

针对开放、非草稿、目标 dev 的 PR，按当前 head 核对 Codex Bot 结构化回执。每次推送重新等待，旧提交、普通评论及表情不能证明完成。等待时仅同步、查 CI 与核对人工反馈。等待满 10 分钟仍未完成才新增公开标签，已有标签跨连续推送保留到审查结束。按 codexLabelChanges 逐帖刷新后 preview、apply 并回读辅助标签 awaiting Codex review，保留主状态与优先级，不单独评论。不可提前评审、催促、更新分支或合并。

同步时仅在前一完整版本、操作、标签和一分钟内的成功执行回执均匹配且仅该辅助标签变化时，记录 reviewLabelEcho 并保留原 wake。仍核对投递、人工反馈和其他变更，不按账号过滤事件。

完成及时撤标。findings 逐条验证和跟进，clear 仍需独立审查。失败、结果不明确或 30 分钟超时（首次同步历史项按最后活动估算）主动接手完整审查，记录原因，不能视为通过。迟到结果按当前 head 复查。新提交使旧结论失效。

## 首次回复

首次实质性评论由 preview 自动附加身份说明与人工介入方式。按真实 Bot 主讨论正文判断，旧回执或曾经发言不能证明已介绍。不要手动拼接、单发欢迎语或在提示里点名维护者。用户要求人工时只提醒相关维护者，保护项不参与。评论、状态和邮件回执仍按原流程核验。

每轮同步后先检查 flow status 的 missingIntroductions。按授权在发送后续回复前，运行
`python3 scripts/introductions.py N`，核实目标是开放帖最早的 easydict-bot 主评论、只在原文前添加固定说明，原文和回执保持不变。
再运行 `python3 scripts/introductions.py N --approved TOKEN`，逐帖检查 verified 和 URL。跳过暂停、人工接管、保护、等待审查和在途项。身份说明不代表界面验证，不改变状态。
发生中断时使用同一入口不带 token 核对 status.outreachPending 中的 intro 记录，结果不明不重试。禁止新发介绍或编辑其他账号的评论。
