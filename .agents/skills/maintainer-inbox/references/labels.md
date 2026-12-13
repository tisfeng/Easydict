# 标签

保留 bug、enhancement、discussion、documentation、localization、dependencies 及无关人工属性。状态和优先级分别互斥。

- Issue：等待补充 need more info，待关闭 pending closure，信息充分且方向已明确 ready，已修复待发布 fixed in next release。
- PR：等待作者 needs author，待复查 needs review，需重新设计 needs redesign。
- 共用：人工取舍 needs decision，正在验证、实现或审核 in progress。未分诊可无状态。
- P0 为数据、隐私、严重崩溃或核心不可用，立即通知。P1 为高频故障、重要回归，P2 为一般缺陷和明确的改进。缺证据仍可标优先级。避免给未接受的需求承诺开发。

传 `{"op":"labels","number":123,"version":"…","state":"ready","priority":"P1"}` 给 flow。省略字段保留原值，null 清除。每次只返回一步 preview，apply 后刷新，确认无新证据再按最新版本继续至空数组。保留维护者手改和待发布保护。普通类型标签用 preview label，清理过期标签用 unlabel。停用 PR wanted、help wanted、good first issue 引导。旧 priority、todo、please follow issue template 结合内容迁移，不改历史关闭项。
