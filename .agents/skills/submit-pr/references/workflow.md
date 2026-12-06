# submit-pr 工作流契约

本文件说明 `submit_pr.py` 与调用 Agent 在 `plan`、默认与 `draft` 模式下的职责和契约，执行前需完整阅读。

运行 helper 前选择一个可用 Python 3.10+ 解释器，同一任务的 `plan` 和 `apply` 使用同一解释器；不要为此修改目标项目的 Python 配置，找不到兼容解释器时报告缺口。

## Repository 拓扑发现

helper 只接受指向 `github.com` 的 SSH 或 HTTPS remote，按以下顺序解析：

1. **base repository**：显式 `--repo`、`GH_REPO`、所有 GitHub remote 所属 fork 网络的唯一根仓库；多个根仓库时停止。
2. **base remote**：显式 `--base-remote`，否则唯一指向 base repository 的 remote（不因名为 `origin` 就信任）。
3. **base branch**：显式 `--base`、attached 当前分支的 `branch.<name>.gh-merge-base`、GitHub repository 的 default branch；detached checkout 跳过 branch-scoped 配置。
4. **head remote**：显式 `--head-remote`、attached 当前分支的 `branch.<name>.pushRemote`、`remote.pushDefault`、唯一 fork remote、attached 当前 upstream、base remote；detached 跳过 branch-scoped 配置，任一步产生多个有效候选时停止。
5. **fork 网络校验**：head repository 必须与 base repository 位于同一 fork 网络；跨 fork PR 使用 `<owner>:<branch>` 作为 `gh` 的 head 参数。

显式参数只解决歧义，不绕过 remote URL、fork 网络与 GitHub 返回身份校验。同次调用内复用已验证的 repository 元数据、push URL 和冻结 SHA，但不跨 helper 调用缓存，也不省略写入前后的状态校验。

## 分支决策

分支命名与字面名称校验统一使用 [`git-commit` 的命名工具](../../git-commit/references/branch-naming.md)；普通本地提交不受 PR 来源分支限制。base branch、GitHub default branch 及重复传入的 `--protected-branch` 均为保护分支。

- `preflight` 为只读分支预检：解析拓扑、检查当前分支与显式 `--head-branch`，不 fetch、不写 ref/文件或 push。调用 Agent 在提交 staged 内容、fetch 或 `apply` 前运行；`plan` 与 `apply` 内部仍会重复该检查。
- 当前分支与 base 或 GitHub default 同名时，`preflight`、`plan` 和 `apply` 一律拒绝（即使传入不同的 `--head-branch`），提示用户新建并切换任务分支后重试（已有提交会被新分支保留）。
- 显式 `--head-branch` 不得与任何保护分支同名（跨 fork 仍按名称比较），冲突时尝试的后缀候选同样跳过保护分支。
- 当前分支已是默认 Conventional 非保护任务分支，或与显式非保护 `--head-branch` 同名时直接复用；当前为其他保护分支、非 Conventional 分支或 detached HEAD 时，必须显式传入 `--head-branch`。
- Detached HEAD：调用 Agent 拟定分支名并在 `preflight`、`plan`、`apply` 传入同一 `--head-branch`（helper 不从标题猜名）；`plan` 以 `current_branch: null` 和 `would-create`/`would-update`/`would-reuse` 预览，`apply` 从冻结 HEAD 创建、更新或复用本地 ref，不切换 checkout。

## 工作树与提交

- `preflight` 与 `plan` 在 `GIT_OPTIONAL_LOCKS=0` 下只读执行，不 fetch、不写 ref 或临时文件；`plan` 可报告 staged、unstaged、untracked 状态与前提缺口。
- `apply` 要求工作树完全干净；在本地 ref 写入前复查 checkout attached/detached 状态、HEAD 与目标 ref，并依赖 Git worktree 检出保护不移动其他 worktree 检出的分支。
- helper 不运行 `git add`/`git commit`，不自动改写或剔除历史；有 unstaged/untracked 时停止，仅 staged 非空时由调用 Agent 按宿主交付规则提交。`apply` 在保护分支检查后精确 fetch base，要求 `<base-remote>/<base>` 是 HEAD 的祖先且范围非空；调用 Agent 仍需做语义范围审查。

## 固定 PR 正文契约

PR 标题须为英文 Angular-style `type(scope): subject`（不随正文或对话语言变化）。正文只使用 Skill 自带的 [固定模板](../assets/pull_request_template.md)，依次包含：

1. `背景 / Context`：动机、目标和必要约束。
2. `变更内容 / Changes`：实际行为或实现变更，不重复验证结果。
3. `关联 Issue / Linked Issues`：有证据的关联 Issue 与 PR 及其关系。
4. `验证 / Verification`：仅列实际执行的检查及结果；未执行说明原因。
5. `验证附件 / Verification Media`：展示录屏及补充截图，缺口显示提示；现有截图调用保留 `截图 / Screenshots`；非 UI 修改无附件且无缺口时为 `N/A`。

禁止发现、读取或合并目标仓库任何位置的 GitHub PR 模板；若仓库显式规则与固定结构冲突则停止并说明。helper 要求非空 `--title`、`--context`、`--changes`、`--verification`，拒绝 `--summary`、`--template`、`--extra-body-file` 或任意正文文件。

