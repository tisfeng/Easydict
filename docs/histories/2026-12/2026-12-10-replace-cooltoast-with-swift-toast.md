## 2026-12-10 | 任务：使用公开 SPM `MacToast` 替换 Easydict 中的 `CoolToast`

- **Links:** https://github.com/tisfeng/Easydict/pull/1453, https://github.com/tisfeng/MacToast
- **Context:** `Antigravity / Gemini 4 Neon / macOS 27.2.1 (26B131) / Xcode 27.2 (27B52)`

### 目标

修复空白区域 OCR 触发旧 `CoolToast`（ObjC + XIB）撑满 800pt 异常横幅的问题，并将核心 SwiftUI + 非激活 `NSPanel` 悬浮提示模块抽离为公开零依赖 SPM `MacToast` 接入 Easydict。

### 关键决策与变更

- **架构取舍**：社区主流 SwiftUI Toast 库在 macOS 仅适用于窗口内 overlay，无法覆盖静默 OCR 与全局快捷键等无可见窗口场景；因此独立发布零依赖 SPM `MacToast`（初始 `0.1.0`，经 `0.2.0`、`0.3.0` 演进至 `0.3.1` / `8d575b2`），在 Easydict 侧仅保留薄适配层。
- **适配与桥接**：在 `Toast.swift` 中通过 `@MainActor AppToast` 封装顶部去重横幅与复制 HUD，使用 `@objc public enum EZToastKind` 与 `@objc(EZToastBridge)` 供 Objective-C 调用；保留 `QueryError.noResult` 空结果警告区分与复制 HUD 本地化 `.accessibilityLabel`（不再包含早期 `0.1.0` 试验性的 `readValueOfKey` 播报覆写）。
- **调用迁移与清理**：迁移 4 个业务文件中的全部 8 处有效 Toast 调用（URL Scheme 回调、OCR 错误、静默 OCR 复制反馈、Anki 反馈与全局快捷键），经 `EZBaseQueryViewController` 与 `EZWindowManager` 透传截图屏幕与 AppKit 锚点坐标；补齐 7 个 locale 的 `toast.copied_to_clipboard`、`toast.url_scheme.success`、`toast.url_scheme.failed`；彻底移除 `CoolToast` 源码、XIB、桥接头引入与致谢条目。
- **保留边界**：`EZSchemeParser` 既有固定英文状态文案与同工作区 `Scoco` 残留 `CoolToast` 调用未在本任务内修改。

### 验证

- `.agents/scripts/agent-xcodebuild.sh build-for-testing`：合入最新 `origin/dev` 并锁定 `MacToast 0.3.1`（`8d575b2`）后通过（`exit 0`，`Project warnings: 0`）。
- `.agents/scripts/agent-preflight.py --base origin/dev`：全部适用静态检查通过。
- 历史布局测量（`0.1.0` 阶段 `NSHostingController.sizeThatFits`）：中文空 OCR 提示为 `259×52pt`，英文 `378×52pt`，短文案 `82×36pt`。
- 实机 GUI 验收暂未完成（运行期间存在既有 `Xcode-27.2.0` 调试会话归属限制，按规范保留现场）。

### 后续

- 在 `MacToast` 中提升或开放配置 `NSPanel` 窗口层级（当前 `.floating` 低于 Easydict 查词浮窗层级），随后在 Easydict 升级依赖以解决浮窗内 Anki 反馈或顶部横幅被查词窗遮挡的问题。
- 在无调试会话冲突时完成 `Easydict-debug.app` 实机 GUI 验收与截图（空白 OCR、静默 OCR、浮窗 Anki 反馈、多屏与全屏 Space、点击穿透及 VoiceOver）。
