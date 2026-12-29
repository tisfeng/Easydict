## 2026-12-20 | 任务：自动评论与审查线程的身份核验

- **Links:** [PR #1465](https://github.com/tisfeng/Easydict/pull/1465)、
  [12-20 回复身份](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-12/2026-12-20-bot-followup.md)、
  [12-20 线程回读](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-12/2026-12-20-bot-review-threads.md)
- **Context:** `Codex / GPT-6 / macOS 27.2.1 / Xcode 未使用`

### 目标

避免自动回复被误认成维护者本人发言，并能在中断后识别已完成的步骤。

### 关键决策与变更

- 发布流程选择版本和对象，项目维护入口处理身份、写入和回执。去重时保留旧身份的有效记录，排除翻译副本。
- 普通回复与解决审查线程分开核验。解决线程时才请求额外的 Contents 写权限，范围限本仓库。
- 同一应用的评论作者类型为 Bot，resolvedBy 则是带 [bot] 后缀的 User，需按字段分别判断。

### 验证

- [PR #1465](https://github.com/tisfeng/Easydict/pull/1465) 上三组安装令牌查询 viewerCanResolve 都返回 false，不能单独据此否决。
- 在明确授权下用 Pull requests 写令牌回复，用两项写权限令牌解决。实际 mutation 与回读均为已解决，resolvedBy 为 easydict-bot[bot]。
- 本次只处理已核实的漏译，未解除 PR 的 UI 验收要求。未对同一线程反复重开测试其他权限组合。
