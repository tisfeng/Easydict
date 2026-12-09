## 2026-12-08 | 任务：修复添加未启用服务刷新查询窗口、默认启用新增服务并优化弹窗选中态

**Links:** N/A

### 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Gemini 4 Neon (High)`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

1. 在设置页「服务」点击左下角 `+` 添加未启用服务（开关未打开）时，不应该导致查询窗口刷新、中断或清理当前查询结果。
2. 添加服务后，服务默认应为启用状态。
3. 改进「添加服务」弹窗卡片 UI 交互，将鼠标悬停（Hover）与已选中（Selected）的视觉样式明确区分开。

### 变更

- **新增服务默认启用逻辑（`LocalStorage`）**：
  - 在 `Easydict/Swift/Service/Model/Storage/LocalStorage.swift` 中新增 `defaultEnabledOnAddition(for:)`，使 `built-in`、`no-key`、`key` 服务首次添加（以及先前关闭并移除后再次添加）时默认设 `enabled = true`，同时保留既有 `enabledQuery` 与其他持久化配置。
  - CLI 风险服务（`apiKeyRequirement == .agentCLI`，含 Claude Code、Codex、GitHub Copilot）保持 `enabled = false`，确保用户开启开关时仍经过风险提示确认弹窗。
- **未启用服务变更通知双层过滤（`ServiceTabViewModel` + `EZBaseQueryViewController`）**：
  - `Easydict/Swift/View/SettingView/Tabs/TabView/ServiceTab.swift` 中 `addServices(_:)`、`removeSelectedServices()`、`moveServices(fromOffsets:toOffset:)` 与 `setServiceEnabled(_:for:)` 仅在当前窗口已启用服务 ID 列表或顺序发生变化时发送 `.serviceHasUpdated`。
  - `Easydict/objc/ViewController/Window/BaseQueryWindow/EZBaseQueryViewController.m` 的 `handleServiceUpdate:` 在处理同窗口非 `autoQuery` 通知时，先比对 `[self latestServices]` 的唯一标识数组与当前 `self.serviceTypeIds`，一致时直接跳过 `resetAllCellWithServices:`。
- **「添加服务」弹窗四态视觉区分（`AddServiceTile`）**：
  - `Easydict/Swift/View/SettingView/Tabs/TabView/ServiceTabListViews.swift` 中重构 `AddServiceTile`：未选中默认态使用控制背景色与 0.5pt 浅边框；Hover 态使用中性微灰底色与 1pt 边框；选中态使用强调色淡底、1.5pt 强调色内描边（`strokeBorder`）与右侧 `checkmark.circle.fill` 图标；选中并 Hover 态进一步加深强调色底与实色边框。
- **单元测试**：
  - 新增 `EasydictTests/Service/ServiceTabAdditionTests.swift` 并注册到 `Easydict.xcodeproj/project.pbxproj`，覆盖普通/CLI 服务默认启用、重新添加保留 `enabledQuery`，以及添加/移动/移除未启用服务时不触发 `.serviceHasUpdated` 等 6 个用例。

### 设计意图

采用源头按已启用列表变更过滤通知、接收端比对 `serviceTypeIds` 兜底的双层策略，既消除添加未启用服务及调整未启用项时的无效重置，又完整保留 URL Scheme 全局刷新（`windowType == .none`）和模型切换触发的 `autoQuery` 路径；同时为 CLI 服务保留开启开关前的风险确认契约。

### 验证

- `.agents/scripts/agent-xcodebuild.sh test -only-testing:EasydictTests/ServiceTabAdditionTests CODE_SIGNING_ALLOWED=NO`：6/6 用例通过（`TEST SUCCEEDED`，`Project warnings: 0`）。
- `.agents/scripts/agent-xcodebuild.sh build-for-testing CODE_SIGNING_ALLOWED=NO`：通过（`TEST BUILD SUCCEEDED`，`Project warnings: 0`）。
- `.agents/scripts/agent-preflight.py`：全部命中项通过（`whitespace_conflicts`、`added_source_files`、`markdown_links`、`swiftlint` 均 `PASS`）。
- 手动界面实测（`Easydict-debug`）：
  - 侧悬浮窗口固定查询 `"hello"` 后添加 `Claude Code`（`cli`），开关保持关闭，查询窗口内容与结果未被重置或清空；
  - 添加 `Bing 翻译`（`no-key`）后开关默认启用并同步至查询窗口；
  - 「添加服务」弹窗在浅色与深色模式下默认、Hover、选中及选中+Hover 四态区分清晰且无裁切。

### 受影响文件

- `Easydict/Swift/Service/Model/Storage/LocalStorage.swift`
- `Easydict/Swift/View/SettingView/Tabs/TabView/ServiceTab.swift`
- `Easydict/Swift/View/SettingView/Tabs/TabView/ServiceTabListViews.swift`
- `Easydict/objc/ViewController/Window/BaseQueryWindow/EZBaseQueryViewController.m`
- `EasydictTests/Service/ServiceTabAdditionTests.swift`
- `Easydict.xcodeproj/project.pbxproj`
- `docs/histories/2026-12/2026-12-08-service-add-default-enable-and-ui.md`

### 后续事项

- None
