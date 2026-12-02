## 2026-12-02 | 任务：优化 Agent 编译缓存管理与过期 DerivedData 自动清理

**Links:** [执行计划](../../exec-plans/completed/2026-12/2026-12-02-optimize-agent-build-cache.md)

### 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Gemini 4 Neon (High)`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

清理已合入或失效的 DerivedData 目录，并落地编译缓存上限、CAS 目录迁移、checkout 文件锁、过期 worktree 自动回收与本地 IDE 前缀映射优化。

### 变更

- 新增 `.agents/scripts/agent-xcodebuild.py` 并将 `.agents/scripts/agent-xcodebuild.sh` 改为薄包装入口；默认 CAS 迁至 `~/Library/Caches/Easydict/CompilationCache.noindex`，默认传入 `COMPILATION_CACHE_LIMIT_SIZE=4G` 并按 Xcode `parseSizeLimit` 契约校验 `^(0|[1-9][0-9]*[KMGT]?)$`。
- `.agents/scripts/prewarm-source-packages.py` 增加 `checkout_lock`（`.easydict-build.lock`）、`checkout_dir_name`、锁感知 `SourcePackages` 预热与 `prune_derived_data`（清理孤儿或闲置超过 3 天的 checkout 目录，跳过持锁目录并至少保留一份可用 `SourcePackages` 种子）。
- 更新 `.agents/scripts/README.md` 与 Git 忽略的本机 `Easydict-debug.local.xcconfig`（补齐 `SWIFT_ENABLE_PREFIX_MAPPING=YES`、`CLANG_ENABLE_PREFIX_MAPPING=YES` 与 `COMPILATION_CACHE_LIMIT_SIZE=4G`）。
- 清理本机已合入的 `Easydict-Agent` 旧目录（`codex_worktrees_fa39_*`、`codex_worktrees_3209_*`）；旧 `Easydict-Agent/CompilationCache.noindex` 因仍被 `lldb-rpc-server` 映射保留未动。

### 设计意图

将可随时丢弃的 checkout 产物与跨工作树共享的 CAS 物理隔离，同时在脚本层补齐容量上限、文件锁与 3 天/孤儿回收，避免 `DerivedData` 随多 worktree 并行开发无限膨胀，并防止清理工具误删热编译缓存。

### 验证

- `bash -n .agents/scripts/agent-xcodebuild.sh`、`/usr/bin/python3 -B -m py_compile`、`git diff --check` 全部通过。
- 沙盒单元测试（CAS 上限格式、环境变量/参数 `ENABLE_PREVIEWS` 拦截、`checkout_lock` 排他/共享锁、`prune_derived_data` 各场景）全部通过。
- `.agents/scripts/agent-xcodebuild.sh build CODE_SIGNING_ALLOWED=NO` 真实 Debug 构建通过（`561s`, `exit 0`, `Compilation cache: 765 hits / 3301 cacheable tasks (23%)`, 新 CAS 目录 `1.8G`）；`.agents/scripts/agent-xcodebuild.sh --help` 与 `.agents/scripts/agent-xcodebuild.sh prune` 通过。

### 受影响文件

- `.agents/scripts/agent-xcodebuild.py`
- `.agents/scripts/agent-xcodebuild.sh`
- `.agents/scripts/prewarm-source-packages.py`
- `.agents/scripts/README.md`
- 本文件及归档执行计划

### 后续事项

- 待当前 Xcode 调试会话停止后，可手动删除旧 `~/Library/Developer/Xcode/DerivedData/Easydict-Agent/CompilationCache.noindex`（与 `BuildTools-fmjdxwuxuevpvcgymftnjtvqjtsr`）。
