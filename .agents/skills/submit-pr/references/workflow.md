# submit-pr 工作流契约

执行前阅读；[`submit_pr.py`](../scripts/submit_pr.py) 需 Python 3.10+ 解释器（全部子命令与参数见 `--help`）。

## 拓扑与分支规则

- **拓扑解析**：只接受指向 `github.com` 的 SSH/HTTPS remote（不支持多 push URL）。未指定时按 fork 网络与 push/upstream 配置解析；存在歧义时停止并要求显式 `--repo`、`--base-remote`、`--base` 或 `--head-remote`。
- **保护分支**：base branch、GitHub default branch 与 `--protected-branch` 均为保护分支。
  - 当前分支与 base 或 default 同名时一律拒绝（即使传了不同 `--head-branch` 也须先切任务分支）；显式 `--head-branch` 也不得与保护分支同名。
  - 当前分支已是默认 Conventional 非保护分支或与显式非保护 `--head-branch` 同名时直接复用；处于其他保护分支、非 Conventional 分支或 detached HEAD 时须传 `--head-branch`（detached 下 `apply` 直接创建/更新分支 ref 而不切换 checkout；`inspect`/`--update-existing` 也可传 `--pr <number>` 直接锁定 PR 的真实 head 分支，不产生 `-2` 后缀分支）。
- **新建预览**：需要选取候选名时，`plan` 通过一次只读 `git ls-remote` 核对字面名和后缀候选，不 fetch。
  本地缺少判断祖先所需的远端提交时，先报告缺口。新建或幂等复用的 `apply` 必传 `--expected-plan-sha256 <plan_sha256>`，
  单独传 `--expected-head-sha` 已不足够。指纹锁定两端仓库、remote、分支与提交、标题、正文、草稿状态、Issue 策略及附件类型和描述。
  本地附件内容另行核实。执行时重新核查，目标变化或改选后缀时停止，重新预览后再执行。
- **范围校验**：`apply` 要求工作树完全干净，fetch 精确 base 后校验 `<base-remote>/<base>` 为 `HEAD` 祖先且范围非空；调用方须自行确认语义范围正确。

## 标题、正文与关联证据

- **标题与模板**：英文 Angular `type(scope): subject`；新建 PR 正文严格使用[固定模板](../assets/pull_request_template.md)五段结构（若仓库规则冲突则停止）：
  1. `背景 / Context`：动机、目标与约束。
  2. `变更内容 / Changes`：实际实现变化（不重复验证结果）。
  3. `关联 Issue / Linked Issues`：有证据的关联 Issue/PR 及其关系。
  4. `验证 / Verification`：实际检查与结果（未执行说明原因）。
  5. `验证附件 / Verification Media`（旧纯截图参数沿用 `截图 / Screenshots`）：录屏、截图或补传提示，非 UI 修改无附件且无缺口时为 `N/A`。
- **语言**：1) 当前请求明确偏好；2) 当前对话主要语言；3) 英语（与仓库硬约束冲突时停止询问）。模板标题、PR 标题、命令、路径、SHA 与检查名保留原文，预览时标明语言及来源。
- **关联证据与 `--issue-policy`**：
  - 预览前从任务上下文、`git log`、历史 PR 及其引用追溯原始 Issue，用 `gh issue list --repo OWNER/REPO --state all --search QUERY` 补查。逐一读原帖与讨论，区分直接相关、仅作背景和误匹配。已关闭的 Issue 也要核查，不能用历史 PR 替代原帖。
  - 新建用 `--issue 'REF 关系说明'` 和 `--related-pr URL '关系说明'` 分别列明，更新按下文的正文漂移流程保留原文并补漏。核对预览与已确认的关联清单，症状相似但根因未明时中性引用并注明待验证项。查无关联可留空，查询失败须报告缺口。
  - 用户或项目禁止自动关闭 Issue 时，新建和更新均须在 `inspect`、`plan`、`apply` 传入 `--issue-policy forbid`。`inspect` 也核查远程标题、正文与 `closingIssuesReferences`。发现冲突时停止并说明，不擅自改写历史提交。
  - `--issue-policy` 默认 `neutral`（不主动写 `Fixes`/`Closes`/`Resolves`）；`allow` 显式允许；`forbid` 同时扫描正文、标题与 `base..HEAD` 提交信息并要求最终 `closingIssuesReferences == []`。

## 关联 Issue 跟进

