# 编码规范

机械规则已由 [`.swiftlint.yml`](../../.swiftlint.yml)、[`.swiftformat`](../../.swiftformat) 和
[`.agents/scripts/agent-preflight.py`](../../.agents/scripts/agent-preflight.py) 强制执行；本文仅保留需人工判断的约束。构建与测试见 [`build-and-test.md`](build-and-test.md)。

## 跨语言代码质量

以下规则适用于手写的 Swift、Objective-C、Python、Shell、JavaScript/TypeScript 和其他源码。

### 复杂度与改动范围

- 不为仅凭猜测、缺乏现实触发依据的竞态或安全边界情况增加复杂度，不擅自扩大改动范围。
- 如果认为仍有必要增加防护，先说明具体触发条件、出错过程和影响、发生可能性及其依据，
  以及预计新增的代码量和维护成本；获得用户明确同意后再实现。无法可靠判断概率时明确说明，
  不编造数值。

### 组织与命名

- 按功能和明确职责组织代码；解析、UI、I/O、编排和验证混杂时，在当前任务范围内提取同级文件或模块。
- 每个源码文件聚焦一个职责；现有大文件不自动纳入当前任务范围。
- 名称应表达意图；避免不必要的全局可变状态；代码库已经采用 async/await 时优先沿用。

### 注释

- 为公开 API，以及职责、约束、副作用或实现原因不明显的模块、类型和函数添加必要文档；不注释
  明显 accessor 或薄 wrapper。
- 注释说明代码本身无法表达的意图、约束或副作用，并随行为更新；保留现有文件头。

## 语言与迁移

- 新功能优先使用 Swift/SwiftUI；现有 AppKit 或 Objective-C 集成需要时沿用对应边界。
- 现有 Objective-C 允许必要的 bug 修复，不要求为局部修复先迁移。迁移只在任务范围内进行。
- Swift 迁移进度见 [`swift-migration.md`](../exec-plans/active/swift-migration.md)。

## Swift 组织与实践

- 每个 Swift 文件聚焦一个主要 class 或 struct；紧密耦合的 protocol、简单模型、私有 helper
  或直接支持主类型的 extension 可以同文件维护。
- 将同一 protocol 的函数放在一起，并使用 `// MARK: - <ProtocolName>` 标记。
- Swift 文档注释使用简洁英文。
- 默认使用实例成员或局部定义；只有明确的类型级契约，或确实需要跨实例共享同一份资源或状态时，
  才使用 `static` 属性和方法。不能仅因常量不变、方法无状态或没有访问 `self` 就使用 `static`。
- 必须共享的可变状态应集中到职责明确的组件，说明共享范围、生命周期和同步方式，只保留必要的
  类型级入口。不通过改成顶层全局成员规避本规则，也不将必须共享的状态机械复制到各个实例。
- 常量使用满足需要的最小作用域，优先采用局部或实例 `let`；仅单个模块使用的常量留在该模块内。
  确需统一管理的跨模块 App 级常量放入 `AppConstants`，按 `// MARK:` 分组并以领域前缀命名；
  不为一两个值新建独立常量类型。同类外部标识集合（如 `AppBundleIDs`）可单独维护；
  其中的类型级成员仍须符合上述 `static` 使用条件。

## 库与 API

- SwiftUI background 优先使用 trailing-closure 或专用 shape-style 重载。
- 常规 HTTP 请求优先使用 Alamofire 的 async/await API；流式 SSE / 字节流或系统下载委托等场景沿用相邻的 `URLSession` 用法。

## 本地化

- 所有用户可见 UI 文本必须本地化，不在 SwiftUI、AppKit、脚本或打包 web 资源中硬编码。
- `Localizable.xcstrings` 是应用主 String Catalog。新增 key 或改变含义时检查现有 locale，
  并更新所有受影响的 locale。
- 在 UI 和字符串 API 中优先直接使用静态 String Catalog key；不动态构建本地化 key，也不拼接本地化片段，本地化完整句子并传入运行时参数。
- 公共贡献说明位于 `docs/user-docs/en/How-to-translate-Easydict.md` 及其中文对应文档。
