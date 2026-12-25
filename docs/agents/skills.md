# 外部 Skill 资产

## 管理与边界

- 受管 Skill 清单、版本与 hash 见 `skills-lock.json`，完整快照保存在 `.agents/skills/`，供离线审查与执行。
- 普通任务禁止手工修改受管快照或 `skills-lock.json` 中的 hash；仅在用户明确要求升级时通过安装器同步。
- `release-easydict`、`maintainer-inbox` 与 `submit-issue` 是项目专属 Skill，不进入 `skills-lock.json`。
- 同步或升级后须核对目录 hash、`skills-lock.json` 与项目专属 Skill，并运行 `.agents/scripts/agent-preflight.py` 及受影响 Skill 测试。

精简或重构项目专属 Skill 前，逐项核对原有内容选择、输出格式、授权边界、失败恢复和验收规则。保留对应入口与可执行检查，关键行为补回归测试。删除或放宽规则须说明理由和影响。

## 来源基线：`tisfeng/skills`

- **核对日期**：2026-12-25
- **其余五项的版本与引用**：`v0.20.3`（tag `788e6acd2dd00c8bd4fa8ebf9f267a55ed772510`，peeled commit `47aa56dc3543df9f1576ca1863679f3ae334880b`）
- **review-pr**：锁定 `tisfeng/skills` 提交 `9f60908368a4966c1e0134a59da473dbdad4db6f`，包含自动关单证据采集。远端尚无该提交时须从持有该对象的本地来源安装。
- **安装命令**（仓库根目录执行；若默认 npm cache 权限异常，传独立 `npm_config_cache`）：

```bash
npx -y skills@1.5.25 add \
  https://github.com/tisfeng/skills/tree/v0.20.3 \
  --skill code-maintenance git-commit review submit-pr worktree-rebase-merge \
  --agent codex --yes --copy --full-depth

npx -y skills@1.5.25 add \
  https://github.com/tisfeng/skills/tree/9f60908368a4966c1e0134a59da473dbdad4db6f \
  --skill review-pr --agent codex --yes --copy --full-depth
```

- 统一分支命名规范只在 [branch-naming.md](../../.agents/skills/git-commit/references/branch-naming.md) 维护。
- `code-maintenance` 默认只读检查近 7 天最多 50 个提交，指定每日巡检时可从上次成功的提交继续。

## PR 模板同步

升级 `submit-pr`、调整其正文规范或修改 [GitHub 默认 PR 模板](../../.github/pull_request_template.md)时，以受管的 [Skill 模板](../../.agents/skills/submit-pr/assets/pull_request_template.md)和[写作规则](../../.agents/skills/submit-pr/references/workflow.md#标题正文与关联证据)为准，在同次变更中同步默认模板及[贡献指南](../../CONTRIBUTING.md)的相关说明。

预检比对二级标题及顺序。人工核对内容要求，保留邀请制、贡献说明和 Issue 关联规则，允许未使用 Agent 的贡献者省略 Agent 验证。关联章节改名时，验证邀请制 Bot 对新旧标题的识别。
