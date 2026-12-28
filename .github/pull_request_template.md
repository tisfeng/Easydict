> [!IMPORTANT]
> **外部 PR 暂时实行邀请制，包括草稿。** 请先在 Issue 中讨论并获得维护者邀请，在下方「关联 Issue 与 PR」填写编号。Bot 会自动关闭未经邀请的 PR。漏填时直接补全原描述，核验通过后会重新打开。
>
> **External PRs, including drafts, are temporarily by invitation only.** Wait for a maintainer’s invitation and include the issue number under “Related Issues & PRs”. The bot closes uninvited PRs. If you forgot the link, edit this PR to have it checked again.

> 新功能请先在 Issue 中讨论，尤其是新增控件、设置项或改变默认行为时。请阅读[贡献指南](https://github.com/tisfeng/Easydict/blob/dev/CONTRIBUTING.md)，确保理解并验证了所有改动。还不熟悉代码时，提交详细的 Issue 就很好。
>
> Please discuss new features in an issue first, especially new controls, settings, or changes to defaults. Read the [contribution guide](https://github.com/tisfeng/Easydict/blob/dev/CONTRIBUTING.md) and make sure you understand and test every change. If you’re new to the codebase, a detailed issue is enough.

> 即使 PR 最终由我们重新实现，只要采用了你的实质贡献，我们也会邀请你成为共同作者。
>
> If we use your approach in a rewrite, we’ll still invite you to be a co-author.

## 为什么修改 / Why

<!-- 用 1–3 句话说明问题、影响和目标。新功能请说明谁会受益、对其他人的影响，以及新增入口或改变默认行为的必要性。
In 1–3 sentences, describe the problem, its impact, and your goal. For features, explain who benefits,
how others are affected, and why any new controls or changes to defaults are needed. -->

## 主要变更 / Key Changes

<!-- 按重要性列出行为变化和兼容性风险，通常 1–3 条。
List the most important behavior changes and compatibility risks first. Usually 1–3 bullets suffice. -->

## Agent 验证 / Agent Verification

<!-- 未使用 Agent 可删除本节。通过用户日常使用的入口实测核心功能，无法实测时说明原因和未验证的行为。
概括核心结果、未解决的失败和影响合并的验证缺口，通常 1–3 条，最多 5 条。
Delete this section if you did not use an agent. Test core behavior as a user would. If you
couldn’t, explain why and what remains untested. Summarize key results, unresolved failures,
and gaps that affect the merge decision in 1–3 bullets (5 maximum). -->

## 人工验证 / Manual Verification

<!-- 简述人工验证结果或未验证的原因。待确认项用清单写明操作和预期。通常 1–3 条，最多 5 条，无需人工验证时可删除本节。
Summarize manual checks or explain why you skipped them. Use a checklist with steps and expected
results for pending checks. Aim for 1–3 items (5 maximum). Omit if no manual checks are needed. -->

## 效果演示 / Demo

<!-- 从用户实际入口展示核心功能的输入和结果。演示 CLI 时，在终端运行文档中的命令并展示真实输出。
已有界面改动请并排展示同条件下的前后截图。新界面可附截图或录屏，可关闭的功能也请展示关闭状态。
无可演示的行为变化时可省略本节。更新 PR 时请复核演示和人工验证步骤。
Show real input and results through the usual user entry point. For a CLI, run the documented
commands in a terminal and show the output. Compare existing UI side by side under the same
conditions. For new UI, include a screenshot or recording. Show the disabled state when applicable.
Omit this section if there is no behavior change to demonstrate. Recheck the demo and manual steps
when updating the PR. -->

## 关联 Issue 与 PR / Related Issues & PRs

<!--
填写邀请对应的 Issue，免邀且无关联时可留空。可附相关 PR，简述每项关联。
可用 Refs #<issue-number>、完整 Issue 链接或 owner/repo#<issue-number>。
PR 标题、正文和提交信息中请勿使用 Closes、Fixes、Resolves 等关键词，也不要在 Development 侧栏设置自动关闭。
合并后请勿手动关闭 Issue。包含该改动的正式版发布后，我们会自动关闭。

Include the invitation issue. Leave blank only if exempt and no issue applies.
Link related PRs if relevant and briefly explain each connection.
Use Refs #<issue-number>, a full issue URL, or owner/repo#<issue-number>.
Avoid Closes, Fixes, and Resolves in the PR title, description, and commit messages.
Don’t set up automatic closure in the Development sidebar. Leave the issue open
after merge. We’ll close it automatically once the change ships in a stable release.
-->

-
