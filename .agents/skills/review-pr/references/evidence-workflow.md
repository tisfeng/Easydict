# PR 证据收集、问题核查与刷新

## PR 身份与初始快照

1. 接受 `https://github.com/<owner>/<repo>/pull/<number>`、`<owner>/<repo>#<number>` 或当前仓库 checkout 内的编号；缺参或歧义时先澄清，并确认 Git、已认证 `gh` 与兼容 Python 可用。
2. 运行单次收集（推荐加 `--out <task-temp>/snapshot.json` 供 `prepare_pr.py --pr-json` 与 `refresh --snapshot` 复用）：

```bash
python3 "<review-pr-skill-dir>/scripts/pr_review_api.py" collect \
  --repo <base-owner>/<base-repo> --pr <number> \
  --out <task-temp>/snapshot.json
```

3. 核对 `mode: collect` 与 PR 身份一致；checks 必须绑定冻结 `headRefOid`（空 checks 集合不视为绿色 CI）；检查 `summary.context.coverage` 与 `summary.truncated`（远程 `files`/`commits` 被截断时优先以本地 Git 为准，只读模式下明示未完整覆盖且禁止据此给出完整通过结论）。
4. **手动回退**：仅在 `pr_review_api.py` 不可用时使用——`gh pr view` 冻结 `number`/`url`/`headRefOid`/`baseRefName`/`baseRefOid` → GraphQL 全分页读取 `reviewThreads` 及回复与 `gh pr checks --json bucket,link,name,state,workflow` → 结束时再次 `gh pr view` 核对上述 5 个身份字段未漂移。

## 问题背景、主张核查与价值判断

- 阅读 PR 标题与完整描述，取得所有实际 closing issue 及用户指定问题的正文，提炼触发场景、期望结果、关键验收条件与非目标并附来源；部分修复按明确范围评价并检查是否过度关闭 issue；引用标签或作者自称不自动代表已完成，无 issue 时可基于 PR 描述与项目契约建立目标（不足标为推断，不反向从 diff 编造需求）。
- `pr_review_api.py` 默认采集 closing issue 与标题/正文直接引用（`mentioned`，代码块内引用需人工补齐）。缺来源或讨论可能影响复现、范围或验收时，在 `collect` 追加可重复参数（短编号 `#N` 按 PR base 仓库解析）：
  - `--issue OWNER/REPO#NUMBER`
  - `--issue-comments OWNER/REPO#NUMBER`（未读取时保留 `not_requested`，不得声称已读讨论）
- `bodies_collected` 仅代表文本已采集，保留 `partial`、`permission_denied`、`unavailable`、`not_issue` 等覆盖缺口。
- 审查代码前核查 PR/Issue 关键主张（根因、触发条件、受影响路径、是否在冻结 `base` 已修；复杂 PR 可用短表，**主张核查不重复计入代码问题数**），并给出价值判断：**值得解决** / **仅部分值得解决**（说明应收敛范围）/ **不值得解决／建议关闭** / **待维护者决定**。即使价值偏低，明确请求的完整 PR 审查仍须按[完成与停止条件](../SKILL.md#完成与停止条件)走完全流程。

## 代码范围、验证与 CI 归因

- 本地准备冻结 base/merge-base/remote head 后，在 `<prepared-checkout>` 内按配套 `review` 的[commit/range 协议](../../review/references/commit-range-snapshot.md)对 `<frozen-merge-base> <remote-head-sha>` 读取完整文件清单、raw diff 与空白检查（不用本地 latest-base merge HEAD 替代 remote head）。
- **`git_objects` 模式**：本地分支领先远程 head 时，源码、测试与调用链须通过 `git show <review-head-sha>:<path>` 与 `git ls-tree -r --name-only <review-head-sha>` 读取，报告链接使用准确远程 SHA，不得把当前工作区状态或本地领先测试结论归属给远程 PR；收尾复验本地 `HEAD` 未漂移。
- **验证与修前/修后对照**：绑定同一 `headRefOid` 且全通过的 checks 可作证据，仍须按仓库规则、高风险发现或未覆盖路径补充针对性验证（默认不 `--watch`）。PR 引入归因对比 `frozen-merge-base` 与远程 head；集成结果对比 `frozen-base` 与集成候选（叠加 follow-up 时分别记录原候选与最终候选 SHA 及结果）。运行时对照仅在干净隔离环境执行；受限于 `git_objects`/只读或环境无法复现时标为验证限制。
- **红 CI 归因**（必须按证据四选一）：
  - `已确认由 PR 引入`：同条件 `merge-base` 通过且证据指向 PR 改动（可附注 `base` 是否同挂）。
  - `基线既有失败（非本 PR 引入）`：准确 `merge-base` 或无分叉 `base` 同根因失败。
  - `目标 base 也存在同类失败（PR 是否引入未确认）`
  - `归因未确认`
- 开放线程按[线程检查、回复与关闭](thread-resolution.md)统一判定表评估。

## 最终刷新

所有完整 PR 审查在输出最终结论前必须运行（存在本地准备、验证、冲突处理、本地提交或线程操作时，在这些操作完成后立即运行）：

```bash
python3 "<review-pr-skill-dir>/scripts/pr_review_api.py" refresh \
  --snapshot <task-temp>/snapshot.json
```

- `--snapshot` 自动复用冻结的 repo/PR/head/base/四项指纹与本轮 `--issue`/`--issue-comments` 范围；手工传参时必须同时提供 `--expected-head`、`--expected-base-sha` 与全部四项 `--expected-*-fp`（漏传字段时 `full_check: false` 且不会返回 `unchanged: true`）。
- `unchanged: true` 时可复用冻结证据。
- 发现变化时按变更项局部更新：head 变化需重新准备并重审 diff/finding/对照；base 变化重冻范围并复核红 CI 归因；PR/context 变化重核目标、主张与方案；threads 变化更新评论条目；checks 变化更新 CI 状态。
- 处理完新活动后须再刷新一次直至无未检查项（将本轮已处理的最新刷新结果存为新 `--out <task-temp>/refresh-next.json` 并推进 `--snapshot` 基线，同时保留初始快照作归因）；持续漂移或读取失败时停止并如实报告已审查 SHA 与未覆盖范围。
