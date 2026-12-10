# Swift/Xcode 专项规则

仅在目标代码包含 Swift、SwiftUI 或 Xcode 项目时加载；项目自身的 `AGENTS.md`、构建配置和代码模式优先。

## Swift 与 SwiftUI

- 遵循仓库声明的 Swift 版本、部署目标与 API 可用性；优先 `guard`、`switch` 与早返回，避免嵌套三元与隐式副作用。
- 保留协议/类型边界以及公开 API、`Codable`、属性包装器、错误类型和调用方可见行为；仅在类型系统确有需要时引入 `Any`/`AnyView`。
- 保持 SwiftUI 视图身份、状态所有权与生命周期语义，仅在明显改善职责或复用性时拆分视图；检查取消、重复触发和销毁后行为。

## 并发与工程边界

- 优先结构化并发与可取消操作；保持 actor、`MainActor`、`Sendable` 与线程安全约束，不通过删除隔离标注或强转绕过编译器，避免无理由使用 detached task 或隐藏共享可变状态。
- 尊重 target membership、模块边界、编译条件与资源归属；使用项目既有脚本构建测试，不凭空创建 scheme，明确记录未运行的构建/测试限制。
