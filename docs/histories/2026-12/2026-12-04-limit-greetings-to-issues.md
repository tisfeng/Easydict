## 2026-12-04 | 任务：仅保留 Issue 欢迎评论

**Links:** [失败的 Greetings 运行](https://github.com/tisfeng/Easydict/actions/runs/47162143523) · [GitHub 政策公告](https://blog.github.com/changelog/2026-12-02-github-actions-will-block-pull-request-target-by-default-in-affected-public-repo/)

### 执行上下文

- **Agent Name:** `Codex`
- **Model:** `GPT-6`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

移除 `Greetings` 的 `pull_request_target` 触发，仅保留 Issue 欢迎评论。

### 变更

- 将工作流触发设为 `issues`，移除 PR 欢迎文案和 `pull-requests: write` 权限。

### 设计意图

GitHub 的公开仓库策略在任务创建前拦截了 PR 欢迎工作流。保留 Issue 路径及其写入评论所需的 `issues: write` 权限。

### 验证

- `actionlint .github/workflows/greetings.yml` 和 `git diff --check` 通过。
- 比较修改前后的 YAML，确认差异仅涉及 PR 触发、PR 权限和 PR 文案。

### 受影响文件

- `.github/workflows/greetings.yml`

### 后续事项

- 线上 Issue 触发尚未验证。
