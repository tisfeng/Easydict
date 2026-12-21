## 2026-12-20 | 任务：由维护 Bot 回复并解决审查线程

- **Links:** [OCR 线程回执](https://github.com/tisfeng/Easydict/pull/1465#discussion_r4993709506)、[github/gh-aw #35726](https://github.com/github/gh-aw/issues/35726)
- **Context:** `Codex / GPT-6 / macOS 27.2.1 / Xcode 未使用`

### 目标

避免推送修复后遗漏开放线程，确保回复与 Resolve 均由 easydict-bot 执行。

### 关键决策与变更

- 通用提交和审查流程负责触发与判断，项目入口负责身份、保护、回执和重试。
- 仅解决线程的安装令牌同时请求 Pull requests 和 Contents 写权限，限 Easydict。普通评论不扩大授权。
- GitHub 对同一 App 返回的评论作者是 Bot，resolvedBy 是带 [bot] 后缀的 User。按各自字段验证。

### 验证

- [PR #1465](https://github.com/tisfeng/Easydict/pull/1465) 上三组安装令牌查询 viewerCanResolve 都返回 false，不能单独据此否决。
- 在明确授权下用 Pull requests 写令牌回复，用两项写权限令牌解决。实际 mutation 与回读均为已解决，resolvedBy 为 easydict-bot[bot]。
- 本次只处理已核实的漏译，未解除 PR 的 UI 验收要求。未对同一线程反复重开测试其他权限组合。
