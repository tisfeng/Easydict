## 2026-12-07 | 任务：升级受管 Skills 至 v0.12.0

**Links:** [Skills v0.12.0](https://github.com/tisfeng/skills/releases/tag/v0.12.0)

### 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Unknown`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

在上游发布 `v0.12.0` 后，通过临时 worktree 更新 `Easydict` 的 `dev` 分支上锁定的 `tisfeng/skills` 依赖并本地提交。

### 变更

- 通过 `skills@1.5.25` 从固定 tag `v0.12.0` 同步六项受管技能，实际变更落地于 `review`、`review-pr`、`submit-pr` 与 `skills-lock.json`（新增 `submit-pr` 验证截图/录屏附件支持并修复附件回读校验、跨 fork PR 复用与执行边界精简；补齐 `review` 与 `review-pr` 的审查意见批判性吸收与分诊规范）。
- 更新 `docs/agents/skills.md` 的来源基线版本、annotated tag / peeled commit 与安装命令。

### 设计意图

以固定 tag `v0.12.0`（peeled commit `2d1502065ae60f7e3928b05c776fc8e0fe97fd3b`）更新受管快照，保留 `fireworks-tech-graph`、项目专属技能及 `.claude/skills` 符号链接不变。

### 验证

- 六项技能共 50 个文件与固定 tag `v0.12.0` 隔离安装逐字节一致，独立重算的 SHA-256 与 `skills-lock.json` 一致。
- `python3.12 -m json.tool skills-lock.json`、`SKILL.md` frontmatter 与相对链接检查、`.claude/skills` 符号链接检查、`compileall`、`bash -n` 与 `git diff --check` 通过。
- 安装版受管技能单元测试全部通过（`git-commit` 27 项、`worktree-rebase-merge` 6 项、`review-pr` 79 项、`review` 7 项、`submit-pr` 19 项，共 138 项）。

### 受影响文件

- `.agents/skills/review/`
- `.agents/skills/review-pr/`
- `.agents/skills/submit-pr/`
- `skills-lock.json`
- `docs/agents/skills.md`
- `docs/histories/2026-12/2026-12-07-upgrade-skills-v0.12.0.md`

### 后续事项

- None（本次仅本地提交至 `dev`，未推送远端）
