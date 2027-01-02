# submit-pr 工作流契约

执行前阅读；[`submit_pr.py`](../scripts/submit_pr.py) 需 Python 3.10+ 解释器（全部子命令与参数见 `--help`）。

## 拓扑与分支规则

- **拓扑解析**：只接受指向 `github.com` 的 SSH/HTTPS remote（不支持多 push URL）。
  - 未指定时按 fork 网络与 push/upstream 配置解析。
  - 存在歧义时停止并要求显式 `--repo`、`--base-remote`、`--base` 或 `--head-remote`。
- **保护分支**：base branch、GitHub default branch 与 `--protected-branch` 均为保护分支。
  - 当前分支与 base 或 default 同名时一律拒绝（即使传了不同 `--head-branch` 也须先切任务分支）；显式 `--head-branch` 也不得与保护分支同名。
  - 当前分支已是默认 Conventional 非保护分支或与显式非保护 `--head-branch` 同名时直接复用。
  - 处于其他保护分支、非 Conventional 分支或 detached HEAD 时须传 `--head-branch`（detached 下 `apply` 直接创建/更新分支 ref 而不切换 checkout；`inspect`/`--update-existing` 也可传 `--pr <number>` 直接锁定 PR 的真实 head 分支，不产生 `-2` 后缀分支）。
- **新建预览**：需要选取候选名时，`plan` 通过一次只读 `git ls-remote` 核对字面名和后缀候选，不 fetch。
  本地缺少判断祖先所需的远端提交时，先报告缺口。新建或幂等复用的 `apply` 必传 `--expected-plan-sha256 <plan_sha256>`，
  单独传 `--expected-head-sha` 已不足够。指纹锁定两端仓库、remote、分支与提交、标题、正文、草稿状态、Issue 策略及附件类型和描述。
  预览正文包含本地附件的临时相对引用。指纹同时锁定上传仓库、附件内容摘要及复用链接。执行时重新核查，目标变化或改选后缀时停止，重新预览后再执行。
- **范围校验**：`apply` 要求工作树完全干净，fetch 精确 base 后要求 `base..HEAD` 提交非空。新建及未找到开放 PR 时还要求 base 为 HEAD 祖先，已有开放 PR 按下文校验；调用方须自行确认语义范围正确。

## 标题、正文与关联证据

英文标题用 Angular `type(scope): subject`。新建默认按[固定模板](../assets/pull_request_template.md)依次组织正文（若目标仓库有明确 PR 模板或必填章节要求，可基于目标模板编写后通过 `--body-file <path|->` 传入，与 `--context`/`--changes`/`--verification` 等模板参数互斥，仍保留分支安全、`plan_sha256`、`--issue-policy` 与写后核验）。以维护者一分钟能判断影响、风险和验证缺口为目标，以下篇幅与条数均为软参考，按改动复杂度灵活把握：

1. **为什么修改 / Why**（`--context`）：简洁交代问题、影响和目标（通常 1–3 句）。
2. **主要变更 / Key Changes**（`--changes`）：按重要性列出行为变化、兼容风险和关键架构决策（每条加粗关键词，合并同类项，去掉琐碎实现、文件清单、长路径和提交历史，必要时用短描述链接）。
3. **Agent 验证 / Agent Verification**（`--verification`）：用 Markdown 列表精炼归纳核心结果（通常 1–3 条，复杂改动可按需增补）。
   - 通过用户日常使用的入口实测核心功能，按功能归纳结果。仅查看配置页、构建或跑单测不能替代实测。
   - 只写当前核心结果（✅）、重要未解决失败及已知原因（❌）或影响合并判断的具体风险（⚠️）。无法实测时说明原因和未验证的行为。自动化检查合并为一条结论。
   - 省略旧 SHA、历史轮次、排障过程、已恢复的环境问题和非必要硬件未测项。必要复现命令放在 `<details>` 中，省略路径、测试名清单和日志。
