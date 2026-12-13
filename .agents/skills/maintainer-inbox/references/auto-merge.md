# 低风险合并

以下条件必须全部满足。仅维护者在专用小时任务明确持续授权时可执行，普通 review-pr 本身不授权合并。

1. 需求已确认，目标 dev，单一低风险改动。仅限普通用户文档纠错、链接、本地化、已证明无行为变化的代码整理或小范围独立可验证 Bug 修复。新功能、服务、复杂交互、重构、依赖、脚本、工程/CI、Agent 规则、权限、认证、隐私、安全、迁移、设计争议、反复修改和未获独立验收均转人工，文件白名单只是附加检查。
2. 作者之外的独立审查完成，全部必要测试和真实场景通过，无未解决意见、反对、暂缓或待决事项。Draft 禁合并；仅本自动化创建、有绑定记录且已满足上述要求的草稿可标 ready for review，之后刷新重审并等待全部检查。
3. 刷新后用 evidence 记录真实 head、base、version、reason、scenarios（每项含 input、expected、actual、status=pass），附 independent_review（独立审核记录链接或会话 ID）和 risk（docs、localization、cleanup 或 isolated-fix）。flow 传 `{"op":"gate","number":123,"version":"…"}`，检查最新快照、必需检查和可合并性。任何失败、缺失、跳过或漂移即停止，禁止替代命令绕过。核对全部必需检查来源和 GitHub 当前分支保护。
4. 使用仓库选定合并方式（未指定采用 squash），立即执行 `gh pr merge N -R tisfeng/Easydict --squash --match-head-commit HEAD_SHA`，禁止 --admin、强推、延迟自动合并。失败先对账，不能重复盲试。回读 PR MERGED、merge commit 已进入 dev 后才记完成。原 Issue 按发布跟进规则处理。
