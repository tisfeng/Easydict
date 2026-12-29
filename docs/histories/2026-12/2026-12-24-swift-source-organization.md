## 2026-12-24 | 任务：Swift 源码整理中的工程引用与状态归属

- **Links:** [12-23 依赖清理](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-12/2026-12-23-project-cleanup.md)、
  [12-23 源码归属](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-12/2026-12-23-source-layout.md)、
  [12-24 工程导航](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-12/2026-12-24-reorganize-project-navigation.md)、
  [12-24 状态归属](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-12/2026-12-24-separate-feature-responsibilities.md)、
  [12-24 分组修复](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-12/2026-12-24-swift-source-organization.md)
- **Context:** `Codex / GPT-6 / macOS 27.2.1 / Xcode 27.3`

### 目标

目录调整后构建仍能成功，但 Xcode 导航可能失效。按功能整理时还要确认运行时状态没有被拆散。

### 关键决策与变更

- 致谢页面移动后，旧分组仍引用相对 SOURCE_ROOT 的锁文件。将清单归入 App，保留资源路径，视图归入 Settings。分别核对磁盘、分组、编译和资源成员。
- 偏好键按用途组织，保持原存储键和序列化格式。查询会话持有语言检测与 OCR 控制器，负责取消和过期结果检查。
- 提取 CLI 启动与协议配置时，会话状态留在原 actor。Bing 在锁内交换请求归属，锁外取消旧请求。
- MDict 的不同资源独立计费，超出当前查询预算的缓存命中不改变淘汰顺序。

### 验证

核对 362 个应用及 63 个测试 Swift 文件的导航和编译归属。一轮 71 张 OCR 对照中，前后同样 9 张偏离基准，逐项内容一致。
后续批次最终复跑 23 个套件 96 项通过。未覆盖跨应用划词、实体 MDD 大资源和全部服务的 GUI。
