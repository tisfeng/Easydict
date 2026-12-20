# 低风险合并

以下条件必须全部满足。仅维护者在专用定时任务明确持续授权时可执行，普通 review-pr 本身不授权合并。手动合并的 CI 等待例外不适用。

1. 需求已确认，目标 dev，单一低风险改动。仅限事实明确的文档更正、使用和排查指南、链接、本地化、已证明无行为变化的代码整理或小范围独立可验证 Bug 修复（包括有前后实测证据的简单显示异常）。新功能、服务、复杂交互、重构、依赖、脚本、工程/CI、Agent 规则、权限、认证、隐私、安全、迁移、设计争议、反复修改和未获独立验收均不得自动合并，先完成自主审查与验证，最后按需交人工，文件白名单只是附加检查。
   构建或使用说明涉及 `CONTRIBUTING.md` 的事实更正、同主题新增的按日期归档记录也可自动处理。须逐行复核为纯指南变更，独立审核确认不改变贡献政策、执行命令、权限或维护规则，evidence 明记 `risk: "docs"`、`docs_scope: "guidance"`。修改旧历史、删除、改名、混入源码或其他规则文件均不适用此例外。
2. 作者之外的独立审查完成，全部必要测试和真实场景通过，无未解决意见、反对、暂缓或待决事项。Draft 禁合并；仅按旧规则由本自动化创建、有绑定记录且已满足上述要求的草稿可标 ready for review，之后刷新重审并等待全部检查。
3. 核实[合并说明](labels.md#状态变更说明)并刷新。按[贡献署名](credits.md)准备 credits、members 及最终消息。用 `evidence` 记录 `explanation`（本 PR 的维护者评论 URL）、head、base、version、reason、scenarios（每项含 input、expected、actual、status=pass）、independent_review（与 finish 一致的独立审查会话 ID）和 risk（docs、localization、cleanup 或 isolated-fix）。向 flow 传 `{"op":"gate","number":123,"version":"…"}` 校验评论、快照、必需检查和可合并性。核对检查来源和分支保护，遇失败、缺失、跳过或漂移即停止，禁止绕过。
4. 使用仓库选定合并方式（未指定采用 squash），立即执行 `gh pr merge N -R tisfeng/Easydict --squash --match-head-commit HEAD_SHA`，有共同作者时必须按署名规则传入已核验的标题和完整正文。禁止 --admin、强推、延迟自动合并。失败先对账，不能重复盲试。回读 PR MERGED、merge commit 已进入 dev 并核对实际署名后才记完成。原 Issue 立即按[发布跟进](daily.md)说明。常规合并结果按[定时维护](automation.md)汇入晚报。

遇到 BEHIND 时停止本次合并，按[更新分支](pr-triage.md#更新分支)处理。新提交到达后复用原审核对话，复查增量及完整合并结果，重验最新 CI 与 gate。仅因旧路径限制而转人工的，复核原因消失后更新本地决定并清理自动化添加的旧状态，不得移除维护者的暂缓或其他阻塞。
