# 维护晚报

[定时维护](automation.md)或手动请求指定交付晚报时，按以下流程执行。沿用主入口排序，仅需维护者决定的事项使用决策卡。普通查询仍默认离线。

## 核对与交付

1. 读取 `~/.codex/easydict-maintenance/ledger.json` 和最新日报，汇总当天 Gmail 处理结果、分支更新回执（见 `status.branches`）、自动回复、任务、PR 和失败回执。
2. 分页读取本仓库开放 Issue/PR 及自上次扫描以来的状态变化，仅对新增、变化、消失编号运行 `sync --numbers`（缺库时先 `sync`）。仅机器人翻译不升优先级。
3. 用 `list --all` 评估开放项，用 `list --queue` 恢复待决和在途动作；P0–P2 分级沿用原标准，完整修复待发布项移出待处理区。
4. 先完成发布跟进，再从 `list --daily`（已排除 `fixed in next release` 与 `release` 项）选取最多 3 个独立问题；展开第 1 项，汇总标签、已完成与关闭数量。已修复待发布项单列，不占三个名额。
5. 写入 `daily/YYYY-MM-DD.md`（上海日期），原子替换 CSV、日报与 `ledger.json`。关键分页失败时保留原台账并注明缺口。

## 发布跟进

定时维护发现合并时立即跟进，晚报复核遗漏。以下公开操作仅在维护者授权内执行。

- 核对已合并 PR、实际进入 dev 的提交、关联 Issue 及最新稳定版。仅完整实现且稳定版尚未包含时，按[状态变更说明](labels.md)先在原帖说清完成的内容、关联 PR 和下版发布计划，再标 `fixed in next release`，记为 `release`（记录 PR、commit、时间和评论 URL）。例如“已在 #1451 中支持 Antigravity CLI 本地翻译，下个版本就可以用了。”已有标签但遗漏回复时仅补说明，已有等价说明不重复。局部修复、仅关联或尚未合并不得承诺发布。
- 复查带 `fixed in next release` 的开放 Issue：核实稳定版已包含全部修复且无复发后，用原子 `close`（先说明具体修复版本，再以 `completed` 关闭）。
