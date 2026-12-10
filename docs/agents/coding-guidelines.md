# 编码规范

机械规则已由 [`.swiftlint.yml`](../../.swiftlint.yml)、[`.swiftformat`](../../.swiftformat) 和 [`.agents/scripts/agent-preflight.py`](../../.agents/scripts/agent-preflight.py) 强制执行；本文仅保留需人工判断的约束。构建与测试见 [`build-and-test.md`](build-and-test.md)。

## 跨语言代码质量

- **极简优雅**：代码结构与 UI 交互都保持简洁克制，优先统一公共抽象、合并碎片文件，不堆砌非必要的中间协调层、防御性分支或干扰用户的警告/弹窗提示。
- **改动范围与复杂度**：仅针对明确需求或有现实触发依据的边界情况编写防护代码，不擅自扩大改动范围；确需新增复杂防护时，先说明触发条件、影响与维护成本，确认后再实现。
- **职责与状态**：解析、UI、I/O 与编排职责清晰分离；现有大文件不自动纳入重构范围；避免不必要的全局可变状态，优先沿用既有 `async/await` 模式。
- **注释**：为公开 API 及非显而易见的约束、副作用或设计原因补充注释（不注释明显 accessor 或薄 wrapper），保留现有文件头。

## 语言与迁移

- **语言**：新功能与新增独立源码文件默认使用 Swift（既有 Objective-C 可通过 `<Easydict-Swift.h>` 调用）；除非存在必须由 Objective-C/C 承载的底层集成或桥接约束，否则不新建 `.h`/`.m` 文件。
- **UI 框架边界**：将语言选择与 UI 框架解耦，按交互职责选择 SwiftUI 或 Swift + AppKit：
  - 设置页、调试窗口、静态信息展示与常规独立面板优先使用 SwiftUI。
  - 核心查词窗口、悬浮/弹窗、窗口定位与尺寸约束、焦点/快捷键响应、复杂文本编辑及高频滚动列表优先使用 Swift + AppKit；避免通过依赖 SwiftUI 底层私有视图或零散命中补丁维持窗口行为。
- **Objective-C 迁移**：现有 Objective-C 允许直接修复 bug，不要求顺带迁移；迁移只在任务范围内进行。后续迁移核心查词窗口等 AppKit 界面时，优先迁移为 Swift + AppKit，而非强行重写为纯 SwiftUI。

## Swift 组织与实践

- 每个 Swift 文件聚焦一个主要类型（紧密耦合的辅助模型或直接支持它的 `extension` 可同文件维护）；同一 `protocol` 的实现集中放置并使用 `// MARK: - <ProtocolName>` 标记；文档注释使用简洁英文。
- 仅在存在明确类型级契约或需要跨实例共享状态/资源时使用 `static`；共享可变状态集中到职责明确的组件并说明同步方式，不通过顶层全局变量规避。
- 常量使用最小作用域（优先局部或实例 `let`）；跨模块 App 级常量放入 `AppConstants`（按 `// MARK:` 分组并带领域前缀），同类外部标识集合（如 `AppBundleIDs`）可单独维护，不为一两个值新建常量类型。

## 库与 API

- SwiftUI `background` 优先使用 trailing-closure 或专用 shape-style 重载。
- 常规 HTTP 请求优先使用 Alamofire 的 `async/await` API；流式 SSE / 字节流或系统下载委托沿用相邻的 `URLSession` 用法。

## 本地化

- 应用自身的 UI 文案与面向用户的固定提示使用 `Localizable.xcstrings` 本地化；新增 key 或调整语义时同步更新受影响 locale，优先使用静态 key 完整句并传入运行时参数。
- 外部接口、CLI、协议或系统返回的原始信息与底层技术报错可直接原样展示，不强制本地化。
- 公共翻译指南见 [`docs/user-docs/en/How-to-translate-Easydict.md`](../user-docs/en/How-to-translate-Easydict.md) 及中文对应文档。
