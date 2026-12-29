# PR 证据收集、问题核查与刷新

## PR 身份与初始快照

1. 接受 `https://github.com/<owner>/<repo>/pull/<number>`、`<owner>/<repo>#<number>` 或当前仓库 checkout 内的编号；缺参或歧义时先澄清，并确认 Git、已认证 `gh` 与兼容 Python 可用。
2. 运行单次收集（推荐加 `--out <task-temp>/snapshot.json` 供 `prepare_pr.py --pr-json` 与 `refresh --snapshot` 复用；`<task-temp>` 与线程 `PLAN.json` 须建在仓库外临时目录如 `mktemp -d`，避免污染工作树，审查结束后清理）：

```bash
python3 "<review-pr-skill-dir>/scripts/pr_review_api.py" collect \
  --repo <base-owner>/<base-repo> --pr <number> \
  --out <task-temp>/snapshot.json
```

3. 核对 `mode: collect` 与 PR 身份一致。
   - 顶层 `baseRefOid` 是目标分支实时 SHA（`baseRef.target.oid`，核对 `refs/heads/` 与分支名），用于准备和刷新。
     `prBaseRefOid` 与 `pr.baseRefOid` 保留 PR 元数据，可能滞后。两值不同本身不触发重试。无法确认实时引用时停止完整审查并说明缺口。
   - 核对 `state` 与 `isDraft`：非 `OPEN`（`CLOSED`/`MERGED`）的 PR 按只读复盘输出，不执行 `apply-threads` 或合并/关闭建议；`Draft` PR 标注草稿状态，不得给出“当前可合并”。
   - checks 必须绑定冻结 `headRefOid`（空 checks 集合不视为绿色 CI）。
   - 检查 `summary.context.coverage` 与 `summary.truncated`（远程 `files`/`commits` 被截断时优先以本地 Git 为准，只读模式下明示未完整覆盖且禁止据此给出完整通过结论）。
   - 检查 `summary.issue_closure`。分别核实文本候选与 GitHub 返回的关联，结合宿主规则、目标分支和合并方式判断实际影响。命中不自动阻止合并，也不授权改写、关单或解除关联。
4. **手动回退**：仅在 `pr_review_api.py` 不可用时使用。
   1. `gh pr view` 核对 `number`/`url`/`headRefOid`/`baseRefName`，另用 `git ls-remote --refs <base-repo-url> refs/heads/<baseRefName>` 冻结唯一精确匹配的目标分支 SHA。
   2. GraphQL 全分页读取 `reviewThreads` 及回复与 `gh pr checks --json bucket,link,name,state,workflow`。
   3. 核查完整标题、正文、全部提交的完整消息及分页的 `closingIssuesReferences`，报告来源和缺口。
   4. 结束时重复上述身份与实时分支查询。

## 版本漂移

- 分页期间 head 改变、准备失败且 `snapshot_drift: true` 或刷新 `changed_fields` 含 `head` / `base` 时，
  自动沿用原仓库、PR 和 issue 范围重新 `collect` 到新文件。每次重新检查身份、状态与授权，再用新快照重新准备。
  全程共享两次重试额度（首次之外），耗尽则保留现场并报告每轮 SHA。禁止删掉 expected 参数、直接采信 fetch 结果或重放写操作。
- head 更新后重新审查完整 diff、发现、测试与线程。base 更新或改目标时重新核对主张、唯一 merge-base、受影响差异与 CI 归因。
  沿用原只读或 worktree 限制。普通关联分支只可快进，按 head 命名的分支在 head 变化后重新选取并保留旧分支。
  身份不明、分叉、本地修改或集成冲突时停止，不按漂移处理。

## 自动关单证据

`collect` 与每次 `refresh`（含 `--out` 摘要）均返回 `summary.issue_closure`。

- `matches` 标明 `source`（`title`、`body`、`commit`）、提交 `sha`（仅提交）、关键词起始行 `line`（从 1 开始）、片段 `match`（最多 512 字符）、`repo`、`number` 与 `example`。同一目标可有多个来源。提交按页读取完整 `message`，仅保留摘要与命中，`commit_count` 为读取条数。
- 宿主可直接加载 [issue_closure.py](../scripts/issue_closure.py) 调用 `scan(text, repository)`，返回相同命中列表（不含来源和 SHA）。中性提及不计入候选。close、fix、resolve 的词形、链接、GH- 编号及宽松分隔均作为待核查线索。围栏、行内代码、缩进、引用与 HTML 注释中的示例仅作启发式标记，仍需核对原文。
- `closingIssuesReferences` 独立列出 GitHub 返回的仓库、编号与链接。文本候选不能证明 GitHub 将关单，缺少文本候选也不能排除已有的关联。
- `coverage: complete` 仅表示已覆盖返回的证据。`partial` 时按 `gaps` 补查，刷新会将 `issue_closure` 列入 `unchecked_fields`。分页失败或 head 漂移时重新采集，禁止把失败当作无命中。

## 问题背景、主张核查与价值判断

- 阅读 PR 标题与完整描述，取得所有实际 closing issue 及用户指定问题的正文，提炼触发场景、期望结果、关键验收条件与非目标并附来源。
- 部分修复按明确范围评价并检查是否过度关闭 issue。
- 引用标签或作者自称不自动代表已完成，无 issue 时可基于 PR 描述与项目契约建立目标（不足标为推断，不反向从 diff 编造需求）。
- `pr_review_api.py` 默认采集 closing issue 与标题/正文直接引用（`mentioned`，代码块内引用需人工补齐）。缺来源或讨论可能影响复现、范围或验收时，在 `collect` 追加可重复参数（短编号 `#N` 按 PR base 仓库解析）：
  - `--issue OWNER/REPO#NUMBER`
  - `--issue-comments OWNER/REPO#NUMBER`（未读取时保留 `not_requested`，不得声称已读讨论）
