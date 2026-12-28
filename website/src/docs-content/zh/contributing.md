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

请在 Issue 中用真实场景说明谁会受益、使用频率和现有功能的不足，无需估算人数。

我们优先解决共性需求。即使实现简单，收益有限的功能通常也不添加。请权衡对其他用户的影响和维护成本，优先复用现有交互或按需显示入口，避免增加不必要的设置。

## 开始开发

推荐在运行 macOS Tahoe 26.6 或更高版本的 Apple 芯片 Mac 上使用 Xcode 27。Xcode 26.6 的 `actool` 会在编译应用图标时失败。

1. 克隆仓库，切换到 `dev`。阅读 [AGENTS.md](https://github.com/tisfeng/Easydict/blob/93d8984f4f626001cba37ccfa9f890de0189e80f/AGENTS.md) 和[相关设计](https://github.com/tisfeng/Easydict/blob/93d8984f4f626001cba37ccfa9f890de0189e80f/docs/design-docs/README.md)，了解现有行为和调用关系。
2. 用 Xcode 打开 `Easydict.xcodeproj`，等 Swift Package Manager 按 `Package.resolved` 解析依赖后，选择 `Easydict` scheme 编译运行。
3. 经常调试划词或 OCR 时，建议运行 `./BuildTools/setup-team.sh` 配置本地 Apple Development 签名，避免每次重新构建后都要授权。脚本支持 Team ID、`--adhoc` 和 `--uninstall`。

## 提交前的审查与验证

- **自查改动**　审查最终 diff，确保能解释每项改动并独立排查问题，使用 Agent 时也一样。排除无关修改、本地配置、密钥和用户数据。行为变化请同步必要的测试和用户文档。
- **实际验证**　从用户日常入口验证目标场景、正常流程和关键边界。Agent 审查、自动测试和 CI 不能替代实测。纯文档等静态改动只需检查相关链接、格式或配置。
- **记录结果**　写明验证环境、步骤和结果，说明哪些行为未验证及原因。使用 Agent 提交 PR 前，须核对贡献者身份并完成[提交前确认](https://github.com/tisfeng/Easydict/blob/93d8984f4f626001cba37ccfa9f890de0189e80f/docs/agents/submit-pr.md)。

## 提交 Pull Request

- 按[命名规范](https://github.com/tisfeng/Easydict/blob/93d8984f4f626001cba37ccfa9f890de0189e80f/.agents/skills/git-commit/references/branch-naming.md)创建独立任务分支提交 PR，勿直接从 `dev` 或 `main` 发起。目标分支默认是 `dev`，除非维护者另有指定。每个提交聚焦一件事，使用 Angular-style 提交信息。
- 按 [PR 模板](https://github.com/tisfeng/Easydict/blob/dev/.github/pull_request_template.md)说明目的、改动、影响和验证结果。演示时请展示真实输入和结果。修改已有界面时，请并排展示前后截图。
- **合并后保持 Issue 开放。** PR 标题、正文和提交信息中不要用 `Closes`、`Fixes`、`Resolves` 等关键词，也不要在 Development 侧栏设置自动关闭。已解决的问题会标为 `fixed in next release`。包含该改动的正式版发布后，系统会自动通知参与者并关闭 Issue。

## 提交后

逐条回应 Codex 和其他审查者的意见。有效问题请修复并重新验证，有分歧时请提供证据继续讨论，保留未解决状态。更新后检查 CI、冲突和未解决的评论，复核演示与人工验证步骤，再请求复审。

人工审查没有固定时限，通常优先处理范围明确、验证充分的 PR。缺少验证、设计有明显缺陷或需要大量返工的 PR 可能会被关闭。维护者会综合正确性、产品方向、兼容性和维护成本决定是否合并。

---

[参与本地化](/zh/docs/localization/) · [构建与测试](https://github.com/tisfeng/Easydict/blob/93d8984f4f626001cba37ccfa9f890de0189e80f/docs/agents/build-and-test.md) · [编码规范](https://github.com/tisfeng/Easydict/blob/93d8984f4f626001cba37ccfa9f890de0189e80f/docs/agents/coding-guidelines.md) · [Agent 技能](https://github.com/tisfeng/skills)
