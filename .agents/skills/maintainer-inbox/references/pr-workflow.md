# PR 全流程维护

单个 PR 由用户在当前对话直接发起或继续处理时，按[手动单个 PR](tasks-and-verification.md#手动单个-pr)留在当前工作树处理；自动维护先按[人工意见与协调](patrol-and-ops.md#人工意见与协调)跳过受保护项（仅保留冲突标记与机械冲突例外）。

## 1. PR 准入（邀请制）

当仓库 Actions 变量 `PR_INVITATIONS` 设为 `invite-only` 时，自动维护在对普通 PR 分类前先读取 process-event 的 admission，变化后按需运行 `flow` `{"op":"pr-admission","id":"本轮 id"}`：

- **放行渠道**：写权限账号、`allow` 白名单用户 ID、开放 Issue 上仓库所有者直接添加的 `PR invited` 标签，或有写权限的维护者指令。邀请绑定 Issue 与数字用户 ID，有效 30 天。
- **邀请指令**：在 Issue 评论中单独一行写 `/invite`（原帖作者）或 `/invite @login`（指定用户），前后可有说明。引用、代码块和行内代码中的示例不生效。每条评论只写一条指令。说明中再次提及 `/invite` 时请用反引号包住示例，普通文本或链接里重复出现该字符串会拒绝邀请。引用后请空一行，再写邀请，避免被 Markdown 解析为引用续行。Issue 的 `/revoke`、`/revoke @login` 和 PR 的 `/accept` 仍须独占整条评论。
- **执行协议**：对到期 `pending` 项先传 `number` 预览（`invite`/`revoke`/`admit`/`close`/`restore`），核对后传 `approved` token 执行并核对结果。`PR admitted` 为辅助放行标记，不自动清理。
- **关闭初评**：对 `assess` 列表读取正文与 diff（不运行外部代码），调用 `flow` `pr-assess` 标记 `ordinary` / `review` / `urgent`，供晚报汇总。

### 关联进展

1. 准入后、结束事件前运行 `flow` `{"op":"issue-pr","id":"本轮 id"}`。手动省略 id。逐对读取 pending，核实最新 Issue、PR 描述、实际 head diff、其他方案和已有评论。准入、引用和关闭关键词都不证明解决。优先处理新建、关闭、重开、合并及移除关联，再完成邀请交接。无邀请及准入规则启用前的 PR 同样覆盖。
2. 每对传上述 op、id 和 `issue,pr,head,coverage,evidence`。coverage 为 direct（直接处理）、partial（部分覆盖）或 reference（仅参考或解除关联），evidence 写实际改动和边界。手动纠错可传 reassess。核对预览后原请求加 approved=token 执行。读回负责人、标签、评论链接及队列。保护、交接、证据不足项保留，晚报查 issuePRs。失败先核对实际结果，禁止重复发帖。
3. 开始处理时添加 PR 作者，保留他人和手动撤销，无法指派则记入晚报。已有等价说明用 reuse 传评论 URL。否则 body 用一两句写作者、PR 直链及具体范围，草稿如实说明。不要邀请参与、催促、额外致谢或承诺。多方案合并一条说明并逐项复用。重复提交、转正式、CI 和审查静默。部分修复保留剩余工作。完整覆盖且 PR 已排实测才转移重复验证。
4. 未合并关闭或解除关联说明结果及替代方案，仅撤回能证明由 Bot 添加且不再需要的指派。没有其他有效方案则重评。重开恢复处理。合并先走[原合并收尾](#防止提前关单)，复用其 Issue 回帖，只有核实完整修复才标待发布。仓库外部合并也须核对实际合并内容。正式发布只走[发布跟进](outreach.md#发布)，复用版本通知记录，部分解决不关单。合并通知和版本通知均保持简短。已结束的历史讨论不批量补发。

### 静默补指派

- 具体 Issue 资格接口明确返回不可指派时，关联记录保存 `pending_assignment`、原因、上海日期、作者评论创建时间及同秒 ID 集合、负责人基线与最近非本 App 指派事件。普通 PR 更新保留等待。编辑、删除旧评论不回退进度。状态和晚报只读 `pendingAssignments`，不单独唤醒。
- 人工操作优先。等待后添加、换人、移除或清空（含恢复原样）停止该关联补指派，已手动添加的作者不归 Bot。其他关联的 Bot 操作独立。普通评论不代表接管，不影响其他维护。明确手动请求可按点名范围直接调整负责人，不借自动重试覆盖人工决定。
- 增删前取凭据后重读负责人和事件，以 `assigner` 判断操作者，无法确认按人工处理。先持久化操作意图，重新查看名单与目标的新 Bot 事件后确认归属。中断后只核对结果，证据不足保留意图，人工核实前禁止重发。撤回仅限归属仍有效且无其他有效同作者关联。
- 首次添加时随意图保存来源 PR 及通知记录，未确认的关联仍须核对，即使此时已关闭或解除关联。重开沿用原人工决定。补指派接口失败或关联待核时分别退避 5、15、60 分钟，连续四次后等下一日完整扫描且至少间隔一小时。仅随正常维护复查，记录错误信息及重试时间供本地核查。
- 自动事件同步后，`flow end` 检查 PR 作者在原 Issue 的新评论。完整扫描按上海日期每天兜底一次。重新查看两帖、准入、保护、作者、关联版本及现有负责人，仅补加符合资格的作者，再次确认。关闭、合并、解除关联或人工撤销后不补。其他人评论、翻译、普通编辑不触发。不得催促、改权限、重发进展或重跑标签与验证。
- 检查 `assignments` 操作结果。遇保护或版本变化先重核关联，接口错误留待后续复查。仅手动迁移历史资格不足记录时用 `flow` `{"op":"issue-pr","enrollAssignments":[[Issue编号,PR编号]]}`，复核已选关联后可直接补指派，重跑跳过已迁移项。

### 邀请后的 Issue 交接

- 先核实维护者分工，再处理邀请。同一条原文明确要求维护侧先提交 PR、邀请对方协作时，先按[维护者优先任务](patrol-and-ops.md#维护者优先任务)登记 `deliver-pr`，再预览回执并核对 `collaboration`。这份邀请保留提交资格，不等待对方开 PR。旧回执已进入等待时，按下述交接流程核对并回到 `needs triage`，继续原交办，不重发邀请。
- 单独邀请、明确交给贡献者开发及其他独立邀请仍按原规则等待。分工不明时暂停开发，向维护者确认，不凭优先级标签推断分工。

- 复用已核验邀请记录。主状态 `awaiting PR` 表示等待贡献者提交，不授予权限，不替代 `PR invited`。权限仍由 `prGrant`、`prUsed` 和原始指令的 30 天期限决定。
- 每次处理 `pr-admission` 后重读 `prInvitations`，包括历史记录和已准入 PR 关联的 Issue。同号后续预览出现 `plan.target` 时，核对贡献者、期限、关联与标签差量，再用同一入口传 `approved` 执行。手动核对结果用 `flow` 的 `{"op":"invitation-state","number":N}` 预览并传令牌确认。写入中断先刷新，按剩余差量重试，不重发邀请。交接只改主状态和移除待实测标签，保留类型、优先级、Assignee 及调查证据。
- 等待期间继续接收事件、答疑、检查 PR 与到期情况，不催促，不自动重复开发、实测或另开 PR。人工直接指定的任务照常执行。遇在途任务、保护或已有不明确的关联，先核实进度，不覆盖或抢占。
- 关联 PR 获准后切换 `in progress`，合并后沿用原有修复核实及发布流程。未合并关闭、撤销或到期后回到 `needs triage` 重新判断，不重放旧实测。仍有其他有效邀请则继续等待。贡献者明确放弃时经人工或当轮维护者代理核实，预览和执行均附 `decline`（该贡献者的原评论 URL）及 `reason`，只结束对应等待，不代发撤权指令。普通评论、翻译及推测均不能触发放弃。

## 2. 分支更新与冲突修复

- **无冲突更新分支**：
  - <a id="纯分支同步"></a>收到 dev 推送只评估合并影响，不批量追平。只有目标分支强制要求同步、改动有关联、无法验证兼容性或已核实的修复前置步骤才调用 [Update branch](https://docs.github.com/en/rest/pulls/pulls#update-a-pull-request-branch)。锁定 expected_head_sha，核实可写、无暂停和在途冲突后传 `flow` `{"op":"update-branch","number":123,"head":"…","base":"最新 dev","version":"…","approved":true,"impact":"需要重新 CI 的具体原因"}`。CLEAN 也要核实实际落后。保留冷却、次数限制和 check-branch 回执，结果不明不重发。
  - 监听器和手动 Update branch 共用同一判定。核实 GitHub 签名、提交者、双亲、版本与讨论内容后，正常 CI、Codex 评审进度和无问题的完成摘要、机器人翻译均在本地处理。同批其他任务照常推进。新提交、人工反馈、新发现、失败检查或冲突变化按常规流程处理。
  - 保留原有人工待办。已通过复审的纯同步不触发定时催办或重复复审。其他事件或每日扫描看到 `verify_sync` 时只核对基线影响，按下方验证规则复用原独立对话。仅在影响实际行为或缺少证据时补验，不重新派整单。同步记录不代表验证、批准或合并授权。
  - **区分作者改动与基线更新**。只按 PR 自身改动的行为、范围、风险判断复杂度。纯同步不计入作者提交数、改动量、返工或复杂度，不扣分、不升级人工、不重复邀审。保留原评分和场景证据，实际权限、安全、产品决策等独立门禁仍有效。
  - **核对来源**。记录 PR 返回的 base 和 dev 实际 tip。扫描的 recheck 查看 `compare`、`scope`。缺对象先 fetch，使用完整对象在可信工作树运行 `python3 -B "$DEV/.agents/skills/maintainer-inbox/scripts/pr_review.py" OLD_HEAD OLD_BASE HEAD BASE`。同一 head 或沿第一父链逐次合入 dev 且每次结果树与 Git 干净自动合并完全一致才可复用。文件哈希、行号随基线变化不算作者修改。作者提交、冲突改写、历史不明或仍缺对象走 `review`。
  - **按影响复验**。`incremental` 确认指南或维护改动无关后复用。`impact_review` 核对基线差异、调用链、依赖、权限、构建与 CI，只补受影响或未验场景。仅 tip 前进时也检查实际 tip 的增量。记录 `reuse` 的原 head/base、原始结果、差异、影响依据与新增验证，不冒充新实测。由原独立对话确认后重新 finish，核对当前线程、CI、授权、署名和 gate。不得移植旧批准。
- **继续处理待验证的冲突**：
  - 每轮核对 `status.conflictReady`，优先可实测项，同组最早积压优先。复用 `developmentThread` 前核实绑定，不用独立复审对话开发。刷新 head 和 dev tip，重跑 `conflict-plan`，按[信任矩阵](tasks-and-verification.md#信任矩阵)重评旧限制。
  - `uiDeferredUntil` 只推迟前台实测。对仍可推进的后台冲突工作，独立 PR 用 `reserve` 传 `role:"development"`、`purpose:"conflict"` 和本轮 `head`、`base`。关联 Issue 沿用原有的任务分配入口。禁止自动处理的项只私下说明，不分配任务或推送。未到期或静默时不操作前台，不为同一阻塞重复分配任务。普通时段有空位时至少推进一个到期项，无可推进项则记录缺项与复查时间。
  - 按冲突改动确定必验范围。独立于冲突的整个 PR 的 UI 待办不阻塞已验证的普通合并补丁，推送后用新 head 更新待办。影响 UI 的冲突必须实测，复杂移植沿用完整门禁。已解决但尚待实测时，在 `ui-pending` 附 `conflictTree`（冻结树完整 SHA）和 `base`（dev tip），写清已验与剩余步骤。登记候选保留同一 head 未到期的前台冷却；确认原阻塞消失时先单独重评。候选记录仅供提醒，不能代替复审、推送或合并凭证。
- **冲突修复（标准 Git Merge + 保护边界 + CAS 推送）**：
  - 等待产品决定不阻止处理冲突。对所有已准入的冲突 PR（含无 UI 待办的项），能同时保留双方行为时照常分配、验证并推送。保留原产品待办和 `needs decision`，按新 head 同步记录，不重复邀审、不自动合并。若解决冲突本身必须选择产品方案，私下说明具体取舍，等待决定后再继续，不重复派发。
  - 收件箱及派发的独立开发对话拥有常设授权，可在验证与独立复审通过后普通推送至原 PR 非默认分支（含允许维护者修改的 fork）。
  - 先在独立任务工作树拉取最新远端 `head` 与 `dev` tip（`base`），运行 `flow` `conflict-plan` 分流，再用标准 `git merge --no-commit --no-ff "$base"` 解决冲突并核对调用链、工程引用与无冲突标记（自动保护 `.github/` 与 `.agents/` 路径）。
  - 冻结候选树（`git write-tree`），按[信任矩阵](tasks-and-verification.md#信任矩阵)先审查候选，再完成构建、测试与独立只读审查，随后传 `preview-conflict`（附 `credits`/`members`）核对变更清单，确认无误后传 `resolve-conflict`（`approved:true` 及 `riskReason`/`validation`/`independentReview`），由脚本执行带 CAS 校验的普通推送并核对远端提交的两个父提交，确认本地清理完成。
  - 若需手动叠加翻译目录或复杂移植，先确认授权与原设计，在独立任务工作树验证后走同一 `preview-conflict` / `resolve-conflict` 推送路径。确需作者提供权限、环境或设计意图时，记录阻塞一次告知并转 `needs author`。

## 3. 自动维护的小范围修复

针对明确的小范围问题（编译错误、遗漏译文、简单适配、边界或布局缺陷），在获准维护范围内优先主动修复而非反复催作者：

如 preview-repair 要求先同步，只有已查实的 CI 失败或待修线程才可例外。核实问题、修复范围与授权，确认无人工、作者、实测等待且 CI 未在跑，独立 PR 标为 in progress，decide 传当前 version、state=test、repairBase=实际 dev tip，reason 写清修复与同步必要性。仅在 update_for_repair 后执行更新，沿用权限、冷却和次数限制。变更后重核。无关失败及单纯落后不得走此路径。

1. 在独立任务工作树基于最新 `head` 修改常规源码、测试、本地化或文档文件（`Easydict/` 或 `EasydictTests/` 下的 `.swift`/`.m`/`.h`/`.xcstrings`/`.strings`/`.md`，允许新增测试文件），保持原设计且不顺手重构。
2. 完成验证与独立只读复审：纯逻辑/非界面改动（`uiRequired:false`）在静默时段亦可执行；涉及界面（`uiRequired:true`）须在 `normal` 时段完成实测截图并附 `uiVerification`。
3. 手动开发走[手动单个 PR](tasks-and-verification.md#手动单个-pr)，按当前改动判定 UI 影响。自动修复先结束已绑定的开发任务，再用 `git write-tree` 冻结树，运行 `preview-repair` 核对 diff，最后传 `apply-repair`（`approved:true`、`risk`、`riskReason`、`reproduction`、`build`、`validation`、`independentReview`、`uiRequired`）执行普通推送并核实远端 `head`、CI 与线程。

## 4. 独立复审与技术邀审

- **独立复审**：
  - 先按[处理顺序](issues.md#处理顺序)核实需求、方案与实现，再用 `review-pr` 的 `pr_review_api.py collect` 只读取证并配合 `review` 语义审查，核对精准 `head`/`base`/diff/CI/线程。
  - 审查结果由独立对话回传，主会话通过 `flow finish` 结束任务（`stage` 可选 `merge` / `fix` / `ci` / `manual`），并按[审查线程处理](outreach.md#审查线程处理)回复与解决已确认修复的线程。
  - 出现反复信号（有效修订 ≥3 轮、有效提交 ≥15、开放 ≥30 天有争议或连续回归）时转专项复核，给出明确收敛建议（继续、简化、拆分、重设计、维护者接手或关闭）。有效修订和提交均排除已证明的纯同步。原始提交数达到阈值时先取全 base..head 对象，预检和最终门禁统一核对，历史缺失或数量不符先补取，未核实的合并仍计入。
- **技术邀审**：
  - 当 PR 已通过独立审查、CI 全绿且本地验证完备，仍需人工决断时，记录完整 `evidence` 并 `decide` 标记 `pending_manual:true`。
  - 传 `flow` `reviewers`（`focus` 至多 8 个核心路径）筛选近一年相关且具写权限的真人维护者，核实后执行 `invite`（`approved:true` + 简短中文 `question`），由 `easydict-bot` 正式 Request review 并主讨论一次 `@` 提醒。
  - 48 小时无响应可 `remind` 一次，72 小时可 `backup` 补邀一人；不公开敏感或紧急风险，直接私下汇报维护者。

### 统一评审报告

所有 PR（含 Bug、新功能、文档及维护）先读原帖、关联 Issue、讨论、实际执行路径与备选方案。独立审查者逐项给证据，主会话核实后用现有 `evidence` 保存。旧记录缺项按原始材料补齐，证据不足标待查，不猜分或默认通过。

**补评和增量核对**。优先读 `reviewNotes`、既有 evidence、待验步骤和上次独立对话。版本改变按上文核对差异，复用仍适用的结论。缺失或过期的报告只补差异和空项，报告已有、验证未完时只继续验证。草稿在明确要求时只做本地初评。

- 仅本地评审或暂缺验收时，照常 reserve、bind 原独立对话。主会话核对结果后用 `finish` 传 thread、当前 head、base、version、`result: "static_review"`，不传 stage。report 包含 need、approach、alternative、implementation、verification、next 说明及 scores 四项，证据不足用 null，写清受阻条件与下一步。结果保存在 reviewNotes，不覆盖正式证据或既有决定，不作为实测、邀审、合并或发言凭证。
- `recheck` 表示有未核对的变化。核实当前提交、反馈、线程和 CI 后，仍等待实测的 test 项用 `ui-pending` 或 `ui-defer` 传最新 version、reason 和 `checked: true`，仅记录本次变化已核对。纯排队、延期或保存冲突候选不能传 checked。其他决定用 decide 更新，保留人工待办。新反馈、失败检查和版本变化仍需核查，不能静默复用批准。

**macOS 私有接口**允许合理使用。能解决实际问题、影响范围可控且不会危害用户环境的普通调用，可按常规改动验收。不得仅因接口未公开就扣分、升级为复杂修复、要求额外批准或阻塞合并。

- 按实际行为判断。核查作用域、权限、数据去向、失败降级、结束后的状态恢复、兼容性与维护成本。有同等可靠且更简单的公开方案时优先采用。仅对有依据的具体代价或缺陷评分，无法确认影响时先补查。
- 例如仅在截图期间改变本进程光标行为、不可用时沿用原逻辑、结束后恢复的调用可以接受。另行评估刷新开销和焦点影响。绕过用户授权、暴露隐私、破坏数据或留下系统级副作用的行为仍按安全与权限规则处理。新功能的产品批准要求不变。

- 版本与范围写 `number/version/head/base/independent_review/risk/reason`、实际文件和关联贡献 `credits/members`。四段各写一句可核实理由，`need` 说明受益者与问题价值，`approach` 解释根因、边界和取舍，`alternative` 比较更简单方案，`implementation` 说明代码质量、失败与退出路径、维护成本，`verification` 概括实测和回归。Bug 必填 `before/after`。recheck 先看 compare 的四个版本；相同版本只复核新增反馈、线程和 CI，版本不同交给上方脚本，不直接重新分配整个任务。
- `scores` 用上述四段同名字段，依次权重 20%、30%、30%、20%。按 0.5 分递增，逐项结合证据说明扣分原因。5 证据充分且做法优秀，4.5 仅有轻微改进空间，4 满足要求且取舍可接受，3.5 基本合理但仍有必须解决的问题，3 有明显不足，2.5 需要较大调整，2 方向或实现有实质缺陷，1.5 仅有局部价值，1 需求不成立或关键行为失败。任一项 ≤2 复议方向，最低分大于 2 且低于 4 先改进，四项均 ≥4 且加权 ≥4 才能推进。分数不授权关闭或覆盖硬阻塞。
- `blockers` 列出阻塞发现、优先级、路径、影响与修复建议，无则空数组。必验 `scenarios` 逐项记 input、expected、actual、status，全部 pass。`gaps` 只记录有依据且明确获准豁免的必要项。保留 CI、线程、证据链接。用 `decide` 写下一步、负责人、唤醒条件。只读试跑不写账、不评论、不占任务。
- `flow status` 的 assessments 返回分数、分流和信号是否匹配，实际动作看 progress。公开评审按下方统一表格生成，不把评分当作合并授权。
- 尚无有效批准、无阻塞且通过独立验证与 CI 的 `complex-fix`、`feature` 当轮 finish manual、decide shown 并按上方邀审。新功能另填可公开的 `tradeoff`（受益用户、定位、默认行为、设置与维护代价、简化办法）、`recommendation`（推荐及理由）。外部 PR 邀审可附产品问题。无人可邀时单独发布报告，不重复分配任务。
- 收到决定时先读完整上下文与后续意见。除下述执行指令外，仅非作者、有写权限真人的当前提交 APPROVED，或明确指向完整 head 的同帖同意评论可作自动凭证。记录 `approval` 的 url、head、updatedAt、quote 原文和 basis 判断依据。条件逐条核实，含糊、撤回、变更、未满足或仅同意方向不能算通过。直接手动授权走手动路径。不得自动清除人工限制。
- **tisfeng 在 GitHub 正式批准当前 head** 即默认同意产品方案和实现，含空正文或仅写 LGTM。保留评审全文（空正文可省 quote），核实无未满足条件或后续反对后，`product` 和 `implementation` 默认均为 true。不再邀审、追问或等待产品决定。即使还在等 CI 或 Codex，也先记录决定，按新版本更新 evidence、decide 并撤销已解决的产品待办，保留其他阻塞。已开 GitHub 自动合并时跟踪实际结果，不重复发起合并。
- **维护者明确交办合并**：即使 tisfeng 是作者，仍可在同帖用「同意，做最后检查，没问题就合并。」「检查通过后合并」「可以合并」等明确指令交办。先核实发言时的实际 head，若期间有作者修改，不得将旧评论绑定到新补丁。按 direction 登记 ownerGoal=merge、orderHead 和 orderBase（均为发言时的完整 SHA，旧记录核实后补录）。approval 附 orderHead（原 head）、head（当前）、url、updatedAt、quote（完整原文）、basis、conditionsMet=true、impact（条件与基线增量验证）。自动复用限已验证的纯同步，后续异议、修改、撤回、条件变化均重评。普通确认不授权，标签不授权。保留独立审查、全部必要验证和真实人工限制。核清旧误判后用 decide 更新，不要求维护者再次点合并。
- 普通评论和其他维护者的批准仍须明确记录 `implementation:true`，新功能还须明确认可产品并记 `product:true`。普通评论不因来自 tisfeng 自动构成批准。
- `candidate` 或已核准项核清人工待办后刷新 evidence、decide，当前独立通过可用 `flow follow` 传 number/version/stage=merge 从 prepare_merge 继续处理，否则增量复审。等候期间转 manual 并保留唤醒原因。不得用打分跳过现有安全检查。
- 旧邀审后的新 head 需要再次批准时，`reconfirm` 在新 head 的公开报告中提醒维护者一次，列出补丁是否相同、增量结论和待确认范围，decide 记 shown、pending_manual 与等待原因。保留之前的邀请记录，不向原审查者重复发送邀请或提醒。收到对当前提交的明确决定后重新核验。

### 截图验收与补齐

- 按[PR 截图要求](../../../../docs/agents/submit-pr.md#pr-截图验收)核对正文和评论。已有合格截图直接引用，区分作者提供的图片和本机实测结果。
- 缺图时优先用本机实测的脱敏截图补齐，只补测缺失场景。外部 PR 保留作者正文，由 `easydict-bot` 在授权范围内用 PR 评论展示截图，注明版本和场景，回读确认图片可见。
- 无法补齐时在 `verification` 说明原因，将缺失场景列入 `blockers` 并保留待办。允许发言时一次说明缺口，避免重复催促。继续其他检查，补齐并核实前不通过验收、不邀审、不合并。

### 表格评审评论

自动维护同步后、每次正式评审后和结束前检查 `flow status` 的 `progress.*.reviewOutcome`，同时处理已有人工等待的漏报。遵守禁言、人工接管、暂停、只读与同日提醒去重。仅本地初评不发布。当前 head、base、讨论或 CI 有变化先增量复核。用 easydict-bot 在 PR 发布并回读，不能仅记 private。写入受阻时保留待办和重试条件，结果未知先对账。

- `publish_and_check_merge`：说明通过、实际风险和仍待核实的条件。历史人工等待逐条核查来源，若仅因误认为本轮一律禁止合并，核实无其他阻塞后更新 decide，解除该项误记，按第 5 节当轮推进。不得自动撤销真实人工限制。
- `publish_and_request_owner`：写明取舍、推荐及待决定的问题，仅外部 PR 由模板 @tisfeng。维护者自己的 PR 仍等待有效授权。可随首次邀审发布，邀审不可用或需先结束 CI 跟进时单发报告。收到有效批准后更新公开结论。
- `publish_status`：说明未通过或待验证项、责任人和下一步。状态变化时补充新结论，同一 head 同一结论复用。已证明的纯同步沿用通过报告，不重复发表格或催促。检查失败、线程未解决或其他门禁阻塞时说明具体原因及恢复条件，保留跟进，不得宣称已经合并。
- `recheck`：报告与独立评审不符，先核实并纠正记录，禁止提前发布通过结论。

1. 在可信技能目录用 `python3 -B scripts/review_report.py` 从 stdin 读取 `{"evidence":完整评审记录,"public":公开摘要,"author":作者登录名}`，只输出 Markdown。分数和权重沿用评审记录，加权结果最多显示两位小数，省略末尾零，禁止手填综合分。公开摘要单独撰写，不复制内部日志、路径、凭据或未核实的推测。
2. `public` 传四项短评 need、approach、implementation、verification，非空 checks 数组及 conclusion（结论、下一步，复审时说明旧问题解决情况）。每项检查写 name、status、detail。pass ✅ 通过、fail ❌ 失败、risk ⚠️ 需决策、pending ⏳ 必验待办、optional ⚪ 非阻塞缺口。只列实际相关项，超过五项自动折叠。维度无证据用 null，显示 —，不得当作通过。低分或阻塞必填 fix，说明位置、影响和建议。
3. 新功能补 product，按「用户价值」「产品定位」「交互复杂度」「维护成本」四个键各传 status、detail。待决摘要统一写推荐意见，不再罗列 A/B/C。维护者自己的 PR 用自然语言写建议和理由，结合正文和后续意见评估已有决定，省略选项和批准请求，报告、邀审、复审及提醒均不 @ 本人。作者身份不授予合并权限。
   - 技术结论与当前状态分开写。仅缺授权时技术评审可通过。明确存在会改变方案的产品分歧时，在 product.dispute 写明分歧、影响及建议，等待产品决策。可接受的代价只在相关行说明。收到有效决定后移除 dispute，有新异议先复核批准有效性。
4. 新功能或复杂修复仅在技术通过、必验与 CI 通过、无开放阻塞且尚缺有效批准时，提供 `public.decision`。摘要放在最前，详细评分、验证与产品评估折叠。产品分歧优先写清争议。已有批准或可自动合并时简述结果和下一步。需要修改时先写 fix，待验证时先用 conclusion 说明缺项。
   - `overview` 一两句讲用户原来遇到什么、现在怎么用。接着用 `checked` 概括检查结果、实测和重要缺口，分数与技术结论由模板生成。
   - `points` 只列影响决断的事项，每项用 `name`、`impact`、`recommendation` 写选择、具体影响与建议。已明确的取舍说明影响即可，无额外事项传空数组，不凑数。非阻塞建议单列到可选的 `suggestion`。
   - `advice` 三选一，`merge` 建议合并、`adjust` 建议调整后合并、`defer` 建议暂缓合并。`reason` 说明理由及其他选择的代价。后两者和产品分歧必须有对应事项。推荐不构成授权。
5. 核对预览与当前 head/base、原始验证、公开权限。常规 PR 的 `preview` 传 op=comment、purpose、number、version 和 report（仅 public 对象，替代 value）。首次邀审给 `flow invite` 同传 report 和简短 question，维护者提及由脚本生成。优先在邀审中附表，已有报告时用普通评论流程补充变化的结论，提醒、补邀及普通状态通知不重复附表。更新旧评论需明确授权，保留原链接与 Bot 标记，再次确认。

## 5. 自动合并

维护者已持续授权收件箱自动维护对符合下列条件的 PR 执行合并，包括由 Issue 自动开发的 PR。交付 PR 的子任务授权止于建 PR，后续由主维护独立评审、核验与合并（普通 `review-pr` 不授权合并；手动合并按 [`SKILL.md`](../SKILL.md#验收与合并)）：

1. **适用范围**：目标 `dev`、非草稿。单一低风险 `docs/localization/cleanup/isolated-fix/dependency` 当轮推进。复杂修复与新功能须再通过上方人工门禁。敏感服务、重构、其他依赖、工程/CI（下述例外除外）、权限、安全、隐私或争议改动交人工，混合改动按最高风险分流。
   - 同时有翻译资源且工程文件仅在 knownRegions 新增语言代码的，按 localization 核验。新增源码或资源引用先专项核对目标、构建阶段与构建结果，涉及签名、权限、依赖或脚本时明确列出风险。超出自动范围且已获直接授权时按手动合并流程执行，无需用户操作网页。
   - **Dependabot 官网依赖**：定期更新和告警修复按实际差异判定。仅 GitHub Bot `dependabot` 修改 `website/package-lock.json`，可同时修改同目录 `package.json` 中已有依赖的版本。直接依赖和原路径升级限稳定版补丁和次版本（0.x 仅补丁），保留版本范围前缀。缺 Git 对象先 fetch 核定版本再检查。
   - 独立审查核对发布来源、完整性、安装脚本及构建和部署影响，必填 evidence 的 `dependency_tree_review`，记录锁文件差异与兼容依据。有路径增删时追踪传递依赖新增、移除、移位及去重后实际解析的版本。缺证据先补审，新增安装脚本、来源异常、兼容性存疑或需额外安全决策时交人工。
   - 按官网指南在干净环境禁用安装脚本执行 `npm ci --ignore-scripts --no-audit`、check、build、check:links、check:smoke，不部署。独立复审通过后写 `risk: dependency`，按 candidate 推进，无需邀审或等待维护者确认。除必需检查外还须 Website CI 成功。
   - 旧依赖记录进入 `recheck` 时，即使版本相同也核实原等待原因。仅因依赖类别待人工的，更新 evidence 和 decide，按上方 candidate 流程继续处理。仍有人工限制的保留原待办，在 manual 证据的 `dependency_blocker` 写明原因，避免重复复核。
2. **完备前置**：独立审查通过、全部必需 CI 绿色、无未解决线程或待测项、已准备[合并说明](issues.md#标签与状态说明)与[共同署名](credits.md)、记录 `evidence`。
   - 每次合并（包括 verify_base）先取远端 dev tip 与 head 完整对象，运行 `flow` `{"op":"integration","head":"…","tip":"…"}`。current 为真表示已包含最新 dev。否则核实 upstream、调用链、构建及合并树，必要时本地构建。涉及重叠文件、工程配置、相关接口、验证不明时先同步并等新 CI。确认无影响时在 gate 或 squash 的 merge-before 附 integration 对象，保留 head、tip、tree 并补 impact、verification。必须以远端 tip 作 merge-before 的 base。严禁用 PR 缓存基线代替 tip。执行前再次核实 tip，变化只重新检查增量，不重复邀审。合并后核对实际父提交及树，变化立即复核。
3. **门禁与执行**：运行 `flow` `{"op":"gate","number":123,"version":"…","message":"最终标题与正文"}` 核验检查、安全路径、署名与防提前关单，通过后立即执行 `gh pr merge N -R tisfeng/Easydict --squash --match-head-commit HEAD_SHA`（显式传入已核验的标题与正文）。
4. **合并后收尾**：确认状态为 `MERGED`、目标分支包含提交及实际署名，立即执行下方 `merge-after` 与[发布跟进](patrol-and-ops.md#发布跟进)。

## 防止提前关单

所有合并（手动、自动与本地合并推送）均须执行轻量合并前后核验，防止提交消息或 PR 正文中的 GitHub 关闭关键词在正式版发布前提前关闭 Issue：

若巡查发现 GitHub 已在收件箱流程外合并且没有合并前快照（同步结果提示 `missingMergeSnapshot`），不要补造快照或重复运行 `merge-after`。查时间线、实际提交、目标分支、署名与关联 Issue 的关闭事件，按实际覆盖范围走 `issue-pr`、致谢、标签清理和发布跟进。发现误关或缺证据时保留待办并报告，不能记为已通过合并前检查。

1. **合并前（`merge-before`）**：fetch 远端目标分支与已审 head，按[贡献与署名](credits.md)核实来源。每次必须明确提交 `credits`，仅确认无人需要署名时传空数组。同一 head 重新检查时不得丢弃已核实名单。所有路径都检查标题、正文、关闭关联、最终消息及 `base..head` 全历史，发现关单指令或缺少署名就停止。
   - **本地合并**：向 `flow` 传 `{"op":"merge-before","number":123,"base":"远端目标 SHA","head":"已审 SHA","local":"实际待推送 SHA","credits":[],"members":{}}`，有贡献时替换为准备好的名单和来源版本。快进时 `local=head`，双亲合并时传父提交依次为 base、head 的合并提交。直接读取该提交的署名，不能另传消息。快进缺署名时停止，按分支策略改用可保留署名的合并方式并重验，不改写已推送历史。
   - 即使署名检查失败，同一 PR 和 head 的已核实账号仍会保留。仅当贡献者明确撤回时，人工核对原文后在手动 `merge-before` 中附 `"withdrawals":{"被移除的数字 ID":"撤回依据"}`，逐一说明所有移除项。
   - **本地推送**：核对 origin 仓库、目标分支保护、最新 base/head 和待推送 SHA。仅用本次返回的完整 `refspec` 执行 `git push origin "$refspec"`，不得改用可移动的分支名。更换候选、合并方式或来源后须重验。
   - **GitHub squash**：手动明确选择该方式时，去掉 `local`，传 `"method":"squash"` 与 `message`（最终标题和全文），按上方带 head 校验的命令原样提交。自动合并由 `gate` 调用同一检查。两种方式合并后均由 `merge-after` 核验 GitHub 对每位共同作者的识别；失败保留待办，仅重试核验，不重复推送。
2. **合并后（`merge-after`）**：拉取最新 `dev` 并传 `{"op":"merge-after","number":123}` 核实合并提交可达且原开放 Issue 未被误关（若发生误关立即停止收尾并报告）。手动和自动合并均按[合并致谢](outreach.md#合并致谢)预检并回复 PR 及已解决的关联 Issue。完整修复且尚未发布的开放 Issue 保持开放并标 `fixed in next release`。传 `{"op":"merge-after","number":123,"fixed":[456]}` 再次查看评论和标签，核对 `replyReceipts` 包含 PR 和各 Issue。对部分解决的长期征集帖，先以 `issue-pr` 登记 merged、partial 并用 reuse 关联刚发出的进展评论，原帖保持开放，不加待发布标签。`fixed` 只列全部待发布开放 Issue，无则传空数组，仍须确认 PR 回复已发出。