- `bodies_collected` 仅代表文本已采集，保留 `partial`、`permission_denied`、`unavailable`、`not_issue` 等覆盖缺口。
- **阅读 PR diff 前**，基于冻结 `base` 源码与背景材料核查 PR/Issue 关键主张（根因、触发条件、受影响路径、是否在冻结 `base` 已修；复杂 PR 可用短表，**主张核查不重复计入代码问题数**），并给出价值判断：**值得解决** / **仅部分值得解决**（说明应收敛范围）/ **不值得解决／建议关闭** / **待维护者决定**。
  - 若已有确凿证据证实问题不成立、基线已修或明确非目标，且核对变更文件清单未发现夹带其他有效修复，跳过逐行实现深审与参考方案构思，仅只读核查开放线程与 CI（不执行回复/关闭线程）、运行最终刷新并输出关闭建议。
- **防锚定参考方案与方案判断**：问题值得解决且改动非琐碎（或存在架构争议）时，推荐在细读完整 PR diff 前先基于核实目标、验收条件、冻结 `base` 源码与既有架构独立构思一条**最小参考方案**（改动入口、核心思路、边界与验证点）；探索性或纯局部改动可灵活切入、先读 diff 再对照审视更优解。\
  展开完整 diff 后与参考方案对照并给出明确判断：
  - **方案好**：实现方向合理、无根本架构缺陷，质量不逊于参考方案（可直接采纳）或仅需局部补齐（在此基础上修改优化）。
  - **方案不好**：问题成立但实现思路不佳、引入高风险或返工代价高于重写；建议关闭原 PR 并说明原因与重写思路。
  - 证据不足时标为**证据不足**；有具体缺陷/风险按 P 级 finding 报告，无缺陷但存在低风险更优解放入待确认决策 `Q`。

## 代码范围、验证与 CI 归因

- 本地准备冻结 base/merge-base/remote head 后，在 `<prepared-checkout>` 内按配套 `review` 的[commit/range 协议](../../review/references/commit-range-snapshot.md)对 `<frozen-merge-base> <remote-head-sha>` 读取完整文件清单、raw diff 与空白检查（不用本地 latest-base merge HEAD 替代 remote head）。
- **`git_objects` 模式**：本地分支领先远程 head 时，源码、测试与调用链须通过 `git show <review-head-sha>:<path>` 与 `git ls-tree -r --name-only <review-head-sha>` 读取，报告链接使用准确远程 SHA，不得把当前工作区状态或本地领先测试结论归属给远程 PR。
  - 收尾复验本地 `HEAD` 未漂移。

### 验证与修前/修后对照

绑定同一 `headRefOid` 且全通过的 checks 可作证据，仍须按仓库规则、高风险发现或未覆盖路径补充针对性验证（默认不 `--watch`）。

- **对照端点**：PR 自身归因对比 `frozen-merge-base`（Before）与远程 head（After）；集成场景对比 `frozen-base`（Before）与集成候选（After，叠加 follow-up 时分别记录原候选与最终候选 SHA 及结果）。
- **分级证据**：
  - **逻辑 / 代码 / CLI / 测试类**：在干净隔离环境用同一最小复现命令或回归测试，展示 Before 失败/旧行为与 After 通过/新行为及关键输出摘要。
  - **UI / 交互 / 视觉类**：同输入、同配置、同窗口状态留存 Before/After 对比截图路径与现象差异。
  - **无法本地运行**（只读模式、`git_objects` 限制、缺外部凭证、跨平台或外部不可信 PR 安全隔离）：不得笼统写“未实测”，须写明具体阻塞原因与静态替代证据（调用链、状态与边界分析等）。

### 红 CI 归因

必须按证据四选一：

- `已确认由 PR 引入`：同条件 `merge-base` 通过且证据指向 PR 改动（可附注 `base` 是否同挂）。
- `基线既有失败（非本 PR 引入）`：准确 `merge-base` 或无分叉 `base` 同根因失败。
- `目标 base 也存在同类失败（PR 是否引入未确认）`
- `归因未确认`

### 开放线程

开放线程按[线程检查、回复与关闭](thread-resolution.md)统一判定表评估。

## 最终刷新

所有完整 PR 审查在输出最终结论前必须运行（存在本地准备、验证、冲突处理、本地提交或线程操作时，在这些操作完成后立即运行）：

```bash
python3 "<review-pr-skill-dir>/scripts/pr_review_api.py" refresh \
  --snapshot <task-temp>/snapshot.json
```

- `--snapshot` 自动复用冻结的 repo/PR/head/base/四项指纹与本轮 `--issue`/`--issue-comments` 范围。
- 关单证据计入 PR 指纹，旧快照可直接刷新，首次会报告 PR 变化。核查后推进基线。
- 手工传参时必须同时提供 `--expected-head`、`--expected-base-sha` 与全部四项 `--expected-*-fp`（漏传字段时 `full_check: false` 且不会返回 `unchanged: true`）。
- `unchanged: true` 时可复用冻结证据。
- 发现变化时按变更项局部更新：
  - head 或 base 变化按[版本漂移](#版本漂移)处理。
  - PR/context 变化重核目标、主张与方案。
  - threads 变化更新评论条目。
  - checks 变化更新 CI 状态。
- 处理完新活动后须再刷新一次直至无未检查项（将本轮已处理的最新刷新结果存为新 `--out <task-temp>/refresh-next.json` 并推进 `--snapshot` 基线，同时保留初始快照作归因）；持续漂移或读取失败时停止并如实报告已审查 SHA 与未覆盖范围。
