## 2026-12-02 | 任务：优化 Agent 编译缓存管理与过期清理并加固限容策略

**Links:** [执行计划](../../exec-plans/completed/2026-12/2026-12-02-optimize-agent-build-cache.md) · 前置提交 `a987c4e73`

### 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Gemini 4 Neon (High)`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

清理已合入或失效的 DerivedData 目录，迁出共享 CAS 并设置容量上限与超过 3 天/孤儿目录自动回收；经 Codex 审查协调后，将默认 `COMPILATION_CACHE_LIMIT_SIZE` 提高至 `16G` 并修复审查指出的并发与边界问题。

### 变更

- 新增 `.agents/scripts/agent-xcodebuild.py` 并将 `.agents/scripts/agent-xcodebuild.sh` 改为薄包装入口；默认 CAS 迁至 `~/Library/Caches/Easydict/CompilationCache.noindex`，默认上限设为 `16G`（按 `^(0|[1-9][0-9]*)([KMGT]?)$` 与 `<= Int64.max` 同时校验环境变量及命令行 `COMPILATION_CACHE_LIMIT_SIZE=` 覆盖）。
- `.agents/scripts/prewarm-source-packages.py` 补充无新建/不跟随软链/`touch=False` 锁选项、`.checkout-meta.json` 独立 clone 归属区分、锁内 TOCTOU 复核、严格 `.pruning-*` 匹配、复用锁与 pins 的保底种子校验，以及先暂存重定位后再执行 Git 校验的完整隔离预热流程。
- 更新 `.agents/scripts/README.md` 与 Git 忽略的本机 `Easydict-debug.local.xcconfig`（同步 `COMPILATION_CACHE_LIMIT_SIZE = 16G`、`SWIFT_ENABLE_PREFIX_MAPPING = YES`、`CLANG_ENABLE_PREFIX_MAPPING = YES`，并明确 `SIZE` 优先与清理工具排除建议）。

### 设计意图

结合 LLVM 两代滚动回收机制（单代超过 `LIMIT_SIZE / 2` 换代），`16G` 上限为多 worktree 共享热缓存提供约 `8G` 单代空间；锁内复核、已有锁要求与独立 clone 元数据避免清理逻辑误伤旧入口目录或其它本地 clone。

### 验证

- `bash -n .agents/scripts/agent-xcodebuild.sh`、`/usr/bin/python3 -B -m py_compile`、`git diff --check` 全部通过。
- 沙盒单元测试覆盖 `16G` 默认值、Int64 溢出与 CLI 非法 `COMPILATION_CACHE_LIMIT_SIZE` 拒绝、`nan`/`inf` 保留天数拒绝、无锁旧目录保护、独立 clone 区分、TOCTOU `touch=False`、严格 `.pruning-*` 清理、损坏种子下最后可用种子保底与缺失 artifact 预热拒绝，全部通过。
- `.agents/scripts/agent-xcodebuild.sh build CODE_SIGNING_ALLOWED=NO` 真实构建（首轮 `561s`, `765/3301` 命中；`16G` 加固后增量 `43s`, `exit 0`）及 `.agents/scripts/agent-xcodebuild.sh --help`、`prune` 均通过。

### 受影响文件

- `.agents/scripts/agent-xcodebuild.py`
- `.agents/scripts/agent-xcodebuild.sh`
- `.agents/scripts/prewarm-source-packages.py`
- `.agents/scripts/README.md`
- 本文件及归档执行计划

### 后续事项

- 待当前 Xcode 调试会话停止后，可手动删除旧 `~/Library/Developer/Xcode/DerivedData/Easydict-Agent/CompilationCache.noindex`（与 `BuildTools-fmjdxwuxuevpvcgymftnjtvqjtsr`）。
