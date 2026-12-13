# 提交 PR 前的贡献者确认

Agent 向 `tisfeng/Easydict` 创建 PR（含草稿）或更新已有 PR 时，在执行
[`submit-pr`](../../.agents/skills/submit-pr/SKILL.md) 的任何写操作前完成以下检查。
只读预览和独立的本地开发、提交无需确认。

1. 用本次提交所用的 GitHub 账号执行
   `gh repo view tisfeng/Easydict --json viewerPermission`，以目标仓库的权限为准。
   仅 `ADMIN`、`MAINTAIN` 免除此项确认。其他权限或无法核实身份时，向用户展示下方提示并暂停。
2. 等用户明确选择。最初的“提交 PR”请求不能代替确认。未确认时不得为提交 PR
   自动提交、推送、上传附件、创建或更新 PR。选择改提 Issue 时先准备草稿，不自动发布。
3. 确认后继续原流程，仍须完成[审查与验证](../../CONTRIBUTING.md#提交前的-review-与验证)。
   同一账号、目标和改动范围在本次提交中只确认一次；任一发生变化时重新检查。

## 提示

> 如果你不熟悉项目代码，或无法独立审查和验证 AI 生成的改动，建议先提交详细的 Issue。
>
> 请确认你已阅读[贡献指南](../../CONTRIBUTING.md)，理解并审查了全部改动，完成了相应验证，并愿意跟进审查意见。
>
> - 改提 Issue（推荐）
> - 我已确认，继续提交 PR
> - 取消
