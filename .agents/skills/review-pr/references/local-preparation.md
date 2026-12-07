# PR 本地准备与 latest-base

仅在允许 Git 准备的 PR 审查中读取；不用于绕过只读、不改 Git 状态或不切分支限制。

## 分支与 remote 安全

- contributor remote 名须与 PR head repository owner login 完全一致（同名 remote 指向他处时停止）。
- 默认本地模式优先复用 PR head 同名分支：upstream 校验以实际 remote 仓库 URL 和分支为准（不用同名分支、PR 作者或 remote 别名代替核验）。一致直接复用，落后仅 fast-forward；新建分支自动 tracking `<owner>/<head-branch>`。
- 已关联同名分支干净且领先远程 head 时保留本地提交并以 `git_objects` 模式审查冻结远程 SHA；分叉、受保护分支名或与 base 同名时停止，不静默另建分支。
- 已关联同名分支在其他干净 worktree 打开时直接复用并记其 `checkout.path` 为后续 cwd（保留原 checkout 状态，目标脏或不可用时停止）。
- 未关联同名分支：确认本人 PR 且无 upstream 时可补设准确 upstream；本人分支 upstream 不匹配时停止；其他作者或无法确认且冲突/被占时按 [统一分支命名](../../git-commit/references/branch-naming.md) 生成审查分支。既有 review 分支只在干净、位于准确 head 且 tracking `<owner>/<head-branch>` 时复用，否则停止。
- 多阶段 review 须将首次回执 `checkout.branch` 传给 `--reuse-branch` 并继续在回执路径工作（`--merge-latest` 下仍要求准确位于远程 head，领先即停止）。显式 `--worktree` 路径位于 `../.review-pr-worktrees/<repo>/pr-<number>[-merge]-<head-short-sha>`；审查后保留分支和 worktree 供调试。

## 准备 helper

普通本地与显式 worktree 准备（仅明确授权更新最新 base、解冲突或审查集成时追加 `--merge-latest`；已有 `collect --out` 文件时可传 `--pr-json <file>` 省去重复 `gh pr view`）：

```bash
python3 "<review-pr-skill-dir>/scripts/prepare_pr.py" --expected-head <head-sha> --json <pr-ref>
python3 "<review-pr-skill-dir>/scripts/prepare_pr.py" --worktree --expected-head <head-sha> --json <pr-ref>
```

须校验 `status: prepared` 且 repo/number/head/base/merge-base/checkout/upstream 与快照及本地状态一致。注意区分冻结远程 `head_sha`/`review.head_sha` 与 `checkout.head_sha`（`review.mode` 为 `checkout`、`git_objects` 或 `integration`）；`failed` 回执保留现场而不自动清理。

## 普通审查、latest-base 与冲突恢复

- 无 latest-base 授权时，即使 GitHub 报冲突或 base 领先仍按冻结远程 head 审查；可用 `git merge-base --is-ancestor <frozen-base-sha> <remote-head-sha>` 与只读 `git merge-tree <frozen-merge-base> <frozen-base-sha> <remote-head-sha>` 辅助判断。
- 授权 `--merge-latest` 前说明可能创建本地 merge commit（本地模式沿用所选分支 `git merge --no-edit`，仅显式 `--worktree --merge-latest` 使用隔离 merge 审查分支）。
- 合并遇冲突停下时在实际准备 checkout 中检查 `git status --short`、`git diff --name-only --diff-filter=U` 与 `git diff --cc`，按语义解决并仅暂存已解决文件后 `git commit --no-edit`；需产品决策或无法安全解决时保留现场并停止。
- 若准备后怀疑本地状态漂移，复验当前分支、HEAD、干净状态、upstream，以及 `git_objects` 祖先关系或 latest-base merge 的双 parent 身份。
