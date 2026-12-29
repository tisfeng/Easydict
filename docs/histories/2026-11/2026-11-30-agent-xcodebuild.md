## 2026-11-30 | 任务：验证 Xcode 与 Agent 的编译缓存复用

- **Links:** [11-27 跨工作树缓存](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-11/2026-11-27-worktree-cas-build-cache.md)、
  [11-30 IDE 对照](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-11/2026-11-30-agent-xcodebuild.md)、
  [12-08 脚本计时](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-12/2026-12-08-optimize-agent-scripts.md)
- **Context:** `Codex / GPT-6 / macOS 27.2.1 / Xcode 27.2 (27B52)`

### 目标

区分共享缓存目录、单次构建内部复用和不同入口之间真正的编译命中。

### 关键决策与变更

- 不同工作树隔离 DerivedData。锁定依赖、编译参数、源码路径映射和索引设置都可能改变缓存键。
- IDE 需要正常断点和索引。没有交叉命中证据时，不把 Agent 的前缀映射和索引参数直接推广给 IDE。
- 脚本进程开销要单独测量，不能把依赖检查的提速当作全量构建提速。

### 验证

在 e1f218b3c 上，Agent 空缓存构建 383 秒，命中 791/3295。IDE 空缓存和 Agent 预热后分别耗时
1449.12 和 1284.93 秒，均为 0/1213。同期有其他构建，时间差不能归因于共享缓存。

仅移走 IDE 的 AppDelegate.o 再构建，命中 1/1，恢复文件摘要一致。LLDB 断点能定位到正确源码。
12 月单独测量 66 个依赖的修订检查，减少逐包启动 Git 后从 2787.5 ms 降至 14.33 ms。
后续[验证复用](../2026-12/2026-12-24-build-verification-guards.md)还需区分测试包和可启动应用。
