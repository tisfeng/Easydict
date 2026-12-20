# Gmail 与 Spark

使用 Gmail 连接器中维护者指定的 Primary 账号。账户不符或连接不可用时停止邮件操作并记录。无需启动邮件客户端。

1. 轻量轮用 `mail-window`，完整轮用 `mail-window --full` 扩大回溯以补迟到通知。均从上次成功游标重叠查询，跨夜和周末不截断。`mail-window` 返回 query 和 through。给 query 加 `before:<through>`，不限制未读。用 Gmail 搜索分页至结束。把每封的 id、from_、subject、snippet 原样组成 JSON 数组，完整交给 `mail-sync --through <through>`。可用安全 JSON 编码，不持久化正文。分页不全不提交游标。检查 failed、`mail-status` 和 `mail-drain`，即使本轮无新邮件也重试失败编号。主题无法定位的项目通知单独人工核对。
2. `flow` 的 status.mail 按状态、编号列出精确消息 ID。逐封核对仓库、来源、GitHub 事件和处理结果。仅凭主题、发件人、已同步标记或同一编号不能认定处理完成。已完成回复/分类/绑定/关闭/审查、确认重复或纯翻译，传 `{"op":"mail","number":123,"ids":["abc"],"status":"processed","reason":"处理依据或回执"}`。待人工用 manual，未处理或失败留 new。发出邀审或 @ 本人不代表人工决策已完成，相关待决邮件留在 manual，不把用户已读的邮件改回未读。人工决定已有回执后逐封核实，转 processed 并补标读。
3. 只给 processed 中对应的单封 Gmail 消息移除 UNREAD，保留其他标签和同会话其他消息。回读确认后传同一编号和 IDs，status 改为 read。原本已读只做本地确认。失败仅重试 processed 的标读步骤。禁止整线程、按搜索结果批量标读或发邮件。Spark 通过同一账户同步，角标受用户设置影响。

每轮检查 `mail-sync.outstanding` 和退出前的 `flow status`。即使搜索为空，也要按编号逐封核对窗口外的 new 和 processed。mailSeen 仅表示同步完成。只对 new 做分诊，processed 只补标读回执。历史邮件先核对最新快照、原决定和对应事件，已读不重复改 Gmail。未完成的保留原状态，在本轮记录编号、原因与下一步。manual 等待决定，不因无增量、帖子关闭或同帖其他信已读而清空。

每轮先核对 status.translationCandidates 和其余 new 消息，也复查此前误归 manual 的翻译通知。仅对 GitHub 通知地址、项目与编号相符、发件身份为 github-actions[bot] 且原评论开头为 Bot automatically translated this content.（行内邮件先跳过代码上下文，核对 issues-translate-action:review-comment 标记、原文及 GitHub Bot 身份） 的翻译通知，逐封核对原评论后直接 processed、单封标读并回读。候选仅用于加速，正文引用、身份不明、其他机器人或人工邮件禁止按翻译标读。过滤机器人噪声，保留 Codex 审查和 CI 结果。邮件同步不可抢跑同帖 Webhook 等待。
