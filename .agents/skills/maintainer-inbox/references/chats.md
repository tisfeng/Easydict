# 对话调度协议

`inbox.py chat` 从 stdin 读取一个 JSON 对象，输出 JSON。使用可信 checkout 和原收件箱的 SQLite 锁。编号与映射跨 worktree、改名、版本变化和关闭保留。标题统一为 `Easydict · Issue #编号 · 中文主题` 或 `Easydict · PR #编号 · 中文主题`。主题简述场景或目标，最多 30 字。首个主编号保持稳定，后续 PR、重复报告等绑定为别名。

> **宿主工具先决条件**：`set_thread_title`、`list_threads`、`read_thread`、`create_thread`、`send_message_to_thread`、`wait_threads` 属于桌面多对话宿主能力。若当前宿主（如 CLI 或其他 Agent 环境）不提供这些工具，**继续使用收件箱其余同步、列表、预览与写入能力，并暂停自动分派专用对话**，禁止通过另开普通会话绕过去重。

1. 用 `{"op":"lookup","numbers":[1433,1386]}` 查 primary 与 routes。首次由用户指定的主对话核实当前 hostId、projectId、threadId，使用 `primary` 操作传入这三个字段并用 `set_thread_title` 命名。其他对话把调度交回 primary。后续写操作必须带 `caller`，值为当前主对话 ID。
2. 核对当前版本、用户选项、同组卡片、已有 chat 索引与历史。以一个可独立解决的问题为单位。只绑定确认同一问题的编号，跨多个独立问题的 PR 保留自己的主对话，引用相关对话。无绑定时分页查 `list_threads` 的 history，包括归档，按项目、完整编号、别名和主题查找，必要时 `read_thread` 核实。排除主对话和仅提及该问题的综合对话。发现已有绑定的其他主编号时一起传入。多个候选、映射冲突或工具不可用时暂停创建，给出推荐与备选。
3. 调用 `reserve`，传 `caller`、`numbers`（主编号在前）和 `topic`。`reuse` 时核实项目、`hostId`、`threadId` 并复用，归档先恢复。`wait` 表示创建进行中，先查状态，禁止再次创建。`create` 表示取得占位，有已核实的历史对话就直接绑定并统一标题，否则调用 `create_thread`，使用 `primary.projectId`、返回的 `title` 和交接提示。遵循宿主工具的环境选择规则，共享 checkout 的写入与桌面操作串行。
4. 创建后立即用 `bind` 传 `caller`、`token`、`hostId`、`threadId`。排队时等正式 ID，创建超时或绑定失败先用 `lookup` 和历史核对并补绑。仅确定创建未发生且没有在途调用时可 `cancel`，传 `caller`、`token`、`confirmedAbsent=true`。已绑定但不可访问时暂停并排查，禁止另开。标题用于发现，正式 ID 用于复用。
5. 主对话轮换或别名误绑时，仅在维护者**明确确认**后使用显式迁移入口：
   - 迁移主对话：`{"op":"migrate-primary","oldThreadId":"<旧主对话ID>","hostId":"...","threadId":"<新主对话ID>","projectId":"...","confirmedByMaintainer":true}`（要求无任何在途 `reserve` 占位）。
   - 解除误绑别名：`{"op":"unbind","caller":"<主对话ID>","numbers":[1386],"expectedThreadId":"<已绑专用对话ID>","confirmedByMaintainer":true}`（禁止解绑在途占位，且解绑主编号时必须同时解绑同线程的全部别名或一并迁移）。
6. 交接包含编号和链接、原始需求、已选动作、授权边界、版本、已有证据位置、待验证项及主对话 ID。已有对话用 `send_message_to_thread` 只发增量任务，先查运行状态和最新结果，避免重复执行。新建时初始提示就是任务。独立验收需要全新上下文时，在专用对话内委派验收 Agent。
7. 用 `wait_threads` 按 `hostId` 和游标检查进展，跟进至完成或明确阻塞。子对话报告结论、证据、限制和建议。主对话刷新受影响事项，保存决定与证据，展示可点击的对话入口和 A 推荐/B 备选。历史授权限于原任务，外部写入仍按预览批准规则执行。
