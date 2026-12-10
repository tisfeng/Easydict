## 2026-12-10 | 任务：重构设置界面并拆分本地自动保存设置

**Links:** None

### 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Gemini 4 Neon`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

移除设置中的「本地自动保存」开关（保留 OCR 截图默认保存）；参考 Scoco 将设置重整为更简洁优雅的结构与二级模态窗口，保留现有设置项；将收藏与历史记录收口为显式开关；修复服务页左右留白并按窗口启用情况动态显示窗口选择器。

### 变更

- **设置顶层架构与二级弹窗**：将顶层 8 个 Tab 收敛为「通用」「翻译」「截图与 OCR」「服务」4 个 Tab，统一窗口尺寸为 `960 × 760`；移除 `AdvancedTabItemView` 彩色方块图标，新增 `ModalSheetContainer`、`SettingRowLabel` 与 `ShortcutRows` / `ShortcutListSection`，将低频及高级选项、全部快捷键、禁用名单、隐私、更新与关于、应用集成和收藏/历史分别收进二级 Sheet。
- **「本地自动保存」拆分与收藏记录开关**：移除 `localAutoSave`（`EZConfiguration_kLocalAutoSave`），新增 `enableQueryRecords`（`EZConfiguration_kEnableQueryRecords`，默认 `false`）及一次性 `persistentDomain(forName:)` 迁移；关闭时停止新增历史与译文回填、隐藏标题栏「添加到收藏」与通用页查看入口，开启后恢复记录并在通用页提供「查看收藏与历史记录」入口；恢复 `Screenshot` 默认异步保存最近 10 张诊断截图，移除 OCR 原文 Info 日志与 CLI Logger 的 `localAutoSave` 门控。
- **服务页留白与动态窗口选择器**：调整 `ServiceTab` 左右与顶部边距对齐详情表单；`ServiceTabViewModel.visibleWindowTypes(...)` 固定保留侧悬浮窗口，仅在鼠标/快捷键划词使用迷你窗口时显示 `.mini`，仅在开启主窗口（`!hideMainWindow`）时显示 `.main`，可见窗口少于 2 个时隐藏分段选择器，当前选中窗口被隐藏时自动回退 `.fixed`。
- **本地化、测试与文档**：在 `Localizable.xcstrings` 移除 2 个旧键并补全 17 个新键的 7 语种翻译；新增 `QueryRecordManagerTests`，扩展 `ServiceTabAdditionTests`，更新 `CombinedOCRTranslationTests` 与中英文 `GUIDE.md`。

### 设计意图

将原本杂糅在单一隐私开关下的「查询历史记录」「截图留存」与「OCR/CLI 日志」解耦：诊断截图默认后台留存且不阻塞主线程，查询历史与收藏由用户显式开关控制，所有既有设置项完整保留并按任务场景分级呈现，便于后续继续精简淘汰低价值选项。

### 验证

- `.agents/scripts/agent-preflight.py`：`[PASS]`（`whitespace_conflicts`、`json_xcstrings`、`added_source_files`、`markdown_links`、`test_policy`、`swiftlint` 全部通过）。
- `.agents/scripts/agent-xcodebuild.sh test CODE_SIGNING_ALLOWED=NO -only-testing:EasydictTests/QueryRecordManagerTests -only-testing:EasydictTests/ServiceTabAdditionTests -only-testing:EasydictTests/DiagnosticScreenshotTests -only-testing:EasydictTests/LocalizationTests`：4 个 suite 共 17 项测试全部通过，`Project warnings: 0`。
- `agent-debug-app.py` 实机界面核对：验证了 4 个顶层 Tab、收藏开关切换与列表弹窗、隐私与更新弹窗、启用主窗口后服务页动态显示「侧悬浮窗口 | 主窗口」以及服务页留白与对齐，并已清理调试实例与临时偏好。

### 受影响文件

- `Easydict/Swift/View/SettingView/`
- `Easydict/Swift/Feature/Configuration/`
- `Easydict/Swift/Feature/Screenshot/Screenshot/Screenshot.swift`
- `Easydict/Swift/Feature/Shortcut/View/ShortcutListSection.swift`
- `Easydict/Swift/Service/`
- `Easydict/objc/ViewController/`
- `Easydict/App/EasydictApp.swift`
- `Easydict/App/Localizable.xcstrings`
- `Easydict.xcodeproj/project.pbxproj`
- `EasydictTests/`
- `docs/user-docs/`

### 后续事项

- None
