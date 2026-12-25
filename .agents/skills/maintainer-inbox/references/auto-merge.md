# 低风险合并

以下条件必须全部满足。仅维护者在专用定时任务明确持续授权时可执行，普通 review-pr 本身不授权合并。手动合并的 CI 等待例外不适用。

1. 需求已确认，目标 dev，单一低风险改动。仅限事实明确的文档更正、使用和排查指南、链接、本地化、已证明无行为变化的代码整理或小范围独立可验证 Bug 修复（包括有前后实测证据的简单显示异常）。新功能、服务、复杂交互、重构、依赖、脚本、工程/CI、Agent 规则、权限、认证、隐私、安全、迁移、设计争议、反复修改和未获独立验收均不得自动合并，先完成自主审查与验证，最后按需交人工，文件白名单只是附加检查。
   构建或使用说明涉及 `CONTRIBUTING.md` 的事实更正、同主题新增的按日期归档记录也可自动处理。须逐行复核为纯指南变更，独立审核确认不改变贡献政策、执行命令、权限或维护规则，evidence 明记 `risk: "docs"`、`docs_scope: "guidance"`。修改旧历史、删除、改名、混入源码或其他规则文件均不适用此例外。
2. 作者之外的独立审查完成，全部必要测试和真实场景通过，无未解决意见、反对、暂缓或待决事项。Draft 禁合并；仅按旧规则由本自动化创建、有绑定记录且已满足上述要求的草稿可标 ready for review，之后刷新重审并等待全部检查。
3. 核实[合并说明](labels.md#状态变更说明)并刷新。按[贡献署名](credits.md)准备 credits、members 及最终消息。用 `evidence` 记录 `explanation`（本 PR 的维护者评论 URL）、head、base、version、reason、scenarios（每项含 input、expected、actual、status=pass）、independent_review（与 finish 一致的独立审查会话 ID）和 risk（docs、localization、cleanup 或 isolated-fix）。先确认[提前检查](automation.md#提前检查关单风险)已通过，再按下文准备完整历史。向 flow 传 `{"op":"gate","number":123,"version":"…","message":"最终标题和全文"}` 校验评论、快照、必需检查和可合并性。核对检查来源和分支保护，遇失败、缺失、跳过或漂移即停止，禁止绕过。
4. 使用仓库选定合并方式（未指定采用 squash），立即执行 `gh pr merge N -R tisfeng/Easydict --squash --match-head-commit HEAD_SHA`，显式传入 gate 已检查的最终标题和完整正文（含适用的共同署名）。禁止 --admin、强推、延迟自动合并。失败先对账，不能重复盲试。回读 PR MERGED、merge commit 已进入 dev 并核对实际署名后才记完成。立即按下文执行合并后检查和发布跟进。常规合并结果按[定时维护](automation.md)汇入晚报。

遇到 BEHIND 时停止本次合并，按[更新分支](pr-triage.md#更新分支)处理。新提交到达后复用原审核对话，复查增量及完整合并结果，重验最新 CI 与 gate。仅因旧路径限制而转人工的，复核原因消失后更新本地决定并清理自动化添加的旧状态，不得移除维护者的暂缓或其他阻塞。

## 防止提前关单

以下检查同时适用于手动与自动合并。GitHub 在提交进入默认分支时会处理提交说明中的[关闭关键词](https://docs.github.com/en/issues/tracking-your-work-with-issues/using-issues/linking-a-pull-request-to-an-issue)。PR 页面只列关联链接、`closingIssuesReferences` 为空也可能关单。合并授权、管理员绕过和 CI 等待例外均不豁免这些检查。

1. 从可信本地 dev 执行 `python3 -B scripts/inbox.py flow`，通过标准输入传 JSON。准备已审查的完整 base、head 对象和全部祖先，缺失时从目标仓库 fetch dev 与该 PR 的 head 到本地，核对 SHA。脚本只读取 Git 对象，不切换或运行贡献者代码。自动合并由 `gate` 调用同一检查。手动合并前传 `{"op":"merge-before","number":123,"base":"完整 SHA","head":"完整 SHA","message":"最终合并标题和全文"}`。本地创建双亲提交后，推送前再次传入同样参数并追加 `local` 为实际合并提交完整 SHA，仅可推送此次核对的 SHA。任何输入变化须重查。
2. 逐条检查 PR 标题、正文、GitHub 关闭关联、候选消息与 `base..head` 全历史（含侧支、每条提交的标题和正文）。缺对象、数量不符、状态漂移或疑似关闭指令均停止，说明来源、行号和影响。正文中的完整代码示例和引用行由提前检查与合并检查共同过滤。GitHub 明示的关闭关联始终阻止合并，标题、历史提交和最终消息按纯文本检查。普通引用用 `Refs` 或中性链接。修改正文、改写历史或改变合并策略需相应授权，不能仅编辑 PR 正文掩盖旧提交，也不能先合并再重开。检查不代替原有审查、署名和写授权。
3. 合并后立即获取最新 dev 对象，传 `{"op":"merge-after","number":123}` 核实合并提交可达，逐项比较合并前后的同仓 Issue。任何原本开放的 Issue 被关闭都要停止收尾，查事件操作者、时间、来源提交与发布状态，报告并按授权恢复。保留原已关闭项和无关人工决定。若合并后仅文案变化，重新扫描实际提交、标题、正文和关联，确认无关闭指令、无新增 Issue、原开放项仍开放后记录新旧摘要即可收尾。中断时根据 `pendingMergeChecks` 及远端事实续查，不重放合并。若 PR 关闭但未合并，`merge-after` 确认后结束该待办。
4. 按[发布跟进](daily.md#发布跟进)判断实际解决范围，完整修复且未发布的 Issue **保持开放**，逐帖说明并标 `fixed in next release`，移除冲突的旧主状态，保留优先级。不得把普通关联或部分修复标为已解决。再传 `{"op":"merge-after","number":123,"fixed":[456]}` 列出上述全部待发布项，回读开放状态和唯一主标签后收尾。确无此类项时才传空数组。快照无关联 Issue 且复查无新增时首次 merge-after 自动完成，核对 verifiedAt 后无需重复执行。正式版发布并确认包含修复后由发布流程关单。
