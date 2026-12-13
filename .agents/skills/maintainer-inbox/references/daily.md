# 维护晚报

由同一小时任务在每天北京时间 21:00 后首轮运行一次，沿用主入口排序、决策卡和三项上限，普通查询仍默认离线。

## 核对与交付

1. 读取 `~/.codex/easydict-maintenance/ledger.json` 和最新日报，汇总当天 Gmail 处理结果、自动回复、任务、PR 和失败回执。
2. 分页读取本仓库开放 Issue/PR 及自上次扫描以来的状态变化，仅对新增、变化、消失编号运行 `sync --numbers`（缺库时先 `sync`）。仅机器人翻译不升优先级。
3. 用 `list --all` 评估开放项，用 `list --queue` 恢复待决和在途动作；P0–P2 分级沿用原标准，完整修复待发布项移出待处理区。
4. 先完成发布跟进，再从 `list --daily`（已排除 `fixed in next release` 与 `release` 项）选取最多 3 个独立问题；展开第 1 项，汇总标签、待发布、已完成与关闭数量。
5. 写入 `daily/YYYY-MM-DD.md`（上海日期），原子替换 CSV、日报与 `ledger.json`。关键分页失败时保留原台账并注明缺口。

## 发布跟进

仅在维护者持续授权有效的日报任务中执行以下动作，其余情况改为建议：

- 对新合并 PR 核对关联 Issue，确认完整修复后记为 `release`（记录 PR、commit、时间）。稳定版尚未包含时，补标签 `fixed in next release`。
- 复查带 `fixed in next release` 的开放 Issue：核实稳定版已包含全部修复且无复发后，用原子 `close`（先说明具体修复版本，再以 `completed` 关闭）。
