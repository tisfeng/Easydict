# 变更历史

- `YYYY-MM/`：按完成月份归档的变更记录。
- [`template.md`](template.md)：新记录模板（保留必填字段、章节和顺序）。

## 触发条件

- 满足以下任一条件且最终产生仓库差异时，在 `YYYY-MM/` 创建记录：
  - 创建了执行计划（[`../exec-plans/`](../exec-plans/README.md)）；
  - 涉及跨模块改动、架构/工程配置决策或复杂排障；
  - 用户明确要求记录 history。
- 常规小改动（单模块局部修复、文案或格式微调等）无需创建 history，直接由结构化 Git commit message 承载。

## 命名与 slug

- 同一任务的 history 与 plan 共用 `YYYY-MM-DD-<slug>.md` 文件名并跨轮复用。
- `<slug>` 使用小写 kebab-case（完整标准标识如 `release-0.1.1`、`upgrade-skills-v0.3.8` 可保留点号），不使用空格、下划线、大写字母、斜杠、反斜杠或冒号。

## 内容要求

- 记录已落地结果、关键设计与验证结论，不复制完整对话；存在 plan 时链接归档后的 plan。
