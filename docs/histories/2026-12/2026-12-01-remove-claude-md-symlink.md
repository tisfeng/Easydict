## 2026-12-01 | 任务：移除 `.claude/CLAUDE.md` 软链

**Links:** none

### 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Unknown`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

移除不再需要的 `.claude/CLAUDE.md` 软链，同时保留 `.claude/skills` 软链，并清理主工作树 `.tmp` 中的过期临时文件。

### 变更

- 删除 `.claude/CLAUDE.md`（原指向 `../AGENTS.md`）。
- 保留 `.claude/skills -> ../.agents/skills` 软链不变。
- 清理主工作树 `.tmp` 中的旧构建日志、回执草稿与 `asc-workflow.json` 运行副本（不进入版本控制）。

### 设计意图

Claude Code 已支持直接读取 `AGENTS.md`，无需继续维护 `CLAUDE.md` 软链；保留 `.claude/skills` 以维持项目级 Skill 发现兼容性。

### 验证

- `ls -la .claude`：确认仅保留 `skills -> ../.agents/skills`。
- `git grep -n 'CLAUDE\.md' -- ':!docs/histories/*' ':!docs/exec-plans/*'`：确认仓库现行文件无 `.claude/CLAUDE.md` 引用。
- `git diff --check`：通过。
- 本次未运行 Xcode 构建或测试（未触及源码、测试或工程配置）。

### 受影响文件

- `.claude/CLAUDE.md`（删除）
- 本记录

### 后续事项

- None
