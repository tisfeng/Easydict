# 标签

保留 bug、enhancement、discussion、documentation、localization、dependencies 及无关人工属性。状态和优先级分别互斥。

- Issue：等待补充 need more info，待关闭 pending closure，待分诊 needs triage，调查中 investigating，已明确待实现 awaiting implementation，已修复待发布 fixed in next release。
- PR：待评估 needs triage，等待作者 needs author，等待项目方处理 needs maintainer，待复查 needs review，需重新设计 needs redesign。
- 共用：人工取舍 needs decision，正在验证、实现或审核 in progress。每个开放 Issue 和 PR 应有且只有一个处理状态和一个优先级，人工保护项除外。
- P0 为数据、隐私、严重崩溃或核心不可用，立即通知。P1 为高频故障、重要回归，P2 为一般缺陷和明确的改进。缺证据仍可标优先级。避免给未接受的需求承诺开发。

## 首次补录与复核

- 每轮看 flow status.classification。完整轮按 scan.classification 与 scan.conflictLabelChanges 逐帖复核，包括未变化的历史项、草稿与机器人提交。写前逐号 sync、核实最新原文、方向、审查和代码，先判断价值、方案和实现。不得按是否有冲突、关键词或作者类型推断责任方。暂停、人工接管、no bot、等待 Codex 和事件合并窗口继续遵守原限制。
- 仅补缺失字段时，Issue 沿用 [Issue 分诊](triage.md)。PR 将下面的数组传给 preview。state 与 priority 均须明确，已有值必须保持，reason 记本帖判断依据和下一步。只有实时确认冲突且还未标记时才带 conflict=true。只允许补缺，不覆盖已有状态，不处理多重标签。按原流程逐项审核 token、apply 并同步回读。needs triage、优先级、冲突标记及重复标签清理默认静默。首次补录其他主状态须先说明并传 explanation。
  ```json
  [{"op":"intake","number":123,"version":"最新版本","state":"needs maintainer","priority":"P2","reason":"原分支受保护，需维护者核对写权限","conflict":true,"explanation":"<同帖评论 URL>"}]
  ```