### 正文与报告语言

起草前按顺序取第一个可用来源作为 `{USR_PREFERRED_LANGUAGE}`：1) 当前请求/对话明确偏好；2) 当前对话主要交流语言；3) 用户系统首选语言（macOS `AppleLanguages`、POSIX `LC_ALL`/`LC_MESSAGES`/`LANG`/`locale` 或 Windows PowerShell culture）；4) 英语。目标仓库明确要求特定语言时作为独立硬约束并在预览中说明，与用户明确偏好冲突时停止询问；固定模板标题、提交信息、分支名或单独英文终端 locale 不覆盖已确定的对话语言。

正文各节、自拟 Issue/附件说明与最终报告默认使用单一首选语言（仅在用户或仓库明确要求时双语）；PR 标题、Angular `type(scope)`、Issue 关键字、命令、路径、branch、SHA、API、产品名和检查名保留原文。调用 Agent 运行 helper 前需核对标题英文与正文语言并在预览中标注语言及来源；helper 只校验格式并原样渲染。

### 关联证据

预览前结合任务上下文、提交信息与真实 diff，通过 `git log <base-ref> -- <paths>`、`git log -S <literal>`、`git log --follow` 及只读 `gh issue view`/`gh pr view`/`gh pr diff`/GitHub 搜索核对引入、替代或临时修复当前行为的 Issue 与 PR；剔除例行更新与纯关键词误匹配，证据不足时省略，整段无证据留空。

- `--issue 'REF 关系说明'`：REF 接受 `#123`、完整 Issue URL 或 `owner/repo#123`（兼容旧纯 REF）。
- `--related-pr URL '关系说明'`：使用明确 GitHub `/pull/<number>` URL，中性渲染。两者均可重复，每条一行。

## Issue 策略

`--issue-policy` 控制 GitHub 自动关闭引用：

- `neutral`（默认）：调用 Agent 不主动生成 `Fixes`/`Closes`/`Resolves`，允许用户明确要求的正文包含；helper 不额外限制。
- `allow`：显式允许 closing keyword。
- `forbid`：扫描正文与 `base..HEAD` 完整提交信息，并在创建后要求 `closingIssuesReferences == []`。

## 验证附件交付

### 选择材料

- 静态布局、文案、主题或终态用截图；动画、流式更新、手势和多步交互优先用短录屏，细节难辨认时补少量关键帧。
- 预览前主动检查当前对话（含调用 Skill 之前）已有的图片、录屏、链接和工具产物；确认来自本次验证并逐一检查画面、音频和文件脱敏后优先复用，省去重复材料。仅聊天可见且拿不到文件或可用 URL 时说明缺口。

### 预览与新建

