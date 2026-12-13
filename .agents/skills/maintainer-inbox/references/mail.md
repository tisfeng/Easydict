# Gmail 与 Spark

使用 Gmail 连接器中维护者指定的 Primary 账号。账户不符或连接不可用时停止邮件操作并记录。无需启动邮件客户端。

1. `mail-window` 返回 query 和 through。给 query 加 `before:<through>`，不限制未读。用 Gmail 搜索分页至结束。把每封的 id、from_、subject 原样组成 JSON 数组，完整交给 `mail-sync --through <through>`。可用安全 JSON 编码，不持久化正文。分页不全不提交游标。检查 failed、`mail-status` 和 `mail-drain`，即使本轮无新邮件也重试失败编号。主题无法定位的项目通知单独人工核对。
2. `flow` 的 status.mail 按状态、编号列出精确消息 ID。逐封核对仓库、来源、GitHub 事件和处理结果。仅凭主题、发件人、已同步标记或同一编号不能认定处理完成。已完成回复/分类/绑定/关闭/审查、确认重复或纯翻译，传 `{"op":"mail","number":123,"ids":["abc"],"status":"processed","reason":"处理依据或回执"}`。待人工用 manual，未处理或失败留 new。manual 需解决后才能转 processed。
3. 只给 processed 中对应的单封 Gmail 消息移除 UNREAD，保留其他标签和同会话其他消息。回读确认后传同一编号和 IDs，status 改为 read。原本已读只做本地确认。失败仅重试 processed 的标读步骤。禁止整线程、按搜索结果批量标读或发邮件。Spark 通过同一账户同步，角标受用户设置影响。
