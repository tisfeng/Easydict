# 外部 Skill 资产

## 管理与边界

- `skills-lock.json` 登记的 6 个受管 Skill（`code-maintenance`、`git-commit`、`review`、`review-pr`、`submit-pr`、`worktree-rebase-merge`）以完整快照保存在 `.agents/skills/`，供离线审查与执行。
- 普通任务禁止手工修改受管快照或 `skills-lock.json` 中的 hash；仅在用户明确要求升级时通过安装器同步。
- `release-easydict` 与 `maintainer-inbox` 是项目专属 Skill，不进入 `skills-lock.json`。
- `.claude/skills` 指向 `.agents/skills`，不是独立副本。
- 同步或升级后须核对目录 hash、`skills-lock.json`、项目专属 Skill 与符号链接，并运行 `.agents/scripts/agent-preflight.py` 及受影响 Skill 测试。

## 来源基线：`tisfeng/skills`

- **核对日期**：2026-12-07
- **版本与引用**：`v0.13.0`（tag `cb6ebcfbe5716bd49ceb9a2e86bad725eff78f40`，peeled commit `6ac1e2bd91e31207a49e178313ec98ed6f043714`）
- **安装命令**（仓库根目录执行；若默认 npm cache 权限异常，传独立 `npm_config_cache`）：

```bash
npx -y skills@1.5.25 add \
  https://github.com/tisfeng/skills/tree/v0.13.0 \
  --skill code-maintenance git-commit review review-pr submit-pr worktree-rebase-merge \
  --agent codex --yes --copy --full-depth
```

- 统一分支命名规范只在 [branch-naming.md](../../.agents/skills/git-commit/references/branch-naming.md) 维护。
- `code-maintenance` 包含按技术栈条件生效的规则，完整保留快照并在执行时只采用适用于 Swift/macOS 的部分。
