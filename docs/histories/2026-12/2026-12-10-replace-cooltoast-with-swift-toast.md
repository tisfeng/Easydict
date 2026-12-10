## 2026-12-10 | 任务：使用纯 SwiftUI + NSPanel Toast 替换 Easydict 中的 CoolToast

**Links:** None

### 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Gemini 4 Neon`
- **Environment:** `macOS 27.2.1 (26B131) / Xcode 27.2 (27B52)`

### 用户请求

在 Easydict 中对空白区域执行 OCR 时，屏幕顶部出现了一条 800pt 宽、图标与双行居中文字割裂的异常提示横幅。用户要求调研成熟 Swift / SwiftUI 提示方案，并将旧 Objective-C/XIB 库 `CoolToast` 全面替换为 Swift 实现。

### 变更

- 新增轻量无依赖 Swift Toast 子系统（`Easydict/Swift/Utility/Toast/`）：
  - `ToastLayoutCalculator.swift`：纯几何计算（屏幕最大宽度上限、顶部居中避让刘海与菜单栏、`near` 锚点越界翻转与 `visibleFrame` 钳制）。
  - `ToastContentView.swift`：`ToastBannerView`（`SFSafeSymbols` + `.regularMaterial` 毛玻璃圆角卡片 + 深浅色自适应描边）与 `ToastCopiedHUDView`（`40×40` 轻量复制对勾 HUD）。
  - `ToastPanelController.swift`：独立非激活 `ToastPanel`（`.borderless` + `.nonactivatingPanel`、`canBecomeKey = false`、`ignoresMouseEvents = true`、`orderFrontRegardless()`），支持系统减弱动态效果与基于 presentation token 的竞态保护。
  - `Toast.swift`：Swift `Toast` 门面、`ToastPresenter`（`MainActor` 单窗管理、同屏幕/近锚点去重合并、VoiceOver 辅助功能播报、`duration` 有限区间保护）及 `@objc(EZToastBridge)` Objective-C 桥接。
- 本地化补齐：在 `Easydict/App/Localizable.xcstrings` 为全量 7 个 locale 新增 `toast.copied_to_clipboard`、`toast.url_scheme.success`、`toast.url_scheme.failed`。
- 全面迁移与清理：
  - 替换 `EZBaseQueryViewController.{h,m}`（URL Scheme 回调、OCR 错误、静默 OCR 复制反馈并透传 `captureScreen` / `capturePoint`）、`EZWindowManager.m`、`EZWordResultView.m`（记录按钮点击坐标展示 Anki 反馈）、`ShortcutAction.swift`（全局快捷键状态反馈）及 `AnkiConnectSettingsView.swift`（锁定请求发起窗口所属屏幕）。
  - 移除 `Easydict/objc/Libraries/CoolToast/` 全部 13 个文件、`Easydict-Bridging-Header.h` 中的 `EZToast.h` 引入、`String+Convenience.swift` 废弃注释、`AcknowListView.swift` 中的 `CoolToast` 致谢条目，以及 `Easydict.xcodeproj/project.pbxproj` 中的源码与 XIB 资源引用。
- 单元测试：新增 `EasydictTests/Utility/Toast/ToastLayoutCalculatorTests.swift`，覆盖多屏负坐标、最大宽度收敛、近锚点触边翻转与超限尺寸安全钳制。

### 设计意图

- 经 GitHub 生态调研与架构评估，高星 SwiftUI Toast 库（如 `PopupView`、`AlertToast`、`SimpleToast`）在 macOS 仅适用于已有窗口视图内 overlay，无法覆盖静默 OCR 与全局快捷键等无可见窗口场景；`DynamicNotchKit` 偏向顶部刘海容器且不支持操作点 `✓` 反馈。
- 自研约 300 行纯 SwiftUI + 非激活 `NSPanel` 方案零第三方依赖，可同时覆盖顶部紧凑提示与操作点轻量 HUD，并彻底修复旧 `CoolToast` 在 `CTCommon.m` 行数误算（`ceil(38 / 18) = 3 > 2` 强制拉宽至 `800pt`）与 XIB 约束覆写、全屏尺寸透明窗抢焦点等结构问题。
- 保留边界：本次仅替换 Easydict，`EZSchemeParser.m` 内部既有英文固定状态文案与同工作区 `Scoco` 残留 `CoolToast` 调用未在本任务内修改。

### 验证

- `.agents/scripts/agent-xcodebuild.sh build-for-testing`：通过（`exit 0`，`Project warnings: 0`，且构建产物 `Contents/Resources/` 已无 `ToastWindowController.nib`）。
- `.agents/scripts/agent-xcodebuild.sh test-without-building -only-testing:EasydictTests/ToastLayoutCalculatorTests`：4/4 用例通过（最新最终树执行）。
- `.agents/scripts/agent-preflight.py`：通过（`json_xcstrings`、`added_source_files`、`markdown_links`、`test_policy`、`swiftlint` 均 `[PASS]`）。
- 布局测量脚本核对：`NSHostingController.sizeThatFits(in: CGSize(width: 420, height: 500))` 实测中文空 OCR 提示 `"OCR 结果为空。\n⚠️ 请手动选择识别语言再次尝试。"` 为 `259×52pt`（英文 `378×52pt`、短文案 `82×36pt`）。
- 实机 GUI 验收受阻：运行 `.agents/scripts/agent-debug-app.py stop` 时，因本机 Xcode 路径为 `Xcode-27.2.0.app` 而脚本匹配 `Xcode.app` 导致无法确认附加调试工作区，脚本拒绝停止正在调试的既有 `Easydict-debug` 会话；按仓库安全守则保留现场未强行接管，实机截图与焦点/多屏交互仍待在 GUI 环境核验。

### 受影响文件

- `Easydict/Swift/Utility/Toast/Toast.swift`
- `Easydict/Swift/Utility/Toast/ToastContentView.swift`
- `Easydict/Swift/Utility/Toast/ToastLayoutCalculator.swift`
- `Easydict/Swift/Utility/Toast/ToastPanelController.swift`
- `Easydict/App/Easydict-Bridging-Header.h`
- `Easydict/App/Localizable.xcstrings`
- `Easydict/Swift/Feature/Shortcut/Model/ShortcutAction.swift`
- `Easydict/Swift/Utility/Extensions/String/String+Convenience.swift`
- `Easydict/Swift/View/AcknowListView/AcknowListView.swift`
- `Easydict/Swift/View/SettingView/Tabs/TabView/AnkiConnectSettingsView.swift`
- `Easydict/objc/ViewController/View/WordResultView/EZWordResultView.m`
- `Easydict/objc/ViewController/Window/BaseQueryWindow/EZBaseQueryViewController.h`
- `Easydict/objc/ViewController/Window/BaseQueryWindow/EZBaseQueryViewController.m`
- `Easydict/objc/ViewController/Window/WindowManager/EZWindowManager.m`
- `Easydict/objc/Libraries/CoolToast/*`（删除 13 个文件）
- `Easydict.xcodeproj/project.pbxproj`
- `EasydictTests/Utility/Toast/ToastLayoutCalculatorTests.swift`

### 后续事项

- 在无外部调试会话冲突时启动 `Easydict-debug.app` 实机核验空白 OCR、静默 OCR、多屏接缝、全屏 Space、点击穿透及 VoiceOver 播报效果。
- 可按需要单独任务清理 `Scoco` 中残留的 `CoolToast` 与 `EZToast` 调用。