- 非草稿 PR 设置 needs author 前先按当前版本 decide，state 用 author，reason 写已做的尝试，authorBlocker 写只有作者能提供的证据、意图或权限。补录也须满足。旧判断失效时主动复核，Bot 已接手则说明无需作者操作，切换到 in progress，实测延期另加辅助标签。主状态待评估才用 needs triage。尚未就绪的草稿或必须由作者修订用 needs author，已交回且确认无冲突才用 needs review，实际开始处理才用 in progress。评估与修订方向按 PR 分诊规则处理。主状态变化继续按下文先说明再变更，新增替代标签后才可移除旧标签。纯纠错优先复用已核实说明，无凭据不绕过保护。
- GitHub 确认冲突时保留 has conflicts，禁止进入 needs review。逐项复核 classification.conflictReview，即使已有冲突标签、旧 expectedState 一致也要处理。先按下列规则替换主状态，再补缺失标签或优先级，保留实测队列。尚未解除冲突也要继续核查反馈和审查线程。
  - 按[冲突移植与交回](pr-triage.md#冲突移植与交回)先主动处理，只有需要维护者介入才用 needs maintainer。尚未评估用 needs triage，已在实现或验证用 in progress。等待名额时记录队列和下次检查条件，不虚报开工。确需本人取舍沿用 needs decision 及其凭据要求。仍在首次评估、重设计或等待作者时保留相应状态，只有作者能处理时才转 needs author。
  - 新增 needs review 前，预览与执行均须实时确认同一 PR、来源提交和目标分支为 MERGEABLE，并已撤掉 has conflicts。未知或漂移时重查，不猜测责任人。
- has conflicts 独立反映 GitHub 确认的冲突。独立增删用 scan.conflictLabelChanges 的 label / unlabel 候选，按最新版本重新预览和回读。脚本复核 PR 和 head，UNKNOWN 保留原标记后重查。先检查能否由项目处理，不能仅因冲突要求作者修改。标记本身不授权合并、邀审或修复。
- decide 可用 expectedState 记录 Agent 结合上下文判定的目标主状态。复核结论明确时填写，标签与判断不符先重查原文和人工更改。尚缺实质进展说明用 progress=pending，补发或确认已有说明后更新 decide。不得把先前判断自动覆盖到新的人工决定上。

## 每轮复核

- 逐项检查 classification 的 pendingExplanation、decisionReview 和 conflictFollowup。旧评论只证明曾经沟通，必须核实是否解释了当前变化。已暂停或禁止操作的项目保留待办，不能自动撤销保护。
- 仅确需本人选择时用 needs decision。先发可公开的说明，刷新后用 decide 传 expectedState=needs decision、explanation 和非空文本 question、options、recommendation、ownerOnly（为什么不能自主决定）。自动补齐 shown、pending_manual 和 public。Issue 直接复用[评估](triage.md#持续分诊)字段，maintainer 对应 ownerOnly，无需重复填写。再用同一说明改标，刷新后按新版本记录。缺权限、普通缺陷、未实测或技术难度本身均不构成人工取舍。仅私下可说的事项不为改标强行公开。
- 冲突解除后当轮核对最新 head、CI、审查线程、主状态和责任人。静默撤标，按授权处理能推进的工作或交接。刷新后按实有主状态 decide，传 expectedState，无对外变化用 progress=unchanged，有实质结果用 public 及已核实的说明，消除 conflictFollowup。不能只同步标签就结束。
- 先区分受限操作、敏感内容与可公开进展。附件中的私人配置不引用，私有 API、工程签名和隔离测试要求本身不禁止说明。能脱敏就正常说明并同步 UI 等标签。仅连脱敏进展都不能公开时用 private，填写不含秘密的 privateReason 并私下报告。unchanged 不能清除未解释的进展。自动审查等待标记仍按协调规则处理。

## Issue 关闭原因

`cannot reproduce` 仅用于[实测未复现](triage.md#实测未复现)后暂时关闭的 Bug。与 `insufficient information` 互斥，均使用 not_planned，重开时撤销。两者都不代表修复，不通过普通 label / unlabel 改动。

`insufficient information` 仅标记[核实后关闭的 Issue](triage.md#issue-的质量检查)，不是开放帖的处理状态。仅通过质量流程添加和撤销。首次提醒使用 need more info，满 24 小时复核后仍缺关键内容才关闭并替换此标签，保留其余标签。

## 待界面实测

`awaiting UI verification` 是 Issue 和 PR 共用的辅助标签，保留主状态和优先级。仅实际有待测场景时使用，静默本身不触发。

- 入队和完成后立即核对 `flow status.uiLabelChanges`，每轮恢复时也检查。逐项同步最新版本、保护和新证据。单独增删 UI 标记默认静默，走 preview、apply，刷新并核对差异消失。失败保留待办，禁止绕过回执。
- 完成时按下节判断是否有可交付结果，刷新版本后 ui-done，随即撤标。只有标签且结果缺失或过期时返回 reconcile，只查 status.uiResults、实测记录和最新提交，不直接 preview。缺证据或场景有变则重新 ui-defer，不凭队列为空撤标。完成或取消后才移除。关闭前清理，已关闭或受保护项不补写。验证失败继续修复，仍需实测则更新队列。队列或标签存在时均禁止邀审和合并。

## 状态变更说明

仅有内部进展用 unchanged 记录，不发阶段播报。普通主讨论 preview 的 comment 必填 purpose，限 answer（回答新问题）、request（需对方提供信息或行动）、decision（具体取舍）、result（新结论或交付结果）、notice（必要状态说明）。传参前核对上下文，不能用 notice 包装确认、交接、排队或无结论的尝试。作者已修复且无冲突先转待复审，开始验证才标 in progress，禁止提前宣称通过。

主状态变更（needs triage 和重复清理除外）、关单、重开、合并及有参与者价值的结论需要说明原因、结果和下一步。辅助标签 manual review、awaiting UI verification、awaiting Codex review、has conflicts 和优先级默认静默。相同主状态已有等价说明时复用，不因内部进度变化重复回复。若冲突需作者操作或维护者取舍，明确说明具体阻塞。

同轮相邻变化合并说明。自身回执、纯翻译、无实质影响的同步和 CI 轮询不刷屏。所有 decide 必填 progress。对公开进展传 progress=public 和已核实的 explanation 评论 URL，无法脱敏的事项按上文私下报告，无实质变化用 unchanged。缺回执或预登记用 pending 保留待办，核对成功后再结束该项。除质量流程明确授权的补齐恢复外，重开须另获授权。
合并前说明复审结果和合并计划，实际结果与计划不符时补充说明。关闭及待关闭遵循下文顺序。

逐帖查重，本轮等价的维护者说明（含已核验的收件箱代发评论）复用一次。正文编辑、提交记录和其他机器人消息不能替代说明。
交付前核实实际状态和评论链接，报告缺项，仅在原授权内补漏。已关闭或合并帖按[机器人身份](automation.md#机器人身份)保留草稿。

需要公开说明时先用 `preview comment`、`apply` 发说明，刷新核对作者、正文和 URL。用 `explanation` 传同帖维护者评论 URL，直接 `preview label/unlabel` 也遵守此规则。回复失败或结果未知先停止，按原 token 对账。标签已在但本次缺说明时只补回复。记录回执到 `decide`。待关闭按[专门流程](triage.md)先标再说明，未核实说明不得计时或关闭。关闭用主入口的原子操作。

传 `{"op":"labels","number":123,"version":"…","state":"awaiting implementation","priority":"P1","explanation":"<同帖说明 URL>"}` 给 flow。省略字段保留原值，状态和优先级均不接受 null。核对同一个预览中的 add、remove 和 final。手动指定整体变更用 编号:labels。一次 apply 先补后删，每步回读，仅操作指定分组。中断可能已完成部分操作，先查 token、远端及保护状态，维护者确认剩余操作未生效后用 reconcile --confirmed-unsent TOKEN 对账，重新同步并仅预览差额。单独授权 label 或 unlabel 时只执行对应单步。保留维护者手改和待发布保护。普通类型标签用 preview label，清理过期标签用 unlabel。停用 PR wanted、help wanted、good first issue 引导。旧 priority、todo、please follow issue template 结合内容迁移，不改历史关闭项。

只有维护者手动管理 no bot。命中后本地保留保护，status.manualHolds 列出保留项。观察到撤标事件，先 sync，再用 flow check-release 传 number 核对最后一次事件、人工身份、仓库权限与版本。未能确认继续保护。只取消本地保护，不代为撤标。状态和优先级均先加新值，后删旧值。
