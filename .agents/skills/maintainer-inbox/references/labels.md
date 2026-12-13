# 标签

保留 bug、enhancement、discussion、documentation、localization、dependencies 及无关人工属性。状态和优先级分别互斥。

- Issue：等待补充 need more info，待关闭 pending closure，信息充分且方向已明确 ready，已修复待发布 fixed in next release。
- PR：等待作者 needs author，待复查 needs review，需重新设计 needs redesign。
- 共用：人工取舍 needs decision，正在验证、实现或审核 in progress。未分诊可无状态。
- P0 为数据、隐私、严重崩溃或核心不可用，立即通知。P1 为高频故障、重要回归，P2 为一般缺陷和明确的改进。缺证据仍可标优先级。避免给未接受的需求承诺开发。

## 状态变更说明

同一轮状态变更只说明一次，复用已覆盖本次变更的维护者评论。合并前在 PR 说明复审结果和合并计划，合并结果与计划不符时补充说明。

先用 `preview comment`、`apply` 发说明，刷新核对作者、正文和 URL。用 `explanation` 传同帖维护者评论 URL，直接 `preview label/unlabel` 也遵守此规则。回复失败或结果未知先停止，按原 token 对账。标签已在但本次缺说明时只补回复。记录回执到 `decide`。待关闭按[专门流程](triage.md)先标再说明，未核实说明不得计时或关闭。关闭用主入口的原子操作。

传 `{"op":"labels","number":123,"version":"…","state":"ready","priority":"P1","explanation":"<同帖说明 URL>"}` 给 flow。省略字段保留原值，null 清除。每次只返回一步 preview，apply 后刷新，确认无新证据再按最新版本继续至空数组。保留维护者手改和待发布保护。普通类型标签用 preview label，清理过期标签用 unlabel。停用 PR wanted、help wanted、good first issue 引导。旧 priority、todo、please follow issue template 结合内容迁移，不改历史关闭项。
