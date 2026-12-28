# Worktree 集成回执

直接提交或完成 rebase/merge 后读取，以实际 Git 状态为准，不重草或翻译已有提交信息。

## 集成结果

先输出“集成结果”，包含：

- 源分支、目标分支与目标 checkout；源提交数及集成模式（`direct-commit` / `existing-target-worktree` / `temporary-target-worktree`）。
- Rebase、Merge 与 Push 的实际状态（直接提交模式三项均写“未执行”）；源/目标 worktree 最终状态。
- 临时 worktree 路径与清理结果（如适用）；原始 detached commit 与源分支创建/复用情况（如适用）。
- 超出 `git diff --check` 的验证：实际命令与结果；未运行时写“未执行（本次仅运行 git diff --check）”或“未执行（直接提交模式）”。

## 提交回执

- 单源提交，或本轮 `git-commit` 拆分新建且未经 rebase 改写 OID 的提交，在集成结果后完整附加 `git-commit` 回执。
  - 单源复用已有提交（`preexisting-source-commit`）时动作写“本次未创建新提交；合并的是源分支已有提交”，提交后校验写“未执行（本次复用已有提交）”。
- 经 rebase 改写多个源提交或复用/混合已有多个源提交时：
  - 列出每个最终完整 hash 与 subject。
  - 用合并前冻结目标 OID 与 rebase 后源 OID 运行 `git diff --shortstat <target>...<source>` 生成范围统计（注明属本轮新建后 rebase 或复用已有提交），不以单条 message 代表整个范围。
  - `git-commit` 是提交统计与消息格式的唯一来源。
