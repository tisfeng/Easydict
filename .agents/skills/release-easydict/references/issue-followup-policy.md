# Issue 跟进判定与评论策略

## 关联关系分类

对候选列表中来自 `candidates.json` 的每个 `(issue_number, pr_number)` 给出唯一分类并附可验证证据 `evidence`：

- `fixes`：PR 的 GitHub Closing Keywords（如 `Fixes #123`、`Closes #123`、`Resolves #123`）、Linked Issues 或明确实现报告中的根因修复直指该 Issue。
- `related`：PR 与该 Issue 共享组件或问题现象，但属于前置重构、部分改善、信息补充或未宣布解决该 Issue 原诉求。
- `rejected`：误匹配引用（例如示例编号、日志行号、无关历史提及或明确声明不处理该 Issue）。

## 解决状态与关闭阈值

| PR 关联情况 | `resolution` | `outcome` | 允许动作 | 证据约束 |
| --- | --- | --- | --- | --- |
| 至少一条 `fixes` 且确认已完整解决原问题 | `resolved` | `fixed` / `implemented` | 评论版本通知 + `completed` 关闭（重开保护见下文） | `negative_evidence` 为空 |
| 存在 `fixes` 但仍有反证（未覆全场景、仍可复现、被随后续回退） | `not_resolved` | `fixed` / `implemented` | 仅发通知（不关闭） | `negative_evidence` **必填**且具体 |
| 仅 `related` 或全部 `rejected` | `not_applicable` | `not_applicable` | 仅对有 `related` 关联项发谨慎通知；全部拒绝或无关联时不通知，历史标签与 Beta 通知不能单独作为依据 | `negative_evidence` 为空 |

- **重开默认保持开放**。逐项查看候选的 `transitions`、评论、修复 PR 及发布记录。发布后重开、再次重开、仍有回归反馈或原因不明时不得自动关单。
- **发布前误关**。仅当本次 `fixes` PR 的提交触发唯一一次提前关闭、仓库所有者在发布前重开，且维护者或项目机器人明确解释重开仅为等待发布时，在 `resolved` 决策中填写 `premature_reopen_comment`（该解释的 GitHub 评论直链），在 `reason` 中说明误关经过和完整修复依据。不得仅凭时间或标签推断。
  脚本要求候选与当前均带 `fixed in next release`，事件、原帖及说明一致，说明在发布前完成。误关后出现其他反馈或编辑时保持开放，只忽略已识别的翻译副本及发布后带本版本、渠道和 Issue 精确标记的未编辑项目机器人回执。已有该回执只补关单，旧版模糊匹配仅用于去重。
- **手动标记 Issue**。对无关联修复 PR 但有可信历史 Beta 通知或带开放 `fixed in next release` 标签的候选 Issue，若核实已在当前或已发布版本中解决，设 `resolution="resolved"` 并提供非空 `release_evidence`；执行前若标签已被移除则自动退回保留开放（`label_removed`）。
- **PR 保底原则**：对已纳入发布的所有人工 PR，无论是否也通知了关联 Issue，统一在其 PR 下发布带版本直链与渠道说明的通知，仅对外部贡献者致谢，绝不关闭 PR。

## 评论语言与内容规范

- 依据 Issue / PR 原文与关键评论语言选择 `language`：`en` 或 `zh-Hans`（混合或中文语境优先 `zh-Hans`）。
- 通知模板由脚本基于 version、channel（beta 标明需开启 Beta 更新或测试版入口）、Release URL 与 HTML marker 自动生成，按版本、渠道、对象类型与编号独立去重。只信任维护者通知，兼容旧标记及明确版本链接。转正后说明正常检查更新即可。
- 禁止无证据猜测；若证据不足以定性 `resolved`，宁可保守标为 `not_resolved` 并写明 `negative_evidence`。
