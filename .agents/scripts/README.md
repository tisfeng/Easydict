# Agent 构建与预检脚本

`.agents/scripts/` 提供 Easydict 的确定性构建、预检与 Debug 实例管理入口。触发条件与验收边界见[构建与测试](../../docs/agents/build-and-test.md)。

## 构建与测试（`agent-xcodebuild.sh`）

从仓库根目录运行下列命令（其他目录调用时使用绝对路径）：

```bash
.agents/scripts/agent-xcodebuild.sh build
.agents/scripts/agent-xcodebuild.sh test -only-testing:EasydictTests/UtilityFunctionsTests

# 多次运行测试时，在同一 DerivedData 下先构建一次，再复用兼容的测试产物
.agents/scripts/agent-xcodebuild.sh build-for-testing
.agents/scripts/agent-xcodebuild.sh test-without-building -only-testing:EasydictTests/UtilityFunctionsTests

# 手动触发过期 Agent DerivedData 清理（孤儿 worktree 或闲置超过 3 天）
.agents/scripts/agent-xcodebuild.sh prune
```

脚本固定使用 `Easydict.xcworkspace`、`Easydict` scheme 和 Debug 配置，其他 Xcode 参数跟在动作后。需要锁定依赖时加 `-onlyUsePackageVersionsFromResolvedFile`。每个 DerivedData 目录使用自己的 `.easydict-build.lock` 避免并发争用；接入 `xcbeautify` 等管道时先设置 `set -o pipefail`。在构建动作（`build`、`build-for-testing`、`test`）下，脚本会汇总 `Project warnings` 并在存在项目自身编译器或 SwiftLint 警告时返回非零退出码；第三方依赖或工具链提示另记为 `Other warnings`。

## 静态预检（`agent-preflight.py`）

```bash
.agents/scripts/agent-preflight.py                      # 检查未提交变更、相关 Skill 测试与 SwiftLint
.agents/scripts/agent-preflight.py --base <ref>         # 包含 <ref>..HEAD 已提交范围
.agents/scripts/agent-preflight.py --skip-swiftlint     # 跳过 SwiftLint
.agents/scripts/agent-preflight.py --skip-skill-tests   # 跳过自动触发的项目专属 Skill 测试
```

统一检查空白与冲突标记、Shell/Python 语法、JSON/`.xcstrings` 合法性与新增 key 命名、新增源码文件命名与作者头、Markdown 相对链接/锚点、受影响的项目专属 Skill 测试（`maintainer-inbox` / `release-easydict`）以及 `swiftlint lint --strict`。

## Debug 实例管理（`agent-debug-app.py`）

```bash
.agents/scripts/agent-debug-app.py status           # 只读查看运行实例与 Xcode 会话
.agents/scripts/agent-debug-app.py stop             # 停止冲突的 Debug 实例或 Xcode 调试会话
.agents/scripts/agent-debug-app.py launch           # 启动当前 worktree 构建的 Debug 包并核对 PID
.agents/scripts/agent-debug-app.py cleanup          # 退出测试实例并恢复先前停止的 Xcode 会话
```

仅操作 `com.izual.Easydict-debug`，绝不触碰正式版 `com.izual.Easydict`。状态持久化在被忽略的 `.tmp/agent-debug-session.json`。

## 工作树与编译缓存

| 环境变量 | 默认行为 | 何时设置 |
| --- | --- | --- |
| `EASYDICT_AGENT_DERIVED_DATA_PATH` | 产物位于 `~/Library/Developer/Xcode/DerivedData/Easydict-Agent/<checkout-id>`，标识由工作树路径派生 | 同一工作树并发构建时，为每个构建指定独立的绝对路径 |
| `EASYDICT_AGENT_CAS_PATH` | 工作树共用 `~/Library/Caches/Easydict/CompilationCache.noindex` | 隔离编译缓存时指定绝对路径 |
| `EASYDICT_AGENT_CAS_LIMIT_SIZE` | 默认传入 `COMPILATION_CACHE_LIMIT_SIZE=16G` | 需要调整容量上限时设为 `0`（不限）、纯正整数（单位字节）或带大写 `K`/`M`/`G`/`T` 后缀的值 |
| `EASYDICT_AGENT_DISABLE_CAS` | 构建启用共享 CAS、Swift/Clang 前缀映射并关闭 CLI 索引 | 设为 `1` 可使用真实源码路径调试，或在沙盒无法使用 CAS 时回退 |
| `EASYDICT_AGENT_PRUNE_DAYS` | 使用默认 DerivedData 路径时，自动清理孤儿 worktree 与闲置超过 `3` 天的空闲目录 | 需要调整保留天数时设置；设为 `0` 关闭清理 |
| `EASYDICT_AGENT_DISABLE_PRUNE` | 自动清理开启（会尝试保留一份匹配的 `SourcePackages` 种子） | 设为 `1` 可跳过清理 |
| `EASYDICT_AGENT_ALLOW_WARNINGS` | 存在项目自身编译器或 SwiftLint 警告时构建失败 | 仅临时排障时设为 `1`；交付门禁禁止使用 |

- 首次构建时由 [prewarm-source-packages.py](prewarm-source-packages.py) 按 `Package.resolved` 复用本机匹配的 `SourcePackages` 种子，无可用种子时回退 Xcode 解析。
- `COMPILATION_CACHE_LIMIT_SIZE` 优先级高于 `COMPILATION_CACHE_LIMIT_PERCENT`；使用第三方缓存清理工具时建议排除 `~/Library/Caches/Easydict/CompilationCache.noindex`。
- 新工作树需要本机签名时可从主工作树复制 `Easydict-debug.local.xcconfig`，无需签名时附加 `CODE_SIGNING_ALLOWED=NO`。

## 可选的 IDE 缓存配置

要让本机 Easydict Debug 在保留真实源码路径与断点的同时复用 SDK/工具链的编译缓存，可在 `Easydict-debug.local.xcconfig` 添加以下设置。实际对照方法见[本机对照记录](../../docs/histories/2026-11/2026-11-30-agent-xcodebuild.md)。

```xcconfig
COMPILATION_CACHE_ENABLE_CACHING = YES
COMPILATION_CACHE_CAS_PATH = $(HOME)/Library/Caches/Easydict/CompilationCache.noindex
COMPILATION_CACHE_LIMIT_SIZE = 16G
SWIFT_ENABLE_PREFIX_MAPPING = YES
CLANG_ENABLE_PREFIX_MAPPING = YES
SWIFT_ENABLE_PROJECT_PREFIX_MAPPING = NO
CLANG_ENABLE_PROJECT_PREFIX_MAPPING = NO
```
