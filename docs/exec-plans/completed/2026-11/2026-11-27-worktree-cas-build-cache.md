# 多工作树 Xcode CAS 编译缓存与冷构建提速

- 状态：completed
- 创建日期：2026-11-27
- 完成日期：2026-11-29
- 负责人：isfeng
- 关联 Issue/PR：none

## 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Unknown`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

## 背景

多 Agent 并行使用 git worktree 开发时，每个 worktree 必须隔离 `-derivedDataPath`，导致新
worktree 冷编译与构建时间过长。Xcode 27.2 支持全局共享 CAS 编译缓存与 Swift/Clang Prefix
Mapping，但直接套用通用命令在 Easydict 上存在 `#filePath` 测试失效、SwiftPM 路径未映射、
`SWIFT_ENABLE_EXPLICIT_MODULES` 警告、`BuildTools`（`swiftformat`）重复冷编译（实测冷构建
`652.44s`）以及新 worktree 缺少被 `.gitignore` 忽略的 `Easydict-debug.local.xcconfig` 等问题。

## 目标与范围

- 目标结果：建立独立 DerivedData + 共享 CAS + Prefix Mapping + 关闭 CLI Index Store 的
  多工作树加速工作流，配套修复测试路径依赖、缓存 `BuildTools` `swiftformat` 二进制，并
  记录 APFS CoW `SourcePackages` 预热与新 worktree 签名处理方案。
- 允许修改路径：
  - `docs/agents/build-and-test.md`
  - `Easydict.xcodeproj/project.pbxproj`
  - `EasydictTests/Service/Codex/ChatGPTSignIn/CodexAccountTestSupport.swift`
  - `EasydictTests/Service/Codex/ChatGPTSignIn/CodexComponentStoreTests.swift`
  - `docs/exec-plans/active/2026-11-27-worktree-cas-build-cache.md`
  - `docs/exec-plans/completed/2026-11/2026-11-27-worktree-cas-build-cache.md`
  - `docs/histories/2026-11/2026-11-27-worktree-cas-build-cache.md`
- 同任务 history：`docs/histories/2026-11/2026-11-27-worktree-cas-build-cache.md`
- 用户限制：CAS 路径放在 `~/Library/Developer/Xcode/DerivedData/Easydict-Agent/CompilationCache.noindex`；
  仅执行本地提交，不 push；不更改 `codeql.yml` 与 `release-build.sh`。
- 非目标：不修改 Release 归档、CI CodeQL 或生产应用功能代码。
- 验收标准：
  - `plutil -lint Easydict.xcodeproj/project.pbxproj` 与 `Format` 脚本 `sh -n` 通过。
  - Prefix Mapping 下 `CodexAccountTests`、`CodexAccountRecoveryTests`、`CodexRuntimeTests`、
    `CodexComponentStoreTests` 全部通过。
  - 新 worktree 冷构建命中共享 CAS，且不生成 `BuildTools/.build`；双 worktree 并发构建安全完成。

## 工作计划

1. 创建活动执行计划并修复两处 Codex 测试的 `#filePath` 路径读取。
2. 更新 `Easydict.xcodeproj/project.pbxproj` 的 `Format` 构建阶段，按 `BuildTools` 依赖哈希缓存
   `swiftformat` 二进制。
3. 更新 `docs/agents/build-and-test.md`，补充共享 CAS、Prefix Mapping、`SWIFT_ENABLE_EXPLICIT_MODULES=YES`、
   APFS CoW 预热与新 worktree `Easydict-debug.local.xcconfig` 规范。
4. 在主工作树与临时第二 worktree 实测构建、Codex 测试、CAS 命中率、并发安全与静态检查。
5. 执行代码审查，完成并归档计划，补写 history 并创建本地提交。

## 风险与决策

- 决策：使用 `CodexRuntimeDescriptor.load(release:)` 替代 `#filePath` 回溯目录，复用已打包至
  `Easydict-debug.app` 的 `CodexRuntime` 清单与目录文件。
- 决策：`BuildTools` 缓存放在 `~/Library/Caches/Easydict/BuildTools/<hash>/swiftformat`，原子写入，
  缓存目录不可写时回退本地构建结果并仍执行格式化。
- 决策：在 `cas_flags` 中加入 `SWIFT_ENABLE_EXPLICIT_MODULES=YES`，并同步映射 `$worktree_root=/^wt`
  与 `$agent_dd=/^dd`。
- 决策：新 worktree 缺少 `Easydict-debug.local.xcconfig` 时，实测与文档均明确可从主工作树复制或使用
  `CODE_SIGNING_ALLOWED=NO`。

## 进度

- [x] 创建活动执行计划
- [x] 修复 Codex 测试 `#filePath` 依赖
- [x] 更新 `Format` Build Phase 缓存 `swiftformat`
- [x] 更新 `docs/agents/build-and-test.md`
- [x] 实测单/双 worktree 构建、测试、CAS 命中率与并发构建
- [x] 代码审查与归档提交

## 验证

- `plutil -lint Easydict.xcodeproj/project.pbxproj`：通过（`OK`）；提取 `Format` 脚本 `sh -n` 通过。
- `git diff --check` 与文档新增行显示列宽（≤100 列）检查：通过。
- 主工作树 `xcodebuild build-for-testing`（含共享 CAS + Prefix Mapping）：成功（267s），
  `CompilationCacheMetrics: 1285 hits / 3423 cacheable tasks (38%)`，`swiftformat` 二进制已缓存至
  `~/Library/Caches/Easydict/BuildTools/<hash>/swiftformat`，SwiftLint 无新增警告。
- 主工作树 `xcodebuild test-without-building`（`CodexAccountTests`、`CodexAccountRecoveryTests`、
  `CodexRuntimeTests`、`CodexComponentStoreTests`）：4 个 suite 共 44 项测试全部通过（17.690s）。
- 第二 worktree（`/tmp/easydict-cas-verify`，空 `Build/` + APFS CoW `SourcePackages` 预热 14s）冷构建：
  成功（142s），`CompilationCacheMetrics: 3255 hits / 3284 cacheable tasks (99%)`，共享 CAS 占用
  `2.3G`，且未生成 `/tmp/easydict-cas-verify/BuildTools/.build`。
- 双 worktree 并发 `xcodebuild build`（共享同一 CAS 目录）：两个进程同时完成（62s，exit 0）。
- 只读代码审查（`git diff` 对照 `55fa72c27`）：无 P0–P3 finding。

## 完成条件

- 全部静态检查、Prefix Mapping 测试、双 worktree CAS 与并发实测通过。
- 完成只读代码审查并修复所有有效 finding。
- 更新本计划并归档至 `completed/2026-11/`，生成 history 并完成本地提交。
