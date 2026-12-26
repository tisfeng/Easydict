---
title: "贡献指南"
---

## 如何参与

欢迎用母语或你最熟悉的语言提交 Issue、参与讨论和审查 PR。翻译 Bot 会协助沟通。想提交 PR，请先了解 [PR 邀请制](#pr-邀请制)。

## 反馈问题

请先搜索已有 Issue。反馈缺陷时，请提供版本、复现步骤和相关日志，上传前移除隐私信息。提出建议时，请描述实际场景和期望结果。

## 参与项目维护

你可以从感兴趣的 Issue 或 PR 开始，帮助用户解决问题、复现 Bug、讨论功能需求、审查代码或验证改动。这些工作不一定需要会写代码，也无需提前报名或等待分配任务。

正式维护者由项目团队根据持续的实际贡献和协作情况邀请，目前不接受直接申请。详情请参阅[欢迎参与 Easydict 项目维护](https://github.com/tisfeng/Easydict/issues/1475)。

## 贡献与署名

如果你不熟悉项目代码，提一个详细的 Issue 就很好了。能帮我们复现问题的步骤、一个真实的使用场景，或者一个好的解决思路，都是有价值的贡献。

**只要你的建议被采纳，你就可以成为相关提交的共同作者（Co-author）。** 你不必是 Issue 或 PR 的发起人，也不必亲自写代码。

比如，你在别人的 Issue 下提出了解决思路，或在审查 PR 时给出了更自然的译文。如果你的补充信息帮助我们定位并修复了问题，也可以署名。

有时 PR 的思路很好，但结合项目现有设计，重新实现会更合适。我们会说明原因和后续安排。即使原 PR 没有合并，只要采用了你的实质贡献，同样会邀请你署名。

署名完全自愿。如果你不希望署名，或希望使用特定的公开名字，请在讨论中告诉我们。我们可以使用 GitHub 提供的 `noreply` 邮箱，无需公开私人邮箱。

## PR 邀请制

目前待审查的 PR 较多，外部 PR [暂时实行邀请制](https://github.com/tisfeng/Easydict/issues/1493)，包括文档、翻译和草稿。已有 PR 不受影响。仓库写入者以及获准直接提交的长期贡献者和 Bot 免邀。

1. 先搜索或新建 Issue，说明使用场景、解决思路和你愿意承担的工作。也可以在别人的 Issue 下认领。
2. 等维护者明确邀请并收到 Bot 确认后再动手。确认需求、指派 Issue 或点赞都不代表发出邀请。
3. 在邀请发出后的 30 天内提交一个 PR，在模板的「关联 Issue 与 PR」中填写对应的 Issue 编号。邀请仅适用于该项工作，后续更新沿用同一个 PR，合并前仍须审查。

Bot 会说明原因并关闭未获邀请的 PR。如果已获邀请但漏填了 Issue，请直接补全原 PR 描述，核验通过后 Bot 会重新打开。遇到误判请在原帖留言，无需重复提交。

## 新功能的取舍

开发前请先在 Issue 里讨论谁会受益、使用频率和现有功能的不足。一个真实场景就很有帮助，无需估算用户人数。

我们优先考虑有共性的需求。对于受益用户极少的功能，即使实现简单，也要权衡实际收益、对其他用户的影响和长期维护成本。收益有限时，通常不予添加。优先复用现有交互，或只在相关场景显示入口，让不需要它的人可以照常使用。新增设置开关也会增加选择负担。

## 代码贡献要求

如果你还不熟悉项目或缺少相关开发经验，提交详细的 Issue 就好。受邀提交 PR 时，请遵循以下要求。

- 开发前请先沟通目标和实现方向，阅读 [AGENTS.md](https://github.com/tisfeng/Easydict/blob/93d8984f4f626001cba37ccfa9f890de0189e80f/AGENTS.md) 和相关模块的现有设计。
- 确保能解释每项改动、独立排查问题、验证实际效果并跟进审查意见。
- 保持范围聚焦，不混入无关修改、本地配置、密钥或用户数据。
- 缺少必要验证、设计存在明显缺陷、引入不必要复杂度或需要大量返工的 PR 可能会被关闭。

## 使用编程 Agent

使用 Agent 不会转移贡献者的责任。提交者应理解最终代码，确认改动符合项目架构、代码规范和实际需求，并排除无关修改、虚构实现或未经验证的假设。

### Skill

常用 Skill，包括 `review`、`review-pr`、`submit-pr`、`git-commit` 和 `worktree-rebase-merge` 等，由 [`tisfeng/skills`](https://github.com/tisfeng/skills) 统一维护。具体能力、安装和使用方式以上游文档为准；Easydict 的项目专属规则仍以 [`AGENTS.md`](https://github.com/tisfeng/Easydict/blob/93d8984f4f626001cba37ccfa9f890de0189e80f/AGENTS.md) 为准。

## 开始开发

项目使用 Swift Package Manager 管理依赖。推荐使用 Xcode 27（需搭载 Apple 芯片且运行 macOS Tahoe 26.6 或更高版本的 Mac）。Xcode 26.6 编译应用图标时会在 `actool` 失败。步骤如下：

1. 克隆仓库并切换到 `dev` 分支。
2. 使用 Xcode 打开 `Easydict.xcodeproj`，等 Xcode 按工程的 `Package.resolved` 解析依赖后，选择 `Easydict` scheme 编译运行。
3. 经常调试划词或 OCR 时，建议配置本地 Apple Development 签名（避免 ad-hoc 重建重置权限）：运行 `./BuildTools/setup-team.sh`（支持传 Team ID、`--adhoc` 或 `--uninstall`）。

修改前请先理解涉及的实际行为、调用关系和架构边界。

## 提交 Pull Request

- 使用 Agent 提交 PR 时，须先按[提交前确认](https://github.com/tisfeng/Easydict/blob/93d8984f4f626001cba37ccfa9f890de0189e80f/docs/agents/submit-pr.md)检查贡献者身份并完成必要确认。
- PR 默认以 `dev` 为目标分支；维护者指定其他目标时以其为准。
- 提交 PR 时使用独立任务分支作为来源分支，不直接使用 `dev` 或 `main`。这项要求仅适用于 PR 来源分支，不限制日常本地提交。
- 分支命名统一遵循 [`git-commit` 分支命名规范](https://github.com/tisfeng/Easydict/blob/93d8984f4f626001cba37ccfa9f890de0189e80f/.agents/skills/git-commit/references/branch-naming.md)。
- 提交使用 Angular-style 格式，并保持单个提交语义聚焦。
- PR 应说明目的、主要变化、影响范围和验证结果。UI 变化请附截图或录屏；行为变化请同步必要测试和用户文档。

### 关联与关闭 Issue

在 PR 模板的「关联 Issue 与 PR」中填写 `Refs #123` 或 Issue 链接。请勿在 PR 标题、正文或任何提交信息中使用 `Closes`、`Fixes`、`Resolves` 等自动关闭关键词，也不要在 Development 侧栏设置自动关闭。

**PR 合并后，请保持 Issue 开放。** 已解决的问题会标记为 `fixed in next release`。包含该改动的正式版发布后，我们会自动通知并关闭相应的 Issue。

## 提交前的审查与验证

对于 Agent 参与的改动，提交 PR 前必须仔细审查最终 diff，并在实际使用场景中验证。至少覆盖原问题或目标场景、正常流程和受影响的关键边界；Agent 审查、自动测试和 CI 都不能替代实际场景验证。

请在 PR 中写明验证环境、步骤、结果和未验证项。纯文档或其他静态修改按实际范围完成链接、格式或配置检查即可；不要把未运行的构建或测试写成已通过。

## 提交后的审查流程

本项目会为 GitHub Pull Request 启用 Codex Automatic reviews。PR 进入审查阶段后，Codex 会按照适用的 [`AGENTS.md`](https://github.com/tisfeng/Easydict/blob/93d8984f4f626001cba37ccfa9f890de0189e80f/AGENTS.md) 规则提供额外审查；也可以通过 [`@codex review`](https://learn.chatgpt.com/docs/third-party/github) 请求审查。

请先逐条甄别并处理 Codex 和其他审查者的意见：

- 有效问题应修复并重新验证。
- 不准确或不适用的评论不必盲从，但应回复原因，并提供代码、测试或运行证据。
- 有分歧时继续讨论，不要只为清空状态而直接将讨论标记为已解决。
- 更新代码后检查 CI、冲突和剩余评论，确认没有无人回应或尚未处理的有效问题。

自动审查是额外的质量检查，不能替代贡献者自查、测试、分支保护或维护者的最终判断。

## 审查周期与处理优先级

当前活跃维护者数量有限，待审查的 PR 较多，因此人工审查周期可能较长，也无法承诺固定处理时间。等待期间请主动自查 diff、处理 CI 和冲突、回复审查意见、补齐验证证据；准备完成后可以简要说明进展并请求复审。

范围明确、证据充分的高质量 PR 通常会被优先处理，例如：

- 明确修复可复现的 bug，或解决具体且已充分说明的问题。
- 改动聚焦，代码清晰，并符合现有架构与代码规范。
- 提供自动测试或可靠的实际场景验证结果，且 CI 通过。
- 审查意见已充分处理，没有无人回应或尚未处理的有效开放问题。

优先处理不代表必然合并；维护者仍会根据正确性、产品方向、兼容性和维护成本作出最终判断。

## 详细文档

- [参与本地化](/zh/docs/localization/) · [Localization guide](/docs/localization/)
- [产品与技术设计](https://github.com/tisfeng/Easydict/blob/93d8984f4f626001cba37ccfa9f890de0189e80f/docs/design-docs/README.md)
- [构建与测试](https://github.com/tisfeng/Easydict/blob/93d8984f4f626001cba37ccfa9f890de0189e80f/docs/agents/build-and-test.md)
- [编码规范（代码质量、Swift/API 与本地化）](https://github.com/tisfeng/Easydict/blob/93d8984f4f626001cba37ccfa9f890de0189e80f/docs/agents/coding-guidelines.md)
- [Agent 开发入口](https://github.com/tisfeng/Easydict/blob/93d8984f4f626001cba37ccfa9f890de0189e80f/AGENTS.md)
