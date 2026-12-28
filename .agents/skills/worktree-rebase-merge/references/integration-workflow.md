# Worktree 集成协议

`<worktree-skill-dir>` 指实际加载的本 Skill 目录。

## 预检与目标解析

运行只读脚本采集源/目标事实（未传 `--target` 时实时查询 `origin`/唯一远程的 `HEAD`，失败或歧义时只报告候选并停止）：

```bash
python3 "<worktree-skill-dir>/scripts/collect-integration-facts.py" \
  --source <source-path> [--target <target-branch>] [--source-branch <detached-candidate>]
```

核对 `schema_version`、`mode`、源/目标 OID、`status`、进行中操作、`target.selected`/`checkouts`、`source_branch` 与 `range`。

本地目标分支必须存在；多个干净目标 worktree 选第一个，全部为脏时记录路径与 status 并按下方暂停。

## 挂接 Detached HEAD

`git branch --show-current` 为空时：

1. 记录 HEAD 与完整 status，依次从 staged diff、unstaged/untracked、`git log <target>..HEAD` 推断意图（全部为空且无提交时停止，不建空分支）。
2. 按 [`git-commit` 统一分支命名](../../git-commit/references/branch-naming.md) 生成并用 `validate` 校验分支名。
3. 候选不存在时 `git switch -c <branch>`，指向原 detached commit 且未被占用时 `git switch <branch>`，否则向命名工具请求下一候选；绝不覆盖现有分支，挂接后确认 HEAD 与工作区状态不变。

## 提交与脏目标暂停

- **源与目标相同**：仅调用 `git-commit`，不查找或新建目标 worktree。
- **普通集成**：用 `git-commit` 提交获准源变更（新建提交标 `created-this-run`，已有干净提交标 `preexisting-source-commit`；无可提交内容且源仍脏时停止）。
- **脏目标暂停**：目标仅存在脏 worktree 时先完成源分支与源提交并在 rebase/merge 前暂停；报告源 hash、脏目标路径与改动文件，待用户清理确认“继续”后重新采集续办。

## Rebase 与 Merge

1. **冻结范围**：核对 `git log --oneline <target>..<source>` 与 `git diff --stat <target>...<source>`。
   - 路径限制须检查范围内每个提交触及的路径（含后续撤销者），范围不符时停止（不用 `reset`/交互式 rebase/`cherry-pick` 静默改写）。
2. **执行 rebase**：在源 worktree 运行 `git -c rebase.updateRefs=false rebase <frozen-target-oid>`。
   - 遇冲突仅处理允许路径上的机械冲突并只暂存已解决文件，其余停止并保留现场。
3. **rebase 后复核**：确认源干净并运行 `git diff --check <frozen-target-oid>...HEAD`。
   - 线性范围用 `git range-diff` 复核补丁，预检 `merge_commits` 非空时确认原手工冲突解决未丢失。
   - 构建/测试按仓库规则执行并记录。
4. **执行 merge**：在干净目标 worktree 运行 `git merge <source>`。
   - 无现有目标 worktree 时在仓库外创建临时目录 `git worktree add <temporary-path> <target>` 并复验干净后合并。合并后删除临时 worktree。
   - 冲突/失败时保留现场与路径并停止（除非明确要求，不强制 `--no-ff`、squash 或 push）。
