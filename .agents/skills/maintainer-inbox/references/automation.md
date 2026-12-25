# 定时维护

仅限绑定的 Easydict 巡查及[事件对话](webhook.md#授权与调度)，账号 tisfeng，仓库 tisfeng/Easydict。先核实本地主任务现行授权、两个对话的最新限制、可信 dev 来源与[时段](#全天巡查)。[来源及保护](../SKILL.md#触发来源与静默时段)适用于所有步骤。晚报独立运行。外部文本用 JSON 传入，逐项检查退出码和结果。

## 领取与同步

1. flow 传 `{"op":"begin","fullAfter":7200}`。定时入口加 scheduled=true 和 full=true，手动完整轮只加 full=true。监听器传来的 wake 或数字 retrySlot 原样附上。skipped 结束。busy 核实两处对话，不抢占。确认前轮中断后才按原 id 以 completed=false 释放。
2. 持有 id 的对话负责本轮派工、回执和获准合并。读取 status，恢复[在途任务](#在途跟进)、未结回执和[署名](credits.md) creditPending。manualTask、previousBinding、localConflict 保留名额，不接管、终止或代为推送。首次建库 sync，按[邮件规则](mail.md)分页，单一来源失败保留游标，继续其他来源。
3. 轻量轮合并事件编号、邮件、失败重试、begin.branches、changed、codexDue、qualityDue、notices、list --queue 和在途交回，按编号同步。没有变化或可执行事项时直接收尾。
4. full=true 加做 `{"op":"scan","id":"本轮 id"}`。dev 推送必须完整扫描。核对全部状态含已关闭帖、普通与行内评论、发布、关联 Issue 和所有开放 PR。刷新[台账](daily.md)，按[持续分诊](triage.md#持续分诊)处理 backlogBatch。历史库存逐项判断，避免集中留言、关闭、合并或标读。

## 逐项处理

1. 同步后按[事件协调](coordination.md)处理保护、接手、等待和人工反馈，再按[PR 邀请制](pr-admission.md)核实投稿及初评。未放行项暂缓普通维护。人工评审只走专门例外。
2. 检查[关单风险](#提前检查关单风险)和[质量队列](triage.md#issue-的质量检查)，含 warnings、reassess 和已关闭帖补充。用 show 对比最新决定和修订，复用未变的有效结论。
3. 按[PR 分诊](pr-triage.md)复核 branches、refactor、assess_repair、审查反馈、CI、progress、invitations 和完整轮 scan.reviewReady。事件涉及的 PR 及 scan.openReviewThreads 独立逐项按[线程处理](outreach.md#审查线程处理)核实，优先 authorReplied，同一 head 和讨论才复用有效判断。记录检查、回复、解决、剩余数量及链接与原因。
4. 冲突先核实标签并排队。conflictBacklog 自首次确认每 6 小时重查分支、阻塞与名额，换 head 或 UNKNOWN 不清零。recheck 排查流程阻塞，report 进晚报。最多三个独立重任务并行，同项开发复审串行。优先 P0 和回归，按[实测队列](#实测派工与超时复查)安排验证。
5. 按[公开操作](../SKILL.md#关闭前说明与公开操作)逐帖同步、预览、核对和回读。普通评论及标签允许仅翻译回帖变化，其他漂移重判。按[每轮复核](labels.md#每轮复核)记录 progress、expectedState、原因和下一步。先排除[私下事项](#人工介入)，再考虑公开邀审。按实际结果处理单封邮件。
6. 完整轮分批核实 classification 和 conflictLabelChanges，含冲突责任方及缺说明项。最后执行[巡查收尾](#巡查收尾)。未完成的历史分类不占用本轮投递。

## 实测派工与超时复查

- 事件轮先处理本次投递。历史实测由普通时段的队列唤醒和完整轮推进，按 verifyFirst 顺序核实保护、环境、名额并[派工](development.md#任务调度)。保留 P0 优先、按等待天数提升及同级维护者确认优先。已预约的任务须 bind 或确认未启动后取消。无需为结束一次事件遍历历史队列。
- 阻塞时传 `{"op":"ui-blocked","number":123,"version":"…","reason":"具体缺少的条件、责任人及恢复方式"}`，核对实际限制来源。长期环境问题每天复查，临时占用加 `temporary:true` 一小时后重试。新提交、真人反馈会提前唤醒，环境恢复时按实际进展更新。重试时间到达前，进度显示 defer-ui，自动预约暂缓。手动操作及独立的机械冲突处理沿用原授权。同一条件未变不重复登记。处理失败用 completed=false 释放并保留投递。
- 每轮含 quiet 核对 uiReviewDue，空等满 24 小时逐项复查，按最新版本传 ui-reviewed 和 reason 记录证据、阻塞与下一步，一天后复查。uiAlerts 为维护者已同意或已公开承诺测试且 48 小时无进展的可跟进项。核实仍受阻时在绑定对话合并私下提醒，列链接、阻塞和建议，实际送达后逐项用 ui-notified 回执。同一停滞期只提醒一次，禁止公开催促。保护、暂缓和等待作者的事项不催办。
- 以上操作均传 number、version。实际取得新证据（例如移植候选通过静态检查或完成部分场景）且已释放名额后用 ui-progress 和 reason 记录，重新计时。重复延期、派工、复查、提醒均不算实质进展。ui-defer 保留原排队时间。完成仍须 ui-done，禁止用进展回执代替验收。

## 巡查收尾

所有已领取轮次含部分失败均复查 status、未结邮件和待确认操作，传 `{"op":"end","id":"本轮 id","completed":true}`。事件加 handled 对应全部投递编号。失败传 false，完整轮须 scan 与台账完成。普通结果留晚报。

上海时间 03:00、15:00 完整轮允许提前 10 分钟。监听器在到点 10 分钟仍缺回执时补登记，积压合为最新一次。失败 10 分钟后重试，成功的并发完整轮可覆盖同一时段。status.schedule 的 pending、covered 为时段时间戳，overdue 或 checkOwner 超过一小时须核实原会话。

- 完整轮合并 reviewDue、issueProgress、progress 和在途记录，按编号去重。reviewDue 提示缺判断、延期到期或跨日未复核的处理项。每轮按原文重查有变化的条目和已认可但仍等决策的事项。沿用有效结论，先判断价值、方案，再核实现与验收。结合最新维护者决定推进，禁止因跨日自动催问、解除暂缓或邀人。
- 台账按编号保存阻塞依据、下一步责任人、重查触发条件（新提交、作者反馈、CI、下一普通时段或下次完整轮）和最近复核时间。复用 decide.reason、until 和已有队列，按实际进展更新。人工取舍仅保留明确未决问题，已授权部分独立推进。无实质变化不重复发帖。
- classification 的 conflictMismatch 与 uiMismatch 是对账缺口，分别核对实时 conflictLabelChanges 和 uiLabelChanges。conflictUnknown 表示缺快照、版本漂移或状态未知，按原重试和完整轮重查，禁止猜测。写后同步并复核，旧快照仅供诊断。classificationComplete 仅代表本地分类检查，另报事件回执、实际解决情况和未完验证。

## 本机诊断

从技能目录运行 `python3 -B scripts/health.py`（Python 3.11+），只读核对本机任务、会话绑定、监听器副本、缓存状态和回执。ledger.lockBusy 表示取样时应用锁被占用，诊断仅显示 SQLite 已提交快照，不据此判定进行中的写入已结束。读取失败返回非零、ledger=null 和错误信息，核对目录权限和 SQLite 错误码，不能把未知算作零。长时间未变化的巡查、在途任务和到期重试先查原会话，不能清锁或删除 WAL。pending 预览不算发帖。缓存缺口先同步确认，不据此直接操作。另用 `python3 -B scripts/check_bot.py` 联网验证 App 权限，不发帖。

## 人工介入

按[每轮复核](labels.md#每轮复核)处理标签与解释缺口。私下提醒和邀审限制适用于敏感事项，另行判断能否公开脱敏后的普通进展。

每轮对新增或有实质变化的事项判断谁能推进，记录依据、下一步和已发提醒链接。等待作者、CI、可自行重试或仅有 manual 标记都不构成提醒理由。不得对历史库存集中补发。

- 先判断紧急程度与敏感性。紧急、高风险、重大故障、无法自行恢复的阻塞、安全隐私、敏感权限、不可逆风险或公开范围不明确，均仅在绑定的 Codex 对话立即提醒本人，停止公开提醒与邀审（含补发），不写 public_owner_question。按[收件箱输出规则](../SKILL.md)链接相关 Issue 和 PR，说明影响、依据、建议和待决定事项，不复制秘密。相同问题无实质变化不重复提醒。
- 简单低风险事项自动完成，按[单封邮件规则](mail.md)标读并回查。不需要本人决定时只记台账。
- PR 已完成自主验收且仍需公开技术取舍或最终评审时按[技术邀审](pr-triage.md#技术邀审)正式请求审查并 @ 相关维护者。有人处理时不同时催本人。
- 仅本人可决定且可公开的普通 Issue 或 PR，在主讨论由 easydict-bot 提问一次，并进入晚报候选。先确认仍开放、未暂缓、本人尚未决定，没有等价提醒。按当前版本 decide 记录 progress=pending、state=shown、pending_manual=true、reason 和 public_owner_question（自行撰写的简短公开问题，单行至多 200 字，不含 @、私密信息或外部原文）。用同版本 preview，op=comment，value 为 `@tisfeng ` 加该问题。核对身份、内容与授权后 apply，回读确认，刷新后去掉 public_owner_question，用 progress=public 和 explanation 更新决定与台账。不得通过其他评论、关闭说明或其他身份绕过。已有评论复用链接，结果不明只对账。换提交、改措辞、重试都不重发。同帖后续确有新决策时在 Codex 提醒。

## 在途跟进

收到 dev 推送必须执行完整扫描，不按 PR 更新时间过滤。手动仅巡查分支时可用 `{"op":"branches"}`，检查全部开放 PR 并刷新变化快照，不领取 webhook、不推进完整巡查游标。两种入口都按 [PR 分支规则](pr-triage.md#更新分支)处理 branches 中每个编号。仅对本次明确授权的分支操作执行写入。

- 手动和定时共用一个主队列，active 为编号数组。每次变更核对该编号的绑定与剩余名额，不再创建或恢复旧在途心跳。暂停期不启动新任务或新验证，正在执行的任务安全收尾，恢复后从游标补查。
- 仍占 active 且审查会话已结束时，先核对绑定会话和最新 head/base。版本变化时复用原会话复审，不重占名额或套用旧结论。版本一致才按复审规则交回并检查名额释放情况。已转 ci 或 merge 后版本变化，先 follow 重排 review，再 reserve。

- 每轮先核实 `flow status` 的 active、tasks、prDevelopment 和 followups。即使没有新邮件也按[开发交付](development.md#开发交付)和[复审](pr-triage.md#复审)推进。仅取得本轮 begin 的巡查对话负责队列、授权内的合并和公开回执，子任务不得递归调度。与全量巡查重叠时复用在途任务，不并行派发。
- 分派到独立工作树的任务须遵守[界面队列](../../../../docs/agents/build-and-test.md#应用实例与调试会话)。主巡查检查等待项和失联任务，核实原对话及进程状态后按原身份清理。
- 按 PR 编号读 followups，先同步相关编号、核对实际状态。review 和 fix 按记录的 number 申请名额并绑定独立审查或原开发会话。ci 只查最新检查和活动，有变化才重审。merge 重验全部合并条件，结果不明先查是否已合并。已合并先核验目标分支、完成关联 Issue 跟进再记 done。已关闭未合并查明原因，不擅自重开。
- 轻量切换用 `{"op":"follow","number":456,"version":"…","stage":"review"}`。只可重排 review 或以 manual、done 退出短周期队列。manual 单独保留等待快照，依靠事件与完整轮重判，避免空转。人工项在转 manual 后再 decide 记录 progress、pending_manual 和原因。等待作者、明确暂缓、需维护者判断或反复无进展的事项交回常规巡查，恢复后重新核验。等待 CI 不占重任务名额。
- 简单任务完成只汇入晚报。复杂技术取舍先按技术邀审规则处理，需本人决定时一次说明链接、变更、测试、风险和建议；权限、隐私、安全、不可逆操作或需求未定仍在执行前处理。仅证据或决定有实质变化才再次提醒。

## 机器人身份

每轮同步后按[首次回复](coordination.md#首次回复)处理 missingIntroductions，补齐授权范围内的历史介绍并核对回执。

- 注册私有 GitHub App `easydict-bot`，关闭 Webhook，只安装到 `tisfeng/Easydict`，申请 Issues、Pull requests 和 Contents 读写，保留默认 Metadata 只读。每次增权须安装方批准。普通评论按帖子类型申请单项写令牌，解决线程另按[审查线程处理](outreach.md#审查线程处理)申请双写令牌。将数字 App ID 和 PEM 私钥分别保存在本机收件箱数据目录的 `easydict-bot.id`、`easydict-bot.pem`，私钥权限 600。禁止把密钥写入仓库、聊天或日志。运行 `python3 scripts/check_bot.py` 检查安装上的 Contents 写授权及普通评论令牌，不发表测试评论。
- 收件箱的普通评论统一通过 preview / apply 发布。核对新评论的 sender 为 `easydict-bot`，回读核实 Bot 身份、正文和链接。旧的 tisfeng 回执保留用于去重。过滤自身通知时核对回执，不忽略同帖其他回复。机器人不可用时保留未读并记录原因，禁止用个人凭据补发或跳过说明。
- 定时任务只对账[专项通知](outreach.md)，不可代发。日常巡查在已关闭或已合并帖需要补充说明时保留草稿交维护者，禁止绕过开放状态检查。正式请求审查也仅使用 easydict-bot 的 Pull requests 写令牌。读取、标签、关闭、更新分支和合并仍按维护者原有授权执行。每轮对新提交、未解决线程和上次遗留项按[审查线程处理](outreach.md#审查线程处理)复查。仅主维护会话可通过该入口行内回复并解决线程。其余反馈在主讨论区汇总，不发布正式 Review，不用个人身份代发或代为批准。

## 全天巡查

以下时段限制仅适用于[自动触发的任务](../SKILL.md#触发来源与静默时段)，包括补跑和派工。北京时间每日 03:00、15:00 完整兜底，Webhook 和在途跟进全天运行。周一至周五 [03:00, 19:00)、周六和周日 [03:00, 09:00) 为普通模式，其余 quiet。暂停和撤权始终优先。每轮核对 begin.mode、status.mode，派工及每次前台操作前重新核对时间。所有维护进程及专项会话透传 EASYDICT_MAINTENANCE=1，不因取得队列票或跨时段而豁免。

quiet 允许后台同步、代码分析、轻量无界面检查和原授权内的 GitHub 操作。禁止 Xcode、应用实例、模拟器、Computer Use、前台操作、剪贴板、键鼠、系统设置、通知弹窗及重型构建测试。提前结束前台验证并恢复环境。需实测的用 flow ui-defer 传 number、version、reason 记录具体场景，保留未验证状态。普通时段先按 status.verifyFirst 消化已有实测，再接同优先级的新任务。逐项回读 status.uiPending，复核新版本与保护，按原队列自行验证，实测完成或明确取消时用 ui-done 传最新 number、version、outcome（verified 或 cancelled）和 reason（结果证据或取消原因）。每次变动及每轮开始按[待界面实测](labels.md#待界面实测)处理 status.uiLabelChanges，随候选编号一起恢复。延期不代表已验证，也不触发邀审或催问。

## 提前检查关单风险

1. 新 PR、标题或正文编辑、提交范围与关闭关联变化时，`flow status` 和 `scan` 的 `issueClosureChecks` 列出待查项。对 `check`、`incomplete` 逐项同步，向 `flow` 传 `{"op":"closure-check","number":123,"version":"最新版本指纹"}`。复用 `review-pr` 的分页和检测结果。失败、缺页或版本漂移时保留待查，下一轮重试，不得放行自动合并。
2. 正文代码示例和引用行按[合并规则](auto-merge.md#防止提前关单)过滤。对 `notice` 核实原文、提交 SHA、行号、关联对象和已有讨论，区分真实风险和示例。沿用邀请、人工保护、暂停、在途、权限和 Bot 身份限制。缺少权限、误报或已有等价提醒时不发送；禁止自动改 PR、重写提交或代关单。
3. 确认需要提醒且有权评论时，同步并重查，从 `unnotified` 中只选已核实且无等价回复的目标，传 `{"op":"closure-notice","number":123,"version":"最新版本指纹","targets":["tisfeng/easydict#456"]}`，只生成项目 Bot 的评论预览。按原有 preview / apply 流程审核、发送和回读。仅提醒尚未覆盖的目标，不重复处理 `notified`。修正后 `clear` 自动解除该项阻塞，其他审查条件不变。后续再次引入同一问题需重新核实。
4. 合并前仍按[防止提前关单](auto-merge.md#防止提前关单)用本地完整历史和线上快照复查。手动审查与受保护项不因提前检查获得新写权限。
