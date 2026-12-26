---
name: submit-issue
description: 适配 Easydict 仓库格式的 GitHub Issue 规划、查重、创建与幂等复用技能（支持 bug 与 feature 模板，bug 强制校验应用版本号与日志 ZIP）。创建 PR 使用 submit-pr；日常维护与回复使用 maintainer-inbox。
---

# 提交 Easydict GitHub Issue

规划、查重并创建或幂等复用 `tisfeng/Easydict` GitHub Issue。模板与仓库 [`.github/ISSUE_TEMPLATE/`](../../../.github/ISSUE_TEMPLATE/) 保持一致（仅支持 `bug` 与 `feature`，无 `dev` 模板），配合仓库自动翻译工作流使用 `--lang zh|en` 单语结构。

## 模式与原则

- **`plan`**：只读解析目标仓库与标签、搜索潜在重复 Issue（`potential_duplicates`）并生成预览。
- **默认**：先完成 `plan` 预览与查重，向用户确认（或命中已知审批边界）后执行 `apply` 并读回验证。

用户要求只读、暂缓或确认时立即停止；所有内容必须来自对话、源码定位或真实复现，**禁止编造应用版本号、设备信息、重现步骤或日志**，缺必填项时先补问用户。

## 主流程

1. 读取[工作流契约](references/workflow.md)确定类型（`bug` / `feature`）、语言（`zh` / `en`）、必填字段（`bug` 必须提供 `--app-version` 和 `--logs`）与脱敏要求；提交 Bug 或涉及截图、录屏时读取[附件交付与补传恢复](references/attachments.md)。
2. 确认单 Issue 单主题，收齐真实信息后运行 `plan`（`python3 -B .agents/skills/submit-issue/scripts/submit_issue.py plan ...`），向用户展示标题、标签、完整正文与疑似重复项；高度相似时先提示确认。
3. 获准后，若为 Bug，先通过 GitHub 网页编辑器上传原始日志 ZIP 或复用已有附件，将附件 URL 传给 `--logs`。两种类型均运行 `apply`（如有本地图片或录屏则加 `--screenshot-file`），执行新建或同标题幂等复用，并读回验证 `issue_verification.status == "passed"`。
4. 若需建后补传截图，按[附件交付与补传恢复](references/attachments.md)处理。最终报告 Issue URL、编号、仓库、类型、标签、`issue_action` 与附件结果。

## 安全红线

- 只支持 `github.com` 仓库；拓扑歧义、仓库归档或 Issues 关闭时停止，不向仓库写入临时文件。
- `bug` 类型必须提供具体 Easydict 版本号（如 `2.28.1`）；不得填写“最新 / latest / unknown”等占位词，也不得擅自用未实测版本猜测替代。
- `bug` 必须附带实际运行日志 ZIP。缺包时请用户从菜单栏「帮助 → 导出日志」获取。缺少有效附件链接、下载或验证失败时停止提交，禁止用摘要、占位文字或事后补传代替。
- 传入未知标签时停止；未获要求时不设 `assignee`、`milestone`、`project`。
- 遇多条同标题开放 Issue、同标题但正文/标签不一致或写后验证失败时停止，不覆盖现有 Issue 或重复新建。
- 仅在 `apply` 成功且 `issue_verification.status == "passed"` 后可报告 Issue 已提交并验证通过。
