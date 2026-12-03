## 2026-12-03 | 任务：加固 Agent 依赖种子校验与 CAS 百分比模式支持

**Links:** `6cca0c041` · [2026-12-02-optimize-agent-build-cache.md](2026-12-02-optimize-agent-build-cache.md)

### 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Gemini 4 Neon (High)`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

复核周度代码维护建议后，修复 DerivedData 清理时对 `SourcePackages` 依赖种子的浅校验误判，以及构建脚本拒绝 CAS 百分比模式参数的问题，并补充单元测试与真实构建验证。

### 变更

- 在 [`.agents/scripts/prewarm-source-packages.py`](../../../.agents/scripts/prewarm-source-packages.py) 中抽离路径字符校验 `_has_supported_path_chars` 与引用校验 `_validate_seed_references`，改进 `matches_lockfile`（先核对目录结构、边界与 pins，再按需执行 Git 校验），并让 `_has_valid_seed` 与预热保持同一校验口径（Git `HEAD`、干净工作树、路径字符及远端产物/alternates 存在性）；清理阶段对非当前构建目录的 peer 加共享锁，对已持排他锁的 `current_directory` 免重入加锁，挑选保底种子按 `last_used` 降序短路返回。
- 在 [`.agents/scripts/agent-xcodebuild.py`](../../../.agents/scripts/agent-xcodebuild.py) 中新增 `validate_cas_percent`（校验 `0..100` 整数）并允许命令行显式传入空值 `COMPILATION_CACHE_LIMIT_SIZE=`；当仅传入 `COMPILATION_CACHE_LIMIT_PERCENT=` 时自动注入 `COMPILATION_CACHE_LIMIT_SIZE=` 覆盖默认值与 `.local.xcconfig`，同时跳过对未使用 `EASYDICT_AGENT_CAS_LIMIT_SIZE` 环境变量的校验。
- 更新 [`.agents/scripts/README.md`](../../../.agents/scripts/README.md) 中 CAS 百分比模式用法与沙盒单测入口说明，并新增 [`.agents/scripts/test_agent_xcodebuild.py`](../../../.agents/scripts/test_agent_xcodebuild.py)（18 项隔离沙盒单元测试）。

### 设计意图

统一清理与预热两端的种子有效性定义，防止含未跟踪文件、修订不符、损坏 alternates 或缺失远端产物的 `SourcePackages` 挤掉唯一可用的旧种子；同时使命令行百分比模式参数行为与文档及 `Easydict-debug.local.xcconfig` 优先级关系保持一致。本次仅修改脚本、脚本说明及新增脚本单测，Copilot 用户指南未改动。

### 验证

- `bash -n .agents/scripts/agent-xcodebuild.sh`、`/usr/bin/python3 -B -m py_compile .agents/scripts/agent-xcodebuild.py .agents/scripts/prewarm-source-packages.py .agents/scripts/test_agent_xcodebuild.py`、`git diff --check`：均通过。
- `/usr/bin/python3 -B .agents/scripts/test_agent_xcodebuild.py -v`：18 项沙盒测试全部通过（`OK`，6.449s / 8.830s）。
- `.agents/scripts/agent-xcodebuild.sh build COMPILATION_CACHE_LIMIT_PERCENT=101`：按预期在调用 `xcodebuild` 前返回退出码 `2`。
- `.agents/scripts/agent-xcodebuild.sh prune`：通过（exit 0）。
- `.agents/scripts/agent-xcodebuild.sh build CODE_SIGNING_ALLOWED=NO COMPILATION_CACHE_LIMIT_SIZE= COMPILATION_CACHE_LIMIT_PERCENT=50`：通过（142s，exit 0，成功预热 `SourcePackages`，CAS 命中 `3226 hits / 3255 cacheable tasks (99%)`）。
- `.agents/scripts/agent-xcodebuild.sh build CODE_SIGNING_ALLOWED=NO COMPILATION_CACHE_LIMIT_PERCENT=50`：增量构建通过（47s，exit 0，自动注入 `COMPILATION_CACHE_LIMIT_SIZE=`）。

### 受影响文件

- `.agents/scripts/prewarm-source-packages.py`
- `.agents/scripts/agent-xcodebuild.py`
- `.agents/scripts/test_agent_xcodebuild.py`
- `.agents/scripts/README.md`
- 本记录文件

### 后续事项

- None