1. **核对范围** 新建、复用或更新后，读回 PR 正文，逐条核对 Issue 编号、仓库和关系。漏项按[已有 PR 更新与漂移检查](#已有-pr-更新与漂移检查)补齐。仅在 PR 写后核验通过且关联准确后，才进入回帖步骤。`plan`、仅预览和待确认任务不写入。
2. **确认授权** 回帖由 Agent 在 `submit_pr.py` 之外执行。新建 PR 核验通过后，仅在用户明确授权或其常设授权适用于本次跟进时，向授权范围内直接关联的 Issue 回帖，包括已关闭的 Issue。仅有提交 PR 的请求、正文引用或仓库写权限均不构成回帖授权。无直接关联、仅作背景或未授权时跳过。普通更新或复用不重复通知，明确要求补发或恢复同一已授权任务时只补缺项。
3. **逐帖执行** 写前核对实际 PR 状态、目标仓库与原帖类型，分页读取全部评论。无法核实目标或完成查重时跳过该帖并报告。已有维护者对同一 PR 的等价说明则复用其链接，自动引用事件和机器人消息不能替代。否则用 `gh issue comment NUMBER --repo OWNER/REPO --body-file FILE` 简述 PR 链接、改动、验证结果、当前状态和下一步。以用户偏好和项目规则为准，跨仓库使用完整链接并单独核对授权。不得泄露私信或日志中的隐私，不将提交等同于合并、修复或发布。
4. **核验与恢复** 读回评论核实作者、目标、内容与链接。逐项交付关联 Issue、已发或复用的评论 URL、跳过原因和失败项。超时或结果不明时先回查，未确认缺失不得重发。部分失败保留成功项并说明恢复方式，不重建 PR、不改变 Issue 状态或标签。

## 验证附件交付

- **媒体选择**：静态界面/主题/终态用截图；动画、流式输出、手势或多步交互优先短录屏。优先复用本次验证已脱敏的截图/视频/链接。
- **CLI 参数**：新建 PR 时 UI 改动传 `--ui-change`；已有 HTTPS URL 传 `--screenshot '描述' URL` / `--video '描述' URL`（GitHub 视频 URL 独占段落以触发内嵌播放器）；本地文件传 `--screenshot-file '描述' PATH` / `--video-file '描述' PATH`（同类描述互异，非空且对 base 仓库有写权限；无写权限时先在网页上传再传 URL）；缺口传 `--media-incomplete`（兼容 `--screenshots-incomplete`）。
- **建后补传与部分失败恢复**：
  - `pr_verification.status` 仅代表 PR 核验。附件部分失败或复用未上传时，`needs_media=true`，
    `pr_verification.attachments_status` 分别为 `partial_failure` 或 `skipped_reused_pr`。先核对已有附件，再按需补传。
  - 禁止直接运行 `gh pr edit --attach`（会写回旧正文）；须先 `gh pr view` 确认无人并发修改，在 GitHub 网页上传附件取得 URL 后，使用 `gh pr edit <number> --repo <repo> --body-file <file>` 更新正文，并核实渲染页图片/视频可正常加载播放。
  - 若 `apply` 部分上传失败并返回已创建 PR URL 与 `attachment_warning`，禁止重复新建 PR，先读回同一 PR 再补传缺失项。

## 已有 PR 更新与漂移检查

- **快照采集（`inspect`）**：只读定位唯一开放 PR（支持 `--pr <number>`，仍校拓扑与 `OPEN`；未显式传 `--base` 且未配置 `gh-merge-base` 时自动发现 head 关联的开放 PR 并采用其 `baseRefName`，存在多条不同 base 开放 PR 时报歧义停止）。调用 `gh pr view` 读取远程当前 `title`、`body`、`updatedAt`、`baseRefOid`、`headRefOid`、`isDraft`、`commits` 与 `files`，输出原始正文指纹 `body_sha256`、分节摘要、媒体摘要与机械漂移信号 `drift_signals`（`commits`/`files` 最多返回 100 项，仅作辅助信号，完整范围以冻结本地 Git 为准）。
- **推送前/后描述漂移检查（Description Drift Check）**：
  - **推送前**：对照最新 `base..HEAD` diff（含 `旧远程 head..HEAD` 增量）与当前验证结果，结合 `drift_signals` 逐项核对 `变更内容 / Changes`（及 `title`/`Context`）是否已过时或残留已删类名/文件/废弃方案、`验证 / Verification` 是否仍匹配当前 `HEAD` 实测结果、`关联 Issue / Linked Issues` 是否准确且符合 `--issue-policy`。若正文仍残留被删路径（含 `Linked Issues` 或无反引号路径）或已在 diff 中删除且不存在于 `HEAD` 的符号引用，`apply --update-existing` 默认拒绝推送，须先更新描述（若确需在描述中说明已移除对象，确认后显式传 `--allow-stale-references`）。
  - **推送后**：`apply --update-existing` 写后通过 `gh pr view` 复验 `OPEN`、目标 `headRefOid` 与 `baseRefOid`、最终 `title`/`body` 与 `forbid` 策略；即使本轮无实质漂移仅推代码，也须确认远程描述与最终 `base..HEAD` 一致。
- **保护维护者手工编辑与无损更新**：
  - 更新模式的正文修改统一使用单一入口 `--body-file <path|->`（支持 `-` 从 stdin 读入，保留原文换行；省略 `--body-file` 表示仅推代码或仅改标题，不动正文；禁用新建模式的分节/媒体拼装参数）。调用方应基于 `inspect` 读出的远程 `body` 做最小局部编辑，完整保留未改动节区与维护者备注。
  - 默认严格保护远程媒体（比较时容许 CRLF 和 LF 的差异，写回沿用远端媒体节原始换行）：逐字节保留远程 `截图 / Screenshots` 或 `验证附件 / Verification Media`（含标题、已有链接、手工备注及已删空状态，不得回填维护者手动删掉的图/视频或占位提示），并校验全正文图片/视频/GitHub 附件链接未被增删或隐藏。仅在用户明确要求或 UI 实际变动需补图/换图时，先在网页上传取得 HTTPS URL，再编辑正文并显式传 `--allow-media-change` 经 `body_diff` 预览确认。
  - 仅当 `title` 或规范化后的 `body`（忽略 CRLF 与末尾单个换行）存在实质漂移时，`plan --update-existing` 生成 `body_diff` 并在 `apply --update-existing` 中调用 `gh pr edit --repo <repo>`（仅传发生变化的 `--title` / `--body-file`）；无实质漂移时仅快进推送代码，不动正文。
- **并发防覆盖与已知边界**：
  - `plan --update-existing` 可传入 `inspect` 得到的 `--expected-pr-updated-at` 与 `--expected-pr-body-sha256` 及早拦截并发编辑；`apply --update-existing` 强制校验 `--expected-head-sha`、`--expected-base-sha`、`--expected-pr-updated-at`、`--expected-pr-body-sha256`（可选传 `--expected-pr-title`，传 `--body-file` 时加 `--expected-new-body-sha256`），推送前同时校验同分支无其他未漂移检查的兄弟 PR 或同 base 重复 PR。
  - 推送前先校验 `updatedAt`、原始 `body_sha256`、`baseRefOid` 与原 `title`；由于 `git push` 会刷新 GitHub 的 `updatedAt`，发生分支推送后、调用 `gh pr edit` 前再次 `gh pr view` 确认 `headRefOid` 已推进至目标 SHA 且 `baseRefOid`、原始 `body_sha256`、标题与草稿未变（未推代码时同时要求 `updatedAt` 仍严格未变）。
  - `gh pr edit --body-file` 不提供服务端条件原子写，最后一次读取与写入之间仍有极短竞态窗口；若分支推送成功后编辑前校验或 `gh pr edit` 失败，脚本会明确报告代码已推送而正文未更新，须重新执行 `inspect` → `plan --update-existing` → `apply --update-existing` 恢复。

## 远程写入与验证

- 非更新模式下，`apply` 始终用冻结 SHA 与唯一验证 push URL 执行 `--no-follow-tags` 推送（不 force push），显式参数创建 PR，或对同 `headRefOid` 且字段一致的开放 PR 做幂等复用（多 PR、字段不匹配、或存在旧 head / 未指定 `--base` 时发现其他 base 的开放 PR 且需推新提交时停止，转入 `inspect` → `--update-existing`）。
- 创建、复用或更新后脚本均复验 `OPEN`、base/head 分支与 head SHA（更新模式同时复验 `baseRefOid`）、仓库身份与 `isCrossRepository`、title/body/`isDraft` 及 `forbid` 下 `closingIssuesReferences == []`；仅 `pr_verification.status == "passed"` 时可报告已验证。
