# Xcode 构建与测试

`agent-xcodebuild.sh` 为当前 Easydict 工作树构建本地 Debug 产物。关于选择哪些测试和何时做 UI 验收，见[构建与测试](../../docs/agents/build-and-test.md)。

## 使用

从仓库根目录运行下列命令。在其他目录调用时使用脚本的绝对路径。

```bash
.agents/scripts/agent-xcodebuild.sh build
.agents/scripts/agent-xcodebuild.sh test -only-testing:EasydictTests/UtilityFunctionsTests

# 多次运行测试时，在同一 DerivedData 下先构建一次，再复用兼容的测试产物
.agents/scripts/agent-xcodebuild.sh build-for-testing
.agents/scripts/agent-xcodebuild.sh test-without-building -only-testing:EasydictTests/UtilityFunctionsTests

# 手动触发过期 Agent DerivedData 清理（孤儿 worktree 或闲置超过 3 天）
.agents/scripts/agent-xcodebuild.sh prune
```

脚本固定使用 `Easydict.xcworkspace`、`Easydict` scheme 和 Debug 配置，其他 Xcode 参数跟在动作后。需要锁定依赖时加 `-onlyUsePackageVersionsFromResolvedFile`。同一 checkout 通过 `.easydict-build.lock` 串行互斥，日志末尾显示耗时、DerivedData、CAS 和退出码。接入 `xcbeautify` 等管道时先设置 `set -o pipefail`。

## 工作树与编译缓存

| 环境变量 | 默认行为 | 何时设置 |
| --- | --- | --- |
| `EASYDICT_AGENT_DERIVED_DATA_PATH` | 产物位于 `~/Library/Developer/Xcode/DerivedData/Easydict-Agent/<checkout-id>`，标识由工作树路径派生 | 同一工作树并发构建时，为每个构建指定独立的绝对路径 |
| `EASYDICT_AGENT_CAS_PATH` | 工作树共用 `~/Library/Caches/Easydict/CompilationCache.noindex` | 隔离编译缓存时指定绝对路径 |
| `EASYDICT_AGENT_CAS_LIMIT_SIZE` | 默认传入 `COMPILATION_CACHE_LIMIT_SIZE=4G` | 需要调整容量上限时设为 `0` 或带 `K`/`M`/`G`/`T` 后缀的值（如 `8G`） |
| `EASYDICT_AGENT_DISABLE_CAS` | 构建启用共享 CAS、Swift/Clang 前缀映射并关闭 CLI 索引 | 设为 `1` 可使用真实源码路径调试，或在沙盒无法使用 CAS 时回退 |
| `EASYDICT_AGENT_PRUNE_DAYS` | 默认构建时自动清理孤儿 worktree 及闲置超过 `3` 天的空闲 checkout 目录 | 需要调整保留天数时设置；设为 `0` 可关闭自动清理 |
| `EASYDICT_AGENT_DISABLE_PRUNE` | 自动清理开启（至少保留一份可用 `SourcePackages` 种子，跳过持锁目录） | 设为 `1` 可跳过清理 |

首次构建时，[依赖预热脚本](prewarm-source-packages.py) 按 `Package.resolved` 查找匹配的本机空闲 Agent（带共享锁）或 IDE 依赖，在支持克隆的卷上复制 `SourcePackages`，核对实际 Git 修订及工作树状态，重写路径后原子发布。缺少可用种子时由 Xcode 解析依赖。

- 缓存命中以编译日志为准，纯增量构建可能没有指标。逐任务诊断附加 `COMPILATION_CACHE_ENABLE_DIAGNOSTIC_REMARKS=YES`，容量上限默认 `4G`，也可按需附加 `COMPILATION_CACHE_LIMIT_PERCENT`。清理损坏产物时只清理对应 checkout 并确认目录没有在用；清理共享 CAS 前确认各工作树及 Xcode 调试会话均已结束。
- 工作树、DerivedData 或 CAS 路径含等号、双引号、美元符号、反斜杠或换行时，脚本自动关闭 CAS。`AXSwift` 的 Swift 4 target 可能提示需要 explicit modules。SwiftFormat 随项目构建运行，工具二进制按锁定依赖缓存在本机。
- 新工作树需要本机签名时，可从主工作树复制 Git 忽略的 `Easydict-debug.local.xcconfig`。无需签名的构建可附加 `CODE_SIGNING_ALLOWED=NO`。沿用项目 bundle ID，除非用户要求覆盖。Release、Archive 和 CodeQL 使用各自的入口，直接调用 xcodebuild 时显式指定 DerivedData。

## 可选的 IDE 缓存配置

要让本机 Easydict Debug 在保留真实源码路径与断点的同时复用 SDK/工具链的编译缓存，可在 `Easydict-debug.local.xcconfig` 添加以下设置。IDE 使用自己的 DerivedData、索引和项目源码路径。实际对照方法见[本机对照记录](../../docs/histories/2026-11/2026-11-30-agent-xcodebuild.md)。

```xcconfig
COMPILATION_CACHE_ENABLE_CACHING = YES
COMPILATION_CACHE_CAS_PATH = $(HOME)/Library/Caches/Easydict/CompilationCache.noindex
COMPILATION_CACHE_LIMIT_SIZE = 4G
SWIFT_ENABLE_PREFIX_MAPPING = YES
CLANG_ENABLE_PREFIX_MAPPING = YES
SWIFT_ENABLE_PROJECT_PREFIX_MAPPING = NO
CLANG_ENABLE_PROJECT_PREFIX_MAPPING = NO
```
