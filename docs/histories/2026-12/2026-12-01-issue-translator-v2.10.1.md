## 2026-12-01 | 任务：更新翻译工作流至 v2.10.1

**Links:** [执行计划](../../exec-plans/completed/2026-12/2026-12-01-issue-translator-v2.10.1.md) · [Action 发布](https://github.com/tisfeng/issues-translate-action/releases/tag/v2.10.1) · [原评论](https://github.com/tisfeng/Easydict/pull/1425#issuecomment-7287845243)

### 执行上下文

- **Agent Name:** `Codex`
- **Model:** `Unknown`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

更新 Easydict 的翻译工作流到已发布的 v2.10.1，推送到 dev 并验证 5,022 字符的评论。

### 变更

- 普通翻译工作流引用 `v2.10.1`。
- fork review 发布工作流继续固定完整 SHA，更新到 v2.10.1 的提交 `798b346a9b1527727ec590549784ac0894127bfd`。

### 设计意图

两个入口使用同一发布版本。保留现有触发条件、权限和输入。

### 验证

- 两份 YAML 通过 `actionlint`，结构比较确认只有 Action 引用变更。
- 用 GitHub 发布归档回放原评论。真实 Google 翻译接收 4,927 与 91 字符两段，均返回 HTTP 200。分隔空白在合并时恢复，本地端点收到一条英文回复。
- 回放在本地运行，保留 PR 原有评论和运行记录。

### 受影响文件

- `.github/workflows/issue-translator.yml`
- `.github/workflows/fork-review-comment-translator.yml`

### 后续事项

- 新建评论触发的工作流从默认分支读取更新后的引用。
