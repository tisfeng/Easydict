# 执行计划

- `active/`：进行中的多步骤、跨模块、高风险或架构决策任务计划。
- `completed/YYYY-MM/`：按计划文件名月份归档的已完成计划。
- [`templates.md`](templates.md)：新计划模板（保留必填字段、章节和顺序）。

## 生命周期与规范

- 执行前按 [`templates.md`](templates.md) 在 `active/` 创建计划，完成后按文件名月份移至 `completed/YYYY-MM/`。
- 文件命名与共享 slug 规则（`YYYY-MM-DD-<slug>.md`）以及 history 触发条件见 [`../histories/README.md`](../histories/README.md#命名与-slug)。
- `active/swift-migration.md` 是长期 Objective-C-to-Swift 迁移路线图，不适用按任务命名规则；保持其中进度与源码同步，单个切片需要独立里程碑或验证时另建聚焦计划。