- UI 修改传 `--ui-change`。已有 HTTPS URL 传 `--screenshot '描述' URL` 或 `--video '描述' URL`：图片渲染为 Markdown 图像；GitHub 视频附件 URL 独占段落触发内嵌播放器，不显示描述文本（`--video-file` 的描述用于预览 `pending_media` 与回执识别），视频说明可在 Verification 写明；其他 HTTPS 视频 URL 渲染为可点击链接，交付时须确认目标读者可播放。
- 本地文件传 `--screenshot-file '描述' PATH` 或 `--video-file '描述' PATH`（同类描述须互异，视频支持 MP4/MOV/WebM，优先 H.264 MP4，四选项均可重复）。只读 `plan` 内嵌已有 URL，并在 `pending_media` 列出待传项。
- 显式缺少材料传 `--media-incomplete`（旧截图调用继续兼容 `--screenshots-incomplete`）。仅传 `--ui-change` 默认保留 `截图 / Screenshots` 标题与提示；计划后续补录屏或混合附件时，首次交付应同时传 `--media-incomplete`。无附件的 UI 修改自动显示提示，无需因此改 Draft；指定本地文件时仅在仍有未覆盖缺口时显式传补传标记。
- 获准交付后可用 [GitHub 网页附件编辑器](https://docs.github.com/en/get-started/writing-on-github/working-with-advanced-formatting/attaching-files) 上传脱敏文件并传 URL，或把本地文件交给 `apply` 在新建 PR 时通过 [GitHub CLI 的 `gh pr create --attach`](https://docs.github.com/en/github-cli/github-cli/attaching-files-with-github-cli) 上传（图片传替代文本，视频只传路径）。CLI 上传要求文件非空、操作者对 base repository 具备写权限（`ADMIN`/`MAINTAIN`/`WRITE`；GitHub App 若未返回权限则交由上传端点判定），并受 GitHub 大小限制（图片 10 MB；视频免费 10 MB、付费 100 MB）；无写权限（如跨 fork 贡献）时应在网页上传后传 URL。复用已有 PR 时缺口走下面补传流程。

### 补传与复验

1. 将原始 apply JSON 和已验证正文参数保存到仓库外任务文件。先读回同一 PR 核对身份、head 和正文，再到网页编辑器上传缺失文件并记录 URL（保持未保存）。上传与保存须分离（`gh pr edit --attach` 会自动写回旧正文）；无法分离时保留原正文并报告缺口。
2. 用 `plan --apply-receipt <file>` 加最终 URL 生成预期正文（保留原章节标题、标题、Draft、Issue 策略、既有附件与非附件正文）。保存前立即用上一次已验证正文参数跑 `plan --apply-receipt <file> --verify-pr <number>`；匹配后在编辑器保存或用 `gh pr edit <number> --repo <repo> --body-file <file>` 只更新正文，发现漂移立即停止。仍有缺口时保留提示并说明原因。
3. 用最终参数再次跑 `plan --apply-receipt <file> --verify-pr <number>` 核对完整正文与身份，再用目标读者有权限的会话打开 GitHub 渲染页确认图片加载、视频可播放或外链可访问；无法检查时如实说明。

重试前先读回同一 PR：已达目标直接复验；仍是上次版本则复用已得 URL 只补缺失文件；结果不明时先核对编辑器和远程正文，无法核实时保留原 PR 并报告缺口。CLI 部分上传成功（即使非零退出）时，helper 会核对返回 URL 对应的 PR 并在回执列出 `uploaded_media` 与 `missing_media`，按原 URL 参数 + `uploaded_media` 恢复旧正文并保留当时的补传标记复验，准备新正文时再调整缺口。PR 未编辑时原样重试可复用已有 PR（要求文件内容、顺序与参数不变；视频仅按位置匹配 URL 并返回 `reused_video_notice`），向已有 PR 新增或替换视频须走 `plan --apply-receipt` 流程而非重跑 `apply --video-file`。

## GitHub 写入

push 始终使用冻结 SHA、唯一验证过的 push URL 和精确 refspec（多 push URL 时在写入前停止）：

```bash
git push <validated-push-url> <planned-head-sha>:refs/heads/<head-branch>
```

创建 PR 显式传入全部参数（同仓库 `--head <head-branch>`，fork `--head <owner>:<head-branch>`，`draft` 追加 `--draft`，临时正文文件不在目标仓库内并在返回后清理），禁止依赖 `gh` 隐式推断：

```bash
gh pr create --repo <base-owner/base-repo> --base <base-branch> --head <head-query> --title <title> --body-file <system-temporary-file>
```

## 幂等验证

创建前按 base repository、base branch 和 head query 查询开放 PR（跨 fork 使用 GitHub REST `pulls` 按 `owner:branch` 筛选）：无 PR 则 push 并创建；恰好一个且不可变计划字段一致时允许复用（远程 head 与计划 SHA 相同则不推送，为其祖先则普通快进，领先或分叉时停止）；多个 PR 或任一字段不匹配时停止。

创建或复用后必须验证：`state == OPEN`、base/head branch 与 head SHA、base/head repository 身份与 `isCrossRepository`、title/body/`isDraft` 一致，以及 `forbid` 下 `closingIssuesReferences == []`。任一步失败均保留已完成远程动作并停止，不创建第二个 PR 或覆盖已有 PR；原样重试即可恢复并核验。默认不等待 CI，仅在用户或仓库规则要求时于 helper 返回后另查 checks，且 checks 不能替代上述 PR 验证。

## 输出

helper 向 stdout 输出 JSON。`apply` 结果包含：

- PR URL/编号、base/head repository、remote、branch、冻结 `head_sha`、`is_cross_repository`、`draft`、`issue_policy`
- `branch_action`（`created`/`updated`/`reused`/`current`）、`push_action`（`created`/`updated`/`reused`）、`pr_action`（`created`/`reused`）
- `pr_verification`（`status`、`state`、`title`、`body_sha256`、`head_sha`）与 `non_media_sha256`（含章节标题的附件前正文摘要）
- 本地文件参数返回 `uploaded_media`（`kind`/`label`/`url`）与 `missing_media`（`kind`/`label`）；CLI 非零退出附 `attachment_warning`；复用已有 PR 按位置匹配到视频时附 `reused_video_notice`
- 兼容字段：`non_screenshot_sha256`、`needs_screenshots` 分别沿用 `non_media_sha256`、`needs_media`；传入 `--screenshot-file` 时保留 `uploaded_screenshots` 与 `missing_screenshots`
- `timings_ms`（各阶段诊断耗时）与 `needs_media`（UI 修改无附件、指定附件未交付或显式传补传标记时为 `true`）

常规 `plan` 包含 `current_branch`（detached 为 `null`）与 `planned_branch_action`（`would-create`/`would-update`/`would-reuse`/`current`）。`plan --apply-receipt <file>` 基于成功 apply 回执渲染后续正文（旧回执 `non_screenshot_sha256` 仍可用），其 `needs_media` 仅表示本次传入参数是否渲染提示，交付是否齐全仍以原始回执 `missing_media` 和实际补传结果为准；追加 `--verify-pr <number>` 时只读核对并返回 `pr_verification`，两种用法均不重新发现拓扑或检查 checkout/cached base。

调用 Agent 应直接用成功 JSON 生成最终回执，仅在 helper 成功且 `pr_verification.status == "passed"` 时才可声称对应版本 PR 正文验证通过。
