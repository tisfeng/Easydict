# Worktree 集成协议

执行 `worktree-rebase-merge` 时读取。`<worktree-skill-dir>` 指实际加载的本 Skill 目录。

## 稳定预检

优先运行只读 helper（未传 `--target` 时实时查询 `origin`/唯一远程的 `HEAD` 解析默认分支，失败或歧义时只报告本地 symbolic ref 候选并停止，不静默信任缓存）：

```bash
python3 "<worktree-skill-dir>/scripts/collect-integration-facts.py" \
  --source <source-path> [--target <target-branch>] [--source-branch <detached-candidate>]
```

核对 `schema_version`、`mode`、源/目标 OID、`status`、进行中操作、`target.selected`/`checkouts`、`source_branch` 及 `range`。helper 只读，不判断用户授权，也不替代写入前复验。本地目标分支必须存在；多个干净目标 worktree 选第一个，全部为脏时记录路径与 status 并按下方暂停。

## 挂接 Detached HEAD

`git branch --show-current` 为空时：

1. 记录 HEAD 与完整 status，依次从 staged diff、unstaged/untracked、`git log <target>..HEAD` 推断意图；全部为空时停止。
2. 按 [`git-commit` 统一命名规范](../../git-commit/references/branch-naming.md) 生成并用 `validate` 校验分支名。
3. 候选不存在时 `git switch -c <branch>`，指向原 detached commit 且未被其他 worktree 占用时 `git switch <branch>`，否则向统一工具请求下一冲突候选；绝不移动或覆盖现有分支，挂接后确认 HEAD、staged、unstaged 与 untracked 完全不变。

## 提交与脏目标暂停

- 源与目标相同：仅调用 `git-commit`，不查找/建目标 worktree，不 rebase、merge、fetch、pull 或 push。
- 普通集成：用 `git-commit` 提交获准源变更（仅本次新创建提交标 `created-this-run`，已有干净提交标 `preexisting-source-commit`）；无可提交内容且源仍脏时停止。
- 目标只有脏 worktree 时先完成源分支与源提交，再在范围检查、rebase/merge 前暂停；报告源 hash、脏目标路径与文件及待续步骤，待用户清理说“继续”后重新采集状态续办（源无新变更时复用已有提交）。

## Rebase 与 Merge

- 冻结 `git log --oneline <target>..<source>` 与 `git diff --stat <target>...<source>` 范围；路径限制须检查范围内每个提交触及过的路径（含后续撤销者）。未限定提交时集成完整范围，与用户限定范围不符时停止，不用 `reset`/交互式 rebase/`cherry-pick` 静默改写。
- 在源 worktree 运行 `git -c rebase.updateRefs=false rebase <frozen-target-oid>`；冲突仅处理允许路径上的机械冲突并只暂存已解决文件，其余停止并保留现场。
- rebase 后要求源干净，运行 `git diff --check <frozen-target-oid>...HEAD`；线性范围用 `git range-diff` 复核补丁，预检 `merge_commits` 非空时须确认原手工冲突解决未丢失。超出 `git diff --check` 的构建/测试按仓库规则与授权执行并在回执记录。
- 合并在已有干净目标 worktree 执行；无目标 worktree 时在仓库外创建临时目录 `git worktree add <temporary-path> <target>` 并复验干净后合并。不使用 `update-ref`、`branch -f` 或切换其他 checkout 更新目标分支；运行 `git merge <source>`，除非明确要求不强制 `--no-ff`、squash、再次 rebase 或 push。合并后删除临时 worktree，冲突/失败时保留目录并报告恢复路径。
