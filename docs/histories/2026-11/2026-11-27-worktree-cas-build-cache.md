## 2026-11-29 | 任务：优化多工作树 Xcode CAS 编译缓存与冷构建

**Links:** [执行计划](../../exec-plans/completed/2026-11/2026-11-27-worktree-cas-build-cache.md), [多工作树 Xcode CAS 编译缓存经验分享](https://x.com/waylybaye/status/2125881503905460570)

### 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Unknown`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

参考多 worktree 共享 CAS 编译缓存与 Prefix Mapping 实践，改进构建测试文档并优化多工作树冷构建速度。

### 变更

- 在 [`docs/agents/build-and-test.md`](../../agents/build-and-test.md) 中补充共享 CAS 缓存
  （`$HOME/Library/Developer/Xcode/DerivedData/Easydict-Agent/CompilationCache.noindex`）、
  `SWIFT_ENABLE_EXPLICIT_MODULES=YES`、Swift/Clang Prefix Mapping（同时映射 `$worktree_root=/^wt` 与
  `$agent_dd=/^dd`）、关闭 CLI Index Store、APFS CoW `SourcePackages` 预热，以及新 worktree 处理
  `Easydict-debug.local.xcconfig` 的规范与公共 `cas_flags` 命令模板。
- 在 [`Easydict.xcodeproj/project.pbxproj`](../../../Easydict.xcodeproj/project.pbxproj) 的 `Format`
  构建阶段按 `BuildTools/Package.swift`、`BuildTools/Package.resolved` 与 `uname -m` 的 SHA-256
  哈希缓存 release 版 `swiftformat` 二进制至 `~/Library/Caches/Easydict/BuildTools/`，并发下采用临时
  文件原子替换，不可写时回退本地构建并继续执行格式化。
- 修复 [`CodexAccountTestSupport.swift`](../../../EasydictTests/Service/Codex/ChatGPTSignIn/CodexAccountTestSupport.swift)
  与 [`CodexComponentStoreTests.swift`](../../../EasydictTests/Service/Codex/ChatGPTSignIn/CodexComponentStoreTests.swift)
  中依赖 `#filePath` 回溯工作树目录读取 `translation-models.json` 的做法，改为通过
  `CodexRuntimeDescriptor.load(release:).catalogURL` 读取已打包资源。
- 后续复核精简 `cas_flags` 中的冗余 `SWIFT_ENABLE_EXPLICIT_MODULES=YES` 并注明 `AXSwift`
  （Swift 4）提示边界，修正 `$HOME` 外路径的 `checkout_id` 前导斜杠处理，完善
  `COMPILATION_CACHE_LIMIT_PERCENT`、`-onlyUsePackageVersionsFromResolvedFile` 以及原子 CoW 预热加
  `workspace-state.json` 路径重写脚本。
- 按 Codex CLI 审查发现继续加固：在 `prefix_maps` 为每个条目保留字面双引号以兼容含空格路径；
  CoW 预热同步重写 `checkouts/*/.git/{config,objects/info/alternates}` 避免种子清理后 Git
  元数据悬空；`Format` 脚本启用 `--only-use-versions-from-resolved-file` 锁定 `swiftformat`
  缓存键与实际版本一致；`checkout_id` 追加完整路径 8 位哈希消除目录碰撞。
- 联合复核收口：`Format` 缓存键加入 `v2-locked` 前缀隔离旧未锁定条目；CoW 预热改用顶格代码兼容
  系统 `/usr/bin/python3`（3.9），解析符号链接种子物理路径并通过 `os.rename` 非嵌套发布；
  `checkout_slug` 限长 64 字符且哈希扩至 12 位，并在文档补充特殊路径与受限沙盒无 CAS 回退说明。

### 设计意图

Xcode 27.2 开启 Prefix Mapping 后，`#filePath` 会在编译期被改写为 `/^wt/...` 导致路径回溯失效；
同时 Easydict 的 25+ 个 SwiftPM 依赖位于各 worktree 独立的 `$agent_dd` 内，`BuildTools` 默认每次在
新 worktree 重编 `swiftformat`（冷构建实测 `652.44s`）。通过双前缀映射、资源读取解耦、APFS CoW
预热与 `swiftformat` 二进制缓存，在保留各 worktree `DerivedData` 与测试宿主完全隔离的前提下实现
跨 worktree 99% 缓存命中与并发安全构建，同时将 CAS 与 Prefix Mapping 严格限定在本地 Debug 构建与
测试范围，不影响 Release Archive 与 CodeQL。

### 验证

- `plutil -lint Easydict.xcodeproj/project.pbxproj`、`Format` 脚本 `sh -n` 与 `git diff --check`：通过。
- 主工作树 `xcodebuild build-for-testing`（共享 CAS + Prefix Mapping）：成功（267s），
  `CompilationCacheMetrics: 1285 hits / 3423 cacheable tasks (38%)`。
- 主工作树 `xcodebuild test-without-building`（`CodexAccountTests`、`CodexAccountRecoveryTests`、
  `CodexRuntimeTests`、`CodexComponentStoreTests`）：4 个 suite 共 44 项测试全部通过（17.690s）。
- 临时第二 worktree（APFS CoW `SourcePackages` 预热 14s，空 `Build/`）冷构建：成功（142s），
  `CompilationCacheMetrics: 3255 hits / 3284 cacheable tasks (99%)`，共享 CAS 目录占用 `2.3G`，且未
  生成 `BuildTools/.build`。
- 双 worktree 并发 `xcodebuild build`（共享同一 CAS 目录）：两个进程均成功完成（62s，exit 0）。
- 后续复核验证：原子 CoW 预热与 `workspace-state.json` 路径重写脚本通过 `jq -e .` 且 13 处原路径
  已全部改写；精简 `cas_flags` 后的增量 `xcodebuild build` 成功。
- Codex 审查修复验证：`plutil -lint` 与 `Format` 脚本 `sh -n` 通过；`BuildTools`
  `--only-use-versions-from-resolved-file` 正反用例（锁定命中与过期 `Package.resolved` 拦截）
  通过；CoW 重写后 133 个文件零 `$seed_dd` 残留且 `git rev-parse HEAD` 正常；带引号 `prefix_maps`
  经实测编译与含空格路径探测验证正确；`checkout_id` 5 组碰撞用例均唯一。
- 联合复核收口验证：`/usr/bin/python3`（3.9.6）在符号链接种子下执行 CoW 预热后完全删除种子，
  `git cat-file -e 'HEAD^{commit}'`、`jq -e .` 与 `os.rename` 非嵌套失败校验均通过；主工作树增量
  `xcodebuild build` 生成并命中 `v2-locked` 新哈希缓存；超 260 字节路径的 `checkout_id`
  长度 ≤77 字节。
- 只读代码审查：无 P0–P3 finding。

### 受影响文件

- `docs/agents/build-and-test.md`
- `Easydict.xcodeproj/project.pbxproj`
- `EasydictTests/Service/Codex/ChatGPTSignIn/CodexAccountTestSupport.swift`
- `EasydictTests/Service/Codex/ChatGPTSignIn/CodexComponentStoreTests.swift`
- `docs/exec-plans/completed/2026-11/2026-11-27-worktree-cas-build-cache.md`
- `docs/histories/2026-11/2026-11-27-worktree-cas-build-cache.md`

### 后续事项

- None