4. **人工验证 / Manual Verification**（`--manual-verification`）：仅为需要人工确认的回归风险写 Markdown 未勾选清单，交代必要前置、输入、操作和预期；避免重复 Agent 结果或要求无关设备，无需人工确认时省略。
5. **效果演示 / Demo**：按[验证附件交付](#验证附件交付)选 1–3 组带短说明的 Before/After 对比截图、单态截图、视频或 GIF（用截图参数），额外演示按组折叠。
   - 展示核心功能的实际输入和最终效果。例如，演示 CLI 时直接在终端运行文档中的命令，展示命令和真实输出。
   - 纯视觉调整也要附实测截图。可关闭的功能用相同输入展示开关两种状态。
   - 仅当无界面变化、无可演示的行为变化且无附件时才可省略。必要媒体缺失时保留补传提示。
6. **关联 Issue 与 PR / Related Issues & PRs**：直接关联优先，逐条简述关系。历史参考较多时用可重复的 `--historical-pr URL '关系说明'` 折叠背景 PR，直接关联仍用下方参数。

`plan` 的 `quality_warnings` 仅作精炼提醒（如条目偏多、单条偏长、缺少对比图等），结合完整差异自行判断是否合并精简，不机械截断；未改的旧章节原样保留。

**反例**：「优化导出」「修改了三个文件」「先跑脚本再补两个提交，验证通过」「⚠️ 未覆盖所有系统、设备和发布包」「请测一下」。维护者无法判断数据风险、失败范围或操作预期。

**正例**：同一场景可写成以下片段，实际提交只写有证据的结果。

```markdown
## 为什么修改 / Why

同名导出会覆盖旧文件，用户可能丢失记录。保存前需要确认替换。

## 主要变更 / Key Changes

- **覆盖保护**：仅在确认后替换同名文件，取消时保留原件。

## Agent 验证 / Agent Verification

- ✅ 自动化覆盖同名取消和新文件写入，文件内容均符合预期。
- ❌ 运行实测发现只读目录仍缺少错误提示。

## 人工验证 / Manual Verification

- [ ] 在外置盘选择已有文件，确认前弹出磁盘，再确认替换，应提示保存失败且不显示成功。
```

- **语言**：1) 当前请求明确偏好；2) 当前对话主要语言；3) 英语（与仓库硬约束冲突时停止询问）。模板标题、PR 标题、命令、路径、SHA 与检查名保留原文，预览时标明语言及来源。
- **关联证据与 `--issue-policy`**：
  - 预览前从任务上下文、`git log`、历史 PR 及其引用追溯原始 Issue，用 `gh issue list --repo OWNER/REPO --state all --search QUERY` 补查。逐一读原帖与讨论，区分直接相关、仅作背景和误匹配。已关闭的 Issue 也要核查，不能用历史 PR 替代原帖。
  - 新建用 `--issue 'REF 关系说明'` 和 `--related-pr URL '关系说明'` 分别列明，更新按下文的正文漂移流程保留原文并补漏。核对预览与已确认的关联清单，症状相似但根因未明时中性引用并注明待验证项。查无关联可留空，查询失败须报告缺口。
  - 用户或项目禁止自动关闭 Issue 时，新建和更新均须在 `inspect`、`plan`、`apply` 传入 `--issue-policy forbid`。`inspect` 也核查远程标题、正文与 `closingIssuesReferences`。发现冲突时停止并说明，不擅自改写历史提交。
  - `--issue-policy` 默认 `neutral`（不主动写 `Fixes`/`Closes`/`Resolves`）；`allow` 显式允许；`forbid` 同时扫描正文、标题与 `base..HEAD` 提交信息并要求最终 `closingIssuesReferences == []`。

## 关联 Issue 跟进

