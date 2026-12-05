## 2026-11-30 | 任务：统一 Agent 构建入口并验证 IDE 缓存复用

**Links:** [执行计划](../../exec-plans/completed/2026-11/2026-11-30-agent-xcodebuild.md)

### 执行上下文

- **Agent Name:** `Codex`
- **Model:** `GPT-6`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

验证 Xcode Debug 与 Agent 共享 CAS 的实际收益，将多工作树构建、依赖预热和命中统计整理为脚本。

### 变更

- 新入口负责 checkout 独立 DerivedData、Debug 缓存参数、测试产物复用与退出码、耗时、路径和命中摘要。
- 依赖预热匹配 SwiftPM 的来源及锁定状态，验证克隆能力和克隆后的路径，原子发布到新的构建目录。
- 构建指南改用脚本，记录本机 IDE Debug 的可选配置。本机设置保存在 Git 忽略的文件中。

### 设计意图

保留 IDE 的索引、调试路径和各工作树的独立产物，用独立的空 CAS 和 Agent 预热 CAS 区分
单轮构建内部命中与跨入口复用。SwiftPM 和 Pods 的实际参数按 target 核对。

### 验证

- 在固定快照 `e1f218b3c` 上，Agent 空 CAS Debug 构建成功，383 秒，791 / 3295 次命中。
- 原生 IDE 的两轮 Debug 构建均成功。使用相同源码、arm64 目的地、依赖和构建路径，每轮从空
  Build、索引和 IDE 默认 CAS 开始。空 CAS 耗时 1449.12 秒，Agent 预热 CAS 耗时 1284.93 秒；
  两轮均为 0 / 1213，未观察到交叉命中。同期有其他项目编译，不能将计时差归因于共享 CAS。
- IDE 日志中主模块使用指定 CAS，78 个 SwiftPM Swift 模块使用 IDE 默认 CAS；AXSwift 没有
  `-cache-compile-job`。抽查 Masonry、JLRoutes、ReactiveObjC 的 Clang 调用未见缓存参数。
  主模块的 IDE 调用保留索引；Agent 开启 scanner prefix maps。`EasydictApp.o` 分别包含
  真实源码路径与映射后的 `/^src` 路径。
- 仅移走 IDE 产物 `AppDelegate.o` 后再次构建，命中 1 / 1，恢复的文件与原件 SHA-256 一致。
  用 LLDB 启动 IDE 构建的 Debug 程序，在 `EasydictApp.swift:20` 实际命中断点并显示正确源码。
- 用 Xcode 自带的 libIndexStore 读取该轮 IDE 索引，`EasydictApp.swift:20:26` 的调用和
  `AppPathMigration.swift:16:17` 的定义使用同一 Swift 符号。临时工作区调用 Jump to Definition，
  重开工作区后重试，编辑器仍停在调用处，界面跳转未通过验收。尚无证据能把这一现象归因于 CAS。
- 66 个依赖匹配锁文件；13 个远端产物和 66 个 Git alternates 在克隆内可用。并发预热只发布一次，
  符号链接种子、带空格的目标路径、修订不匹配和丢失锁文件的回退均已检查。
- 审查时补上对克隆后 Git HEAD 和工作树的检查。用实际的 66 个依赖重跑预热成功；
  另验证了元数据正确但 HEAD 不符、已修改文件及新增未跟踪文件三种种子都会被拒绝。
- 通过新入口完成 `build-for-testing`，再用 `test-without-building` 运行
  `UtilityFunctionsTests`，13 项通过，0 项失败、0 项跳过。
- `bash -n`、系统 Python 语法检查及 `git diff --check` 通过；Xcode 参数错误的退出码 64 正确传出。

### 受影响文件

- `scripts/agent-xcodebuild.sh`
- `scripts/prewarm-source-packages.py`
- `docs/agents/build-and-test.md`
- 本记录及关联执行计划。

### 后续事项

- 日常 IDE 的源码跳转仍需单独核实。保留按用户选择启用的本机 Debug 设置与 IDE 自有索引，
  以实际命中统计评价复用。当前结果不足以支持把 Agent 的前缀映射或索引参数推广到 IDE。
