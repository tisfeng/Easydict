# Easydict 应用架构

Easydict 支持 macOS 13.0 及以上版本，核心基于 AppKit + SwiftUI 混合架构，主要 Xcode 入口为 `Easydict.xcworkspace` 的 `Easydict` scheme。

## 运行时边界

- **应用入口与共享状态**：`Easydict/App` 及对应 Swift 功能模块。
- **翻译服务**：`Easydict/Swift/Service` 下实现各服务的请求构建与响应解析。
- **功能模块与工具**：划词、快捷键、截图与动作路由归入功能模块；可复用事件和 Foundation/AppKit 辅助放在 `Utility`。
- **本地路径管理**：自主管理的本地目录、迁移与日志导出通过 `Utility/AppPathManager` 统一收敛，细节见 [`app-path-management.md`](app-path-management.md)。
- **Objective-C 遗留边界**：仅平台或既有集成需要时沿用 AppKit/Objective-C 边界，新 UI 与新组件采用 SwiftUI（语言与测试约束见 [`../agents/coding-guidelines.md`](../agents/coding-guidelines.md) 与 [`../agents/build-and-test.md`](../agents/build-and-test.md)）。
