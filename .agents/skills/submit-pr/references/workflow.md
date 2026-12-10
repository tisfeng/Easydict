# submit-pr 工作流契约

执行前阅读；[`submit_pr.py`](../scripts/submit_pr.py) 需 Python 3.10+ 解释器（全部子命令与参数见 `--help`）。

## 拓扑与分支规则

- **拓扑解析**：只接受指向 `github.com` 的 SSH/HTTPS remote（不支持多 push URL）。未指定时按 fork 网络与 push/upstream 配置解析；存在歧义时停止并要求显式 `--repo`、`--base-remote`、`--base` 或 `--head-remote`。
- **保护分支**：base branch、GitHub default branch 与 `--protected-branch` 均为保护分支。
  - 当前分支与 base 或 default 同名时一律拒绝（即使传了不同 `--head-branch` 也须先切任务分支）；显式 `--head-branch` 也不得与保护分支同名。
  - 当前分支已是默认 Conventional 非保护分支或与显式非保护 `--head-branch` 同名时直接复用；处于其他保护分支、非 Conventional 分支或 detached HEAD 时须传 `--head-branch`（detached 下 `apply` 直接创建/更新分支 ref 而不切换 checkout）。
- **范围校验**：`apply` 要求工作树完全干净，fetch 精确 base 后校验 `<base-remote>/<base>` 为 `HEAD` 祖先且范围非空；调用方须自行确认语义范围正确。

## 标题、正文与关联证据

- **标题与模板**：英文 Angular `type(scope): subject`；正文严格使用[固定模板](../assets/pull_request_template.md)五段结构（若仓库规则冲突则停止）：
  1. `背景 / Context`：动机、目标与约束。
  2. `变更内容 / Changes`：实际实现变化（不重复验证结果）。
  3. `关联 Issue / Linked Issues`：有证据的关联 Issue/PR 及其关系。
  4. `验证 / Verification`：实际检查与结果（未执行说明原因）。
  5. `验证附件 / Verification Media`（旧纯截图参数沿用 `截图 / Screenshots`）：录屏、截图或补传提示，非 UI 修改无附件且无缺口时为 `N/A`。
- **语言**：1) 当前请求明确偏好；2) 当前对话主要语言；3) 英语（与仓库硬约束冲突时停止询问）。模板标题、PR 标题、命令、路径、SHA 与检查名保留原文，预览时标明语言及来源。
- **关联证据与 `--issue-policy`**：
  - 预览前用 `git log` 与只读 `gh` 查询关联 Issue/PR 并剔除误匹配，以 `--issue 'REF 关系说明'` 与 `--related-pr URL '关系说明'` 传入（无证据留空）。
  - `--issue-policy` 默认 `neutral`（不主动写 `Fixes`/`Closes`/`Resolves`）；`allow` 显式允许；`forbid` 同时扫描正文与 `base..HEAD` 提交信息并要求创建后 `closingIssuesReferences == []`。

## 验证附件交付

- **媒体选择**：静态界面/主题/终态用截图；动画、流式输出、手势或多步交互优先短录屏。优先复用本次验证已脱敏的截图/视频/链接。
- **CLI 参数**：UI 改动传 `--ui-change`；已有 HTTPS URL 传 `--screenshot '描述' URL` / `--video '描述' URL`（GitHub 视频 URL 独占段落以触发内嵌播放器）；本地文件传 `--screenshot-file '描述' PATH` / `--video-file '描述' PATH`（同类描述互异，非空且对 base 仓库有写权限；无写权限时先在网页上传再传 URL）；缺口传 `--media-incomplete`（兼容 `--screenshots-incomplete`）。
- **建后补传与部分失败恢复**：
  - 禁止直接运行 `gh pr edit --attach`（会写回旧正文）；须先 `gh pr view` 确认无人并发修改，在 GitHub 网页上传附件取得 URL 后，使用 `gh pr edit <number> --repo <repo> --body-file <file>` 更新正文，并核实渲染页图片/视频可正常加载播放。
  - 若 `apply` 部分上传失败并返回已创建 PR URL 与 `attachment_warning`，禁止重复新建 PR，先读回同一 PR 再补传缺失项。

## 远程写入与验证

- `apply` 始终用冻结 SHA 与唯一验证 push URL 执行 `--no-follow-tags` 推送（不 force push），显式参数创建 PR；若已有恰好 1 个字段一致的开放 PR 则幂等复用（远程 head 为其祖先时快进；领先、分叉、多 PR 或字段不匹配均停止）。
- 创建或复用后脚本复验 `OPEN`、base/head 分支与 SHA、仓库身份与 `isCrossRepository`、title/body/`isDraft` 及 `forbid` 下的 `closingIssuesReferences == []`；仅 `pr_verification.status == "passed"` 时可报告已验证。
