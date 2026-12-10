## 2026-12-10 | 任务：使用独立公开 SPM `MacToast` 替换 Easydict 中的 `CoolToast`

**Links:** https://github.com/tisfeng/MacToast

### 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Gemini 4 Neon`
- **Environment:** `macOS 27.2.1 (26B131) / Xcode 27.2 (27B52)`

### 用户请求

在 Easydict 中对空白区域执行 OCR 时，屏幕顶部出现了一条 800pt 宽、图标与双行居中文字割裂的异常提示横幅。用户要求调研成熟 Swift / SwiftUI 提示方案，将旧 Objective-C/XIB 库 `CoolToast` 全面替换为 Swift 实现，并进一步将核心提示模块剥离发布为公开 SPM 库 `MacToast` 供 Easydict 等应用接入。

### 变更

- 新建并公开零第三方依赖的 `MacToast` SPM 仓库（`https://github.com/tisfeng/MacToast.git`，MIT 协议，`0.1.0`）：
  - 提供 `ToastCenter`、`ToastBannerView`、`ToastIconHUDView`、`ToastPanelController`、`ToastLayoutCalculator` 与 `ScreenResolver`（支持 macOS 13+ 与 Swift 6 严格并发）。
  - 配备完整几何与生命周期单元测试、`Examples/MacToastDemo` 独立示例 App 及 GitHub Actions CI。
- Easydict 接入 `MacToast`（`0.1.0`）并保留薄业务适配层（`Easydict/Swift/Utility/Toast/Toast.swift`）：
  - 在 `Easydict.xcodeproj/project.pbxproj` 与 `Easydict.xcworkspace/xcshareddata/swiftpm/Package.resolved` 添加远端 `MacToast` 依赖，移除重复的本地 Toast 渲染/布局文件与重复几何单测。
  - 保留 `Toast` 门面、`@objc(EZToastKind)` 与 `@objc(EZToastBridge)` 桥接（含 `QueryError` `.noResult` 映射及 URL Scheme `readValueOfKey` 敏感配置播报覆写）。
- 本地化补齐：在 `Easydict/App/Localizable.xcstrings` 为全量 7 个 locale 新增 `toast.copied_to_clipboard`、`toast.url_scheme.success`、`toast.url_scheme.failed`。
- 全面迁移与清理：
  - 替换 `EZBaseQueryViewController.{h,m}`（URL Scheme 回调、OCR 错误、静默 OCR 复制反馈并透传 `captureScreen` / `capturePoint`）、`EZWindowManager.m`、`EZWordResultView.m`（记录按钮点击坐标展示 Anki 反馈）、`ShortcutAction.swift`（全局快捷键状态反馈）及 `AnkiConnectSettingsView.swift`（锁定请求发起窗口所属屏幕）。
  - 移除 `Easydict/objc/Libraries/CoolToast/` 全部 13 个文件、`Easydict-Bridging-Header.h` 中的 `EZToast.h` 引入、`String+Convenience.swift` 废弃注释、`AcknowListView.swift` 中的 `CoolToast` 致谢条目，以及 `Easydict.xcodeproj/project.pbxproj` 中的旧源码与 XIB 资源引用。

### 设计意图

- 经 GitHub 生态调研与架构评估，高星 SwiftUI Toast 库（如 `PopupView`、`AlertToast`、`SimpleToast`）在 macOS 仅适用于已有窗口视图内 overlay，无法覆盖静默 OCR 与全局快捷键等无可见窗口场景；`DynamicNotchKit` 偏向顶部刘海容器且不支持操作点 `✓` 反馈。
- 自研纯 SwiftUI + 非激活 `NSPanel` 方案零第三方依赖，在 `MacToast` 包内移除 `SFSafeSymbols` 改用原生 SF Symbols，同时在 Easydict 保留 `@objc(EZToastBridge)` 薄桥接层，避免通用 SPM 被 Objective-C 约定或 `QueryError` 等业务类型绑定。
- 保留边界：本次仅替换 Easydict，`EZSchemeParser.m` 内部既有英文固定状态文案与同工作区 `Scoco` 残留 `CoolToast` 调用未在本任务内修改。

### 验证

- `MacToast`（`0.1.0`）：`swift build`、`swift test`（2 个 suite 共 8 项测试通过）、`swift build --package-path Examples/MacToastDemo` 及 GitHub Actions `CI` workflow 均通过。
- Easydict（接入 `MacToast @ 0.1.0` 最终树）：
  - `.agents/scripts/agent-xcodebuild.sh build-for-testing -onlyUsePackageVersionsFromResolvedFile`：通过（`exit 0`，`Project warnings: 0`）。
  - `.agents/scripts/agent-preflight.py`：通过（`whitespace_conflicts`、`markdown_links`、`test_policy`、`swiftlint` 均 `[PASS]`）。
  - 布局测量脚本核对：`NSHostingController.sizeThatFits(in: CGSize(width: 420, height: 500))` 实测中文空 OCR 提示 `"OCR 结果为空。\n⚠️ 请手动选择识别语言再次尝试。"` 为 `259×52pt`（英文 `378×52pt`、短文案 `82×36pt`）。
- 实机 GUI 验收受阻：运行 `.agents/scripts/agent-debug-app.py stop` 时，因本机 Xcode 路径为 `Xcode-27.2.0.app` 而脚本匹配 `Xcode.app` 导致无法确认附加调试工作区，脚本拒绝停止正在调试的既有 `Easydict-debug` 会话；按仓库安全守则保留现场未强行接管，实机截图与焦点/多屏交互仍待在 GUI 环境核验。

### 受影响文件

- `Easydict/Swift/Utility/Toast/Toast.swift`
- `Easydict.xcodeproj/project.pbxproj`
- `Easydict.xcworkspace/xcshareddata/swiftpm/Package.resolved`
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

### 后续事项

- 在无外部调试会话冲突时启动 `Easydict-debug.app` 实机核验空白 OCR、静默 OCR、多屏接缝、全屏 Space、点击穿透及 VoiceOver 播报效果。
- 可按需要单独任务清理 `Scoco` 中残留的 `CoolToast` 与 `EZToast` 调用，或接入 `MacToast`。
