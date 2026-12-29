# PR 本地准备与 latest-base

允许 Git 准备时读取。

## 分支与 remote 安全规则

- **contributor remote**：remote 名须与 PR head repository owner login 一致（同名 remote 指向他处时停止）。
- **默认本地模式（优先复用同名分支）**：
  - 按 actual upstream 仓库 URL 与分支核对关联（不凭分支名、PR 作者或 remote 别名替代）。
  - upstream 一致且分支干净：一致直接使用；落后远程仅 fast-forward；领先远程时保留本地提交，改以 `git_objects` 模式审查冻结远程 SHA。
  - 已关联同名分支分叉时停止；PR 源分支与 base 同名或为受保护分支名时，不复用同名分支，自动回退到隔离的 `review/pr-...` 审查分支。
  - 若该同名分支已在其他干净 worktree 打开，直接复用其 `checkout.path` 作后续 cwd；目标 worktree 脏或不可用时停止。
- **未关联同名分支**：
  - 本人 PR 且无 upstream 时可补设准确 upstream；upstream 不匹配时保留原分支并回退到隔离的 `review/pr-...` 审查分支。
  - 其他作者 PR 或冲突被占时，按[统一分支命名](../../git-commit/references/branch-naming.md)生成审查分支（既有 review 分支仅在干净、位于准确 head 且 tracking 匹配时复用）。
- **多阶段与 worktree**：
  - 默认本地模式后续运行须传首次回执 `checkout.branch` 给 `--reuse-branch`，并在回执 `checkout.path` 继续（head 变化后的新命名分支见[版本漂移](evidence-workflow.md#版本漂移)，`--merge-latest` 下领先即停止）。
  - 显式 `--worktree` 路径位于 `../.review-pr-worktrees/<repo>/pr-<number>[-merge]-<head-short-sha>`。\
    多阶段复用直接传相同 `--worktree`（及按需 `--merge-latest`）参数即可，不可与 `--reuse-branch` 同用；审查后保留分支和 worktree 供调试。

## 准备脚本

```bash
python3 "<review-pr-skill-dir>/scripts/prepare_pr.py" --expected-head <head-sha> --expected-base-sha <frozen-base-sha> --json <pr-ref>
python3 "<review-pr-skill-dir>/scripts/prepare_pr.py" --worktree --expected-head <head-sha> --expected-base-sha <frozen-base-sha> --json <pr-ref>
```

- 使用 `collect` 顶层 `headRefOid` 和 `baseRefOid` 填入两个 expected 参数，同时传 `--pr-json <file>`。手动取证时省略文件并使用已核实的实时 SHA。
  仅在明确授权更新最新 base、解冲突或审查集成时追加 `--merge-latest`。
- 核对回执 `status: prepared`，确认 repo/number/head/base/merge-base/checkout/upstream 与快照一致。
  - 区分远程 `review.head_sha` 与 `checkout.head_sha`（`review.mode` 为 `checkout`、`git_objects` 或 `integration`）。
- `failed` 回执保留现场，仅按[版本漂移](evidence-workflow.md#版本漂移)重试。`git_objects` 仅限成功准备了领先的关联分支。

## latest-base 与冲突处理

- 无 `--merge-latest` 授权时，即使 GitHub 报冲突或 base 领先仍按冻结远程 head 审查（可用只读 `git merge-tree <frozen-merge-base> <frozen-base-sha> <remote-head-sha>` 辅助预判冲突）。
- 授权 `--merge-latest` 前说明可能产生本地 merge commit（本地模式沿用所选分支 `git merge --no-edit`；`--worktree --merge-latest` 使用隔离 merge 分支）。
- 合并遇冲突停下时，在实际准备 checkout 中检查 `git status --short`、`git diff --name-only --diff-filter=U` 与 `git diff --cc`。
  - 按语义解决并仅暂存已解决文件后执行 `git commit --no-edit`。
  - 需产品决策或无法安全解决时保留现场并停止。
- 交付前在 `checkout.path` 复验当前分支、HEAD、干净状态、upstream，以及 `git_objects` 祖先或集成结果身份，保留该目录供调试。
