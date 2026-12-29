# Worktree 集成回执

直接提交或完成 rebase/merge 后读取，以实际 Git 状态为准，简洁汇报核心事实即可（无需套用固定表格，也不必每次附完整提交正文）：

- 源分支、目标分支与目标 checkout、源提交数、rebase/merge/push 实际状态、最终 SHA 以及源/目标 worktree 最终状态。
- 如涉及临时 worktree 清理或从 detached HEAD 创建/复用源分支，一并说明结果。
- 实际运行的验证命令与结果（仅运行 `git diff --check` 时注明）。
- 若本轮新建了提交，附带 `git-commit` 核心提交事实（hash、标题/摘要与 `--shortstat`）；若经 rebase 改写了多个源提交，列出最终各提交 hash/标题及范围 `git diff --shortstat <target>...<source>`。
