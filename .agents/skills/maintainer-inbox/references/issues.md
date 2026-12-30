# Issue 分类、质量复核与标签

## 处理顺序

按以下顺序推进每个 Issue（新证据到达后从受影响的最早一步重判）：

1. **读原文与附件**：优先下载并检查用户上传的附件、截图、录屏和日志（尤其是 `settings.json` 中的快捷键、权限、窗口与服务配置），核对实际场景、版本、重复项和已有功能。日志中的用户隐私内容不写入公开评论或任务记录。
2. **判断价值与方案**：功能建议结合 [新功能的取舍](../../../../CONTRIBUTING.md#新功能的取舍) 评估受益人群、维护成本与更简替代方案；方向明确再核实现。
3. **验证与分流**：结合源码与[可信本地复现](tasks-and-verification.md#信任矩阵)确认问题；能直接调查或修复的按授权推进，信息确有缺口再一次简短补问。

## Bug 质量检查与复现

对开放的真人 Bug 逐项核实（非 Bug 按首次启用时的 `qualitySince` 检查）：

1. **确认问题即通过**：
   - 已复现或源码可明确证明触发路径时，传 `flow` 的 `{"op":"quality-pass","number":123,"version":"…","confirmation":"reproduced|source","evidence":"环境、输入、预期与实际结果"}`，无需再向用户索取日志。
   - 尚未复现但已核实有效日志时，传 `"logsVerified":true` 与核实依据，继续调查或普通补问（不设关闭期限）。
   - 属于咨询或功能建议时先纠正分类（功能建议无需日志），误分类旧提醒用 `quality-pass` 加 `reclassified:true` 解除。
2. **缺日志且无法复现/缺步骤 → 24 小时补充提醒**：
   - 先结束在途任务并清理 `ui-clear`/`ui-done`（若有待测状态），再 `preview` 单条 `quality-warn`（`problem:"logs"`、`logsVerified:false`、`attempt:"not-reproduced"|"insufficient-context"`、`summary` 简述公开验证条件与结果、`reason` 写简短补充请求，日志导出说明与期限由脚本自动追加）。
   - `apply` 核对结果后立即 `flow labels` 切换为 `need more info`（附提醒评论 URL）。
   - 收到作者补充（`reassess`）及时复核：补齐或独立确认走 `quality-pass`，仍缺日志传 `quality-incomplete`。
   - 满 24 小时（`due`）仍无有效日志且无法印证时，用最新版本 `preview` `quality-close`，`apply` 后核实已 `@` 作者、替换为 `insufficient information` 并以 `not_planned` 关闭。
3. **资料齐全但实测未复现 → `cannot reproduce`**：
   - 自动关闭仅限：已通过 `quality-pass` 核实日志、报告版本早于最新正式版，且在最新正式版充分覆盖原场景仍未复现的低风险历史 Bug。
   - 实测前登记 `ui-pending`，完成后传 `ui-done`（`outcome:"verified"`、`attempt:"not-reproduced"`、`channel:"stable"|"dev"`、`testedVersion` 及环境/步骤/结果）。支持使用 `dev` 构建做实测记录，手动指定关闭可直接在授权内使用 `quality-close`（`problem:"unreproduced"`）或仅补标 `quality-tag`。
4. **关闭后复核**：每轮检查 `quality.reassess`，作者补充当前版本证据或独立确认问题时，用 `quality-reopen` 重开、撤标并恢复常规分类。

## 持续分类、标题整理与自动处置

- **待关闭宽限（用户误解、配置错误、已有功能或项目外原因）**：先切换 `pending closure` 并独立评论说明原因、验证方式与 24 小时后关闭提示；刷新后 `flow notice` 记录操作结果开始计时。期间有新证据用 `flow cancel` 撤销；满 24 小时无补充用 `flow expire` 复用原说明关闭。
- **直接自动处置（仅确认事实明确）**：确认重复（`close` + `state_reason:"duplicate"` + `duplicate_of`）、明确无效（`not_planned` + 依据）或垃圾/恶意内容（`not_planned` + 作者主页与数字 ID 供人工拉黑）。
- **标题整理**：空白、默认或过泛的 Issue 标题用 `preview` `op:"title"` 按主诉概括，保留原语言，不单独留言。
- **整理积压的反馈**：每日完整扫描按 `backlogBatch` 推进历史 Issue，首次登记可用 `preview` `op:"intake"` 静默补齐 `needs triage` 与优先级；详细评估后在 `decide` 记录精简核心字段（`state`、`progress`、`reason`，必要时附 `expectedState`/`until`/`explanation`）。
- **轻量 UI 验证队列**：需要桌面实测时用 `flow` 的 `ui-pending`（兼容别名 `ui-defer`）入队，验证完毕传 `ui-done`（`outcome:"verified"|"cancelled"`），取消或解除排队可直接 `ui-clear`。

## 结束时的标签清理

仅对 GitHub 当前为 `MERGED` 或 `CLOSED` 的 PR 静默移除主状态、P0–P3、冲突、UI/Codex 待验、准入及邀请标签。误用于 PR 的 Issue 流程标签也移除，包括 `fixed in next release`。不改 Issue、开放 PR、内容分类、关闭原因、`manual review`、`no bot` 或未知标签，不清除准入记录。人工保护及在途操作优先，普通开放项的唯一状态约束不变。

合并最终核验、普通关闭及准入关闭由脚本收尾。外部关闭和漏项由同步后的自动巡查处理。用 `flow` 的 `{"op":"closed-pr-labels"}` 分页预览历史，或加 `number` 预览一项。手动批量清理须明确授权，逐项核对 remove、keep 与保护后，传同一 op、number 和 approved（该项 token）。只按远端标签 ID 删除，先核实状态与版本再写，修改后再次确认。遇到重开、保护或变化停止该项，结果不明先重新读取，不重发合并、关闭或回复。

## 标签与状态说明

PR 仅初筛前用 `needs triage`。已开始修复、审查或测试用 `in progress`，就绪待审用 `needs review`，确有阻塞按责任方或决策状态标记。巡查核对 `classification.statusMismatch`，包括已排队验证却仍待分类的 PR。按授权复用同帖说明或补充原因与下一步，用 `flow labels` 切换、核对结果后同步 `decide.expectedState`。从 `show` 或 `progress` 查 `manualProgress`，同 head 复用仍适用的结果，CI 和译文更新不要求重测；head 或基线变化核对增量，保留未完成验证。

保留 `bug`、`enhancement`、`discussion`、`documentation`、`localization`、`dependencies` 等类型标签；每个开放项保持唯一处理状态与唯一优先级（P0 数据/隐私/崩溃/核心不可用，P1 高频故障/重要回归，P2 一般缺陷/明确改进）：

| 分组 | 可选标签 | 说明时机 |
| --- | --- | --- |
| Issue 主状态 | `needs triage`、`need more info`、`investigating`、`awaiting implementation`、`awaiting PR`（[已邀请贡献者](pr-workflow.md#邀请后的-issue-交接)）、`pending closure`、`fixed in next release`、`needs decision`、`in progress` | 除 `needs triage` 外，主状态实质变更前说明原因与下一步；同帖已有等价说明直接复用 |
| PR 主状态 | `needs triage`、`needs author`、`needs maintainer`、`needs review`、`needs redesign`、`needs decision`、`in progress` | 确认无冲突（`MERGEABLE`）才可标 `needs review`；非草稿标 `needs author` 前记录仅作者能提供的阻塞 |
| 辅助标签 | `has conflicts`、`awaiting UI verification`、`awaiting Codex review`、`manual review`、`PR admitted` | 默认静默维护；不替代主状态 |
| 关闭原因标签 | `insufficient information`、`cannot reproduce` | 互斥，仅通过质量流程随 `not_planned` 添加，重开时撤销 |

- 使用 `flow` 的 `{"op":"labels","number":123,"version":"…","state":"…","priority":"…"}` 一次预览先补后删并核对结果（省略字段保持原值）。
- 添加 `needs maintainer` 前，必须在同一 PR 主讨论说明为什么需要维护者、由维护者完成哪项操作。用两行「介入原因：…」「维护者任务：…」，例如「介入原因：原查询控制器已移除，作者的补丁无法直接合入。」「维护者任务：把例句移到 Swift 词条视图，验证开关后更新原分支。」按当前事实填写，不照抄示例。已有等价且仍适用的两行说明可复用，否则由 Bot 先说明并核对结果。所有入口传 `explanation` 评论链接；已接手开发用 `in progress`。
- 公开主讨论 `preview comment` 传 `purpose`（`answer`/`request`/`decision`/`result`/`notice`）；纯内部进展在 `decide` 记 `progress:"unchanged"`，不发阶段播报。
- 已合入 `dev` 但尚未发正式版的完整修复：**保持 Issue 开放**，先发说明附 PR 链接与下版发布计划，再标 `fixed in next release`（见[发布跟进](patrol-and-ops.md#发布跟进)）。
