# PR 证据收集与刷新

## PR 身份与初始快照

1. 接受 `https://github.com/<owner>/<repo>/pull/<number>`、`<owner>/<repo>#<number>` 或当前仓库 checkout 内的编号；缺参或歧义时先澄清，并确认 Git、已认证 `gh` 与兼容 Python 可用。
2. 优先运行单次收集（大 PR 可追加 `--out <task-temp>/snapshot.json` 复用与分片读取）：

```bash
python3 "<review-pr-skill-dir>/scripts/pr_review_api.py" collect --repo <base-owner>/<base-repo> --pr <number>
```

3. 核对 `mode: collect` 与 PR 身份一致；checks 必须绑定冻结 `headRefOid`，空 checks 集合不视为绿色 CI；保留 `summary.context.coverage` 缺口。需求提炼与 `--issue`/`--issue-comments` 见[问题背景与功能核对](problem-review.md)。
4. **手动回退**：仅在 `pr_review_api.py` 不可用时使用——`gh pr view` 冻结 `number`/`url`/`headRefOid`/`baseRefName`/`baseRefOid` → GraphQL 全分页读取 `reviewThreads` 及回复与 `gh pr checks --json bucket,link,name,state,workflow` → 结束时再次 `gh pr view` 核对上述 5 个身份字段未漂移。

## 代码范围与语义审查

本地准备冻结 base/merge-base/remote head 后，按配套 `review` 的 [commit/range 协议](../../review/references/commit-range-snapshot.md) 用原生只读 `git` 命令读取 diff（不用本地 latest-base merge HEAD 替代 remote head）：

```bash
git -C <prepared-checkout> merge-base --all <frozen-base-sha> <remote-head-sha>
git -C <prepared-checkout> diff --name-status --find-renames <frozen-merge-base> <remote-head-sha>
git -C <prepared-checkout> diff --binary --full-index --unified=5 --no-ext-diff --no-textconv <frozen-merge-base> <remote-head-sha>
```

- **`git_objects` 模式**：本地分支领先远程 head 时，源码、测试与调用链须通过 `git show <review-head-sha>:<path>` 与 `git ls-tree -r --name-only <review-head-sha>` 读取，报告链接使用准确远程 SHA，不得把当前工作区状态或本地领先测试结论归属给远程 PR；收尾复验本地 `HEAD` 未漂移。
- **验证与 CI**：绑定同一 `headRefOid` 且全通过的 checks 可作证据，仍须按仓库规则、高风险发现或未覆盖路径补充针对性验证（默认不 `--watch`）。历史 patch 空白检查使用 `git diff --check <frozen-merge-base> <remote-head-sha>`。
- **修前/修后对照**：PR 引入归因对比 `frozen-merge-base` 与远程 head；集成结果对比 `frozen-base` 与集成候选（叠加 follow-up 时分别记录原候选与最终候选 SHA 及结果）。运行时对照仅在干净隔离环境执行；无法本地复现或受限于 `git_objects`/只读模式时标为验证限制。
- **红 CI 归因**（必须按证据区分四类）：
  - `已确认由 PR 引入`：同条件 `merge-base` 通过且证据指向 PR 改动（可附注 `base` 是否同挂）。
  - `基线既有失败（非本 PR 引入）`：准确 `merge-base` 或无分叉 `base` 同根因失败。
  - `目标 base 也存在同类失败（PR 是否引入未确认）`
  - `归因未确认`
- **开放线程评估**：结合远程 head 与调用链判定为 `成立`、`部分成立`、`不成立`、`已过时/不适用` 或 `需要产品决策`。

## 最终刷新

输出结论前立即运行：

```bash
python3 "<review-pr-skill-dir>/scripts/pr_review_api.py" refresh \
  --repo <base-owner>/<base-repo> --pr <number> \
  --expected-head <head-sha> --expected-base-sha <frozen-base-sha> \
  --expected-pr-fp <sha256> --expected-context-fp <sha256> \
  --expected-threads-fp <sha256> --expected-checks-fp <sha256>
```

- `unchanged: true` 时可复用冻结证据。
- 发现变化时按变更项局部更新：head 变化需重新准备并重审 diff/finding/对照；base 变化重冻范围并复核红 CI 归因；描述/issue/讨论变化重核目标与方案；thread/reply 变化更新评论条目；checks 变化更新 CI 状态。
- 处理完新活动后须再刷新一次直至无未检查项；持续漂移或读取失败时停止并如实报告已审查 SHA 与未覆盖范围。
