---
title: "贡献指南"
---

欢迎用你熟悉的语言参与讨论，翻译 Bot 会协助沟通。即使不会写代码，也能帮忙复现问题或验证改动。提交 PR 前请先了解 [PR 邀请制](#pr-邀请制)。

- **反馈问题**　先搜索已有 Issue。报告 Bug 时附上版本、复现步骤和相关日志，上传前请移除隐私信息。提出建议时说明使用场景和期望结果。
- **参与维护**　可直接参与 Issue 讨论或审查 PR，无需报名。[正式维护者](https://github.com/tisfeng/Easydict/issues/1475)由团队根据持续贡献和协作情况邀请，暂不接受申请。
- **贡献署名**　采纳你的建议、问题定位或代码后，我们会将你列为相关提交的共同作者，即使原 PR 未合并。

## PR 邀请制

外部 PR [暂时实行邀请制](https://github.com/tisfeng/Easydict/issues/1493)，包括文档、翻译和草稿。已有 PR 不受影响。仓库写入者、获准直接提交的长期贡献者和 Bot 免邀。

1. 在已有或新建的 Issue 中说明使用场景、解决思路和你愿意承担的工作。
2. **等维护者明确邀请并收到 Bot 确认后再动手。** 认可需求、指派 Issue 或点赞都不算邀请。
3. 邀请发出后 30 天内，针对该项工作提交一个 PR，在「关联 Issue 与 PR」填写 `Refs #123` 或 Issue 链接。后续更新沿用该 PR，合并前仍需审查。

Bot 会说明原因并关闭未获邀请的 PR。已获邀请但漏填 Issue 时，补全原 PR 描述即可，核验通过后 Bot 会重新打开。误判请在原帖留言，无需重提。

## 新功能的取舍

请在 Issue 里举个例子，说明你想做什么，现有操作哪里不方便。比如「我每天要对照阅读几十段英文，希望复制译文时能一并保留原文」。

我们优先解决大家反复遇到的问题。评估方案时，会先看能否改进现有操作，再权衡新增按钮或设置带来的便利、对其他用户的影响和长期维护成本。

## 开始开发

[从源码构建](https://github.com/tisfeng/Easydict/blob/dev/docs/agents/build-and-test.md#从源码构建) · [项目约定](https://github.com/tisfeng/Easydict/blob/dev/AGENTS.md) · [设计文档](https://github.com/tisfeng/Easydict/blob/dev/docs/design-docs/README.md)

## 提交前的审查与验证

请先读懂全部改动，从用户实际入口验证目标场景、正常流程和关键边界。使用 Agent 时也一样。纯文档改动检查链接和格式即可。

- **手动提交**　默认从独立任务分支向 `dev` 发起 PR，按 [PR 模板](https://github.com/tisfeng/Easydict/blob/dev/.github/pull_request_template.md)说明改动和验证结果。
- **使用 Agent**　先完成[提交前确认](https://github.com/tisfeng/Easydict/blob/dev/docs/agents/submit-pr.md)，再按 [`submit-pr`](https://github.com/tisfeng/Easydict/blob/dev/.agents/skills/submit-pr/SKILL.md) 创建或更新 PR。

提交后请跟进审查意见，修复后重新验证。合并后请保持 Issue 开放，包含改动的正式版发布后系统会自动关闭。

---

[参与本地化](/zh/docs/localization/) · [编码规范](https://github.com/tisfeng/Easydict/blob/93d8984f4f626001cba37ccfa9f890de0189e80f/docs/agents/coding-guidelines.md) · [Agent 技能](https://github.com/tisfeng/skills)
