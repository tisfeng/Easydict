# 标签

保留 bug、enhancement、discussion、documentation、localization、dependencies 及无关人工属性。状态和优先级分别互斥。

- Issue：等待补充 need more info，待关闭 pending closure，待分诊 needs triage，调查中 investigating，已明确待实现 awaiting implementation，已修复待发布 fixed in next release。
- PR：等待作者 needs author，待复查 needs review，需重新设计 needs redesign。
- 共用：人工取舍 needs decision，正在验证、实现或审核 in progress。每个开放 Issue 应有且只有一个处理状态和一个优先级，人工保护项除外。
- P0 为数据、隐私、严重崩溃或核心不可用，立即通知。P1 为高频故障、重要回归，P2 为一般缺陷和明确的改进。缺证据仍可标优先级。避免给未接受的需求承诺开发。

## 待界面实测

`awaiting UI verification` 是 Issue 和 PR 共用的辅助标签，保留主状态和优先级。仅实际有待测场景时使用，静默本身不触发。

- 入队和完成后立即核对 `flow status.uiLabelChanges`，每轮恢复时也检查。逐项同步最新版本、保护和新证据。先按下节核实说明，将同帖 explanation 加入最新候选，走 preview、apply，刷新并核对差异消失。失败保留待办，禁止绕过回执。
- 完成时先发说明、刷新版本再 ui-done，随即撤标。只有标签且结果缺失或过期时返回 reconcile，只查 status.uiResults、实测记录和最新提交，不直接 preview。缺证据或场景有变则重新 ui-defer，不凭队列为空撤标。完成或取消后才移除。关闭前清理，已关闭或受保护项不补写。验证失败继续修复，仍需实测则更新队列。队列或标签存在时均禁止邀审和合并。

## 状态变更说明

Issue 与 PR 收到新证据、作者提交修复、复现或复审有结论、开始实测、验证受阻或通过、关闭、重开、合并等实质变化时，在当轮按授权同步状态。即使标签未变，也在对应原帖用简短评论说明变化及原因、当前结论、下一步和由谁处理。作者已修复的先转待复审，开始验证才标 in progress，禁止提前宣称验证通过。关联帖有独立进展时分别说明。

同轮相邻变化合并说明。自身回执、纯翻译、无实质影响的同步和 CI 轮询不刷屏。所有 decide 必填 progress。对公开进展传 progress=public 和已核实的 explanation 评论 URL，敏感事项用 private 并私下报告，无实质变化用 unchanged。缺回执或预登记用 pending 保留待办，核对成功后再结束该项。重开须另获授权，不由巡查自动执行。
合并前说明复审结果和合并计划，实际结果与计划不符时补充说明。关闭及待关闭遵循下文顺序。

逐帖查重，本轮等价的维护者说明（含已核验的收件箱代发评论）复用一次。正文编辑、提交记录和其他机器人消息不能替代说明。
交付前核实实际状态和评论链接，报告缺项，仅在原授权内补漏。已关闭或合并帖按[机器人身份](automation.md#机器人身份)保留草稿。

先用 `preview comment`、`apply` 发说明，刷新核对作者、正文和 URL。用 `explanation` 传同帖维护者评论 URL，直接 `preview label/unlabel` 也遵守此规则。回复失败或结果未知先停止，按原 token 对账。标签已在但本次缺说明时只补回复。记录回执到 `decide`。待关闭按[专门流程](triage.md)先标再说明，未核实说明不得计时或关闭。关闭用主入口的原子操作。

传 `{"op":"labels","number":123,"version":"…","state":"awaiting implementation","priority":"P1","explanation":"<同帖说明 URL>"}` 给 flow。省略字段保留原值，null 仅适用于 PR。每次只返回一步 preview，apply 后刷新，确认无新证据再按最新版本继续至空数组。保留维护者手改和待发布保护。普通类型标签用 preview label，清理过期标签用 unlabel。停用 PR wanted、help wanted、good first issue 引导。旧 priority、todo、please follow issue template 结合内容迁移，不改历史关闭项。

只有维护者手动管理 no bot。命中后本地保留保护，status.manualHolds 列出保留项。观察到撤标事件，先 sync，再用 flow check-release 传 number 核对最后一次事件、人工身份、仓库权限与版本。未能确认继续保护。只取消本地保护，不代为撤标。状态和优先级均先加新值，后删旧值。