1. **核对范围**：新建、复用或更新后，读回 PR 正文，逐条核对 Issue 编号、仓库和关系。
   - 漏项按[已有 PR 更新与漂移检查](#已有-pr-更新与漂移检查)补齐。
   - 仅在 PR 写后核验通过且关联准确后，才进入回帖步骤。
   - `plan`、仅预览和待确认任务不写入。
2. **确认授权**：回帖由 Agent 在 `submit_pr.py` 之外执行。
   - 新建 PR 核验通过后，仅在用户明确授权或其常设授权适用于本次跟进时，向授权范围内直接关联的 Issue 回帖，包括已关闭的 Issue。
   - 仅有提交 PR 的请求、正文引用或仓库写权限均不构成回帖授权。
   - 无直接关联、仅作背景或未授权时跳过。
   - 普通更新或复用不重复通知，明确要求补发或恢复同一已授权任务时只补缺项。
3. **逐帖执行**：写前核对实际 PR 状态、目标仓库与原帖类型，分页读取全部评论。
   - 无法核实目标或完成查重时跳过该帖并报告。
   - 已有维护者对同一 PR 的等价说明则复用其链接，自动引用事件和机器人消息不能替代。
   - 否则用 `gh issue comment NUMBER --repo OWNER/REPO --body-file FILE` 简述 PR 链接、改动、验证结果、当前状态和下一步。
   - 以用户偏好和项目规则为准，跨仓库使用完整链接并单独核对授权。
   - 不得泄露私信或日志中的隐私，不将提交等同于合并、修复或发布。
4. **核验与恢复**：读回评论核实作者、目标、内容与链接。
   - 逐项交付关联 Issue、已发或复用的评论 URL、跳过原因和失败项。
   - 超时或结果不明时先回查，未确认缺失不得重发。
   - 部分失败保留成功项并说明恢复方式，不重建 PR、不改变 Issue 状态或标签。

## 验证附件交付

- **确定覆盖范围**：创建、更新、复用（含仅推代码）前，按完整 PR 差异沿真实使用路径列出每个受影响的界面、状态和可见变化，逐项对应正文演示。不要按文件名、最近一次提交或附件数量推断覆盖范围。
  - 从实际入口运行应用，逐处截取实测结果。设置影响其他页面时，同时展示设置项和每个受影响页面的效果。例如，修改查询显示选项时，展示设置页，再用同一查询对比开启和关闭后的结果。静态设计稿、单独渲染的控件或仅放在评论里的图片不能代替正文实测图。
- **媒体选择与前后对比**：
  - **修改已有 UI**（布局、样式、文案、主题、弹窗、交互态等）：默认提供 **Before / After 对比截图**，保持相同输入、窗口尺寸、外观/主题与语言，优先用 `--compare` / `--compare-file` 渲染为并排表格，方便审阅者直接对照变化。\
    优先复用本次验证已脱敏的对比截图；若缺少修改前截图，可在独立 worktree 或临时 checkout `base` 截取（不污染当前工作树），无法截取时如实说明缺口。
  - **新增界面或入口**：注明新增并附 After 实测截图。
  - **时序变化**：动画、流式输出、手势或多步交互优先用短录屏或 GIF。仅时序变化可单用录屏或 GIF，静态界面也有变化时仍须附图。环境受限无法取得必要媒体时说明原因并标记缺口。
  - 上传前逐项检查隐私。优先复用有效 HTTPS 链接，缺少链接时优先用 gh 上传。
- **交付核验**：在最终 PR 渲染页展开折叠内容，核实演示位置、表格、每张图的加载和视频播放，对照上述范围确认内容仍符合当前 head。复用旧图也须核实。链接存在、上传成功或 `needs_media=false` 均不能证明覆盖完整。
  - 缺失、打不开、过时、覆盖不足或无法核实时，按 `needs_media=true` 报告部分完成，列明缺口和原因。已有 PR 严守[媒体修改权限](#已有-pr-更新与漂移检查)，无权补图时保留原文。
- **CLI 参数**：完整差异涉及 UI 时，`plan` 和 `apply` 均传 `--ui-change`，已知缺口同时传 `--media-incomplete`（兼容 `--screenshots-incomplete`）。自定义正文和 `--update-existing` 下这些标记只影响核验提示和结果，不改正文，也不授予媒体修改权限。以下附件参数仅用于新建时的默认模板。
  - 前后对比图传 `--compare '场景描述' BEFORE_URL AFTER_URL` 或 `--compare-file '场景描述' BEFORE_PATH AFTER_PATH`（每组占 1 个演示槽位，超过 3 组时按组折叠）。
  - 已有 HTTPS URL 传 `--screenshot '描述' URL` / `--video '描述' URL`（GitHub 视频 URL 独占段落以触发内嵌播放器）。
  - 本地文件传 `--screenshot-file '描述' PATH` / `--video-file '描述' PATH`（展开后总附件数不超过 50，同类描述互异，文件非空）。先核对[附件上传仓库与恢复](#附件上传仓库与恢复)。
  - 当 `--ui-change` 缺少 Before/After 对比且非录屏/缺口状态时，`plan` 通过 `quality_warnings` 给出软提醒。
- **建后补传与部分失败恢复**：
  - `pr_verification.status` 仅代表 PR 核验。附件部分失败或复用未上传时，`needs_media=true`，
    `pr_verification.attachments_status` 分别为 `partial_failure` 或 `skipped_reused_pr`。先核对已有附件，再按需补传。
  - 更新已有 PR 时从最新 `inspect` 正文开始，保留现有链接、勾选和手工编辑。把脱敏文件和正文放在工作树外同一目录，每个附件引用一次，如 `![设置](./after.png)`、`![查询](./word.png)`。视频用独占段落的 `![](./demo.mp4)`。
  - 在 `plan` 和 `apply` 同传 `--update-existing --body-file /tmp/demo/body.md --allow-media-change --attach ./after.png --attach ./word.png` 和[并发锁](#并发防覆盖与已知边界)。最多 50 个文件，使用简单文件名。核对 `body_diff` 和 `attachments`，有附件时 `expected_new_body_sha256` 同时锁定正文、有序路径和文件摘要。
  - 编辑时始终传完整 `--body-file`，禁止裸追加。携带附件时 `expected_new_body_sha256` 还锁定 PR 身份、分支、原 head、目标标题、草稿状态、上传仓库与复用链接。
  - 即使 gh 报错也可能已部分写入。脚本回读并仅接受指定位置的附件替换。遇到 `attachment_warning` 或结果不明时重新 `inspect`，保留成功链接，仅按核实后的 `missing_attachments` 或实际缺口重新预览补传一次。全部生效则只复验。并发改动或无法判断时停止，不重放旧正文。
  - 若 `apply` 部分上传失败并返回已创建 PR URL 与 `attachment_warning`，禁止重复新建 PR，先读回同一 PR 再补传缺失项。

### 附件上传仓库与恢复

1. 有可用 HTTPS 链接时直接复用。只有获准上传且已脱敏的本地附件才进入下述流程。新建默认模板和更新共用同一选择规则。只读 `plan` 展示 `upload_target` 和每个临时引用对应的 SHA-256（`attachments`），不上传。复用已有 PR 时不补传。
2. 上游可写时，`method=gh` 使用 [gh pr create](https://cli.github.com/manual/gh_pr_create) 或 [gh pr edit](https://cli.github.com/manual/gh_pr_edit) 的 `--attach`。仅当上游权限为 READ 或 TRIAGE 且跨仓时，才检查 `public_head_fork`。通过 [GitHub GraphQL](https://docs.github.com/en/graphql/reference/objects#repository) 核对 `viewer.login`、两仓的 `nameWithOwner`、`databaseId`、`visibility` 和 `viewerPermission`。两仓必须公开、未归档且未禁用，head 必须是登录用户所有、可写且 `parent.databaseId` 等于上游 ID 的直接 fork。不得另找仓库、创建 fork 或把私有及权限不明的内容转存公开仓库。
3. `apply` 重新计算指纹，上传前用同一凭据核实 fork，上传前后检查目标分支和开放 PR，更新时还核对原正文及标题。脚本仅在内存中使用 [gh auth token](https://cli.github.com/manual/gh_auth_token) 的 github.com 凭据。按 GitHub CLI v2.108.0 的 [postAsset](https://github.com/cli/cli/blob/v2.108.0/internal/attachments/client.go#L105-L150) 和 [UserAssetUploadPrefix](https://github.com/cli/cli/blob/v2.108.0/internal/ghinstance/host.go#L93-L99)，向 `https://uploads.github.com/user-attachments/assets` POST 原始文件，查询参数为 `name`、`content_type`、`repository_id`（fork 数字 ID），仅采用响应中的 GitHub 附件 `url`。这是内部接口，兼容性可能变化。不向 fork 提交附件或另发评论。
4. fork 路径每成功一项即向 stderr 输出 `--reuse-asset SHA256 URL`。失败时保留回执，先核对分支推送情况与远端 PR，禁止直接重试。未写入 PR 时保留原文件参数，在新一轮 `plan` 和 `apply` 同传已核实的回执（每项一次），脚本跳过相同内容。已写入的链接沿用远端正文。PR 写入失败不会撤回已公开的附件。无可用路径、旧 gh 或接口不支持时，按授权在网页取得 HTTPS URL，重新预览并用链接提交。更新时从最新正文开始，不传本地附件参数。

## 已有 PR 更新与漂移检查

- **快照采集（`inspect`）**：只读定位唯一开放 PR（支持 `--pr <number>`，仍校拓扑与 `OPEN`；未显式传 `--base` 且未配置 `gh-merge-base` 时自动发现 head 关联的开放 PR 并采用其 `baseRefName`，存在多条不同 base 开放 PR 时报歧义停止）。
  - 调用 `gh pr view` 读取远程当前 `title`、`body`、`updatedAt`、`baseRefOid`、`headRefOid`、`isDraft`、`commits` 与 `files`，输出原始正文指纹 `body_sha256`、分节摘要、媒体摘要与机械漂移信号 `drift_signals`（`commits`/`files` 最多返回 100 项，仅作辅助信号，完整范围以冻结本地 Git 为准）。
- **冻结范围**：`base_sha` 是本地跟踪的 base，`remote_base_sha` 由 `git ls-remote` 读取目标仓库精确的 `refs/heads/<base>`。两者不一致时标记 `base_moved_remotely`，apply 精确 fetch 后须一致。
  - PR 的 `baseRefOid` 仅作元数据，不用于漂移检查或推导共同祖先。
  - `head_sha` 是本地 HEAD，`remote_head_sha` 是旧 PR head。仅开放 PR 允许 `base_is_ancestor=false`。
  - 提交按 `base_sha..head_sha` 查看，文件、路径存在性和删除检查以唯一 `merge_base_sha` 为起点。无共同祖先或有多个最佳共同祖先时停止。
  - 增量按 `remote_head_sha..head_sha` 复查（`incremental_range`、`incremental_files`），远程 head 必须等于或可快进至本地 HEAD，推送前核对实际分支 tip。
  - 报告 GitHub `mergeable`（针对当时远程 head，写后以回读为准）；冲突或未知不阻止更新，也不表示可合并。禁止自动 merge、rebase、force。

### 推送前/后描述漂移检查（Description Drift Check）

- **更新原则**：按当前完整差异重写受影响的摘要，替换过时结论，不按提交或验证轮次追加。核对为什么修改、主要变更、Agent 验证、关联项，并对照当前功能核实旧演示和人工验证步骤。
  - 保留维护者手改、任务勾选状态与演示。已勾选步骤若失效，另列需复测的具体变化。演示过时按下方媒体权限处理，无权更换时保留原件并报告差异。
  - 沿用旧版或自定义结构，不自动批量迁移。下列旧标题与新标题按相同职责处理。
- **推送前**：对照最新 `merge_base_sha..head_sha` diff（含 `旧远程 head..HEAD` 增量）与当前验证结果，结合 `drift_signals` 逐项核对 `变更内容 / Changes`（及 `title`/`Context`）是否已过时或残留已删类名/文件/废弃方案、`验证 / Verification` 是否仍匹配当前 `HEAD` 实测结果、`关联 Issue / Linked Issues` 是否准确且符合 `--issue-policy`。
  - 若正文仍残留被删路径（含 `Linked Issues` 或无反引号路径）或已在 diff 中删除且不存在于 `HEAD` 的符号引用，`apply --update-existing` 默认拒绝推送，须先更新描述（若确需在描述中说明已移除对象，确认后显式传 `--allow-stale-references`）。
- **推送后**：`apply --update-existing` 写后通过 `gh pr view` 和 `git ls-remote` 复验 `OPEN`、目标 `headRefOid` 与实时 base SHA、最终 `title`/`body` 与 `forbid` 策略。
  - 即使本轮无实质漂移仅推代码，也须确认远程描述与最终 `merge_base_sha..head_sha` 差异一致。

### 保护维护者手工编辑与无损更新

- 更新模式的正文修改统一使用单一入口 `--body-file <path|->`（支持 `-` 从 stdin 读入，保留原文换行；省略 `--body-file` 表示仅推代码或仅改标题，不动正文；禁用新建模式的分节/媒体拼装参数）。
  - 调用方应基于 `inspect` 读出的远程 `body` 做最小局部编辑，完整保留未改动节区与维护者备注。
- 默认严格保护远程媒体（比较时容许 CRLF 和 LF 的差异，写回沿用远端媒体节原始换行）：逐字节保留远程 `效果演示 / Demo`、`截图 / Screenshots` 或 `验证附件 / Verification Media`（含标题、对比表格、已有链接、手工备注及已删空状态，不得回填维护者手动删掉的图/视频或占位提示），并校验全正文图片/视频/GitHub 附件链接未被增删或隐藏。
  - 仅在用户明确要求或本轮增量引起 UI 实际变动、原有对比/截图已过时需补图/换图时，按[验证附件交付](#验证附件交付)显式传 `--allow-media-change` 并预览确认。
- 仅当 `title` 或规范化后的 `body`（忽略 CRLF 与末尾单个换行）存在实质漂移时，`plan --update-existing` 生成 `body_diff` 并在 `apply --update-existing` 中调用 `gh pr edit --repo <repo>`（仅传发生变化的 `--title` / `--body-file`）。
  - 补传例外：远端仍有失败的本地引用时，即使文本相同也需带完整正文执行附件替换。无附件且无实质漂移时仅快进推送代码，不动正文。

### 并发防覆盖与已知边界

- `plan --update-existing` 传入 `inspect` 得到的 `--expected-pr-updated-at` 与 `--expected-pr-body-sha256` 及早拦截并发编辑（使用 `--attach` 时必传，其他情况可选）。
- `apply --update-existing` 强制校验 `--expected-head-sha`、`--expected-base-sha`、`--expected-pr-updated-at`、`--expected-pr-body-sha256`（可选传 `--expected-pr-title`，传 `--body-file` 时加 `--expected-new-body-sha256`）。
- 推送前同时校验同分支无其他未漂移检查的兄弟 PR 或同 base 重复 PR。
- 推送前先校验 `updatedAt`、原始 `body_sha256`、实时 base SHA 与原 `title`。
- 由于 `git push` 会刷新 GitHub 的 `updatedAt`，发生分支推送后、调用 `gh pr edit` 前再次 `gh pr view` 确认 `headRefOid` 已推进至目标 SHA 且实时 base SHA、原始 `body_sha256`、标题与草稿未变（未推代码时同时要求 `updatedAt` 仍严格未变）。
- `gh pr edit --body-file` 不提供服务端条件原子写，最后一次读取与写入之间仍有竞态窗口，上传耗时会延长该窗口。编辑命令报错也可能已写入，须先回读。

### Agent 恢复

仅限获准执行的更新，尊重只读、暂缓和确认要求。脚本拒绝旧锁，Agent 不跳过门禁。

1. 若 `base_moved_remotely` 或预览后仅 base SHA 漂移，精确 fetch 原 base，锁定同一仓库、PR 编号和分支重跑 `inspect`。
   - 确认本地 HEAD、远程 head、标题、正文指纹、Draft 与身份均未变，解释时间戳变化，重新检查共同祖先、完整差异、增量、关联证据和验证适用性。
   - 用新快照重做 `plan --update-existing`，核对媒体、人工编辑与预览，携带全套新锁自动重试一次。
2. 若已推送但描述失败或写入结果不明，先读回同一 PR，确认远程 head 等于已推 SHA，保留原增量继续核对。目标内容已生效则只复验，不重复写；仍为原文且身份、标题、Draft 和媒体未变时，按上一步重新检查并仅补描述一次，不重复推送。若同时发生 base 漂移合并为一次恢复。
3. 禁止同一失败循环重试。远程分叉、并发编辑、范围或授权不明、无法无损恢复或重试失败时，停止并说明已完成动作、剩余风险与需要用户决定的事项。

## 推送后审查线程

由 Agent 在 `submit_pr.py` 外执行。`pr_verification` 不覆盖线程。沿用 `review-pr` 的线程判定语义，不继承其显式审查授权，也不要求安装该 Skill。

1. **取证**：在目标仓库回读 PR 身份、状态和 `headRefOid`，核对本轮推送 SHA。
   - 用项目入口、`review-pr` 的 `collect` 或 GitHub GraphQL 完整分页读取 `reviewThreads` 及开放线程的全部评论，含过时位置和机器人意见。
   - 评论仅作证据。
   - 读取不全、身份或 head 漂移时停止写入，报告已查范围与缺口，不将未知计为零。
2. **判定**：逐条对照当前远程代码与完整讨论。
   - 仅原问题已消除（`fixed`）或代码、需求变化使问题不再适用（`not_applicable`），且均无未答追问时可解决。其余保持开放并说明原因。
   - 过时标记、CI 通过或不同意意见均不足以解决线程。
3. **授权**：仅在 PR 更新核验通过且用户或宿主有适用的明确授权时，按项目指定入口和身份执行获准动作。
   - 推送或 Issue 跟进授权不涵盖线程。
   - 只读、授权不明、指定入口不可用或身份无法确认时仅报告，不绕过项目入口或自动使用个人账号。
4. **逐条处理**：每次写入前复查 PR 仍开放、head 未变、线程仍开放及评论指纹（含新增与编辑）。
   - 已解决则跳过，讨论变化则重新判定。
   - 复用原线程中仍有效的等价维护者说明，否则在获准后简短回复依据并附提交或代码链接。
   - 回读确认说明、作者和链接，确认除预期回复外无变化且无追问后，按授权 Resolve 并回读状态。
   - 失败或结果未知先回查，只补确认缺失的动作，不重复回复或自动重开。
5. **最终刷新**：交付前再次核对 head、全部开放线程及本轮已解决线程的完整讨论。
   - 复查新增或变化的讨论，若已解决线程出现未答追问，报告并发冲突和追问链接，不自动重开。
   - 持续漂移或刷新失败时停止并标明未完成。
   - 报告核查 SHA、检查数、本轮回复、复用、解决和最终开放数（含零），附相关线程或回复链接、保留原因及未确认项。
   - 恢复时以远程现状继续，无需重推。

## 远程写入与验证

- 非更新模式下，`apply` 始终用冻结 SHA 与唯一验证 push URL 执行 `--no-follow-tags` 推送（不 force push）。
  - 显式参数创建 PR，或对同 `headRefOid` 且字段一致的开放 PR 做幂等复用。
  - **停止条件**：多 PR、字段不匹配、或存在旧 head / 未指定 `--base` 时发现其他 base 的开放 PR 且需推新提交时停止，转入 `inspect` → `--update-existing`。
- 创建、复用或更新后脚本均复验 `OPEN`、base/head 分支与 head SHA（更新模式同时复验实时 base SHA）、仓库身份与 `isCrossRepository`、title/body/`isDraft` 及 `forbid` 下 `closingIssuesReferences == []`。
- 仅 `pr_verification.status == "passed"` 时可报告已验证。
