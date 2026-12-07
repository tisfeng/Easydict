# 对话调度协议

`inbox.py chat` 从 stdin 读 JSON 对象并输出 JSON，标题统一为 `Easydict · Issue|PR #编号 · 中文主题`（≤ 30 字），首个主编号稳定，后续 PR/重复报告绑为别名。

> **宿主工具先决条件**：`set_thread_title`、`list_threads`、`read_thread`、`create_thread`、`send_message_to_thread`、`wait_threads` 属于桌面多对话宿主能力。若当前宿主不提供这些工具，继续使用收件箱其余能力并**暂停自动分派专用对话**，禁止另开普通会话绕过去重。

1. 用 `{"op":"lookup","numbers":[...]}` 查绑定。首次由用户指定的主对话核实 `hostId`/`projectId`/`threadId` 后用 `primary` 登记并 `set_thread_title`；后续写操作须带 `caller`（主对话 ID）。
2. 以独立可解决的问题为单位（跨多问题的 PR 保留自身主对话）。无绑定时分页查 `list_threads`（含归档），必要时 `read_thread` 核实，排除主对话与综合对话；存在多候选或冲突时暂停并给推荐/备选。
3. 调用 `reserve`（`caller`、`numbers` 主编号在前、`topic`）：`reuse` 核实后复用（归档先恢复）；`wait` 表示创建中，禁止重开；`create` 取得占位后，有已核实历史对话直接绑定，否则 `create_thread` 并立即 `bind`（超时先 `lookup` 核对补绑；仅确定未发生时用 `cancel` 带 `confirmedAbsent=true`）。不可访问时暂停排查，不另开。
4. 主对话轮换或误绑时，仅在维护者**明确确认**后分别调用：
   - `{"op":"migrate-primary","oldThreadId":"...","hostId":"...","threadId":"...","projectId":"...","confirmedByMaintainer":true}`（要求无在途占位）
   - `{"op":"unbind","caller":"...","numbers":[...],"expectedThreadId":"...","confirmedByMaintainer":true}`（解绑主编号须同时解绑全部别名或一并迁移）
5. 交接附编号链接、原始需求、已选动作、授权边界、版本、证据位置、待验证项及主对话 ID；已有对话用 `send_message_to_thread` 只发增量任务（先查状态避免重复）。独立验收须在专用对话内委派全新上下文。
6. 用 `wait_threads` 跟进至完成或阻塞；主对话刷新受影响事项、保存决定与证据，展示对话链接与 A/B 选项。历史授权限于原任务，外部写入仍须预览批准。
