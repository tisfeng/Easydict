## 2026-12-10 | 任务：设置变化与查询状态的边界

- **Links:** [11-20 激活设置](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-11/2026-11-20-open-settings-from-query-menu.md)、
  [12-08 服务变更](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-12/2026-12-08-service-add-default-enable-and-ui.md)、
  [12-10 设置重组](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-12/2026-12-10-settings-ui-redesign.md)
- **Context:** `Antigravity / Gemini 4 Neon / macOS 27.2.1 / Xcode 27.2 (27B52)`

### 目标

打开设置、调整未启用服务或关闭历史记录时，避免中断无关查询或继续写入记录。

### 关键决策与变更

- 从非激活查询窗口打开设置，可能已经创建窗口但前台仍是其他应用。检查 key window 和前台进程，不能只看打开通知。
- 按窗口比较已启用服务及顺序，过滤不改变实际查询的通知。保留全局刷新和模型切换触发的重新查询。
- 拆开查询记录和诊断截图的开关语义。关闭收藏与历史后隐藏相关入口，停止新增记录和异步译文回填。诊断截图仍按独立策略留存。
- 服务页仅展示可用窗口。长期交互约束见[界面设计](../../design-docs/ui-design.md)。

### 验证

先后核对从访达切换到设置、未启用服务变动、收藏开关、弹窗和主窗口选择器。各阶段使用不同构建，不能合计为一次端到端验收。
